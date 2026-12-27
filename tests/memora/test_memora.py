#!/usr/bin/env python3
"""The Memora service against the pinned Memora commit and a real Chroma, with
fake chat and embedding servers.

It needs the venv of services/memora/requirements.lock and Memora's source:
  MEMORA_SOURCE=/path/to/Memora/src PYTHON tests/memora/test_memora.py
"""

import hashlib
import importlib.util
import itertools
import json
import logging
import math
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = pathlib.Path(__file__).resolve().parents[2]
SOURCE = os.environ.get("MEMORA_SOURCE", "")
if importlib.util.find_spec("chromadb") is None or not pathlib.Path(SOURCE, "memora").is_dir():
    # tests/run-tests.sh --strict fails on this line.
    print("SKIP: the Memora service tests need MEMORA_PYTHON with services/memora/requirements.lock, and MEMORA_SOURCE")
    sys.exit(0)
sys.path[:0] = [str(ROOT / "services/memora"), SOURCE]

from osr_memora import engine as engine_module  # noqa: E402
from osr_memora.config import Settings  # noqa: E402
from osr_memora.errors import Transient  # noqa: E402
from osr_memora.models import ChatModel, plain  # noqa: E402
from osr_memora.server import Core, MemoraServer  # noqa: E402

SECRET = "zebra-secret"


def vector(text):
    """Words hashed into 256 dimensions: texts that share words are similar."""
    out = [1e-6] * 256
    for word in re.findall(r"[a-z0-9]+", text.lower()):
        out[int(hashlib.sha256(word.encode()).hexdigest(), 16) % 256] += 1
    size = math.sqrt(sum(x * x for x in out))
    return [x / size for x in out]


class Models(BaseHTTPRequestHandler):
    """Extraction finds "Index = value" lines. `script` holds answers to give first."""

    state = None

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        state = self.state
        if self.path == "/v1/embeddings":
            state["embedded"] += body["input"]
            if state["embedding_down"]:
                return self.reply(503, {})
            return self.reply(200, {"data": [{"index": i, "embedding": vector(t)} for i, t in enumerate(body["input"])]})
        state["chats"].append(body)
        if state["chat_down"]:
            return self.reply(503, {})
        kind = (body.get("response_format") or {}).get("type")
        if kind == "json_schema" and state["no_schema"]:
            return self.reply(400, {})
        prompt = "\n".join(m["content"] for m in body["messages"])
        name = next(n for n, mark in (("policy", "Memora-Control"), ("decision", "should_update"), ("cues", "cue_indices"),
                                      ("facts", "MemIndex")) if mark in prompt)
        if state["script"].get(name):
            answer = state["script"][name].pop(0)
        elif name == "facts":
            text = prompt.split("Input Conversation:", 1)[1].split("\nOutput:", 1)[0]
            answer = {"entries": [{"memory_type": "Factual", "index": i.strip(), "value": v.strip()}
                                  for i, v in re.findall(r"^([^=\n]+)=(.+)$", text, re.M)]}
        elif name == "cues":
            text = prompt.split("# MEMORIES TO PROCESS", 1)[1]
            answer = {"results": [{"memory_index": i, "cue_indices": [f"{i.split()[0]} topic"]}
                                  for i in re.findall(r"Primary Index: (.+)", text)]}
        elif name == "decision":
            answer = {"should_update": False}
        else:
            answer = {"action": "STOP"}
        self.reply(200, {"choices": [{"message": {"content": answer if isinstance(answer, str) else json.dumps(answer)}}]})

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Capture(logging.Handler):
    def __init__(self):
        super().__init__()
        self.lines = []

    def emit(self, record):
        self.lines.append(self.format(record))


