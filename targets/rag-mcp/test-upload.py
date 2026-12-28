#!/usr/bin/env python3
"""osr-rag-upload against a fake REST API on loopback."""

import contextlib
import http.server
import importlib.util
import io
import json
import pathlib
import tempfile
import threading
import unittest
from unittest import mock
from urllib.parse import parse_qs, urlsplit

path = pathlib.Path(__file__).with_name("osr_rag_upload.py")
spec = importlib.util.spec_from_file_location("osr_rag_upload", path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class Api(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        fake, url = self.server.fake, urlsplit(self.path)
        if self.headers["Authorization"] != "Bearer k":
            return self.reply(401, {"error": {"message": "Invalid API key"}})
        if fake["busy"]:
            fake["busy"] -= 1
            return self.reply(503, {"error": {"message": "busy"}})
        if url.path == "/v1/collections":
            return self.reply(200, {"collections": [{"collection_id": c, "permission": p} for c, p in fake["collections"]]})
        if url.path == "/v1/documents":
            query = {k: v[0] for k, v in parse_qs(url.query).items()}
            if query["filename"].endswith(".exe"):
                return self.reply(415, {"error": {"message": "This collection does not take this kind of file"}})
            fake["uploads"].append((query, body))
            return self.reply(202, {"job_id": f"job_{len(fake['uploads'])}", "state": "queued"})
        return self.reply(200, {"job_id": url.path.rsplit("/", 1)[1], **fake["job"]})

    do_GET = do_POST = handle_any


class Upload(unittest.TestCase):
    def setUp(self):
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Api)
        self.fake = self.server.fake = {"collections": [("shared", "write"), ("other", "read")], "uploads": [], "busy": 0,
                                        "job": {"state": "succeeded"}}
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name).resolve()
        self.key = self.folder / ".auth"
        self.key.write_text("Authorization: Bearer k\n")
        settings = self.folder / "settings"
        settings.write_text(json.dumps({"url": f"http://127.0.0.1:{self.server.server_port}", "agent": "hermes-1",
                                        "key_file": str(self.key)}))
        for patch in (mock.patch.object(module, "SETTINGS", str(settings)), mock.patch.object(module.time, "sleep")):
            patch.start()
            self.addCleanup(patch.stop)

    def file(self, name, text="text"):
        file = self.folder / name
        file.parent.mkdir(exist_ok=True)
        file.write_text(text)
        return str(file)

    def run_command(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            return module.main(list(args)), out.getvalue()

    def test_files_are_added_and_followed(self):
        self.fake["busy"] = 1
        status, out = self.run_command(self.file("a/README.md", "one"), self.file("b/README.md", "two"))
        self.assertEqual((status, out.count("indexed:")), (0, 2))
        (first, body), (second, _) = self.fake["uploads"]
        self.assertEqual((first["filename"], first["collection_id"], body), ("README.md", "shared", b"one"))
        self.assertTrue(first["source_uri"].startswith("upload://hermes-1/"))
        self.assertNotEqual(first["source_uri"], second["source_uri"])

    def test_names_are_encoded_and_can_be_chosen(self):
        self.run_command(self.file("my notes @home.md"))
        self.assertRegex(self.fake["uploads"][0][0]["source_uri"], r"^upload://[^\s@]+/my%20notes%20%40home\.md$")
        self.run_command("--as", "docs/guide.md", self.file("x.md"))
        self.assertEqual(self.fake["uploads"][1][0]["source_uri"], "upload://hermes-1/docs/guide.md")
        self.assertEqual(self.fake["uploads"][1][0]["filename"], "guide.md")

    def test_one_failure_is_named_and_the_rest_goes_on(self):
        status, out = self.run_command(self.file("a.exe"), str(self.folder / "gone.md"), str(self.key), self.file("b.md"))
        self.assertEqual(status, 1)
        self.assertIn("does not take this kind of file (HTTP 415)", out)
        self.assertIn("gone.md: no such file", out)
        self.assertIn("hidden files are not uploaded", out)
        self.assertIn("indexed:", out)
        self.assertEqual(len(self.fake["uploads"]), 1)

    def test_jobs_that_fail_or_take_long(self):
        self.fake["job"] = {"state": "failed", "error": "a scan without text"}
        status, out = self.run_command(self.file("a.md"))
        self.assertEqual(status, 1)
        self.assertIn("a scan without text", out)
        self.fake["job"] = {"state": "running"}
        status, out = self.run_command("--wait", "0", self.file("a.md"))
        self.assertEqual(status, module.PENDING)
        self.assertIn("osr-rag-upload --job job_2", out)
        self.fake["job"] = {"state": "succeeded"}
        self.assertEqual(self.run_command("--job", "job_2")[0], 0)

    def test_collections(self):
        self.assertIn("you may to: shared", self.run_command("--collection", "other", self.file("a.md"))[1])
        self.fake["collections"] = [("shared", "write"), ("docs", "admin")]
        self.assertIn("--collection: shared, docs", self.run_command(self.file("a.md"))[1])
        self.assertEqual(self.run_command("--collection", "docs", self.file("a.md"))[0], 0)
        self.fake["collections"] = []
        self.assertEqual(self.run_command(self.file("a.md"))[0], 1)

    def test_a_refused_or_missing_key(self):
        self.key.write_text("Authorization: Bearer old\n")
        status, out = self.run_command(self.file("a.md"))
        self.assertEqual(status, 1)
        self.assertIn("Invalid API key", out)
        self.assertNotIn("old", out)
        self.key.unlink()
        self.assertIn("no upload key", self.run_command(self.file("a.md"))[1])


if __name__ == "__main__":
    unittest.main()
