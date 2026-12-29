#!/usr/bin/env python3
"""Cross-check an ACME domains file against a TLS-terminating frontend's ACLs.

This repo's ACME agent (ubi10/scripts/acme-agent.sh) issues certs for exactly
the domains listed in ACME_DOMAINS_FILE / ACME_DOMAINS -- a plain, human-
maintained list, with zero awareness of haproxy.cfg/conf.d. That's
intentional (see CLAUDE.md): Host-header ACLs can be loose fragments
(`-m beg`, `-m sub`) rather than literal names, so the domains list can't
always be *derived* from them.

What this script does instead: flag drift between the two, so a human can
fix it.
  - A domain in the file that no ACL in the frontend matches -- possibly a
    stale cert nobody routes to anymore.
  - An ACL in the frontend (i.e. a route real traffic can hit) that no
    domain in the file matches -- traffic to it gets the self-signed
    bootstrap cert instead of a real one.

Only TLS-*terminating* frontends (`bind ... ssl`) in the file are read. In an
SNI-*passthrough* frontend HAProxy never presents a cert, so there's nothing
to cross-check.

Usage:
    check-acme-domains.py --domains path/to/domains.txt \\
        --frontend path/to/conf.d/zz-generated.cfg

Exit status: 0 if every domain and every ACL is matched by the other side,
1 if any drift was found, 2 on a usage/parse error or if no routes were found.
"""
import argparse
import re
import sys
from collections import defaultdict

BLOCK_RE = re.compile(r"^(?P<kind>[a-z][a-z-]*)\b(?:\s+(?P<name>\S+))?")
TLS_BIND_RE = re.compile(r"^\s*bind\s.*\sssl(?:\s|$)")
HOST_CRITERION = (
    r"(?:var\(txn\.txnhost\)|(?:req\.)?hdr\(host\)(?:,[\w,()]+)?)"
    r"\s+(?:-i\s+)?-m\s+(?P<method>beg|end|sub|str|reg)\s+(?:-i\s+)?(?P<patterns>\S.*?)"
)
ACL_RE = re.compile(r"^\s*acl\s+(?P<name>\S+)\s+" + HOST_CRITERION + r"\s*$")
INLINE_RE = re.compile(r"^\s*(?:use_backend|http-request)\s.*?\{\s+" + HOST_CRITERION + r"\s+\}")


def load_domains(path):
    """A line may be one domain, or several comma-separated domains that
    acme-agent.sh issues as SANs on one shared certificate -- check each
    individually against the ACLs regardless of how they're grouped into
    certs."""
    domains = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            for domain in line.split(","):
                domain = domain.strip()
                if domain:
                    domains.append(domain)
    return domains


def load_acls(path):
    """Return {acl_name: [(method, pattern), ...]} from the frontends in path
    that terminate TLS (`bind ... ssl`). Other frontends in the same file
    never present a certificate, so they're ignored. Skips pfSense's
    aclcrt_* cert-bundle helpers, which aren't routes."""
    frontends = []
    current = None
    with open(path) as f:
        for lineno, line in enumerate(f, start=1):
            block = BLOCK_RE.match(line)
            if block:
                current = None
                if block.group("kind") in ("frontend", "listen"):
                    current = {"tls": False, "acls": defaultdict(list)}
                    frontends.append(current)
                continue
            if current is None:
                continue
            if TLS_BIND_RE.match(line):
                current["tls"] = True
                continue
            m = ACL_RE.match(line)
            name = m.group("name") if m else f"line {lineno}"
            m = m or INLINE_RE.match(line)
            if not m or name.startswith("aclcrt_"):
                continue
            patterns = [m.group("patterns")] if m.group("method") == "reg" else m.group("patterns").split()
            current["acls"][name] += [(m.group("method"), p) for p in patterns]
    acls = defaultdict(list)
    for frontend in frontends:
        if frontend["tls"]:
            for name, patterns in frontend["acls"].items():
                acls[name] += [p for p in patterns if p not in acls[name]]
    return acls