class Case(unittest.TestCase):
    options = {}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self.temp.cleanup)
        self.state = Models.state = {"chats": [], "embedded": [], "script": {}, "chat_down": False, "embedding_down": False, "no_schema": False}
        self.models = ThreadingHTTPServer(("127.0.0.1", 0), Models)
        threading.Thread(target=self.models.serve_forever, daemon=True).start()
        self.addCleanup(self.models.server_close)
        self.addCleanup(self.models.shutdown)
        url = f"http://127.0.0.1:{self.models.server_port}/v1"
        self.settings = Settings(data_dir=self.temp.name + "/data", clients_file=self.temp.name + "/clients.json", host="127.0.0.1", port=0,
                                 chat_url=url, embedding_url=url, job_retry=0, **self.options)
        # Memora tells texts apart by the second they were stored in.
        seconds = itertools.count()
        clock = unittest.mock.patch("memora.utils.memory.get_current_timestamp", lambda: f"2026-01-01 00:00:{next(seconds):05d}")
        clock.start()
        self.addCleanup(clock.stop)
        self.capture = Capture()
        root = logging.getLogger()
        root.addHandler(self.capture)
        root.setLevel(logging.DEBUG)
        self.addCleanup(root.removeHandler, self.capture)
        self.core = Core(self.settings)
        self.addCleanup(self.core.jobs.close)

    def work(self):
        while self.core.worker.step():
            pass

    def remember(self, text, space="hermes-210"):
        job = self.core.remember(space, {"content": text})["job_id"]
        self.work()
        return self.core.jobs.get(space, job)

    def recall(self, query, space="hermes-210", **options):
        return self.core.recall(space, {"query": query, **options})

    def values(self, space="hermes-210"):
        return sorted(m["memory"] for m in self.core.list(space, {})["memories"])


