#!/usr/bin/env python3
"""Mem0's loopback OpenAI chat endpoint. The router supplies inventory and
ranking; chat payloads go from this process straight to the model servers.
Embeddings do not pass through here (mem0-embedding.service).

  mem0-proxy.py --probe CONFIG_DIR   choose and test a model, print its name
  mem0-proxy.py --serve CONFIG_DIR

direct_dispatch.py is the relay Hermes, OpenClaw and Honcho use; keep this
target's copy the same as theirs (tests/test-repo.sh).
"""

import json
import logging
import os
import sys
import time
from urllib.error import HTTPError, URLError

import direct_dispatch as direct

# Mem0's extraction prompt alone is about 8,000 tokens. With the gateway's
# largest message, the memories and messages Mem0 adds, and the answer, a
# smaller window would silently lose the start of it.
MIN_CONTEXT = 32768
# A model the router does not list yet may be on a host that is still starting.
MODEL_WAIT_SECONDS = int(os.environ.get("MEM0_MODEL_WAIT_SECONDS") or 180)
MODEL_POLL_SECONDS = 10


def json_content(content):
    """The JSON object in a reply, also inside a Markdown code fence (Mem0
    removes those itself), else None."""
    if not isinstance(content, str):
        return None
    text = content.strip()
    if text.startswith("```"):
        text = text.split("\n", 1)[1] if "\n" in text else ""
        text = text.rsplit("```", 1)[0]
    try:
        value = json.loads(text)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


class Mem0Dispatcher(direct.Dispatcher):
    def __init__(self, config, key, backend_keys):
        super().__init__(config["ROUTER_URL"], key, backend_keys, MIN_CONTEXT,
                         assumed_context=direct.AUTO_ASSUMED_CONTEXT)
        self.alias = config["MEM0_MODEL"]
        self.resolved_model = config.get("RESOLVED_MODEL", "")

    def usable(self, entry):
        # Mem0 calls no tools, so any chat model with a large enough window
        # does. An unknown window is not enough to trust it.
        context = entry.get("context_length")
        return isinstance(context, int) and not isinstance(context, bool) and context >= self.min_context

    def candidates(self, body, unpinned=False):
        requested = body.get("model")
        if requested != self.alias:
            raise ValueError(f"Mem0 proxy is configured for {self.alias!r}, not {requested!r}")
        ranked = super().candidates(dict(body, model=self.resolved_model or self.alias), unpinned)
        if not self.resolved_model:
            return ranked
        # The tested model or a replica of it, never another one.
        matches = direct.Candidates(entry for entry in ranked
                                    if entry["name"].lower() == self.resolved_model.lower())
        matches.pinned = ranked.pinned
        matches.reservation = ranked.reservation
        return matches

    def model_list(self):
        return {"object": "list", "data": [{"id": self.alias, "object": "model"}]}

    def usable_names(self):
        return sorted({m["name"] for m in self.inventory().get("models", [])
                       if isinstance(m, dict) and m.get("name") and not m.get("is_embedding") and self.usable(m)})


def settings(directory):
    values = direct.read_env(os.path.join(directory, "proxy.settings"))
    missing = [name for name in ("ROUTER_URL", "MEM0_MODEL") if not values.get(name)]
    if missing:
        raise ValueError("missing proxy settings: " + ", ".join(missing))
    return values


def dispatcher_for(directory):
    config = settings(directory)
    with open(os.path.join(directory, "router-api-key"), encoding="utf-8") as source:
        key = source.read().strip()
    return config, Mem0Dispatcher(config, "" if key == "no-key" else key,
                                  direct.read_env(os.path.join(directory, "backend-keys")))


