"""Tests for check-conf-routing.py and check-acme-domains.py."""
import contextlib
import importlib.util
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))


def run(script, files, *args):
    """Run a checker's main() in a directory holding files; (exit code, output)."""
    spec = importlib.util.spec_from_file_location("checker", os.path.join(HERE, script))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    out = io.StringIO()
    with tempfile.TemporaryDirectory() as d:
        for name, text in files.items():
            with open(os.path.join(d, name), "w") as f:
                f.write(text)
        argv = [script] + [a.replace("DIR", d) for a in args]
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = module.main()
    return code, out.getvalue()


def routing(config):
    return run("check-conf-routing.py", {"a.cfg": config}, "--conf-dir", "DIR")


def domains(names, config):
    return run("check-acme-domains.py", {"d.txt": names, "a.cfg": config},
               "--domains", "DIR/d.txt", "--frontend", "DIR/a.cfg")


HOST = "req.hdr(host),host_only"


class Routing(unittest.TestCase):
    def test_old_style_shadowing(self):
        code, out = routing("frontend fe\n acl plex var(txn.txnhost) -m beg -i plex\n"
                            " acl tank var(txn.txnhost) -m beg -i plextank\n"
                            " use_backend a if plex\n use_backend b if tank\n")
        self.assertEqual(code, 1)
        self.assertIn("possible misroute", out)

    def test_reads_frontend_with_defaults_and_several_patterns(self):
        code, out = routing(f"frontend fe from web\n acl one {HOST} -m str -i a.test b.test\n"
                            f" acl two {HOST} -m str -i c.test b.test\n"
                            " use_backend a if one\n use_backend b if two\n")
        self.assertEqual(code, 1)
        self.assertIn("'b.test'", out)

    def test_suffix_shadows_later_exact_host(self):
        rules = [f" use_backend a if {{ {HOST} -m end -i .x.test }}\n",
                 f" use_backend b if {{ {HOST} -m str -i app.x.test }}\n"]
        self.assertEqual(routing("frontend fe\n" + "".join(rules))[0], 1)
        self.assertEqual(routing("frontend fe\n" + "".join(reversed(rules)))[0], 0)

    def test_lookalike_domain_is_not_shadowed(self):
        code, _ = routing("frontend fe from tcp\n acl a req.ssl_sni -m end -i .snow.test\n"
                          " acl b req.ssl_sni -m end -i .bigsnow.test\n"
                          " use_backend a if a\n use_backend b if b\n")
        self.assertEqual(code, 0)

    def test_counts_skipped_rules(self):
        code, out = routing(f"frontend fe\n acl a {HOST} -m str a.test\n acl p path /x\n"
                            " use_backend a if a p\n use_backend b if p\n use_backend c if a\n")
        self.assertEqual(code, 0)
        self.assertIn("1 host rule(s) checked, 2 other rule(s) skipped", out)

    def test_auth_gap_in_backend_with_defaults(self):
        gate = "backend be from web\n acl ok http_auth(Users)\n"
        self.assertEqual(routing(gate)[0], 1)
        self.assertEqual(routing(gate + " http-request auth if !ok\n")[0], 0)


class Domains(unittest.TestCase):
    TLS = f"frontend fe from web\n bind :443 ssl crt /certs/\n acl app {HOST} -m str -i a.test b.test\n"

    def test_match(self):
        self.assertEqual(domains("a.test\nb.test\n", self.TLS)[0], 0)

    def test_every_exact_host_needs_a_cert(self):
        code, out = domains("a.test\n", self.TLS)
        self.assertEqual(code, 1)
        self.assertIn("-m str b.test", out)

    def test_orphan(self):
        code, out = domains("a.test,b.test\nold.test\n", self.TLS)
        self.assertEqual(code, 1)
        self.assertIn("old.test", out)

    def test_ignores_frontends_without_tls(self):
        code, _ = domains("a.test\nb.test\n", self.TLS + "frontend plain\n bind :80\n"
                          f" acl other {HOST} -m str -i c.test\n")
        self.assertEqual(code, 0)

    def test_wildcard_covers_one_label(self):
        tls = f"frontend fe\n bind :443 ssl crt /c/\n acl app {HOST} -m str -i "
        self.assertEqual(domains("*.x.test\n", tls + "a.x.test\n")[0], 0)
        self.assertEqual(domains("*.x.test\n", tls + "a.b.x.test\n")[0], 1)
        self.assertEqual(domains("*.x.test\n", tls + "x.test\n")[0], 1)

    def test_loose_patterns_are_alternatives(self):
        code, _ = domains("app.test\n", "frontend fe\n bind :443 ssl crt /c/\n"
                          " acl app var(txn.txnhost) -m beg -i app.\n acl app var(txn.txnhost) -m beg -i zzz\n")
        self.assertEqual(code, 0)

    def test_no_routes_is_an_error(self):
        self.assertEqual(domains("a.test\n", "frontend fe\n bind :443 ssl crt /c/\n")[0], 2)


if __name__ == "__main__":
    unittest.main()