class Storing(Case):
    def test_remember_and_recall(self):
        self.assertEqual({"memories": [], "waiting": 0}, self.recall("anything"))
        self.core.remember("hermes-210", {"content": "Alice favourite drink = Alice drinks green tea"})
        self.assertEqual(1, self.recall("Alice drink")["waiting"])
        self.work()
        found = self.recall("Alice favourite drink")
        self.assertEqual("Alice drinks green tea", found["memories"][0]["memory"])
        self.assertEqual(0, found["waiting"])
        self.assertEqual("Alice drinks green tea", self.recall("Alice topic")["memories"][0]["memory"], "found by its cue")
        self.assertEqual([], self.recall("Alice favourite drink", space="hermes-211")["memories"], "another client's memory is its own")
        prompt = self.state["chats"][0]["messages"][0]["content"]
        self.assertIn(str(time.gmtime().tm_year), prompt.split("Timestamp of conversation:")[1][:40])
        self.assertNotIn("{'text'", prompt)

    def test_words_are_found_after_the_index_was_built(self):
        self.remember("Printer model = The printer is a Brother")
        self.recall("printer")                  # builds the word index
        self.remember("Office lamp = The lamp needs an XJ900 bulb")
        self.assertIn("XJ900", self.recall("XJ900")["memories"][0]["memory"])

    def test_same_index_is_not_dropped(self):
        self.remember("Bob city = Bob lives in Oslo")
        self.state["script"]["decision"] = [{"should_update": False}]
        self.assertEqual(1, self.remember("Bob city = Bob works in Bergen")["new"])
        self.assertEqual(["Bob lives in Oslo", "Bob works in Bergen"], self.values())
        self.assertEqual(1, self.remember("Bob city = Bob lives in Oslo")["already_known"])
        self.assertEqual(2, self.remember("Eve pet = a cat\nEve pet = a dog")["new"], "two facts of one text")

    def test_an_index_that_is_a_cue(self):
        self.remember("Alice drink = tea")
        self.assertEqual(1, self.remember("Alice topic = Alice writes about tea")["new"])
        self.assertEqual(["Alice writes about tea", "tea"], self.values())
        for memory in self.core.list("hermes-210", {})["memories"]:
            self.core.forget("hermes-210", {"memory_id": memory["memory_id"]})
        self.assertEqual(0, self.core.engine.memory("hermes-210")._store.count(), "no cue is left behind")

    def test_update_merges(self):
        self.remember("Bob city = Bob lives in Oslo")
        self.state["script"]["decision"] = [{"should_update": True, "best_candidate_index": 0, "updated_index": "Bob home city",
                                             "updated_value": "Bob moved from Oslo to Bergen"}]
        self.assertEqual(1, self.remember("Bob city = Bob lives in Bergen")["updated"])
        self.assertEqual(["Bob moved from Oslo to Bergen"], self.values())
        entry = self.core.engine.memory("hermes-210").all()[0]
        self.assertEqual(["Bob lives in Oslo", "Bob lives in Bergen"], [h["value"] for h in entry.history])
        self.assertEqual("Bob moved from Oslo to Bergen", self.recall("Bob topic")["memories"][0]["memory"])

    def test_bad_decisions_lose_nothing(self):
        self.remember("Bob city = Bob lives in Oslo")
        bad = [{"should_update": True, "best_candidate_index": 7, "updated_value": "x"},
               {"should_update": True, "best_candidate_index": -1, "updated_value": "x"},
               {"should_update": True, "best_candidate_index": 0, "updated_value": None},
               {"should_update": True, "best_candidate_index": 0, "updated_value": " "}]
        for number, decision in enumerate(bad):
            self.state["script"]["decision"] = [decision]
            self.assertEqual(1, self.remember(f"Bob city = fact {number}")["new"], decision)
        self.assertEqual(["Bob lives in Oslo", "fact 0", "fact 1", "fact 2", "fact 3"], self.values())

    def test_update_that_stops_halfway_keeps_the_old_fact(self):
        self.remember("Bob city = Bob lives in Oslo")
        self.state["script"]["decision"] = [{"should_update": True, "best_candidate_index": 0, "updated_value": "Bergen", "updated_index": "Bob new city"}]
        memory = self.core.engine.memory("hermes-210")
        write, memory._write = memory._write, lambda entry: (_ for _ in ()).throw(RuntimeError("full disk " + SECRET))
        self.assertEqual("failed", self.remember("Bob city = Bergen")["state"])
        memory._write = write
        self.assertEqual(["Bob lives in Oslo"], self.values())
        self.assertNotIn(SECRET, "\n".join(self.capture.lines))

    def test_shared_cues_and_a_missing_one(self):
        self.remember("Alice drink = tea\nAlice food = rice")
        memory = self.core.engine.memory("hermes-210")
        first, second = memory.all()
        self.assertTrue(memory.delete(first.index))
        self.assertEqual([second.value], [m["memory"] for m in self.recall("Alice topic")["memories"]])
        memory._store.delete("Alice topic")
        self.assertTrue(memory.delete(second.index))
        self.assertEqual(0, memory.count())

    def test_nothing_remembered_is_logged(self):
        self.remember(f"Alice {SECRET} = Alice likes {SECRET}")
        self.recall(SECRET, deep=True)
        self.state["chat_down"] = True
        self.remember(f"Alice {SECRET} two = {SECRET}")
        self.assertNotIn(SECRET, "\n".join(self.capture.lines))
        self.assertIn("state=succeeded", "\n".join(self.capture.lines))

    def test_forget(self):
        self.remember("Alice drink = tea")
        listed = self.core.list("hermes-210", {})
        self.assertEqual(1, listed["total"])
        memory_id = listed["memories"][0]["memory_id"]
        for space in ("hermes-211", "openwebui-u-" + "0" * 32):
            with self.assertRaisesRegex(Exception, "No such memory"):
                self.core.forget(space, {"memory_id": memory_id})
        self.assertTrue(self.core.forget("hermes-210", {"memory_id": memory_id})["forgotten"])
        self.assertEqual([], self.recall("Alice drink")["memories"])

    def test_survives_a_restart(self):
        self.remember("Alice drink = tea")
        again = engine_module.Engine(self.settings)
        self.assertEqual("tea", again.recall("hermes-210", "Alice drink", 5, False)[0][0].value)


