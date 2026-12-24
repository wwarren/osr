#!/usr/bin/env python3
"""The agent connector's config edits, without a Proxmox host."""

import importlib.util
import io
import os
import pathlib
import tempfile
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


if __name__ == "__main__":
    unittest.main()
