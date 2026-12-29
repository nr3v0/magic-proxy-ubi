#!/usr/bin/env python3
"""Catch two classes of HAProxy conf.d bugs that `haproxy -c` cannot see,
because both are about meaning, not syntax -- `haproxy -c` happily accepts
dangling-but-syntactically-valid ACL orderings.

1. ACL shadowing: in a frontend, `use_backend <B> if <acl>` rules fire in
   file order, first match wins. If an earlier rule's ACL criterion is a
   prefix/substring/suffix of (or identical to) a later rule's criterion on
   the same subject and method, the earlier rule steals all the later
   rule's traffic -- silently, since both rules are individually valid.
   Real example found by hand in this repo: `plex-acl` (-m beg "plex"),
   evaluated before `plextank-acl` (-m beg "plextank"), silently routed
   every plextank.* request to be-plex_ipvANY instead of be-plextank_ipvANY.
   The identical-pattern case of this same check also catches a dead/
   duplicate ACL criterion copy-pasted from a sibling ACL (found in this
   repo's `ospi-acl`, which had a stray `sprinklers.revoweb` line that could
   never fire because `sprinklers-acl`'s own use_backend rule already
   claimed it earlier).

2. Missing auth enforcement: a backend defines `acl <name> http_auth(...)`
   (the gate) but never actually references that ACL in an `http-request
   auth/deny/tarpit ... if/unless <cond>` line (the enforcement) -- so the
   backend looks gated but is wide open. Real example: this repo's
   `be-octocam.cfg` defined `access-backend`/`acme-access` but never
   enforced them, unlike its 6 sibling files using the same pattern.

Rules with one condition are analyzed, either a named ACL or an inline
`{ ... }`. Anything more complex (several ACLs, `unless`) is left unflagged
rather than risk a wrong inference; the summary says how many rules were
skipped, so an "OK" that checked nothing is visible.

Usage:
    check-conf-routing.py --conf-dir ../magic-proxy-config/environments/prod/conf.d
    check-conf-routing.py --conf-dir ubi10/conf.d   # tracked demo, CI smoke test

Exit status: 0 if clean, 1 if findings were reported, 2 on a usage/parse error.
"""
import argparse
import glob
import os
import re
import sys
from collections import defaultdict

BLOCK_RE = re.compile(r"^\s*(?P<kind>frontend|backend|listen)\s+(?P<name>[^\s#]+)(?:\s+from\s+\S+)?\s*(?:#.*)?$")
# Any other section ends the current block.
SECTION_RE = re.compile(r"^(?:global|defaults|userlist|peers|resolvers|cache|program|ring|mailers|crt-store)\b")
HOST_CRITERION = (
    r"(?P<subject>var\(txn\.txnhost\)|req\.ssl_sni|(?:req\.)?hdr\(host\)(?:,[\w,()]+)?)"
    r"\s+(?:-i\s+)?-m\s+(?P<method>beg|end|sub|str)\s+(?:-i\s+)?(?P<patterns>\S.*?)"
)
ACL_HOST_RE = re.compile(r"^\s*acl\s+(?P<name>\S+)\s+" + HOST_CRITERION + r"\s*$")
INLINE_HOST_RE = re.compile(r"^\{\s+" + HOST_CRITERION + r"\s+\}$")
ACL_HTTP_AUTH_RE = re.compile(r"^\s*acl\s+(?P<name>\S+)\s+http_auth\((?P<userlist>\S+)\)\s*$")
USE_BACKEND_RE = re.compile(r"^\s*use_backend\s+(?P<backend>\S+)\s+(?P<word>if|unless)\s+(?P<cond>\S.*?)\s*$")
HTTP_REQUEST_AUTH_RE = re.compile(r"^\s*http-request\s+(?:auth|deny|tarpit)\b.*?\b(?:if|unless)\s+(?P<cond>.+?)\s*$")

# `reg` isn't parsed on purpose: two regexes' relative specificity isn't
# decidable by string comparison.


def load_merged_lines(conf_dirs):
    """Concatenate *.cfg files the same way HAProxy itself does: each
    directory's files in lexical order, directories in the order given."""
    lines = []  # (text, file, lineno)
    for d in conf_dirs:
        for path in sorted(glob.glob(os.path.join(d, "*.cfg"))):
            with open(path) as f:
                for lineno, text in enumerate(f, start=1):
                    lines.append((text, path, lineno))
    return lines


def split_blocks(lines):
    """Yield (kind, name, [ (text, file, lineno), ... ]) per frontend/backend,
    preserving merge order. Lines before the first block are dropped."""
    blocks = []
    current = None
    for text, path, lineno in lines:
        m = BLOCK_RE.match(text)
        if m:
            current = {"kind": m.group("kind"), "name": m.group("name"), "lines": []}
            blocks.append(current)
            continue
        if SECTION_RE.match(text):
            current = None
        if current is not None:
            current["lines"].append((text, path, lineno))
    return blocks


def shadows(method_earlier, pattern_earlier, method_later, pattern_later):
    """True if everything the later criterion matches is also matched by the
    earlier one, i.e. the earlier rule already claims all its requests."""
    pe, pl = pattern_earlier.lower(), pattern_later.lower()
    if method_earlier == "str":
        return method_later == "str" and pe == pl
    if method_earlier == "sub":
        return pe in pl
    if method_earlier == "beg":
        return method_later in ("beg", "str") and pl.startswith(pe)
    if method_earlier == "end":
        return method_later in ("end", "str") and pl.endswith(pe)
    return False