def wait_for_model(dispatcher, model, wait=None, poll=MODEL_POLL_SECONDS, sleep=time.sleep, clock=time.monotonic):
    """Return once the router lists MODEL; ask it to poll its servers meanwhile."""
    wait = MODEL_WAIT_SECONDS if wait is None else wait
    deadline, noted = clock() + wait, False
    while not any(name.lower() == model.lower() for name in dispatcher.router_models()):
        if clock() >= deadline:
            names = dispatcher.usable_names()
            raise ValueError(
                f"the router does not list {model!r} (waited {wait} s): the model is gone or its host is down. "
                "Start that host, or set MEM0_MODEL to a tier such as fast, or to a model Mem0 can use now: "
                + (", ".join(names[:8]) or "none is listed"))
        if not noted:
            print(f"Mem0 proxy: the router does not list {model!r} yet; asking it to poll its servers again "
                  f"for up to {wait} s.", file=sys.stderr)
            noted = True
        try:
            direct.request_json(dispatcher.router_url + "/routing/refresh?probe=false",
                                dispatcher.router_key, {}, timeout=60)
        except (HTTPError, URLError, OSError, ValueError):
            pass
        sleep(poll)


def json_probe(dispatcher, entry, model):
    """The model answers in JSON as Mem0 asks for it. Mem0 stores nothing from
    an answer it cannot parse, and reports no error."""
    body = {"model": model, "messages": [{"role": "system", "content": "Answer with one JSON object and nothing else."},
                                         {"role": "user", "content": 'Return {"memory": []} as JSON.'}],
            "response_format": {"type": "json_object"}, "temperature": 0.2, "max_tokens": 2000, "stream": False}
    advice = "choose another MEM0_MODEL, or set MEM0_SKIP_CHAT_PROBE=true if you have checked this one"
    try:
        with dispatcher.open_backend(entry, body) as response:
            result = json.load(response)
    except HTTPError as exc:
        raise ValueError(f"{entry['name']} refused a request for JSON output (HTTP {exc.code}); {advice}") from exc
    reply = json_content(result["choices"][0]["message"].get("content"))
    if not reply or not isinstance(reply.get("memory"), list):
        raise ValueError(f"{entry['name']} did not return the JSON object it was asked for; {advice}")


def probe(directory):
    config, dispatcher = dispatcher_for(directory)
    model = dispatcher.alias
    wait_for_model(dispatcher, model)
    candidates = dispatcher.candidates({"model": model, "messages": []})
    if not candidates:
        raise ValueError(f"no reachable model for {model!r} reports a context window of {MIN_CONTEXT} tokens or more, "
                         "which Mem0's extraction prompt needs. Serve one, or load the model with a larger window")
    entry = candidates[0]
    if config.get("MEM0_SKIP_CHAT_PROBE") != "true":
        json_probe(dispatcher, entry, model)
    served = dispatcher.served_context([m for m in dispatcher.inventory()["models"]
                                        if m.get("name", "").lower() == entry["name"].lower() and dispatcher.usable(m)])
    if served and served < MIN_CONTEXT:
        print(f"Warning: {entry['name']} is served with a window of {served} tokens; Mem0 needs {MIN_CONTEXT} and may "
              "miss facts in long messages.", file=sys.stderr)
    print(entry["name"])


def serve(directory):
    config, dispatcher = dispatcher_for(directory)
    if not config.get("RESOLVED_MODEL"):
        raise ValueError("RESOLVED_MODEL missing: run the provisioner to choose a model")
    direct.Handler.dispatcher = dispatcher
    logging.basicConfig(level=logging.INFO)
    port = int(os.environ.get("MEM0_PROXY_PORT", "8765"))
    direct.DispatchServer(("127.0.0.1", port), direct.Handler).serve_forever()


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3 or sys.argv[1] not in ("--probe", "--serve"):
            raise ValueError("Usage: mem0-proxy.py --probe|--serve CONFIG_DIR")
        (probe if sys.argv[1] == "--probe" else serve)(sys.argv[2])
    except (ValueError, KeyError, IndexError, TypeError, OSError, HTTPError, URLError) as exc:
        raise SystemExit("Mem0 proxy: " + str(exc)) from None
