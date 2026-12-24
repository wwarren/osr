#!/usr/bin/env python3
"""The "Save to my documents" button, against stand-ins for Open WebUI's models
and a fake gateway. A live Open WebUI is not needed; check the button by hand
when the pinned release moves, since these stand-ins cannot show that."""

import asyncio
import http.server
import importlib.util
import json
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from types import SimpleNamespace as Thing
from urllib.parse import quote, unquote

WORLD = Thing(connections=[], chats={}, files={}, allowed=True)


def module(name, **content):
    made = types.ModuleType(name)
    made.__dict__.update(content)
    sys.modules[name] = made


async def get_config(_key, default=None):
    return WORLD.connections


async def get_chat(chat_id, user_id):
    chat = WORLD.chats.get(chat_id)
    return Thing(chat={"history": {"messages": chat[1]}}) if chat and chat[0] == user_id else None


async def get_file(file_id):
    return WORLD.files.get(file_id)


async def get_user(user_id):
    return Thing(id=user_id, role="user") if user_id else None


async def has_access(_user, _connection):
    return WORLD.allowed


for package in ("open_webui", "open_webui.models", "open_webui.storage", "open_webui.utils"):
    module(package)
module("open_webui.models.chats", Chats=Thing(get_chat_by_id_and_user_id=get_chat))
module("open_webui.models.config", Config=Thing(get=get_config))
module("open_webui.models.files", Files=Thing(get_file_by_id=get_file))
module("open_webui.models.users", Users=Thing(get_user_by_id=get_user))
module("open_webui.storage.provider", Storage=Thing(get_file=lambda path: path))
module("open_webui.utils.access_control", has_connection_access=has_access)
spec = importlib.util.spec_from_file_location("action", Path(__file__).with_name("webui-save-action.py"))
action = importlib.util.module_from_spec(spec)
spec.loader.exec_module(action)


