#!/usr/bin/env python3
"""The Open WebUI registration, against a fake Open WebUI and gateway."""

import http.server
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("integrate-webui.py")
ALL = {"principal_type": "user", "principal_id": "*", "permission": "read"}
GROUP = {"principal_type": "group", "principal_id": "staff", "permission": "read"}
OTHERS = [{"url": "http://a/mcp", "info": {"id": "honcho"}}, {"url": "http://b", "extra": [1]}]


class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def functions(self):
        """The Functions API, as far as the script uses it."""
        if self.headers.get("Authorization") != "Bearer admin":
            return self.answer(401, {})
        if self.server.no_functions:
            return self.answer(400, {"detail": "Functions are disabled"})
        if self.command == "GET":
            return self.answer(200, self.server.functions)
        path = self.path.removeprefix("/api/v1/functions")
        length = int(self.headers.get("Content-Length") or 0)
        form = json.loads(self.rfile.read(length)) if length else {}
        if path == "/create":
            self.server.functions = [{**form, "is_active": False, "is_global": False}]
        elif path.endswith("/toggle/global"):
            if self.server.fail_global:
                return self.answer(500, {})
            self.server.functions[0]["is_global"] = not self.server.functions[0]["is_global"]
        elif path.endswith("/toggle"):
            if self.server.fail_active:
                return self.answer(500, {})
            self.server.functions[0]["is_active"] = not self.server.functions[0]["is_active"]
        else:
            self.server.functions[0].update(form)
        self.answer(200, {})

    def do_GET(self):
        if self.path.startswith("/api/v1/functions"):
            return self.functions()
        key = self.headers.get("Authorization")
        if self.path == "/osr/v1/whoami":
            return self.answer(200, {"client": self.server.client, "per_user": self.server.per_user}) if key == "Bearer rag-key" else self.answer(401, {})
        self.answer(200, {"TOOL_SERVER_CONNECTIONS": self.server.connections}) if key == "Bearer admin" else self.answer(401, {})

    def do_POST(self):
        if self.path.startswith("/api/v1/functions"):
            return self.functions()
        self.server.connections = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["TOOL_SERVER_CONNECTIONS"]
        self.server.writes += 1
        self.answer(200, {})


class Integration(unittest.TestCase):
    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
        self.server.connections, self.server.writes, self.server.client, self.server.per_user = list(OTHERS), 0, "openwebui", True
        self.server.functions, self.server.no_functions = [], False
        self.server.fail_active, self.server.fail_global = False, False
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.admin, self.key = Path(folder.name, "admin"), Path(folder.name, "key")
        self.admin.write_text("admin\n")
        self.key.write_text("rag-key\n")

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)

    def register(self, access="keep"):
        return self.run_script("--access=" + access, self.url, str(self.admin), str(self.key), self.url)

    def test_register_is_admin_only_and_idempotent(self):
        done = self.register()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("admin-only", done.stdout)
        self.assertEqual(self.server.connections[:2], OTHERS)
        added = self.server.connections[2]
        self.assertEqual((added["type"], added["url"], added["key"]), ("mcp", self.url + "/mcp", "rag-key"))
        self.assertEqual(added["headers"], {"X-User-Id": "{{USER_ID}}"})
        self.assertNotIn("access_grants", added["config"])
        self.assertIn("already registered", self.register().stdout)
        self.assertEqual(self.server.writes, 1)

    def test_all_users_on_request(self):
        self.register("all")
        self.assertEqual(self.server.connections[2]["config"]["access_grants"], [ALL])

    def test_an_update_keeps_what_an_administrator_set(self):
        mine = {"url": "http://old/mcp", "key": "old", "headers": {"X-A": "b", "x-user-id": "wrong"}, "config": {"enable": False, "access_grants": [GROUP]},
                "info": {"id": "osr-rag", "name": "Handbook"}}
        self.server.connections = [OTHERS[0], mine, OTHERS[1]]
        self.assertIn("limited to the users and groups", self.register().stdout)
        first, updated, last = self.server.connections
        self.assertEqual([first, last], OTHERS)
        self.assertEqual((updated["key"], updated["url"]), ("rag-key", self.url + "/mcp"))
        self.assertEqual((updated["headers"], updated["config"], updated["info"]),
                         ({"X-A": "b", "X-User-Id": "{{USER_ID}}"}, mine["config"], mine["info"]))

    def test_an_update_renames_the_old_default(self):
        self.register()
        info = self.server.connections[2]["info"]
        self.assertEqual(info["name"], "RAG Memory")
        self.server.connections[2]["info"] = {**info, "name": "OSR Knowledge"}
        self.assertEqual(self.register().returncode, 0)
        self.assertEqual(self.server.connections[2]["info"], info)

    def button(self):
        return [(f["id"], f["is_active"], f["is_global"]) for f in self.server.functions]

    def test_the_button_is_added_once_and_switched_on(self):
        self.assertIn("button was added", self.register().stdout)
        self.assertEqual(self.button(), [("osr_rag_save", True, True)])
        self.assertEqual(self.server.functions[0]["content"], SCRIPT.with_name("webui-save-action.py").read_text(encoding="utf-8"))
        self.assertIn("up to date", self.register().stdout)

    def test_an_upgrade_replaces_the_code_and_keeps_the_switches(self):
        self.register()
        self.server.functions[0].update(content="old", is_active=False)
        done = self.register()
        self.assertIn("was updated; an administrator has it switched off", done.stdout)
        self.assertNotEqual(self.server.functions[0]["content"], "old")
        self.assertEqual(self.button(), [("osr_rag_save", False, True)])

    def test_a_setup_that_stopped_part_way_is_finished_by_the_next_run(self):
        for switch in ("fail_active", "fail_global"):
            self.server.functions = []
            setattr(self.server, switch, True)
            done = self.register()
            self.assertEqual(done.returncode, 3, switch)
            self.assertIn("button was not set up", done.stderr)
            setattr(self.server, switch, False)
            done = self.register()
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn("button was added", done.stdout)
            self.assertEqual(self.button(), [("osr_rag_save", True, True)], switch)

    def test_what_an_administrator_switched_stays(self):
        self.register()
        self.server.functions[0]["is_global"] = False           # assigned to chosen models instead
        self.assertIn("not switched on for every chat", self.register().stdout)
        self.assertEqual(self.button(), [("osr_rag_save", True, False)])
        # Saved again in Open WebUI's editor, which drops the mark, then switched off.
        self.server.functions[0].update(meta={}, is_active=False, is_global=True)
        self.assertIn("switched off", self.register().stdout)
        self.assertEqual(self.button(), [("osr_rag_save", False, True)])

    def test_open_webui_without_functions_still_gets_the_tools(self):
        self.server.no_functions = True
        done = self.register()
        self.assertEqual(done.returncode, 3)
        self.assertIn("button was not set up", done.stderr)
        self.assertEqual(self.server.connections[2]["info"]["id"], "osr-rag")

    def test_refusals_change_nothing(self):
        self.server.client = "hermes-282"
        self.assertIn("does not belong", self.register().stderr)
        self.server.client = "openwebui"
        self.server.per_user = False
        self.assertIn("per-user", self.register().stderr)
        self.server.per_user = True
        self.key.write_text("other")
        self.assertIn("rejected the key", self.register().stderr)
        self.admin.write_text("wrong")
        self.assertNotEqual(self.register().returncode, 0)
        self.assertNotEqual(self.run_script("--check", self.url, str(self.admin)).returncode, 0)
        self.assertEqual((self.server.connections, self.server.writes), (OTHERS, 0))


if __name__ == "__main__":
    unittest.main()