class Queue(Case):
    options = {"job_attempts": 3, "segment": 500, "max_pending": 2}

    def test_a_model_that_is_down_is_retried(self):
        self.state["chat_down"] = True
        job = self.core.remember("hermes-210", {"content": "Alice drink = tea"})["job_id"]
        self.core.worker.step()
        self.assertEqual("queued", self.core.jobs.get("hermes-210", job)["state"])
        self.state["chat_down"] = False
        self.work()
        self.assertEqual("succeeded", self.core.jobs.get("hermes-210", job)["state"])
        self.assertIsNone(self.core.jobs.run("SELECT content FROM jobs WHERE id = ?", job)[0][0], "its text is erased")
        self.state["embedding_down"] = True
        failed = self.core.remember("hermes-210", {"content": "Bob drink = milk"})["job_id"]
        self.work()
        self.assertEqual("failed", self.core.jobs.get("hermes-210", failed)["state"])
        self.assertIsNone(self.core.jobs.run("SELECT content FROM jobs WHERE id = ?", failed)[0][0])

    def test_a_failed_cue_answer_stores_nothing_yet(self):
        with unittest.mock.patch.object(ChatModel, "_ask", autospec=True, side_effect=self.down_for("cue_indices")):
            self.core.remember("hermes-210", {"content": "Alice drink = tea"})
            self.core.worker.step()
        self.assertEqual([], self.values())
        self.work()
        self.assertEqual("tea", self.recall("Alice topic")["memories"][0]["memory"])

    @staticmethod
    def down_for(mark):
        ask = ChatModel._ask

        def answer(model, messages, *args):
            if mark in messages[-1]["content"]:
                raise Transient("down")
            return ask(model, messages, *args)
        return answer

    def test_long_text_goes_on_where_it_stopped(self):
        text = "\n\n".join(f"Topic{n} name = value {n} " + "x" * 300 for n in range(4))
        job = self.core.remember("hermes-210", {"content": text})["job_id"]
        original, calls = self.core.engine.remember, []

        def flaky(space, part, date):
            calls.append(part[:6])
            if len(calls) == 3:
                raise Transient("down")
            return original(space, part, date)
        self.core.engine.remember = flaky
        self.work()
        self.assertEqual(["Topic0", "Topic1", "Topic2", "Topic2", "Topic3"], calls)
        self.assertEqual(4, self.core.jobs.get("hermes-210", job)["new"])

    def test_queue_is_limited_and_private(self):
        first = self.core.remember("hermes-210", {"content": "a = b"})["job_id"]
        self.core.remember("hermes-210", {"content": "a = b"})
        with self.assertRaisesRegex(Exception, "Too many"):
            self.core.remember("hermes-210", {"content": "a = b"})
        self.core.remember("hermes-211", {"content": "a = b"})
        with self.assertRaisesRegex(Exception, "No such job"):
            self.core.jobs.get("hermes-211", first)

    def test_clear(self):
        self.remember("Alice drink = tea")
        self.remember("Bob drink = milk", space="hermes-211")
        self.core.remember("hermes-210", {"content": "waiting = never stored"})
        self.core.jobs.clear("hermes-210")
        self.work()
        self.assertFalse(self.core.jobs.known("hermes-210"))
        self.assertEqual([], self.recall("Alice drink")["memories"])
        self.assertEqual(["milk"], self.values("hermes-211"))
        self.remember("Alice food = rice")
        self.assertEqual(["rice"], self.values(), "the name can be used again")

    def test_an_interrupted_job_runs_again(self):
        job = self.core.remember("hermes-210", {"content": "Alice drink = tea"})["job_id"]
        self.core.jobs.run("UPDATE jobs SET state = 'running' WHERE id = ?", job)
        type(self.core.worker)(self.core.jobs, self.core.engine, self.settings)
        self.work()
        self.assertEqual("succeeded", self.core.jobs.get("hermes-210", job)["state"])

    def test_full_memory(self):
        self.settings.max_memories = 1
        self.remember("Alice drink = tea")
        self.assertIn("full", self.remember("Bob drink = milk")["error"])