class Gateway(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.server.seen.append((self.headers["Authorization"], self.headers["X-User-Id"]))
        if self.path == "/osr/v1/whoami":
            return self.answer(200, {"max_document_bytes": 100})
        name = unquote(self.path.rsplit("/", 1)[1])
        self.server.checks.append(name)
        if name == "hang.txt":
            time.sleep(1)
        if name == "lost.txt" or (name == "blip.txt" and self.server.checks.count(name) == 1):
            return self.answer(503, {"error": {"message": "busy"}})
        state = {"bad.pdf": "failed", "slow.txt": "running"}.get(name, "succeeded")
        self.answer(200, {"job_id": quote(name), "state": state, "error": "it needs OCR." if state == "failed" else None})

    def do_POST(self):
        name = unquote(self.path.split("filename=", 1)[1])
        data = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.sent.append((name, data))
        if name.endswith(".xlsx"):
            return self.answer(415, {"error": {"message": "This kind of file cannot be read."}})
        self.answer(202, {"job_id": quote(name), "state": "queued"})


class Button(unittest.TestCase):
    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Gateway)
        self.server.sent, self.server.seen, self.server.checks = [], [], []
        self.server.handle_error = lambda *_: None         # the button gave up on a check
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        WORLD.allowed, WORLD.files, WORLD.chats = True, {}, {}
        WORLD.connections = [{"info": {"id": "osr-rag"}, "key": "transport", "config": {"enable": True},
                              "url": f"http://127.0.0.1:{self.server.server_port}/mcp"}]
        action.WAIT_SECONDS, action.POLL_SECONDS, action.POLL_TIMEOUT = 0.3, 0.05, 5

    def attach(self, name, data=b"text", owner="ann"):
        path = self.folder / name
        path.write_bytes(data)
        WORLD.files[name] = Thing(user_id=owner, path=str(path), filename=name, meta={"name": name})
        return {"type": "file", "id": name, "name": name}

    def chat(self, *files, owner="ann"):
        """A saved chat: files on the first message, and a later exchange without any."""
        WORLD.chats["c1"] = (owner, {
            "u1": {"role": "user", "parentId": None, "files": list(files)},
            "a1": {"role": "assistant", "parentId": "u1", "files": [{"type": "file", "id": "made-by-the-model"}]},
            "u2": {"role": "user", "parentId": "a1", "files": [{"type": "image", "url": "x"}]},
            "a2": {"role": "assistant", "parentId": "u2"}})

    def click(self, message="a2"):
        """(notification type, its text)."""
        events = []

        async def emit(event):
            events.append(event)

        asyncio.run(action.Action().action({"chat_id": "c1", "id": message}, {"id": "ann"}, emit))
        self.assertTrue(events[-2]["data"]["done"])
        return events[-1]["data"]["type"], events[-1]["data"]["content"]

    def test_the_last_attached_files_go_as_the_signed_in_user(self):
        self.chat(self.attach("Ferry plan.pdf", b"pdf bytes"))
        for message in ("a1", "a2"):
            self.assertEqual(self.click(message), ("success", "Saved to your documents: Ferry plan.pdf."))
        self.assertEqual(self.server.sent[0], ("Ferry plan.pdf", b"pdf bytes"))
        self.assertEqual(set(self.server.seen), {("Bearer transport", "ann")})

    def test_each_file_is_reported(self):
        self.chat(self.attach("ok.txt"), self.attach("sheet.xlsx"), self.attach("bad.pdf"),
                  self.attach("big.txt", b"x" * 101), self.attach("theirs.txt", owner="bob"))
        kind, text = self.click()
        self.assertEqual(kind, "warning")
        self.assertIn("Saved to your documents: ok.txt.", text)
        for expected in ("sheet.xlsx: This kind of file cannot be read", "bad.pdf: it needs OCR",
                         "big.txt: it is over the", "theirs.txt: it was uploaded by someone else"):
            self.assertIn(expected, text)
        self.assertNotIn("..", text)
        self.assertEqual(sorted(name for name, _ in self.server.sent), ["bad.pdf", "ok.txt", "sheet.xlsx"])

    def test_a_file_still_indexing_is_not_called_saved_or_failed(self):
        self.chat(self.attach("slow.txt"))
        kind, text = self.click()
        self.assertEqual(kind, "success")
        self.assertIn("Still indexing: slow.txt.", text)
        self.assertNotIn("Not saved", text)

    def test_a_failed_status_check_is_unknown_and_does_not_stop_other_files(self):
        self.chat(self.attach("lost.txt"), self.attach("ok.txt"))
        kind, text = self.click()
        self.assertEqual(kind, "warning")
        self.assertIn("Indexing status unknown: lost.txt.", text)
        self.assertIn("Saved to your documents: ok.txt.", text)
        self.assertNotIn("Still indexing: lost.txt", text)
        self.assertIn("Click the button again", text)

    def test_one_failed_check_is_asked_again(self):
        self.chat(self.attach("blip.txt"))
        self.assertEqual(self.click(), ("success", "Saved to your documents: blip.txt."))

    def test_a_check_that_hangs_is_cut_short(self):
        self.chat(self.attach("hang.txt"), self.attach("ok.txt"))
        action.WAIT_SECONDS, action.POLL_TIMEOUT = 1.0, 0.2
        started = time.monotonic()
        kind, text = self.click()
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual(kind, "warning")
        self.assertIn("Saved to your documents: ok.txt.", text)
        self.assertIn("Indexing status unknown: hang.txt.", text)

    def test_nothing_is_sent_without_access_a_saved_chat_or_a_file(self):
        self.chat(self.attach("ok.txt"))
        WORLD.allowed = False
        self.assertIn("not been given access", self.click()[1])
        WORLD.allowed, WORLD.connections[0]["config"]["enable"] = True, False
        self.assertIn("not been given access", self.click()[1])
        WORLD.connections[0]["config"]["enable"] = True
        self.chat(self.attach("ok.txt"), owner="bob")   # someone else's chat, or a temporary one
        self.assertIn("own saved chats", self.click()[1])
        self.chat()
        self.assertEqual(self.click()[0], "error")
        WORLD.connections = []
        self.assertIn("not connected", self.click()[1])
        self.assertEqual(self.server.sent, [])


if __name__ == "__main__":
    unittest.main()
