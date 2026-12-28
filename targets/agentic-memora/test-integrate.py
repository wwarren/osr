#!/usr/bin/env python3
"""The MCP registration preserves existing Open WebUI connections and grants."""
import importlib.util
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError

spec = importlib.util.spec_from_file_location(
    "agentic_memora_webui", Path(__file__).with_name("integrate-webui.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
ALL_USERS = {"principal_type": "user", "principal_id": "*", "permission": "read"}


class Response(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def whoami(request, key, body=None):
    """The gateway's answer to /osr/v1/whoami, or None for another URL."""
    if not request.full_url.endswith("/osr/v1/whoami"):
        return None
    if request.get_header("Authorization") != "Bearer " + key:
        raise HTTPError(request.full_url, 401, "Invalid API key", {}, None)
    return Response(json.dumps(body or {"client": "openwebui", "user": None,
                                        "scope": None, "per_user": True}).encode())


class IntegrationTest(unittest.TestCase):
    def test_add_then_update_without_losing_other_connections_or_grants(self):
        with tempfile.TemporaryDirectory() as directory:
            admin = Path(directory, "admin")
            key = Path(directory, "agentic-memora")
            admin.write_text("webui-secret")
            key.write_text("agentic-memora-secret")
            original = {"url": "http://other/mcp", "type": "mcp",
                        "info": {"id": "other"}, "path": "/mcp"}
            state = [original]
            calls = []

            def fake_urlopen(request, timeout):
                answer = whoami(request, key.read_text())
                if answer is not None:
                    self.assertEqual("http://192.0.2.89:8096/osr/v1/whoami", request.full_url)
                    calls.append("WHOAMI")
                    return answer
                self.assertEqual(request.get_header("Authorization"),
                                 "Bearer webui-secret")
                self.assertEqual(timeout, 20)
                calls.append(request.get_method())
                if request.data is not None:
                    state[:] = json.loads(request.data)["TOOL_SERVER_CONNECTIONS"]
                return Response(json.dumps(
                    {"TOOL_SERVER_CONNECTIONS": state}).encode())

            argv = ["integrate-webui.py", "http://127.0.0.1:8080",
                    str(admin), str(key), "http://192.0.2.89:8096"]
            with patch.object(module, "urlopen", fake_urlopen), \
                 patch.object(sys, "argv", argv):
                with patch.object(sys, "argv", ["integrate-webui.py", "--check",
                                                "http://127.0.0.1:8080", str(admin)]):
                    module.main()
                self.assertEqual(["GET"], calls)
                calls.clear()
                module.main()
                self.assertEqual(["GET", "WHOAMI", "POST"], calls)
                self.assertEqual(original, state[0])
                self.assertEqual("http://192.0.2.89:8096/mcp", state[1]["url"])
                self.assertEqual("agentic-memora-secret", state[1]["key"])
                self.assertEqual("/mcp", state[1]["path"])
                # Open WebUI fills in each user's ID; the gateway gives each a memory.
                self.assertEqual({"X-User-Id": "{{USER_ID}}"}, state[1]["headers"])
                # Enabled for every Open WebUI user by default.
                self.assertEqual({"enable": True, "access_grants": [ALL_USERS]}, state[1]["config"])
                state[1]["config"]["access_grants"] = [{"principal_id": "group-1"}]
                state[1]["config"]["enable"] = False
                # An admin added a header, and changed the managed one.
                state[1]["headers"] = {"x-user-id": "fixed", "X-Trace": "on"}
                state[1]["info"]["name"] = "My Memory"
                key.write_text("rotated-secret")
                calls.clear()
                module.main()
                self.assertEqual(["GET", "WHOAMI", "POST"], calls)
                self.assertEqual("rotated-secret", state[1]["key"])
                self.assertEqual({"X-Trace": "on", "X-User-Id": "{{USER_ID}}"}, state[1]["headers"])
                self.assertEqual("My Memory", state[1]["info"]["name"])
                # The admin's grant stays beside the all-users grant, and it is on again.
                self.assertEqual({"enable": True, "access_grants": [{"principal_id": "group-1"}, ALL_USERS]},
                                 state[1]["config"])
                calls.clear()
                module.main()
                self.assertEqual(["GET", "WHOAMI"], calls)
                # --access=keep leaves an admin's choices alone.
                state[1]["config"] = {"enable": False, "access_grants": [{"principal_id": "group-1"}]}
                with patch.object(sys, "argv", [argv[0], "--access=keep", *argv[1:]]):
                    module.main()
                self.assertEqual({"enable": False, "access_grants": [{"principal_id": "group-1"}]},
                                 state[1]["config"])
                # A new connection registered with it is admin-only.
                del state[1]
                with patch.object(sys, "argv", [argv[0], "--access=keep", *argv[1:]]):
                    module.main()
                self.assertEqual({"enable": True}, state[1]["config"])
                with patch.object(sys, "argv", [argv[0], "--access=some", *argv[1:]]), \
                        self.assertRaises(ValueError):
                    module.main()

    def test_a_key_the_gateway_does_not_accept_for_open_webui_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            admin = Path(directory, "admin")
            key = Path(directory, "agentic-memora")
            admin.write_text("webui-secret")
            key.write_text("agent-key")
            argv = ["integrate-webui.py", "http://127.0.0.1:8080", str(admin), str(key),
                    "http://192.0.2.89:8096"]
            for answer, message in (
                    ({"client": "hermes-201", "scope": "hermes-201", "per_user": False}, "hermes-201"),
                    (HTTPError("u", 401, "Invalid API key", {}, None), "rejected the key")):
                writes = []

                def fake_urlopen(request, timeout, answer=answer, writes=writes):
                    if request.full_url.endswith("/osr/v1/whoami"):
                        if isinstance(answer, HTTPError):
                            raise answer
                        return Response(json.dumps(answer).encode())
                    writes.append(request.get_method())
                    return Response(json.dumps({"TOOL_SERVER_CONNECTIONS": []}).encode())
                with patch.object(module, "urlopen", fake_urlopen), patch.object(sys, "argv", argv):
                    with self.assertRaisesRegex(ValueError, message):
                        module.main()
                self.assertNotIn("POST", writes)


class CheckTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name)
        (self.dir / "admin").write_text("webui-secret")

    def test_check_only_reads(self):
        def fake_urlopen(request, timeout):
            self.assertEqual("GET", request.get_method())
            return Response(b'{"TOOL_SERVER_CONNECTIONS": []}')
        for args, refused in ((["http://127.0.0.1:8080", str(self.dir / "admin")], False), (["http://127.0.0.1:8080"], True)):
            with patch.object(module, "urlopen", fake_urlopen), patch.object(sys, "argv", ["x", "--check", *args]):
                if refused:
                    self.assertRaises(ValueError, module.main)
                else:
                    module.main()

    def test_check_rejects_a_response_without_tool_server_connections(self):
        def fake_urlopen(*_args, **_kwargs):
            return Response(b"{}")
        with patch.object(module, "urlopen", fake_urlopen), \
             patch.object(sys, "argv", ["integrate-webui.py", "--check",
                                        "http://127.0.0.1:8080", str(self.dir / "admin")]):
            with self.assertRaises(ValueError):
                module.main()


if __name__ == "__main__":
    unittest.main()
