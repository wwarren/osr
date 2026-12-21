"""Mock the WebUI admin API and the terminal to check safe connection updates.

Run: python3 targets/open-terminal/test-integration.py (stdlib only).
"""
import http.server
import io
import importlib.util
import json
import pathlib
import tempfile
import threading
import unittest
from unittest.mock import patch


SCRIPT = pathlib.Path(__file__).with_name("integrate-webui.py")
SPEC = importlib.util.spec_from_file_location("integrate_webui", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
ALL_USERS = {"principal_type": "user", "principal_id": "*", "permission": "read"}


class Handler(http.server.BaseHTTPRequestHandler):
    """One server plays both parts: Open WebUI's admin API and, at
    /osr/v1/whoami, the terminal's workspace gateway (which wants its own
    bearer key and names the client it belongs to)."""
    connections = []
    posts = 0
    verify_ok = True
    terminal_key = "terminal-secret"
    list_override = None
    gateway = True
    client = "openwebui"
    machines = False   # Open WebUI 0.14: terminals are machines

    def log_message(self, *_args):
        pass

    def reply(self, status, value):
        payload = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == "/osr/v1/whoami":
            if not self.gateway:
                self.reply(404, {"detail": "Not Found"})
            elif self.headers.get("Authorization") != f"Bearer {self.terminal_key}":
                self.reply(401, {"detail": "Invalid API key"})
            else:
                self.reply(200, {"client": self.client, "user": None, "workspace": None})
            return
        self.assert_authorized()
        if self.path == "/api/v1/configs/machines" and not self.machines:
            self.send_response(200)   # an unknown address answers with the page's HTML
            self.end_headers()
            self.wfile.write(b"<!doctype html>")
        elif self.path == self.api()[0]:
            value = self.list_override if self.list_override is not None else self.connections
            self.reply(200, {self.api()[1]: value})
        else:
            self.reply(404, {})

    def do_POST(self):
        self.assert_authorized()
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == self.api()[0] + "/verify":
            self.reply(200 if self.verify_ok else 400,
                       {"status": self.verify_ok, "type": "terminal"})
        elif self.path == self.api()[0]:
            type(self).posts += 1
            type(self).connections = body[self.api()[1]]
            self.reply(200, body)
        else:
            self.reply(404, {})

    def api(self):
        if self.machines:
            return "/api/v1/configs/machines", "MACHINE_CONNECTIONS"
        return "/api/v1/configs/terminal_servers", "TERMINAL_SERVER_CONNECTIONS"

    def assert_authorized(self):
        if self.headers.get("Authorization") != "Bearer admin-secret":
            self.reply(403, {})
            raise AssertionError("Missing admin authorization")


class IntegrationTests(unittest.TestCase):
    def setUp(self):
        Handler.connections = [{"id": "other", "url": "http://other:8000", "key": "old"}]
        Handler.posts = 0
        Handler.verify_ok = True
        Handler.terminal_key = "terminal-secret"
        Handler.list_override = None
        Handler.gateway = True
        Handler.client = "openwebui"
        Handler.machines = False
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.temp = tempfile.TemporaryDirectory()
        self.admin = pathlib.Path(self.temp.name, "admin")
        self.key = pathlib.Path(self.temp.name, "key")
        self.admin.write_text("admin-secret\n")
        self.key.write_text("terminal-secret\n")

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.temp.cleanup()

    def invoke(self, *extra):
        argv = ["integrate-webui.py", "--webui-url", f"http://127.0.0.1:{self.server.server_port}",
                "--terminal-url", f"http://127.0.0.1:{self.server.server_port}",
                "--id", "open-terminal-lxc-281",
                "--admin-token-file", str(self.admin), "--terminal-key-file", str(self.key), *extra]
        with patch("sys.argv", argv):
            MODULE.main()

    def test_add_and_rerun_preserves_other_connection_and_grants(self):
        self.invoke()
        self.assertEqual(len(Handler.connections), 2)
        self.assertEqual(Handler.connections[0]["id"], "other")
        ours = Handler.connections[1]
        self.assertEqual(ours["key"], "terminal-secret")
        # Enabled for every Open WebUI user by default.
        self.assertEqual(ours["config"], {"access_grants": [ALL_USERS]})
        self.assertIs(ours["enabled"], True)
        self.invoke()
        self.assertEqual(Handler.connections[1]["config"], {"access_grants": [ALL_USERS]}, "no second grant")
        trusted = {"principal_type": "group", "principal_id": "trusted", "permission": "read"}
        Handler.connections[1]["config"] = {"access_grants": [trusted], "chat_uploads": True}
        Handler.connections[1]["enabled"] = False
        self.invoke()
        self.assertEqual(len(Handler.connections), 2)
        self.assertEqual(Handler.connections[1]["config"],
                         {"access_grants": [trusted, ALL_USERS], "chat_uploads": True})
        self.assertIs(Handler.connections[1]["enabled"], True)

    def test_access_keep_leaves_access_alone(self):
        self.invoke("--access", "keep")
        ours = Handler.connections[1]
        self.assertEqual(ours["config"], {"access_grants": []}, "a new connection is admin-only")
        trusted = {"principal_type": "group", "principal_id": "trusted", "permission": "read"}
        ours["config"]["access_grants"] = [trusted]
        ours["enabled"] = False
        self.key.write_text("terminal-secret")
        self.invoke("--access", "keep")
        self.assertEqual(Handler.connections[1]["config"], {"access_grants": [trusted]})
        self.assertIs(Handler.connections[1]["enabled"], False)

    def test_an_upgrade_opens_an_admin_only_connection(self):
        self.invoke("--access", "keep")
        self.invoke("--access", "all")
        self.assertEqual(Handler.connections[1]["config"], {"access_grants": [ALL_USERS]})

    def access_only(self, *extra):
        argv = ["integrate-webui.py", "--access-only",
                "--webui-url", f"http://127.0.0.1:{self.server.server_port}",
                "--id", "open-terminal-lxc-281", "--admin-token-file", str(self.admin), *extra]
        with patch("sys.argv", argv):
            MODULE.main()

    def test_access_only_opens_a_registered_connection_without_its_key(self):
        self.invoke("--access", "keep")
        self.key.unlink()
        before = dict(Handler.connections[1])
        self.access_only("--access", "keep")
        self.assertEqual(Handler.connections[1], before)
        self.access_only()
        self.assertEqual(Handler.connections[1], {**before, "config": {"access_grants": [ALL_USERS]}})
        self.assertEqual(Handler.connections[0]["id"], "other")
        posts = Handler.posts
        self.access_only()
        self.assertEqual(Handler.posts, posts, "nothing to save the second time")

    def test_access_only_reads_the_token_from_its_own_stdin(self):
        # upgrade-all.sh pipes the token through pct exec. The inherited stdin
        # is read, never a path: /dev/stdin cannot be opened in an unprivileged CT.
        self.invoke("--access", "keep")
        argv = ["integrate-webui.py", "--access-only",
                "--webui-url", f"http://127.0.0.1:{self.server.server_port}",
                "--id", "open-terminal-lxc-281", "--admin-token-file", "-"]
        token = self.admin.read_text()
        self.admin.unlink()
        with patch("sys.argv", argv), patch("sys.stdin", io.StringIO(token)):
            MODULE.main()
        self.assertEqual(Handler.connections[1]["config"], {"access_grants": [ALL_USERS]})

    def test_access_only_leaves_an_open_webui_without_the_connection_alone(self):
        self.access_only()
        self.assertEqual([item["id"] for item in Handler.connections], ["other"])
        self.assertEqual(Handler.posts, 0)

    def test_the_machines_of_0_14_are_used(self):
        Handler.machines = True
        self.invoke()
        self.assertEqual(len(Handler.connections), 2)
        self.assertEqual(Handler.posts, 1)

    def test_failed_verify_does_not_write(self):
        Handler.verify_ok = False
        with self.assertRaises(RuntimeError):
            self.invoke()
        self.assertEqual(Handler.posts, 0)

    def test_wrong_terminal_key_is_caught_before_saving(self):
        # Open WebUI's verify would pass (it only reads the unauthenticated
        # /api/config); the direct key check must stop the save.
        Handler.terminal_key = "the-real-key"
        with self.assertRaises(RuntimeError) as caught:
            self.invoke()
        self.assertIn("rejected the API key", str(caught.exception))
        self.assertEqual(Handler.posts, 0)

    def test_a_terminal_without_the_gateway_is_refused(self):
        Handler.gateway = False
        with self.assertRaises(RuntimeError) as caught:
            self.invoke()
        self.assertIn("rerun install-target.sh", str(caught.exception))
        self.assertEqual(Handler.posts, 0)

    def test_an_agent_key_is_not_used_for_open_webui(self):
        Handler.client = "hermes-282"
        with self.assertRaises(RuntimeError) as caught:
            self.invoke()
        self.assertIn("not openwebui", str(caught.exception))
        self.assertEqual(Handler.posts, 0)

    def test_malformed_connection_list_is_refused(self):
        Handler.list_override = ["not-an-object"]
        with self.assertRaises(RuntimeError) as caught:
            self.invoke()
        self.assertIn("Unexpected terminal connection entry", str(caught.exception))
        self.assertEqual(Handler.posts, 0)


if __name__ == "__main__":
    unittest.main()