class Answers(Case):
    def test_replies_of_local_models(self):
        self.assertEqual("{}", plain("<think>hm {</think>\n```json\n{}\n```"))
        self.state["script"]["facts"] = ['<think>so</think>```json\n{"entries": []}\n```']
        self.assertEqual("succeeded", self.remember("a = b")["state"])
        self.state["script"]["facts"] = ["no JSON", {"entries": [{"memory_type": "Factual", "index": "Alice", "value": "tea"}]}]
        self.assertEqual(1, self.remember("a = b")["new"], "asked once more")
        self.state["script"]["facts"] = ["no JSON", "still none"]
        job = self.remember("a = b")
        self.assertEqual("failed", job["state"])
        self.assertIn("requested JSON", job["error"])

    def test_server_without_json_schema(self):
        self.state["no_schema"] = True
        self.assertEqual(1, self.remember("Alice drink = tea")["new"])
        self.assertEqual("json_object", self.state["chats"][-1]["response_format"]["type"])

    def test_deep_recall_follows_cues(self):
        self.remember("Alice drink = tea\nAlice car = a red Volvo")
        self.state["script"]["policy"] = [{"action": "RE_QUERY", "new_query": "Alice car"}, {"action": "STOP"}]
        found = self.recall("drink tea", deep=True)
        self.assertTrue(found["deep_search_completed"])
        self.assertIn("a red Volvo", [m["memory"] for m in found["memories"]])
        self.state["script"]["policy"] = [{"action": "EXPAND", "frontier_ids": [["bad"]]}]
        self.assertFalse(self.recall("Alice drink", deep=True)["deep_search_completed"])
        self.state["chat_down"] = True
        found = self.recall("Alice drink", deep=True)
        self.assertFalse(found["deep_search_completed"])
        self.assertTrue(found["memories"], "the plain search still answers")

    def test_segments(self):
        text = "one two. " * 200
        parts = engine_module.segments(text, 500)
        self.assertTrue(all(len(p) <= 500 for p in parts))
        self.assertEqual(text.split(), " ".join(parts).split())
        self.assertEqual(3, len(engine_module.segments("x" * 1200, 500)))


