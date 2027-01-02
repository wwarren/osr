#!/usr/bin/env python3
"""The agent connector's config edits, without a Proxmox host."""

import importlib.util
import io
import os
import pathlib
import tempfile
import tomllib
import unittest
from unittest import mock

path = pathlib.Path(__file__).with_name("connect-agent.py")
spec = importlib.util.spec_from_file_location("agentic_memora_connect_agent", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class Connector(unittest.TestCase):
    def test_environment_keeps_other_values_and_permissions(self):
        with tempfile.TemporaryDirectory() as folder:
            env = pathlib.Path(folder, "service.env")
            env.write_text("A=1\nOSR_AGENTIC_MEMORA_KEY=old\nB=2\n")
            env.chmod(0o600)
            module.environment(env, "new-key")
            self.assertEqual(env.read_text(), "A=1\nB=2\nOSR_AGENTIC_MEMORA_KEY=new-key\n")
            if os.name != "nt":
                self.assertEqual(env.stat().st_mode & 0o777, 0o600)

    def test_pithagoras_preserves_other_mcp_servers(self):
        config = {"mcpServers": {"open-terminal": {"url": "http://terminal/mcp"}}, "note": 1}
        updated = module.pithagoras_config(config, "http://192.0.2.70:9")
        self.assertEqual(updated["mcpServers"]["open-terminal"]["url"], "http://terminal/mcp")
        self.assertEqual(updated["note"], 1)
        self.assertEqual(updated["mcpServers"]["osr-agentic-memora"]["url"], "http://192.0.2.70:9/mcp")
        self.assertEqual(updated["mcpServers"]["osr-agentic-memora"]["headers"]["Authorization"], "Bearer ${OSR_AGENTIC_MEMORA_KEY}")

    def test_vibe_gets_a_file_of_its_own_without_the_key(self):
        with tempfile.TemporaryDirectory() as folder:
            server = pathlib.Path(folder, "osr-agentic-memora.toml")
            with mock.patch.object(module, "VIBE_SERVER", server), mock.patch.object(module.subprocess, "run") as run:
                module.vibe_server("http://192.0.2.70:9")
                entry = tomllib.loads(server.read_text())["mcp_servers"][0]
                self.assertEqual((entry["name"], entry["url"]), ("osr-agentic-memora", "http://192.0.2.70:9/mcp"))
                self.assertEqual(entry["auth"], {"type": "static", "api_key_env": "OSR_AGENTIC_MEMORA_KEY"})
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
        updated = module.opencode_config(config, "http://192.0.2.70:8096")
        self.assertEqual(updated["mcp"]["servers"]["open-terminal"], {"url": "old"})
        self.assertEqual(updated["mcp"]["servers"]["osr-agentic-memora"]["url"], "http://192.0.2.70:8096/mcp")

    def test_deepseek_overlay_is_idempotent(self):
        existing = "- id: existing\n  config: true\n"
        one = module.deepseek_overlay(existing, "http://192.0.2.70:8096")
        two = module.deepseek_overlay(one, "http://192.0.2.70:8096")
        self.assertEqual(one, two)
        self.assertIn("process.env.OSR_AGENTIC_MEMORA_KEY", one)
        self.assertIn("serverName: osr_agentic_memora", one)
        self.assertIn(existing, one)
        self.assertEqual(module.deepseek_overlay(one, None), existing)

    def test_a_removed_key_leaves_the_rest_of_the_environment(self):
        with tempfile.TemporaryDirectory() as folder:
            env = pathlib.Path(folder, "service.env")
            env.write_text("A=1\nOSR_AGENTIC_MEMORA_KEY=old\n")
            module.environment(env, None)
            self.assertEqual(env.read_text(), "A=1\n")

    def test_the_gateway_is_tried_again_until_the_firewall_admits_it(self):
        reply = io.BytesIO(b'{"client": "hermes-1"}')
        opener = mock.Mock()
        opener.open.side_effect = [OSError("timed out"), reply]
        with mock.patch.object(module.urllib.request, "build_opener", return_value=opener), \
                mock.patch.object(module.time, "sleep"):
            self.assertEqual(module.whoami("http://192.0.2.70:8096", "k"), {"client": "hermes-1"})
        # A refused key is not a firewall that is still loading.
        opener.open.side_effect = module.urllib.error.HTTPError("u", 401, "no", {}, None)
        with mock.patch.object(module.urllib.request, "build_opener", return_value=opener):
            with self.assertRaises(module.urllib.error.HTTPError):
                module.whoami("http://192.0.2.70:8096", "k")

    def openclaw_calls(self, action, active=True, fail=False):
        """The commands ACTION runs for an OpenClaw whose Gateway is ACTIVE."""
        calls = []

        def run(command, **options):
            calls.append(command[:1] + command[-1:] if command[0] == "runuser" else command)
            if command[0] == "runuser" and fail:
                raise module.subprocess.CalledProcessError(1, command)
            return mock.Mock(returncode=0 if command[1] != "is-active" or active else 3)

        with mock.patch.object(module.subprocess, "run", side_effect=run), \
                mock.patch.object(module, "environment"), mock.patch.object(module.os.path, "exists", return_value=True):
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
            module.configure("openclaw", "http://192.0.2.70:8096", "k")

        self.assertEqual(self.openclaw_calls(connect), [ask, stop, write, start])
        self.assertEqual(self.openclaw_calls(connect, active=False), [ask, stop, write])
        self.assertEqual(self.openclaw_calls(connect, fail=True), [ask, stop, write, start, "failed"])
        self.assertEqual(self.openclaw_calls(lambda: module.remove("openclaw")),
                         [ask, stop, ["runuser", "mcp.servers.osr-agentic-memora"], start])


if __name__ == "__main__":
    unittest.main()
