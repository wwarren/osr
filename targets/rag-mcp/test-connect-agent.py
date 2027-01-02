#!/usr/bin/env python3
"""The agent connector's config edits, without a Proxmox host."""

import contextlib
import importlib.util
import io
import json
import os
import pathlib
import tempfile
import tomllib
import unittest
from unittest import mock

path = pathlib.Path(__file__).with_name("connect-agent.py")
spec = importlib.util.spec_from_file_location("rag_connect_agent", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class Connector(unittest.TestCase):
    def test_environment_keeps_other_values_and_permissions(self):
        with tempfile.TemporaryDirectory() as folder:
            env = pathlib.Path(folder, "service.env")
            env.write_text("A=1\nOSR_RAG_KEY=old\nB=2\n")
            env.chmod(0o600)
            module.environment(env, "new-key")
            self.assertEqual(env.read_text(), "A=1\nB=2\nOSR_RAG_KEY=new-key\n")
            if os.name != "nt":
                self.assertEqual(env.stat().st_mode & 0o777, 0o600)

    def test_pithagoras_preserves_other_mcp_servers(self):
        config = {"mcpServers": {"open-terminal": {"url": "http://terminal/mcp"}}, "note": 1}
        updated = module.pithagoras_config(config, "http://192.0.2.70:9")
        self.assertEqual(updated["mcpServers"]["open-terminal"]["url"], "http://terminal/mcp")
        self.assertEqual(updated["note"], 1)
        self.assertEqual(updated["mcpServers"]["osr-rag"]["url"], "http://192.0.2.70:9/mcp")
        self.assertEqual(updated["mcpServers"]["osr-rag"]["headers"]["Authorization"], "Bearer ${OSR_RAG_KEY}")

    def test_vibe_gets_a_file_of_its_own_without_the_key(self):
        with tempfile.TemporaryDirectory() as folder:
            server = pathlib.Path(folder, "osr-rag.toml")
            with mock.patch.object(module, "VIBE_SERVER", server), mock.patch.object(module.subprocess, "run") as run:
                module.vibe_server("http://192.0.2.70:9")
                entry = tomllib.loads(server.read_text())["mcp_servers"][0]
                self.assertEqual((entry["name"], entry["url"]), ("osr-rag", "http://192.0.2.70:9/mcp"))
                self.assertEqual(entry["auth"], {"type": "static", "api_key_env": "OSR_RAG_KEY"})
                if os.name != "nt":
                    self.assertEqual(server.stat().st_mode & 0o777, 0o600)
                module.vibe_server("http://192.0.2.71:9")
                self.assertIn("192.0.2.71", server.read_text())
                module.vibe_server(None)
                self.assertFalse(server.exists())
                module.vibe_server(None)
                self.assertEqual(run.call_args.args[0], ["systemctl", "stop", "vibe-acp@*.service"])

    def test_opencode_preserves_other_mcp_servers(self):
        config = {"mcp": {"servers": {"open-terminal": {"url": "old"}}}, "model": "osr/test"}
        updated = module.opencode_config(config, "http://192.0.2.70:8091")
        self.assertEqual(updated["mcp"]["servers"]["open-terminal"], {"url": "old"})
        self.assertEqual(updated["mcp"]["servers"]["osr-rag"]["url"], "http://192.0.2.70:8091/mcp")

    def test_deepseek_overlay_is_idempotent(self):
        existing = "- id: existing\n  config: true\n"
        one = module.deepseek_overlay(existing, "http://192.0.2.70:8091")
        two = module.deepseek_overlay(one, "http://192.0.2.70:8091")
        self.assertEqual(one, two)
        self.assertIn("process.env.OSR_RAG_KEY", one)
        self.assertIn("serverName: osr_rag", one)
        self.assertIn(existing, one)
        self.assertEqual(module.deepseek_overlay(one, None), existing)

    def test_a_removed_key_leaves_the_rest_of_the_environment(self):
        with tempfile.TemporaryDirectory() as folder:
            env = pathlib.Path(folder, "service.env")
            env.write_text("A=1\nOSR_RAG_KEY=old\n")
            module.environment(env, None)
            self.assertEqual(env.read_text(), "A=1\n")

    def test_the_gateway_is_tried_again_until_the_firewall_admits_it(self):
        reply = io.BytesIO(b'{"client": "hermes-1"}')
        opener = mock.Mock()
        opener.open.side_effect = [OSError("timed out"), reply]
        with mock.patch.object(module.urllib.request, "build_opener", return_value=opener), \
                mock.patch.object(module.time, "sleep"):
            self.assertEqual(module.whoami("http://192.0.2.70:8091", "k"), {"client": "hermes-1"})
        # A refused key is not a firewall that is still loading.
        opener.open.side_effect = module.urllib.error.HTTPError("u", 401, "no", {}, None)
        with mock.patch.object(module.urllib.request, "build_opener", return_value=opener):
            with self.assertRaises(module.urllib.error.HTTPError):
                module.whoami("http://192.0.2.70:8091", "k")

    @unittest.skipIf(os.name == "nt", "needs POSIX accounts")
    def test_the_upload_key_is_the_agents_alone(self):
        import pwd
        with tempfile.TemporaryDirectory() as folder:
            account = mock.Mock(pw_dir=folder, pw_uid=os.getuid(), pw_gid=os.getgid())
            other = pathlib.Path(folder, "other")
            other.write_text("untouched")
            path = pathlib.Path(folder, ".osr-rag-upload-auth")
            path.symlink_to(other)
            with mock.patch.object(pwd, "getpwnam", return_value=account):
                self.assertEqual(module.upload_header("hermes", "k1"), path)
                self.assertEqual(path.read_text(), "Authorization: Bearer k1\n")
                self.assertEqual(path.lstat().st_mode & 0o777, 0o600)
                self.assertEqual(other.read_text(), "untouched")
                module.upload_header("hermes", None)
                module.upload_header("hermes", None)
            self.assertEqual(os.listdir(folder), ["other"])
            with mock.patch.object(pwd, "getpwnam", side_effect=KeyError):
                self.assertIsNone(module.upload_header("hermes", None))

    @unittest.skipIf(os.name == "nt", "needs POSIX accounts")
    def test_an_agent_is_told_about_uploading_only_while_it_may(self):
        import pwd
        with tempfile.TemporaryDirectory() as folder:
            account = mock.Mock(pw_dir=folder, pw_uid=os.getuid(), pw_gid=os.getgid())
            agents = pathlib.Path(folder, "workspace", "AGENTS.md")
            command, settings = pathlib.Path(folder, "command"), pathlib.Path(folder, "settings")

            def upload(permission):
                command.write_text("")
                answer = {"collections": [{"collection_id": "shared", "permission": permission}]}
                out, err = io.StringIO(), io.StringIO()
                with mock.patch.object(module, "read_key", return_value="sekrit"), \
                        mock.patch.object(module, "ask", return_value=answer), \
                        mock.patch.object(module, "INSTRUCTIONS", {"hermes": str(agents)}), \
                        mock.patch.object(module, "UPLOAD_COMMAND", str(command)), \
                        mock.patch.object(module, "UPLOAD_SETTINGS", str(settings)), \
                        mock.patch.object(pwd, "getpwnam", return_value=account), \
                        contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    module.upload("hermes", "http://192.0.2.70:8090", "hermes-1")
                return out.getvalue(), err.getvalue()

            self.assertIn("may add documents to shared", upload("write")[0])
            first = agents.read_text()
            self.assertIn("osr-rag-upload FILE", first)
            self.assertNotIn("sekrit", first + settings.read_text())
            self.assertEqual(json.loads(settings.read_text())["agent"], "hermes-1")
            upload("write")
            self.assertEqual(agents.read_text(), first)
            agents.write_text(first + module.START)
            out, err = upload("write")
            self.assertIn("were not changed", err)
            self.assertIn("tell the agent", out)
            agents.write_text(first)
            self.assertIn("grant hermes-1-upload", upload("read")[1])
            self.assertEqual(agents.read_text(), "")
            self.assertEqual(sorted(os.listdir(folder)), ["workspace"])

    def test_every_agent_has_an_instructions_file(self):
        self.assertEqual(set(module.INSTRUCTIONS), {"hermes", "openclaw", "opencode", "pithagoras", "vibe", "deepseek-harness"})

    def test_the_guide_leaves_other_instructions_alone(self):
        block = module.guide(["shared"])
        mine = "# Mine\n\n<!-- osr-hcom:start -->\nbus\n<!-- osr-hcom:end -->\n"
        told = module.with_guide(mine, block)
        self.assertTrue(told.startswith(mine))
        self.assertEqual(module.with_guide(told, block), told)
        self.assertEqual(module.with_guide(told, None), mine)
        self.assertEqual(module.with_guide(mine, None), mine)
        self.assertEqual(module.with_guide(told + "\nafter\n", None), mine + "\nafter\n")
        self.assertIn("--collection NAME", module.guide(["a", "b"]))
        with self.assertRaises(ValueError):
            module.with_guide(mine + module.START, block)

    def openclaw_calls(self, action, active=True, fail=False):
        """The commands ACTION runs for an OpenClaw whose Gateway is ACTIVE."""
        calls = []

        def run(command, **options):
            calls.append(command[:1] + command[-1:] if command[0] == "runuser" else command)
            if command[0] == "runuser" and fail:
                raise module.subprocess.CalledProcessError(1, command)
            return mock.Mock(returncode=0 if command[1] != "is-active" or active else 3)

        with mock.patch.object(module.subprocess, "run", side_effect=run), \
                mock.patch.object(module, "environment"), mock.patch.object(module, "remove_upload"), \
                mock.patch.object(module.os.path, "exists", return_value=True):
            try:
                action()
            except module.subprocess.CalledProcessError:
                calls.append("failed")
        return calls

    def test_openclaw_is_configured_with_its_gateway_stopped(self):
        unit = "openclaw-gateway.service"
        ask, stop, start = (["systemctl", "is-active", "--quiet", unit], ["systemctl", "stop", unit],
                            ["systemctl", "start", unit])
        write = ["runuser", "--replace"]

        def connect():
            module.configure("openclaw", "http://192.0.2.70:8091", "k")

        self.assertEqual(self.openclaw_calls(connect), [ask, stop, write, start])
        self.assertEqual(self.openclaw_calls(connect, active=False), [ask, stop, write])
        self.assertEqual(self.openclaw_calls(connect, fail=True), [ask, stop, write, start, "failed"])
        self.assertEqual(self.openclaw_calls(lambda: module.remove("openclaw")),
                         [ask, stop, ["runuser", "mcp.servers.osr-rag"], start])


if __name__ == "__main__":
    unittest.main()