def domain_matches_pattern(domain, method, pattern):
    d = domain.lower()
    p = pattern.lower()
    if method == "beg":
        return d.startswith(p)
    if method == "end":
        return d.endswith(p)
    if method == "sub":
        return p in d
    if method == "str":
        return d == p
    if method == "reg":
        try:
            return re.search(pattern, domain, re.IGNORECASE) is not None
        except re.error as e:
            print(f"warning: skipping unparseable regex ACL pattern {pattern!r}: {e}", file=sys.stderr)
            return False
    return False


def cert_covers(domain, method, pattern):
    """Does a certificate for domain cover a host this criterion matches?
    `*.example.com` covers exactly one extra label."""
    if domain.startswith("*."):
        suffix = domain[1:].lower()
        p = pattern.lower()
        if method == "str":
            return p.endswith(suffix) and "." not in p[:-len(suffix)] and p != suffix
        # Loose patterns: assume covered only if they sit inside the wildcard's zone.
        return method == "end" and p.endswith(suffix)
    return domain_matches_pattern(domain, method, pattern)


def uncovered_patterns(patterns, domains):
    """Every exact host needs a certificate. Loose patterns of one ACL are
    alternatives for the same route, so one match covers them all."""
    def covered(criterion):
        return any(cert_covers(d, *criterion) for d in domains)
    missing = [c for c in patterns if c[0] == "str" and not covered(c)]
    loose = [c for c in patterns if c[0] != "str"]
    if loose and not any(covered(c) for c in loose):
        missing += loose
    return missing


def domain_matches_any_acl(domain, acls):
    return any(cert_covers(domain, *c) for patterns in acls.values() for c in patterns)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--domains", action="append", required=True, metavar="PATH",
                         help="ACME_DOMAINS_FILE-format file (repeatable)")
    parser.add_argument("--frontend", action="append", required=True, metavar="PATH",
                         help="conf.d frontend file with Host-header ACLs (repeatable; TLS-terminating only)")
    args = parser.parse_args()

    domains = []
    for path in args.domains:
        try:
            domains.extend(load_domains(path))
        except OSError as e:
            print(f"error: can't read domains file {path}: {e}", file=sys.stderr)
            return 2

    acls = {}
    for path in args.frontend:
        try:
            file_acls = load_acls(path)
        except OSError as e:
            print(f"error: can't read frontend file {path}: {e}", file=sys.stderr)
            return 2
        for name, patterns in file_acls.items():
            acls.setdefault(name, []).extend(patterns)

    if not domains:
        print("warning: no domains loaded (empty or all-comment file(s))", file=sys.stderr)
    if not acls:
        print("error: no Host-header rules found in a TLS-terminating frontend -- wrong file?", file=sys.stderr)
        return 2

    orphan_domains = [d for d in domains if not domain_matches_any_acl(d, acls)]
    uncovered_acls = {name: missing for name, patterns in acls.items() if (missing := uncovered_patterns(patterns, domains))}

    if orphan_domains:
        print(f"Domains with no matching route ({len(orphan_domains)}):")
        for d in orphan_domains:
            print(f"  {d}")
        print()

    if uncovered_acls:
        print(f"Routes with no matching cert ({len(uncovered_acls)}):")
        for name, patterns in sorted(uncovered_acls.items()):
            pat_str = ", ".join(f"-m {m} {p}" for m, p in patterns)
            print(f"  {name}: {pat_str}")
        print()

    if not orphan_domains and not uncovered_acls:
        print(f"OK: {len(domains)} domain(s) and {len(acls)} route(s) fully cross-matched.")
        return 0

    print(f"Checked {len(domains)} domain(s) against {len(acls)} route(s): "
          f"{len(orphan_domains)} orphan domain(s), {len(uncovered_acls)} uncovered route(s).")
    return 1


if __name__ == "__main__":
    sys.exit(main())
