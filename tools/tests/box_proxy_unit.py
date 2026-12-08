#!/usr/bin/env python3
"""Dependency-free regression tests: python3 tools/tests/box_proxy_unit.py."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import runpy
import shlex
import stat
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest.mock import patch

TOOLS = Path(__file__).resolve().parents[1]
CLI = runpy.run_path(str(TOOLS / "box-proxy"))

# Only the small HTTP surface used by request() is needed here.
mitm = types.ModuleType("mitmproxy")
mitm.ctx = types.SimpleNamespace(log=types.SimpleNamespace(info=lambda msg: None),
                                 options=types.SimpleNamespace(update=lambda **kw: None))
mitm.http = types.SimpleNamespace(
    HTTPFlow=object,
    Response=types.SimpleNamespace(make=lambda code, body, headers: types.SimpleNamespace(
        status_code=code, content=body)))
spec = importlib.util.spec_from_file_location("addon", TOOLS / "box-proxy-addon.py")
addon = importlib.util.module_from_spec(spec)
with patch.dict(sys.modules, mitmproxy=mitm):
    spec.loader.exec_module(addon)
import signal as _signal


class ProxyTests(unittest.TestCase):
    def flow(self, host="api.example.com"):
        return types.SimpleNamespace(request=types.SimpleNamespace(
            host=host, pretty_host=host, scheme="https", path="/", method="GET", headers={}), response=None)

    def test_header_controls_are_rejected_without_leaking_value(self):
        proxy = addon.BoxProxy()
        proxy.allow_all = True
        proxy.rules = [{"host": "*", "with": "{env:TOKEN}"}]
        for control in ("\r", "\n", "\t", "\x00", "\x1f", "\x7f"):
            with self.subTest(control=repr(control)):
                with patch.object(addon.CREDS, "get", return_value="secret" + control + "suffix"):
                    flow = self.flow()
                    proxy.request(flow)
                    self.assertEqual(flow.response.status_code, 502)
                    self.assertNotIn(b"secret", flow.response.content)
                    self.assertEqual(flow.request.headers, {})

    def test_host_matching_and_denial_json(self):
        proxy = addon.BoxProxy()
        proxy.calls = object()
        proxy.journal = {"calls": ["*.example.com"]}
        self.assertTrue(proxy._journals(self.flow()))
        self.assertFalse(proxy._journals(self.flow("other.com")))
        proxy.rules = [{"with": "secret"}]
        self.assertIsNone(proxy.rule(self.flow()))
        flow = self.flow('bad"\\host')
        proxy.request(flow)
        self.assertEqual(json.loads(flow.response.content)["host"], flow.request.pretty_host)
        # the status line names the host, and nothing in it can break the line
        flow = self.flow("a.example.com\r\nX: y")
        proxy.http_connect(flow)
        self.assertEqual(flow.response.reason, "egress not allowed: a.example.comX:y")

    def test_destination_spoofing_and_connect(self):
        proxy = addon.BoxProxy()
        proxy.allow = ["api.example.com"]
        proxy.rules = [{"host": "api.example.com", "with": "{env:TOKEN}"}]
        for target, claimed in (("attacker.example", "api.example.com"),
                                ("api.example.com", "attacker.example")):
            flow = self.flow(target)
            flow.request.pretty_host = claimed
            with patch.object(addon.CREDS, "get") as get:
                proxy.request(flow)
                self.assertEqual(flow.response.status_code, 403)
                get.assert_not_called()
            for hook in (proxy.http_connect, proxy.requestheaders):
                flow.response = None
                hook(flow)
                self.assertEqual(flow.response.status_code, 403)
        flow = self.flow()
        proxy.http_connect(flow)
        self.assertIsNone(flow.response)

    def test_http_passes_without_resolving_or_injecting_host_credentials(self):
        proxy = addon.BoxProxy()
        proxy.allow = ["api.example.com"]
        proxy.rules = [{"host": "api.example.com", "with": "Bearer {env:TOKEN}"}]
        for hook in (proxy.requestheaders, proxy.request):
            flow = self.flow()
            flow.request.scheme = "http"
            flow.request.headers["authorization"] = "Bearer placeholder"
            with patch.object(addon.CREDS, "get") as get:
                hook(flow)
                self.assertIsNone(flow.response)
                self.assertEqual(flow.request.headers, {"authorization": "Bearer placeholder"})
                get.assert_not_called()
        flow = self.flow()
        with patch.object(addon.CREDS, "get", return_value="real-token") as get:
            proxy.request(flow)
            self.assertEqual(flow.request.headers["authorization"], "Bearer real-token")
            get.assert_called_once()
        proxy.rules = [{"host": "api.example.com", "respond": {"token": "dummy"}}]
        flow = self.flow()
        flow.request.scheme = "http"
        proxy.request(flow)
        self.assertEqual(flow.response.status_code, 200)

    def test_rendered_secrets_are_not_reinterpreted(self):
        with tempfile.TemporaryDirectory() as tmp:
            value = "token{cmd:must-not-run}suffix"
            result = types.SimpleNamespace(stdout=value + "\n")
            with patch.object(subprocess, "run", return_value=result):
                rendered = CLI["render_template"]("Bearer {key}", tmp, [], 60)
            self.assertNotIn(value, rendered)
            files = list(Path(tmp).glob("secret-*"))
            self.assertEqual(len(files), 1)
            self.assertEqual(stat.S_IMODE(files[0].stat().st_mode), 0o600)
            template = rendered.replace("/etc/box-proxy", tmp)
            with patch.object(addon, "CREDS", addon.Creds()):
                self.assertEqual(addon.expand(template, 60), "Bearer " + value)

    def test_host_env_is_rendered_to_a_private_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            value = "real{cmd:not-a-template}token"
            refreshers = []
            with patch.dict(os.environ, LOCAL_LLM_API_KEY=value):
                rendered = CLI["render_template"]("Bearer {env:LOCAL_LLM_API_KEY}", tmp, refreshers, 60)
            self.assertEqual(refreshers, [])
            self.assertNotIn(value, rendered)
            files = list(Path(tmp).glob("secret-*"))
            self.assertEqual(len(files), 1)
            self.assertEqual(files[0].read_text(), value)
            self.assertEqual(stat.S_IMODE(files[0].stat().st_mode), 0o600)
            with patch.object(addon, "CREDS", addon.Creds()):
                self.assertEqual(addon.expand(rendered.replace("/etc/box-proxy", tmp), 60), "Bearer " + value)
            for value in ("", "\n"):
                with patch.dict(os.environ, EMPTY_TOKEN=value):
                    with self.assertRaisesRegex(SystemExit, "host variable EMPTY_TOKEN is empty or unset"):
                        CLI["render_template"]("{env:EMPTY_TOKEN}", tmp, [], 60)
            with patch.dict(os.environ, {}, clear=True):
                with self.assertRaisesRegex(SystemExit, "host variable MISSING_TOKEN is empty or unset"):
                    CLI["render_template"]("{env:MISSING_TOKEN}", tmp, [], 60)

    def test_config_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            for allow, ttl in (([8080], 60), ([""], 60), ("all", "bad"),
                               ("all", None), ("all", float("inf")), ("all", -1)):
                path.write_text(json.dumps({"allow": allow, "rules": [
                    {"host": "api.example.com", "with": "{key}", "ttl": ttl, "fake_env": []}]}))
                with self.subTest(allow=allow, ttl=ttl), self.assertRaisesRegex(SystemExit, "box-proxy:"):
                    CLI["load_config"](str(path))
            path.write_text('{"allow":"all","rules":[{"host":"*","with":"{key}","ttl":"60","fake_env":[]}]}')
            self.assertEqual(CLI["load_config"](str(path))["rules"][0]["ttl"], 60)

    def test_journal_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            for journal in (["calls.jsonl"], "calls.jsonl", {"path": 3}, {"path": "/"},
                            {"path": "dir/"}, {"path": ""}, {"calls": "llm.example.com"},
                            {"calls": [""]}):
                path.write_text(json.dumps({"allow": "all", "journal": journal}))
                with self.subTest(journal=journal), self.assertRaisesRegex(SystemExit, '"journal"'):
                    CLI["load_config"](str(path))
            path.write_text(json.dumps({"allow": "all", "journal": {
                "path": "~/j/calls.jsonl", "calls": ["llm.example.com"]}}))
            CLI["load_config"](str(path))

    def test_journal_path_expands_a_leading_home(self):
        # `box-proxy run` hands the addon the documented "~/..." path verbatim.
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp):
            addon.Calls("~/calls.jsonl", "s").write({"tool": "bash"})
            self.assertTrue(Path(tmp, "calls.jsonl").is_file())
            self.assertFalse(Path(tmp, "~").exists())

    def test_rules_must_be_objects_with_a_closed_placeholder(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            for rules in ({"a": {}}, "nope", [None], [1], ["host"]):
                path.write_text(json.dumps({"allow": "all", "rules": rules}))
                with self.subTest(rules=rules), self.assertRaisesRegex(SystemExit, "rule"):
                    CLI["load_config"](str(path))
            rule = {"host": "api.example.com", "fake_env": []}
            for val in ("Bearer {env:TOKEN", "{env:TOKEN}}", 5, ["{env:TOKEN}"]):
                path.write_text(json.dumps({"allow": "all",
                                            "rules": [dict(rule, **{"with": val})]}))
                with self.subTest(val=val), self.assertRaisesRegex(SystemExit, "\"with\""):
                    CLI["load_config"](str(path))

    def test_hosts_compare_like_dns_names(self):
        proxy = addon.BoxProxy()
        proxy.allow = ["API.GitHub.com.", "*.Example.com"]
        for host in ("api.github.com", "API.GITHUB.COM.", "x.example.com."):
            self.assertTrue(proxy.allowed(host), host)
        self.assertFalse(proxy.allowed("github.com"))
        proxy.rules = [{"host": "API.GitHub.com", "with": "{x}"}]
        self.assertIsNotNone(proxy.rule(self.flow("api.github.com.")))

    def test_journal_survives_odd_payloads_and_drops_queries(self):
        parser = addon.Parser()
        for obj in ({"choices": "bad"}, {"choices": ["bad"]}, {"output": ["bad"]},
                    {"choices": [{"delta": {"tool_calls": ["bad"]}}]}):
            with self.subTest(obj=obj):
                try:
                    parser.feed(obj)
                except (AttributeError, TypeError):
                    pass  # the callers below must swallow it
        proxy = addon.BoxProxy()
        written = []
        proxy.calls = types.SimpleNamespace(write=written.append)
        proxy.journal = {"calls": ["*"]}
        flow = self.flow()
        flow.id = "f1"
        flow.request.path = "/v1/chat?access_token=SECRET"
        flow.response = types.SimpleNamespace(
            headers={"content-type": "text/event-stream"}, stream=None, get_content=lambda: b"")
        proxy.responseheaders(flow)
        tee = flow.response.stream
        tee(b'data: {"choices": ["bad"]}\n')
        tee(b'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"bash","arguments":"{}"}}]}}]}\n')
        tee(b"")
        self.assertEqual(len(written), 1)
        self.assertEqual(written[0]["path"], "/v1/chat")
        self.assertNotIn("SECRET", json.dumps(written))
        written.clear()
        flow.response = types.SimpleNamespace(
            headers={"content-type": "application/json"},
            get_content=lambda: b'{"output": ["bad"]}')
        proxy.response(flow)
        self.assertEqual(written, [])

    def test_fake_env_requires_explicit_valid_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            rule = {"host": "api.example.com", "with": "{env:HOST_TOKEN}"}
            path.write_text(json.dumps({"allow": "all", "rules": [rule]}))
            with self.assertRaisesRegex(SystemExit, 'credential rules need "fake_env"'):
                CLI["load_config"](str(path))
            for names in (None, "TOKEN", {}, [123], [""], ["A=B"], ["A-B"], ["A\nB"], ["é"], ["1TOKEN"]):
                path.write_text(json.dumps({"allow": "all", "rules": [dict(rule, fake_env=names)]}))
                with self.subTest(names=names), self.assertRaisesRegex(SystemExit, '"fake_env" must be a list'):
                    CLI["load_config"](str(path))
            for names in ([], ["CLIENT_TOKEN", "lower_case2", "_TOKEN"], ["TOKEN", "TOKEN"]):
                path.write_text(json.dumps({"allow": "all", "rules": [dict(rule, fake_env=names)]}))
                self.assertEqual(CLI["load_config"](str(path))["rules"][0]["fake_env"], names)
            path.write_text('{"allow":"all","rules":[{"host":"*","respond":{}}]}')
            CLI["load_config"](str(path))

    def test_responses_stream_and_nonstream(self):
        item = {"type": "function_call", "id": "fc_1", "call_id": "call_1",
                "name": "bash", "arguments": ""}
        parser = addon.Parser()
        parser.feed({"type": "response.output_item.added", "item": item})
        for delta in ('{"cmd":', '"ls"}'):
            parser.feed({"type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": delta})
        records = list(parser.records("host", "/v1/responses"))
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["id"], "call_1")
        self.assertEqual(records[0]["arguments"], '{"cmd":"ls"}')
        parser.feed({"type": "response.output_item.done", "item": dict(item, arguments='{"cmd":"ls"}')})
        self.assertEqual(list(parser.records("host", "/"))[0]["arguments"], '{"cmd":"ls"}')
        parser = addon.Parser()
        parser.feed({"output": [dict(item, arguments='{"cmd":"ls"}')]})
        self.assertEqual(list(parser.records("host", "/"))[0]["arguments"], '{"cmd":"ls"}')

    def test_credential_lookups_are_independent_and_single_flight(self):
        creds = addon.Creds()
        started, release, fast = threading.Event(), threading.Event(), threading.Event()
        calls = []
        def lookup(expr):
            calls.append(expr)
            if expr == "slow":
                started.set()
                release.wait(5)
            else:
                fast.set()
            return expr
        with patch.object(creds, "_run", side_effect=lookup):
            threads = [threading.Thread(target=creds.get, args=(expr, 60))
                       for expr in ("slow", "slow", "fast")]
            threads[0].start()
            try:
                self.assertTrue(started.wait(2))
                for t in threads[1:]:
                    t.start()
                self.assertTrue(fast.wait(2))
            finally:
                release.set()
                for t in threads:
                    if t.ident is not None:
                        t.join(5)
            self.assertEqual(calls.count("slow"), 1)

    def test_cli_permissions_and_failed_mint(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = root / "input.json"
            out = root / "state"
            cfg.write_text(json.dumps({"allow": "all", "rules": [
                {"host": "api.example.com", "with": "{cmd:printf token}", "fake_env": ["CLIENT_TOKEN"]}]}))
            args = types.SimpleNamespace(config=str(cfg), dir=str(out), out=None, session=None)
            old = os.umask(0)
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    CLI["cmd_render"](args)
                self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o700)
                for name in ("secret-0", "proxy.json"):
                    self.assertEqual(stat.S_IMODE((out / name).stat().st_mode), 0o600)
                # Run just one refresh iteration, without a long-lived background loop.
                script = (out / "refresh.sh").read_text()
                self.assertIn("umask 077", script)
                command = next(line.strip() for line in script.splitlines() if "base64 -d" in line)
                (out / "secret-0.tmp").write_text("old")
                os.chmod(out / "secret-0.tmp", 0o666)
                subprocess.run(["sh", "-c", "umask 077; " + command], check=True)
                self.assertEqual(stat.S_IMODE((out / "secret-0").stat().st_mode), 0o600)
                cfg.write_text(json.dumps({"allow": "all", "rules": [
                    {"host": "*", "with": "{cmd:echo sensitive >&2; exit 7}", "fake_env": []}]}))
                with self.assertRaises(SystemExit) as exc:
                    CLI["cmd_render"](args)
                self.assertIn("exit 7", str(exc.exception))
                self.assertNotIn("sensitive", str(exc.exception))
                cfg.write_text('{"allow":"all","rules":[{"with":"{token}"}]}')
                with self.assertRaises(SystemExit):
                    CLI["load_config"](str(cfg))
                ca_args = types.SimpleNamespace(confdir=str(root / "ca"))
                (root / "ca").mkdir()
                (root / "ca/mitmproxy-ca-cert.pem").write_text("certificate")
                (root / "ca/mitmproxy-ca-key.pem").write_text("private key")
                with contextlib.redirect_stdout(io.StringIO()):
                    CLI["cmd_ca"](ca_args)
                    for name in ("mitmproxy-ca-key.pem", "mitmproxy-ca.pem"):
                        os.chmod(root / "ca" / name, 0o666)
                    CLI["cmd_ca"](ca_args)
                for name in ("mitmproxy-ca-key.pem", "mitmproxy-ca.pem"):
                    self.assertEqual(stat.S_IMODE((root / "ca" / name).stat().st_mode), 0o600)
                cfg.write_text('{"allow":"none","session":"test"}')
                run_args = types.SimpleNamespace(config=str(cfg), session=None, bind="127.0.0.1:12345",
                    confdir=ca_args.confdir, insecure=False, print_bind=False)
                with patch.dict(CLI["cmd_run"].__globals__, mitmdump=lambda: "/fake/mitmdump"), patch.object(os, "execvpe") as execute:
                    CLI["cmd_run"](run_args)
                env = execute.call_args.args[2]
                runtime = Path(env["BOX_PROXY_CONFIG"])
                self.assertEqual(stat.S_IMODE(runtime.stat().st_mode), 0o600)
                with patch.dict(os.environ, env), patch.object(addon.ctx.options, "update") as update:
                    addon.BoxProxy().load(None)
                update.assert_called_once_with(connection_strategy="lazy", stream_large_bodies="10m")
                self.assertFalse(runtime.exists())
                with patch.dict(CLI["cmd_run"].__globals__, mitmdump=lambda: "/fake/mitmdump"), patch.object(os, "execvpe", side_effect=OSError("failed exec")):
                    with self.assertRaises(OSError):
                        CLI["cmd_run"](run_args)
                self.assertEqual(list((root / "ca").glob("run-*.json")), [])
            finally:
                os.umask(old)


class ReloadTests(unittest.TestCase):
    """Edits to a launch's config reach the running proxy without a restart."""

    RULE = {"host": "api.example.com", "with": "Bearer {cmd:printf one}", "fake_env": ["TOKEN"]}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.cfg = self.root / "box.proxy.json"
        self.dir = self.root / "state"
        self.journal = self.root / "journal"
        self.write({"allow": ["api.example.com"], "rules": [self.RULE],
                    "journal": {"path": str(self.journal / "calls.jsonl")}})
        args = types.SimpleNamespace(config=str(self.cfg), dir=str(self.dir), out=None,
                                     session="s1", subdir="gen-0")
        with contextlib.redirect_stdout(io.StringIO()) as out:
            CLI["cmd_render"](args)
        self.script = out.getvalue().strip()
        self.logs, self.kills = [], []
        self.rl = CLI["Reloader"](str(self.cfg), str(self.dir), "s1", "proxy-1", ["podman"],
                                  journal=CLI["journal_dir"](str(self.journal / "x")),
                                  log=self.logs.append)
        self.addCleanup(self.rl.stop_refresher)
        self.addCleanup(self.tmp.cleanup)

    def write(self, cfg):
        self.cfg.write_text(json.dumps(cfg) if not isinstance(cfg, str) else cfg)

    def rendered(self):
        return json.loads((self.dir / "proxy.json").read_text())

    def check(self, saved=False):
        real = subprocess.run

        def run(argv, *a, **kw):
            if isinstance(argv, list) and argv[:1] == ["podman"]:
                self.kills.append(argv)
                return types.SimpleNamespace(returncode=0, stderr="")
            return real(argv, *a, **kw)
        with patch.object(subprocess, "run", run):
            return self.rl.check(saved=saved)

    def test_first_render_uses_a_generation_directory(self):
        self.assertEqual(self.script, str(self.dir / "gen-0/refresh.sh"))
        self.assertEqual((self.dir / "gen-0/secret-0").read_text(), "one")
        self.assertEqual(self.rendered()["rules"][0]["with"],
                         "Bearer {file:/etc/box-proxy/gen-0/secret-0}")

    def test_an_edit_renders_a_new_generation_and_signals_the_proxy(self):
        self.assertFalse(self.check())  # nothing changed yet
        self.write({"allow": ["api.example.com", "new.example.com"],
                    "rules": [dict(self.RULE, **{"with": "Bearer {cmd:printf two}"})],
                    "journal": {"path": str(self.journal / "other.jsonl")}})
        self.assertTrue(self.check())
        cfg = self.rendered()
        self.assertEqual(cfg["allow"], ["api.example.com", "new.example.com"])
        self.assertEqual(cfg["session"], "s1")
        self.assertEqual(cfg["journal"]["path"], "/var/journal/other.jsonl")
        self.assertEqual(cfg["rules"][0]["with"], "Bearer {file:/etc/box-proxy/gen-1/secret-0}")
        self.assertEqual((self.dir / "gen-1/secret-0").read_text(), "two")
        # the generation the old config points at is untouched until it goes
        self.assertEqual((self.dir / "gen-0/secret-0").read_text(), "one")
        self.assertEqual(stat.S_IMODE((self.dir / "proxy.json").stat().st_mode), 0o600)
        self.assertEqual(self.kills, [["podman", "kill", "--signal", "HUP", "proxy-1"]])
        self.assertIsNotNone(self.rl.refresher)
        self.assertTrue(any("reloaded" in m for m in self.logs), self.logs)
        # the old generation stays through its grace, then goes
        self.assertTrue((self.dir / "gen-0").exists())
        self.assertIsNotNone(self.rl.sweep())
        self.assertTrue((self.dir / "gen-0").exists())
        self.assertIsNone(self.rl.sweep(now=float("inf")))
        self.assertFalse((self.dir / "gen-0").exists())
        self.assertEqual([p.name for p in self.dir.glob(".*")], [])

    def test_a_bad_edit_keeps_what_runs(self):
        before = (self.dir / "proxy.json").read_text()
        for bad, why in (('{"allow": ["api.example.com"', "Expecting"),
                         ({"rules": []}, "needs \"allow\""),
                         ({"allow": "all", "rules": [{"host": "x", "with": "{cmd:exit 3}",
                                                      "fake_env": []}]}, "exit 3"),
                         ({"allow": "all", "rules": [{"host": "x", "with": "{env:BOX_UNSET_VAR}",
                                                      "fake_env": []}]}, "BOX_UNSET_VAR"),
                         ({"allow": "all", "journal": {"path": str(self.root / "elsewhere/c.jsonl")}},
                          "needs a restart")):
            with self.subTest(why=why):
                self.logs.clear()
                self.write(bad)
                self.assertFalse(self.check())
                self.assertEqual((self.dir / "proxy.json").read_text(), before)
                self.assertTrue(any("rejected" in m and why in m for m in self.logs), self.logs)
                self.assertFalse((self.dir / "gen-1").exists())
        self.assertEqual(self.kills, [])
        # a deleted file is not an edit either
        self.cfg.unlink()
        self.assertFalse(self.check())
        self.assertEqual((self.dir / "proxy.json").read_text(), before)

    def test_journal_may_go_but_not_move_and_new_fake_env_is_named(self):
        self.write({"allow": "all", "rules": [dict(self.RULE, fake_env=["TOKEN", "NEW_TOKEN"])]})
        self.assertTrue(self.check())
        self.assertNotIn("journal", self.rendered())
        self.assertTrue(any("NEW_TOKEN" in m and "TOKEN," not in m for m in self.logs), self.logs)

    def test_odd_json_and_failed_writes_are_rejected_not_fatal(self):
        before = (self.dir / "proxy.json").read_text()
        for bad in ("null", "5", "true", '"allow me"', "[]"):
            with self.subTest(bad=bad):
                self.logs.clear()
                self.write(bad)
                self.assertFalse(self.check())
                self.assertTrue(any("rejected" in m for m in self.logs), self.logs)
        self.write({"allow": "all"})
        with patch.dict(CLI["Reloader"].reload.__globals__,
                        write_private_json=lambda *a: (_ for _ in ()).throw(OSError(28, "No space left"))):
            self.assertFalse(self.check())
        self.assertTrue(any("No space left" in m for m in self.logs), self.logs)
        self.assertEqual((self.dir / "proxy.json").read_text(), before)
        self.assertFalse((self.dir / "gen-1").exists())

    def test_a_rejected_edit_is_retried_when_saved_again(self):
        flag = self.root / "logged-in"
        self.write({"allow": ["only.example.com"], "rules": [
            dict(self.RULE, **{"with": f"Bearer {{cmd:test -f {flag} && printf ok}}"})]})
        self.assertFalse(self.check(saved=True))  # the command fails: rejected
        flag.touch()
        self.assertFalse(self.check())  # a quiet look at the same bytes: no retry
        self.assertTrue(self.check(saved=True))  # saved again, unchanged: retried
        self.assertEqual(self.rendered()["allow"], ["only.example.com"])
        self.assertFalse(self.check(saved=True))  # accepted: a re-save is no edit

    def test_an_edit_made_while_render_ran_is_not_lost(self):
        # render read the first version; this lands before the watcher's first look
        self.write({"allow": ["late.example.com"]})
        rl = CLI["Reloader"](str(self.cfg), str(self.dir), "s1", log=self.logs.append,
                             journal=self.rl.journal)
        self.addCleanup(rl.stop_refresher)
        self.assertTrue(rl.check())
        self.assertEqual(self.rendered()["allow"], ["late.example.com"])

    def test_an_edit_that_hands_the_config_to_the_box_is_refused(self):
        project = self.root / "project"
        project.mkdir()
        moved = project / "proxy.json"
        moved.write_text(json.dumps({"allow": "all"}))
        link = self.root / "link.json"
        link.write_text(json.dumps({"allow": ["a.example.com"]}))
        rl = CLI["Reloader"](str(link), str(self.dir), "s1", log=self.logs.append,
                             journal=self.rl.journal, writable=[str(project)])
        self.addCleanup(rl.stop_refresher)
        before = (self.dir / "proxy.json").read_text()
        link.unlink()
        link.symlink_to(moved)  # retargeted into the project mid-session
        self.assertFalse(rl.check(saved=True))
        self.assertTrue(any("which the box can write" in m and "relaunch" in m
                            for m in self.logs), self.logs)
        self.assertEqual((self.dir / "proxy.json").read_text(), before)

    def test_exposure_follows_every_link(self):
        project, dots = self.root / "project", self.root / "dots"
        project.mkdir()
        dots.mkdir()
        (dots / "real.json").write_text("{}")
        self.assertEqual(CLI["exposure"](str(dots / "real.json"), [str(project)]), [])
        self.assertEqual(len(CLI["exposure"](str(project / "x.json"), [str(project)])), 1)
        # home link -> a link inside the project -> the real file elsewhere:
        # the box can retarget the middle one
        (project / "mid.json").symlink_to(dots / "real.json")
        (self.root / "home.json").symlink_to(project / "mid.json")
        found = CLI["exposure"](str(self.root / "home.json"), [str(project)])
        self.assertEqual(len(found), 1)
        self.assertIn("mid.json", found[0])
        # a writable mount that is itself reached through a link still counts
        (self.root / "via").symlink_to(project)
        self.assertEqual(len(CLI["exposure"](str(project / "x.json"), [str(self.root / "via")])), 1)
        self.assertEqual(CLI["exposure"](str(self.root / "project-sibling.json"), [str(project)]), [])

    @staticmethod
    def until(what, ok, tries=100):
        for _ in range(tries):
            if ok():
                return
            threading.Event().wait(0.05)
        raise AssertionError(f"timed out waiting for {what}")

    @staticmethod
    def running(script):
        return subprocess.run(["pgrep", "-f", "^sh " + str(script)],
                              capture_output=True).returncode == 0

    def test_exposure_sees_linked_directories_and_hard_links(self):
        project, safe = self.root / "project", self.root / "safe"
        project.mkdir()
        safe.mkdir()
        (safe / "proxy.json").write_text("{}")
        # proj/conf -> safe: the box can point conf anywhere
        (project / "conf").symlink_to(safe)
        found = CLI["exposure"](str(project / "conf/proxy.json"), [str(project)])
        self.assertTrue(any("conf" in f for f in found), found)
        (self.root / "home.json").symlink_to(project / "conf/proxy.json")
        self.assertTrue(CLI["exposure"](str(self.root / "home.json"), [str(project)]))
        # relative spellings and .. land on the same names
        rel = os.path.relpath(project / "conf/proxy.json")
        self.assertTrue(CLI["exposure"](rel, [str(project) + "/"]))
        self.assertEqual(CLI["exposure"](str(project / "../safe/proxy.json"), [str(project)]), [])
        # a hard link could be anywhere
        os.link(safe / "proxy.json", self.root / "twin.json")
        found = CLI["exposure"](str(safe / "proxy.json"), [str(project)])
        self.assertTrue(any("hard links" in f for f in found), found)

    def test_a_different_route_mid_session_needs_a_relaunch(self):
        a, b = self.root / "a", self.root / "b"
        a.mkdir()
        b.mkdir()
        (a / "p.json").write_text(json.dumps({"allow": ["a.example.com"]}))
        (b / "p.json").write_text(json.dumps({"allow": "all"}))
        link = self.root / "link.json"
        link.symlink_to(a / "p.json")
        project = self.root / "project"
        project.mkdir()
        rl = CLI["Reloader"](str(link), str(self.dir), "s1", log=self.logs.append,
                             journal=self.rl.journal, writable=[str(project)])
        self.addCleanup(rl.stop_refresher)
        before = (self.dir / "proxy.json").read_text()
        link.unlink()
        link.symlink_to(b / "p.json")  # outside every writable mount, but a new route
        self.assertFalse(rl.check(saved=True))
        self.assertTrue(any("different path than at launch" in m for m in self.logs), self.logs)
        self.assertEqual((self.dir / "proxy.json").read_text(), before)
        # said yes at launch (no writable list): applied
        rl = CLI["Reloader"](str(link), str(self.dir), "s1", log=self.logs.append,
                             journal=self.rl.journal)
        self.addCleanup(rl.stop_refresher)
        (b / "p.json").write_text(json.dumps({"allow": ["b.example.com"]}))
        self.assertTrue(rl.check(saved=True))

    @unittest.skipUnless(sys.platform.startswith("linux"), "PR_SET_PDEATHSIG")
    def test_a_refresher_dies_with_a_killed_watcher(self):
        out = subprocess.run(
            ["sh", "-c", f"{shlex.quote(sys.executable)} {shlex.quote(str(TOOLS / 'box-proxy'))} watch "
             f"--config {shlex.quote(str(self.cfg))} --dir {shlex.quote(str(self.dir))} --session s1 "
             f"--refresh {shlex.quote(self.script)} >/dev/null 2>&1 & echo $!"],
            capture_output=True, text=True, timeout=30)
        pid = int(out.stdout.split()[0])
        self.until("the refresher", lambda: self.running(self.script))
        os.kill(pid, 9)
        self.until("the refresher to follow its watcher", lambda: not self.running(self.script))

    def test_the_watcher_process_survives_bad_edits_and_owns_its_refresher(self):
        # The real thing: `box-proxy watch` with a fake container CLI.
        fake = self.root / "ctr"
        fake.write_text(f"#!/bin/sh\necho \"$@\" >>{self.root}/signals\n")
        fake.chmod(0o755)
        log_path = self.root / "watch.log"
        log = open(log_path, "w")
        self.addCleanup(log.close)
        proc = subprocess.Popen(
            [sys.executable, str(TOOLS / "box-proxy"), "watch", "--config", str(self.cfg),
             "--dir", str(self.dir), "--session", "s1", "--refresh", self.script,
             "--journal-dir", CLI["journal_dir"](str(self.journal / "x")),
             "--container", "proxy-1", "--", str(fake)],
            stdout=log, stderr=log, stdin=subprocess.DEVNULL)
        signals = self.root / "signals"
        try:
            self.until("the refresher", lambda: self.running(self.script))
            # nonsense first: logged, and the watcher keeps going
            self.cfg.write_text("null")
            self.until("the rejection", lambda: "rejected" in log_path.read_text())
            self.assertIsNone(proc.poll(), log_path.read_text())
            self.assertFalse(signals.exists())
            # then an editor's save: a new file renamed over the old one
            temp = self.root / ".box.proxy.json.swp"
            temp.write_text(json.dumps({"allow": ["other.example.com"], "rules": [
                dict(self.RULE, **{"with": "Bearer {cmd:printf three}"})]}))
            os.replace(temp, self.cfg)
            self.until("the signal", signals.exists)
            self.assertEqual(signals.read_text(), "kill --signal HUP proxy-1\n")
            self.assertEqual(self.rendered()["allow"], ["other.example.com"])
            new = self.dir / "gen-1/refresh.sh"
            self.until("the new refresher", lambda: self.running(new))
            self.until("the old refresher to stop", lambda: not self.running(self.script))
        finally:
            proc.terminate()
            self.assertEqual(proc.wait(5), 0)
        # stopping the watcher stops the refresher it was running
        self.until("the refresher to stop with the watcher", lambda: not self.running(new))

    def test_the_watcher_leaves_with_the_launch(self):
        # A launcher killed outright runs no exit trap: the watcher notices its
        # parent is gone and takes the refresher down itself.
        out = subprocess.run(
            ["sh", "-c", f"BOX_PROXY_WATCH_TICK=0.2 {shlex.quote(sys.executable)} {shlex.quote(str(TOOLS / 'box-proxy'))} watch "
             f"--config {shlex.quote(str(self.cfg))} --dir {shlex.quote(str(self.dir))} --session s1 "
             f"--refresh {shlex.quote(self.script)} >/dev/null 2>&1 & echo $!; sleep 1"],
            capture_output=True, text=True, timeout=30)
        pid = int(out.stdout.split()[0])
        def reap():
            with contextlib.suppress(OSError):
                os.kill(pid, 9)
        self.addCleanup(reap)
        # the parent shell has exited; the watcher wakes within its tick
        self.until("the watcher to leave", lambda: subprocess.run(
            ["kill", "-0", str(pid)], capture_output=True).returncode != 0, tries=300)
        self.until("its refresher to stop", lambda: not self.running(self.script))

    @unittest.skipUnless(sys.platform.startswith("linux"), "inotify")
    def test_inotify_sees_saves_through_a_symlink_and_ignores_neighbours(self):
        real = self.root / "dotfiles"
        real.mkdir()
        target = real / "proxy.json"
        target.write_text("{}")
        link = self.root / "link.json"
        link.symlink_to(target)
        watch = CLI["InotifyWatch"](str(link))
        self.assertFalse(watch.wait(0.05))
        (self.root / "unrelated").write_text("x")
        (real / "unrelated").write_text("x")
        self.assertFalse(watch.wait(0.1))
        target.write_text('{"allow": "all"}')  # in place, in the link's target directory
        self.assertTrue(watch.wait(1))
        temp = real / "proxy.json.new"
        temp.write_text("{}")
        os.replace(temp, target)  # renamed over
        self.assertTrue(watch.wait(1))


    @unittest.skipUnless(sys.platform.startswith("linux"), "inotify")
    def test_inotify_recovers_a_lost_directory_and_follows_a_chain(self):
        home = self.root / "home"
        home.mkdir()
        cfg = home / "proxy.json"
        cfg.write_text("{}")
        watch = CLI["InotifyWatch"](str(cfg))
        # the directory goes away and comes back: its watch is dead
        home.rename(self.root / "gone")
        self.assertTrue(watch.wait(1))
        while watch.wait(0.1):
            pass
        home.mkdir()
        watch.rewatch()  # what the watcher's next pass does after a hit
        cfg.write_text('{"allow": "all"}')
        self.assertTrue(watch.wait(1))
        # link -> mid -> a; retargeting mid (in its own directory) is seen
        a, b, links = self.root / "a", self.root / "b", self.root / "links"
        for d in (a, b, links):
            d.mkdir()
        (a / "p.json").write_text("{}")
        (b / "p.json").write_text("{}")
        (links / "mid.json").symlink_to(a / "p.json")
        top = self.root / "top.json"
        top.symlink_to(links / "mid.json")
        watch = CLI["InotifyWatch"](str(top))
        new = links / "mid.new"
        new.symlink_to(b / "p.json")
        os.replace(new, links / "mid.json")
        self.assertTrue(watch.wait(1))
        while watch.wait(0.1):
            pass
        (b / "p.json").write_text('{"allow": "none"}')  # the new target's directory is watched now
        self.assertTrue(watch.wait(1))
        self.assertNotIn(str(a), watch.dirs)


class AddonReloadTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "proxy.json"
        self.write({"session": "s", "allow": ["a.example.com"],
                    "rules": [{"host": "a.example.com", "respond": {"x": 1}}]})
        self.proxy = addon.BoxProxy()
        with patch.dict(os.environ, BOX_PROXY_CONFIG=str(self.path)):
            self.proxy.load(None)

    def write(self, cfg):
        temp = self.path.with_suffix(".tmp")
        temp.write_text(cfg if isinstance(cfg, str) else json.dumps(cfg))
        os.replace(temp, self.path)

    def test_reload_swaps_the_config_and_a_bad_one_keeps_it(self):
        self.assertTrue(self.proxy.allowed("a.example.com"))
        self.write({"session": "s", "allow": ["b.example.com"]})
        with patch.object(addon.CREDS, "clear") as clear:
            self.proxy.reload()
        clear.assert_called_once()
        self.assertFalse(self.proxy.allowed("a.example.com"))
        self.assertTrue(self.proxy.allowed("b.example.com"))
        self.assertEqual(self.proxy.rules, [])
        for bad in ('{"allow": ', '["not", "an", "object"]', '{"allow": 5}',
                    '{"allow": "all", "rules": "x"}'):
            with self.subTest(bad=bad):
                self.write(bad)
                self.proxy.reload()
                self.assertTrue(self.proxy.allowed("b.example.com"))
                self.assertFalse(self.proxy.allow_all)
        self.path.unlink()
        self.proxy.reload()
        self.assertTrue(self.proxy.allowed("b.example.com"))

    def test_a_config_with_wrong_types_changes_nothing(self):
        self.write({"session": "s", "allow": ["b.example.com"]})
        self.proxy.reload()
        for bad in ({"allow": "all", "journal": {"path": 5}},
                    {"allow": [5]},
                    {"allow": "all", "rules": [{"with": "x"}]},
                    {"allow": "all", "rules": ["x"]},
                    {"allow": "all", "journal": {"calls": [1]}},
                    {"allow": "all", "journal": ["x"]}):
            with self.subTest(bad=bad):
                self.write(bad)
                self.proxy.reload()  # must not raise
                self.assertFalse(self.proxy.allow_all)
                self.assertEqual(self.proxy.allow, ["b.example.com"])
                # and a request still meets the allow-list: the recheck can't raise either
                self.proxy.checked = -1e9
                flow = types.SimpleNamespace(request=types.SimpleNamespace(
                    host="c.example.com", pretty_host="c.example.com", scheme="https",
                    path="/", method="GET", headers={}), response=None)
                self.proxy.http_connect(flow)
                self.assertEqual(flow.response.status_code, 403)

    def test_sighup_is_ignored_until_the_handler_only_for_a_launch(self):
        old = _signal.getsignal(_signal.SIGHUP)
        self.addCleanup(_signal.signal, _signal.SIGHUP, old)
        # setUp loaded a launch's config: a HUP before `running` is ignored
        self.assertEqual(_signal.getsignal(_signal.SIGHUP), _signal.SIG_IGN)
        # `box-proxy run`'s private copy: no watcher, so HUP keeps ending it
        temp = Path(self.tmp.name) / "run.json"
        temp.write_text('{"allow": "none"}')
        with patch.dict(os.environ, BOX_PROXY_CONFIG=str(temp), BOX_PROXY_CONFIG_TEMP=str(temp)):
            addon.BoxProxy().load(None)
        self.assertEqual(_signal.getsignal(_signal.SIGHUP), _signal.SIG_DFL)
        self.assertFalse(temp.exists())

    def test_a_rejected_config_is_not_reread_on_every_request(self):
        self.write('{"allow": [5]}')
        with patch.object(addon, "log") as logged:
            self.proxy.reload()
            self.proxy.checked = -1e9
            self.proxy._recheck()
        self.assertEqual(logged.call_count, 1)

    def test_traffic_notices_a_missed_signal_within_the_interval(self):
        self.write({"session": "s", "allow": "none"})
        flow = types.SimpleNamespace(request=types.SimpleNamespace(
            host="a.example.com", pretty_host="a.example.com", scheme="https",
            path="/", method="GET", headers={}), response=None)
        with patch.object(addon.time, "monotonic", return_value=self.proxy.checked + 1):
            self.proxy.http_connect(flow)
        self.assertIsNone(flow.response)  # within the interval: the old config still answers
        with patch.object(addon.time, "monotonic", return_value=self.proxy.checked + 1 + addon.BoxProxy.RECHECK):
            self.proxy.http_connect(flow)
        self.assertEqual(flow.response.status_code, 403)

    def test_journal_writer_survives_a_reload_that_keeps_its_path(self):
        self.write({"session": "s", "allow": "all",
                    "journal": {"path": str(Path(self.tmp.name) / "c.jsonl"), "calls": ["*"]}})
        self.proxy.reload()
        calls = self.proxy.calls
        self.write({"session": "s", "allow": "none",
                    "journal": {"path": str(Path(self.tmp.name) / "c.jsonl"), "calls": ["x"]}})
        self.proxy.reload()
        self.assertIs(self.proxy.calls, calls)
        self.write({"session": "s", "allow": "none"})
        self.proxy.reload()
        self.assertIsNone(self.proxy.calls)

    def test_a_real_sighup_reloads_only_a_launch_config(self):
        import asyncio
        import signal as sig

        async def hup():
            self.proxy.running()
            try:
                os.kill(os.getpid(), sig.SIGHUP)
                for _ in range(100):
                    await asyncio.sleep(0.01)
                    if self.proxy.allow_all:
                        break
            finally:
                asyncio.get_running_loop().remove_signal_handler(sig.SIGHUP)
        self.write({"session": "s", "allow": "all"})
        asyncio.run(hup())
        self.assertTrue(self.proxy.allow_all)
        # `box-proxy run`'s copy is gone once read: nothing to reload, no handler
        self.proxy.reloadable = False

        async def registers():
            loop = asyncio.get_running_loop()
            with patch.object(loop, "add_signal_handler") as add:
                self.proxy.running()
            return add.called
        self.assertFalse(asyncio.run(registers()))


if __name__ == "__main__":
    unittest.main()