def analyze_block(block):
    acls = defaultdict(list)  # acl name -> [(subject, method, pattern, file, lineno)]
    http_auth_acls = {}  # acl name -> (userlist, file, lineno)
    use_backend_order = []  # [(acl_name, backend, file, lineno)] in file order
    auth_referenced = set()
    skipped = 0

    def add_host_criterion(name, m, path, lineno):
        for pattern in m.group("patterns").split():
            acls[name].append((m.group("subject"), m.group("method"), pattern, path, lineno))

    for text, path, lineno in block["lines"]:
        m = ACL_HOST_RE.match(text)
        if m:
            add_host_criterion(m.group("name"), m, path, lineno)
            continue
        m = ACL_HTTP_AUTH_RE.match(text)
        if m:
            http_auth_acls[m.group("name")] = (m.group("userlist"), path, lineno)
            continue
        m = USE_BACKEND_RE.match(text)
        if m:
            cond = m.group("cond")
            inline = INLINE_HOST_RE.match(cond)
            if m.group("word") == "if" and inline:
                name = f"inline rule at line {lineno}"
                add_host_criterion(name, inline, path, lineno)
            elif m.group("word") == "if" and re.fullmatch(r"[^\s{}!]+", cond):
                name = cond
            else:
                skipped += 1
                continue
            use_backend_order.append((name, m.group("backend"), path, lineno))
            continue
        m = HTTP_REQUEST_AUTH_RE.match(text)
        if m:
            for tok in m.group("cond").split():
                auth_referenced.add(tok.lstrip("!"))

    shadow_findings = []
    for i, (acl_a, be_a, fa, la) in enumerate(use_backend_order):
        for acl_b, be_b, fb, lb in use_backend_order[i + 1:]:
            if acl_a == acl_b or be_a == be_b:
                continue
            for subj_a, m_a, pat_a, fla, lla in acls.get(acl_a, []):
                for subj_b, m_b, pat_b, flb, llb in acls.get(acl_b, []):
                    if subj_a != subj_b:
                        continue
                    if shadows(m_a, pat_a, m_b, pat_b):
                        dup = m_a == m_b and pat_a.lower() == pat_b.lower()
                        shadow_findings.append({
                            "dup": dup,
                            "frontend": block["name"],
                            "earlier_acl": acl_a, "earlier_backend": be_a,
                            "earlier_pattern": pat_a, "earlier_loc": f"{fla}:{lla}",
                            "later_acl": acl_b, "later_backend": be_b,
                            "later_pattern": pat_b, "later_loc": f"{flb}:{llb}",
                            "use_backend_loc": f"{fb}:{lb}",
                        })

    auth_gap_findings = []
    for name, (userlist, path, lineno) in http_auth_acls.items():
        if name not in auth_referenced:
            auth_gap_findings.append({
                "backend": block["name"], "acl": name, "userlist": userlist,
                "loc": f"{path}:{lineno}",
            })

    checked = sum(1 for name, *_ in use_backend_order if name in acls)
    skipped += len(use_backend_order) - checked
    return shadow_findings, auth_gap_findings, checked, skipped


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--conf-dir", action="append", required=True, metavar="DIR",
                         help="directory of conf.d/*.cfg fragments (repeatable, merged in the order given)")
    args = parser.parse_args()

    for d in args.conf_dir:
        if not os.path.isdir(d):
            print(f"error: not a directory: {d}", file=sys.stderr)
            return 2

    lines = load_merged_lines(args.conf_dir)
    blocks = split_blocks(lines)

    all_shadow, all_auth_gap = [], []
    checked = skipped = 0
    for block in blocks:
        shadow_findings, auth_gap_findings, n_checked, n_skipped = analyze_block(block)
        checked += n_checked
        skipped += n_skipped
        all_shadow.extend(shadow_findings)
        all_auth_gap.extend(auth_gap_findings)

    if all_shadow:
        print(f"ACL shadowing / dead criteria ({len(all_shadow)}):")
        for f in all_shadow:
            if f["dup"]:
                print(f"  [{f['frontend']}] dead criterion: {f['later_acl']} ({f['later_loc']}) duplicates "
                      f"{f['earlier_acl']}'s pattern {f['earlier_pattern']!r} ({f['earlier_loc']}) -- "
                      f"{f['earlier_acl']} is evaluated first (use_backend {f['earlier_backend']}), so this "
                      f"criterion in {f['later_acl']} can never fire")
            else:
                print(f"  [{f['frontend']}] possible misroute: {f['earlier_acl']} {f['earlier_pattern']!r} "
                      f"({f['earlier_loc']}, -> {f['earlier_backend']}) is evaluated before {f['later_acl']} "
                      f"{f['later_pattern']!r} ({f['later_loc']}, -> {f['later_backend']}) and its pattern "
                      f"matches everything {f['later_acl']}'s does -- traffic meant for {f['later_backend']} "
                      f"may land on {f['earlier_backend']} instead")
        print()

    if all_auth_gap:
        print(f"Auth ACL defined but never enforced ({len(all_auth_gap)}):")
        for f in all_auth_gap:
            print(f"  [{f['backend']}] acl {f['acl']} http_auth({f['userlist']}) ({f['loc']}) is never referenced "
                  f"by an http-request auth/deny/tarpit line -- this gate has no effect")
        print()

    print(f"Read {len(blocks)} block(s): {checked} host rule(s) checked, {skipped} other rule(s) skipped.")
    total = len(all_shadow) + len(all_auth_gap)
    if total == 0:
        print("OK: no shadowing or auth gaps found.")
        return 0

    print(f"Found {len(all_shadow)} shadow/dead-criterion finding(s), "
          f"{len(all_auth_gap)} auth-gap finding(s).")
    return 1


if __name__ == "__main__":
    sys.exit(main())