class Http(Case):
    def setUp(self):
        super().setUp()
        env = {**os.environ, "MEMORA_CLIENTS_FILE": self.settings.clients_file, "MEMORA_DATA_DIR": self.settings.data_dir,
               "PYTHONPATH": str(ROOT / "services/memora")}
        self.cli = lambda *args: subprocess.run([sys.executable, "-m", "osr_memora.clients", *args], env=env, capture_output=True, text=True)
        self.keys = {name: self.cli("issue", name).stdout.strip() for name in ("hermes-210", "openwebui")}
        self.server = MemoraServer(self.core)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.core.worker.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.core.worker.join, 5)
        self.addCleanup(self.core.worker.stop)

    def request(self, method, path, body=None, key="hermes-210", **headers):
        headers = {name.replace("_", "-"): value for name, value in headers.items()}
        if key:
            headers["Authorization"] = "Bearer " + self.keys.get(key, key)
        request = urllib.request.Request(f"http://127.0.0.1:{self.server.server_port}{path}", method=method, headers=headers,
                                         data=None if body is None else json.dumps(body).encode())
        try:
            with urllib.request.urlopen(request, timeout=20) as answer:
                return answer.status, json.loads(answer.read() or b"null"), answer.headers
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read() or b"null"), exc.headers

    def rpc(self, method, params=None, **options):
        return self.request("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}, **options)

    def wait(self, path, **options):
        for _ in range(100):
            job = self.request("GET", path, **options)[1]
            if job["state"] not in ("queued", "running"):
                return job
            time.sleep(0.1)
        self.fail("the job did not end")

    def test_keys(self):
        self.assertEqual(200, self.request("GET", "/health", key=None)[0])
        for key in (None, "wrong", ""):
            self.assertEqual(401, self.request("GET", "/osr/v1/memories", key=key)[0])
        who = self.request("GET", "/osr/v1/whoami")[1]
        self.assertEqual(("hermes-210", False, "hermes-210"), (who["client"], who["per_user"], who["workspace"]))
        self.assertEqual(403, self.request("GET", "/health", Origin="http://evil.example")[0])
        self.assertEqual(400, self.request("GET", "/osr/v1/memories", X_User_Id="u1")[0], "an agent cannot name a user")
        self.assertEqual(400, self.request("GET", "/osr/v1/memories", key="openwebui")[0], "Open WebUI must")
        digest = hashlib.sha256(self.keys["hermes-210"].encode()).hexdigest()
        self.assertEqual(0, self.cli("has", "hermes-210", digest).returncode)
        self.assertEqual(1, self.cli("has", "openwebui", digest).returncode)
        self.assertNotIn(self.keys["hermes-210"], pathlib.Path(self.settings.clients_file).read_text())
        self.assertEqual(0, self.cli("revoke", "hermes-210").returncode)
        self.assertEqual(401, self.request("GET", "/osr/v1/memories")[0])
        self.assertNotEqual(0, self.cli("issue", "openwebui-u-0").returncode)

    def test_users_are_separate(self):
        job = self.request("POST", "/osr/v1/memories", {"content": "Alice drink = tea"}, key="openwebui", X_User_Id="alice@x")[1]
        path = "/osr/v1/jobs/" + job["job_id"]
        self.assertEqual("succeeded", self.wait(path, key="openwebui", X_User_Id="alice@x")["state"])
        self.assertEqual(404, self.request("GET", path, key="openwebui", X_User_Id="alice@y")[0])
        found = {user: self.request("POST", "/osr/v1/recall", {"query": "Alice drink"}, key="openwebui", X_User_Id=user)[1]["memories"]
                 for user in ("alice@x", "alice@y")}
        self.assertEqual((1, 0), (len(found["alice@x"]), len(found["alice@y"])))
        self.assertRegex(self.cli("workspaces").stdout, r"^openwebui-u-[0-9a-f]{32}\t1\n$")
        self.assertEqual(0, self.cli("forget-user", "alice@x").returncode)
        for _ in range(100):
            if not self.cli("workspaces").stdout:
                break
            time.sleep(0.1)
        self.assertEqual("", self.cli("workspaces").stdout)

    def test_mcp(self):
        status, answer, headers = self.rpc("initialize", {"protocolVersion": "2025-06-18"})
        self.assertEqual((200, "2025-06-18"), (status, answer["result"]["protocolVersion"]))
        session = {"Mcp_Session_Id": headers["Mcp-Session-Id"]}
        self.assertEqual(202, self.request("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}, **session)[0])
        tools = self.rpc("tools/list", **session)[1]["result"]["tools"]
        self.assertEqual(["memora_recall", "memora_remember", "memora_list", "memora_forget"], [t["name"] for t in tools])

        def call(name, **arguments):
            return self.rpc("tools/call", {"name": name, "arguments": arguments}, **session)[1]["result"]
        job = call("memora_remember", content="Alice drink = tea")["structuredContent"]["job_id"]
        self.wait("/osr/v1/jobs/" + job)
        found = call("memora_recall", query="Alice drink")["structuredContent"]["memories"]
        self.assertEqual("tea", found[0]["memory"])
        self.assertTrue(call("memora_forget", memory_id=found[0]["memory_id"])["structuredContent"]["forgotten"])
        self.assertEqual(0, call("memora_list")["structuredContent"]["total"])
        for name, arguments in (("memora_recall", {}), ("memora_recall", {"query": "x", "limit": 0}), ("memora_recall", {"query": "x", "user": "y"}),
                                ("memora_forget", {"memory_id": "../x"}), ("memora_remember", {"content": "x" * 60001})):
            self.assertTrue(call(name, **arguments)["isError"], arguments)
        self.state["embedding_down"] = True
        down = call("memora_recall", query="Alice")
        self.assertTrue(down["isError"])
        self.assertIn("answer without it", down["content"][0]["text"])
        self.assertEqual(404, self.rpc("ping", key="openwebui", X_User_Id="u", **session)[0], "a session is its client's")
        self.assertEqual(400, self.rpc("ping")[0])
        self.assertEqual(405, self.request("GET", "/mcp")[0])
        self.assertEqual(200, self.request("DELETE", "/mcp", **session)[0])
        self.assertEqual(404, self.rpc("ping", **session)[0])

    def test_rest_input(self):
        for path in ("/osr/v1/memories?limit=x", "/osr/v1/memories?limit=0", "/osr/v1/memories?user=1"):
            self.assertEqual(400, self.request("GET", path)[0], path)
        self.assertEqual(202, self.request("POST", "/osr/v1/memories", {"content": "nul\0 and \ud800 = kept"})[0])
        self.assertEqual(404, self.request("GET", "/osr/v1/other")[0])
        self.assertEqual(413, self.request("POST", "/osr/v1/memories", {"content": "x" * 500000})[0])


if __name__ == "__main__":
    sys.stdout = open(os.devnull, "w")          # Memora prints; the results go to stderr
    unittest.main()
