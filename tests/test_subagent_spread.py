"""Where a batch of sub-tasks lands: the real router and the real dispatchers
over HTTP, with three stand-in model servers. Nothing leaves the machine.

Each batch starts all its requests together and every reply takes HOLD
seconds, so the most requests a server had at once shows how the batch was
spread. Run: python3 -m pytest -q tests/test_subagent_spread.py
"""
import contextlib
import http.server
import importlib.util
import json
import sys
import threading
import time
import urllib.request
from collections import Counter
from pathlib import Path

import pytest

uvicorn = pytest.importorskip("uvicorn")
ROOT = Path(__file__).resolve().parent.parent
HOLD = 0.6
TOOLS = [{"type": "function", "function": {"name": "x", "parameters": {}}}]
ALIKE = [("A", "m27", 27, True), ("B", "m27", 27, True), ("C", "m27", 27, True)]
MIXED = [("A", "m32", 32, True), ("B", "m30", 30, True), ("C", "m27", 27, True)]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class ModelServer(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        lab, label = self.server.lab, self.server.label
        with lab.lock:
            lab.live[label] += 1
            lab.peak[label] = max(lab.peak[label], lab.live[label])
            lab.hits.append((label, body["model"]))
        with lab.turn[label] if lab.one_at_a_time else contextlib.nullcontext():
            time.sleep(HOLD)
        with lab.lock:
            lab.live[label] -= 1
        data = json.dumps({"choices": [{"message": {"role": "assistant", "content": "ok"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Lab:
    def __init__(self, monkeypatch):
        self.lock, self.live, self.peak, self.hits = threading.Lock(), Counter(), Counter(), []
        self.closing, self.url, self.dispatchers = [], {}, []
        self.one_at_a_time, self.turn = False, {label: threading.Lock() for label in "ABC"}
        for label in "ABC":
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ModelServer)
            server.lab, server.label = self, label
            self.start(server)
            self.url[label] = f"http://127.0.0.1:{server.server_port}"
        for key, value in {"MODEL_SERVERS": ",".join(self.url.values()), "ROUTER_API_KEY": "",
                           "MODEL_SERVER_SLOTS": "",
                           "ROUTER_INI": str(ROOT / "services/osr-router/router.ini")}.items():
            monkeypatch.setenv(key, value)
        self.router = load("router_for_spread", "services/osr-router/router.py")
        self.direct = load("dispatch_for_spread", "targets/hermes/direct-dispatch.py")
        self.http = uvicorn.Server(uvicorn.Config(self.router.app, host="127.0.0.1", port=0,
                                                  log_level="error", lifespan="off"))
        threading.Thread(target=self.http.run, daemon=True).start()
        while not self.http.started:
            time.sleep(0.02)
        self.base = "http://127.0.0.1:%d" % self.http.servers[0].sockets[0].getsockname()[1]

    def start(self, server):
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.closing.append(server)

    def close(self):
        self.http.should_exit = True
        for server in self.closing:
            server.shutdown()
            server.server_close()

    def pool(self, models):
        entries = [self.router.build_entry(self.url[label], {
            "name": name, "details": {"parameter_size": f"{size}B"}, "tools": True, "loaded": loaded,
            "context_length": 131072, "served_context_length": 131072}) for label, name, size, loaded in models]
        self.router.INVENTORY.update(models=entries, updated_at=time.time(),
                                     servers={u: {"up": True} for u in self.url.values()})

    def agent(self):
        """One agent CT: its own dispatcher."""
        handler = type("Handler", (self.direct.Handler,),
                       {"dispatcher": self.direct.Dispatcher(self.base, "", {}, 32768)})
        self.dispatchers.append(handler.dispatcher)
        server = self.direct.DispatchServer(("127.0.0.1", 0), handler)
        self.start(server)
        return f"http://127.0.0.1:{server.server_port}"

    def ask(self, base, model, text):
        body = {"model": model, "tools": TOOLS, "messages": [{"role": "user", "content": text}]}
        request = urllib.request.Request(base + "/v1/chat/completions", json.dumps(body).encode(),
                                         {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)

    def begin(self, base, model, count, text="Sub-task {}: read module {}"):
        threads = [threading.Thread(target=self.ask, args=(base, model, text.format(i, i))) for i in range(count)]
        for thread in threads:
            thread.start()
        return threads

    def batch(self, *args, **kwargs):
        for thread in self.begin(*args, **kwargs):
            thread.join()
        return self.spread()

    def spread(self):
        return [self.peak[label] for label in "ABC"]

    def forget(self):
        self.peak.clear()
        self.hits.clear()


@pytest.fixture
def lab(monkeypatch):
    lab = Lab(monkeypatch)
    yield lab
    lab.close()


@pytest.mark.parametrize("through", ["dispatcher", "router"])
@pytest.mark.parametrize("models, model", [(ALIKE, "m27"), (ALIKE, "subagent"), (MIXED, "subagent"),
                                           (ALIKE, "auto")])
def test_a_batch_uses_every_server(lab, through, models, model):
    lab.pool(models)
    assert lab.batch(lab.agent() if through == "dispatcher" else lab.base, model, 6) == [2, 2, 2]


def test_a_named_model_spreads_without_a_router_that_places_requests(lab, monkeypatch):
    lab.pool(ALIKE)
    monkeypatch.setattr(lab.direct.Dispatcher, "_router_places", lambda self: False)
    assert lab.batch(lab.agent(), "m27", 6) == [2, 2, 2]


def test_a_named_model_on_one_server_stays_there(lab):
    lab.pool(MIXED)
    assert lab.batch(lab.agent(), "m32", 3) == [3, 0, 0]


def test_a_batch_follows_the_slots(lab):
    lab.router.SERVER_SLOTS[lab.url["A"]] = 4
    lab.pool(MIXED)
    assert lab.batch(lab.agent(), "subagent", 6) == [4, 1, 1]


def test_the_parents_server_is_used_last(lab):
    lab.pool(MIXED)
    agent = lab.agent()
    lab.ask(agent, "auto", "Plan the work")
    parent = lab.hits[0][0]
    lab.forget()
    lab.batch(agent, "subagent", 2)
    assert parent not in {label for label, _ in lab.hits} and len(lab.hits) == 2


def test_agents_avoid_each_others_servers(lab):
    lab.pool(MIXED)
    first, second = lab.agent(), lab.agent()
    running = lab.begin(first, "subagent", 2)
    time.sleep(HOLD / 2)
    taken = {label for label, _ in lab.hits}
    lab.ask(second, "subagent", "Another agent's sub-task")
    for thread in running:
        thread.join()
    assert len(taken) == 2 and lab.hits[-1][0] not in taken


def test_finished_requests_are_uncounted(lab):
    lab.pool(MIXED)
    lab.batch(lab.agent(), "subagent", 6)
    deadline = time.time() + 5
    while lab.router.agent_requests() and time.time() < deadline:
        time.sleep(0.05)
    assert lab.router.agent_requests() == []


def test_a_fork_with_the_alias_does_not_follow_its_parent(lab):
    lab.pool(MIXED)
    agent = lab.agent()
    lab.ask(agent, "auto", "Shared opening")
    parent = lab.hits[0][0]
    lab.forget()
    lab.ask(agent, "subagent", "Shared opening")
    assert lab.hits[0][0] != parent


def test_a_sub_task_stays_on_its_server(lab):
    lab.pool(MIXED)
    agent = lab.agent()
    for _ in range(3):
        lab.ask(agent, "subagent", "The same sub-task")
    assert len(set(lab.hits)) == 1


def test_a_batch_loads_one_model_on_a_cold_server(lab):
    """Two installed models, neither in memory: siblings must not make the
    server swap between them."""
    lab.pool([("A", "m32", 32, False), ("A", "m30", 30, False)])
    lab.batch(lab.agent(), "subagent", 4)
    assert len(set(lab.hits)) == 1


def test_a_loaded_model_is_not_pushed_out(lab):
    lab.pool([("A", "small", 8, True), ("A", "m32", 32, False), ("B", "m30", 30, True)])
    assert lab.batch(lab.agent(), "subagent", 3) == [0, 3, 0]


@pytest.mark.parametrize("through", ["dispatcher", "router"])
def test_the_comparison_tool_measures_the_difference(lab, capsys, through):
    """Servers that run one request at a time; the parent's model is on one."""
    tool = load("compare_subagents", "tools/compare-subagents.py")
    lab.one_at_a_time = True
    lab.pool(MIXED)
    base = lab.agent() if through == "dispatcher" else lab.base
    assert tool.main(["--url", base + "/", "--parent-model", "m32", "--tasks", "3", "--rounds", "1",
                      "--no-warm-up", "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["inherit"]["used"] == {f"m32 @ {lab.url['A']}": 3}
    assert sum(report["subagent"]["used"].values()) == 3 and len(report["subagent"]["used"]) == 3
    assert report["speedup"] > 1.5


def test_the_comparison_tool_reports_failures(lab, capsys):
    tool = load("compare_subagents", "tools/compare-subagents.py")
    lab.pool(MIXED)
    args = ["--url", lab.base + "/nowhere", "--tasks", "2", "--rounds", "1"]
    assert tool.main(args) == 1 and "nothing was measured" in capsys.readouterr().err
    assert tool.main([*args, "--no-warm-up"]) == 1
    assert "failed: HTTP 404" in capsys.readouterr().out


SIZES = [("A", "l32", 32, True), ("B", "xl125", 125, True), ("C", "f8", 8, True)]


@pytest.mark.parametrize("through", ["dispatcher", "router"])
def test_agent_work_reaches_every_size(lab, through):
    lab.pool(SIZES)
    assert lab.batch(lab.agent() if through == "dispatcher" else lab.base, "auto", 6) == [2, 2, 2]


def test_a_tasks_next_turn_leaves_a_busy_server_and_only_upwards(lab):
    lab.pool(SIZES)
    agent, other = lab.agent(), lab.agent()

    def task():
        lab.dispatchers[0]._inventory_time -= 5          # a turn that comes after its load snapshot expired
        return lab.ask(agent, "auto", "The task") and lab.hits[-1][0]
    assert [task(), task()] == ["A", "A"]                # at once: its own last turn does not count
    running = lab.begin(other, "l32", 1)
    time.sleep(HOLD / 2)
    assert task() == "B"
    for thread in running:
        thread.join()
    assert task() == "B"                                 # and there it stays
    running = lab.begin(other, "l32", 1) + lab.begin(other, "xl125", 1)
    time.sleep(HOLD / 2)
    assert task() == "B"                                 # only the small one is free: it waits
    for thread in running:
        thread.join()


def test_a_task_started_on_a_small_model_returns_to_its_class(lab):
    lab.pool(SIZES)
    agent, other = lab.agent(), lab.agent()
    running = lab.begin(other, "l32", 1) + lab.begin(other, "xl125", 1)
    time.sleep(HOLD / 2)
    lab.ask(agent, "auto", "The task")
    assert lab.hits[-1][0] == "C"
    for thread in running:
        thread.join()
    lab.ask(agent, "auto", "The task")
    assert lab.hits[-1][0] == "A"
