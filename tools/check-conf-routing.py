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

Only single-ACL `use_backend ... if <acl>` / single-condition `http-request
... if <acl>` forms are analyzed; anything more complex (multi-ACL `and`/
`or`, `unless`) is intentionally left unflagged rather than risk a wrong
inference -- see MATCHABLE_METHODS and the parsing functions below.

Usage:
    check-conf-routing.py --conf-dir prod/conf.d
    check-conf-routing.py --conf-dir ubi10/conf.d   # tracked demo, CI smoke test

Exit status: 0 if clean, 1 if findings were reported, 2 on a usage/parse error.
"""
import argparse
import glob
import os
import re
import sys
from collections import defaultdict

BLOCK_RE = re.compile(r"^\s*(?P<kind>frontend|backend)\s+(?P<name>\S+)\s*$")
ACL_HOST_RE = re.compile(
    r"^\s*acl\s+(?P<name>\S+)\s+(?P<subject>var\(txn\.txnhost\)|req\.ssl_sni|hdr\(host\))"
    r"\s+-m\s+(?P<method>beg|end|sub|str)\s+(?:-i\s+)?(?P<pattern>\S+)\s*$"
)
ACL_HTTP_AUTH_RE = re.compile(r"^\s*acl\s+(?P<name>\S+)\s+http_auth\((?P<userlist>\S+)\)\s*$")
USE_BACKEND_RE = re.compile(r"^\s*use_backend\s+(?P<backend>\S+)\s+if\s+(?P<acl>\S+)\s*$")
HTTP_REQUEST_AUTH_RE = re.compile(r"^\s*http-request\s+(?:auth|deny|tarpit)\b.*?\b(?:if|unless)\s+(?P<cond>.+?)\s*$")

# Only methods where "does pattern A's match set contain pattern B's match
# set" has a cheap, unambiguous answer. `reg` is skipped on purpose -- two
# regexes' relative specificity isn't decidable by string comparison.
MATCHABLE_METHODS = {"beg", "end", "sub", "str"}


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
        if current is not None:
            current["lines"].append((text, path, lineno))
    return blocks


def shadows(method, pattern_earlier, pattern_later):
    """True if pattern_earlier's match set contains pattern_later's, i.e. an
    earlier `use_backend ... if` rule using pattern_earlier would already
    have claimed every request pattern_later was meant to catch."""
    pe, pl = pattern_earlier.lower(), pattern_later.lower()
    if pe == pl:
        return True
    if method == "beg":
        return pl.startswith(pe)
    if method == "end":
        return pl.endswith(pe)
    if method == "sub":
        return pe in pl
    if method == "str":
        return False  # exact-match only shadows an identical pattern, handled above
    return False


def analyze_block(block):
    acls = defaultdict(list)  # acl name -> [(subject, method, pattern, file, lineno)]
    http_auth_acls = {}  # acl name -> (userlist, file, lineno)
    use_backend_order = []  # [(acl_name, backend, file, lineno)] in file order
    auth_referenced = set()

    for text, path, lineno in block["lines"]:
        m = ACL_HOST_RE.match(text)
        if m:
            acls[m.group("name")].append((m.group("subject"), m.group("method"), m.group("pattern"), path, lineno))
            continue
        m = ACL_HTTP_AUTH_RE.match(text)
        if m:
            http_auth_acls[m.group("name")] = (m.group("userlist"), path, lineno)
            continue
        m = USE_BACKEND_RE.match(text)
        if m:
            use_backend_order.append((m.group("acl"), m.group("backend"), path, lineno))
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
                if m_a not in MATCHABLE_METHODS:
                    continue
                for subj_b, m_b, pat_b, flb, llb in acls.get(acl_b, []):
                    if subj_a != subj_b or m_a != m_b:
                        continue
                    if shadows(m_a, pat_a, pat_b):
                        dup = pat_a.lower() == pat_b.lower()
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

    return shadow_findings, auth_gap_findings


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
    for block in blocks:
        shadow_findings, auth_gap_findings = analyze_block(block)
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

    total = len(all_shadow) + len(all_auth_gap)
    if total == 0:
        print(f"OK: {len(blocks)} frontend/backend block(s) checked, no shadowing or auth gaps found.")
        return 0

    print(f"Checked {len(blocks)} block(s): {len(all_shadow)} shadow/dead-criterion finding(s), "
          f"{len(all_auth_gap)} auth-gap finding(s).")
    return 1


if __name__ == "__main__":
    sys.exit(main())
