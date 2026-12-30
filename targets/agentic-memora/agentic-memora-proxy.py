#!/usr/bin/env python3
"""Memora's loopback OpenAI chat endpoint. The router supplies inventory and
ranking; chat payloads go from this process straight to the model servers.
Embeddings do not pass through here (agentic-memora-embedding.service).

  agentic-memora-proxy.py --probe CONFIG_DIR   choose and test a model, print its name
  agentic-memora-proxy.py --serve CONFIG_DIR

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

# The largest prompt has the 24,000 bytes of facts the gateway lets through, or
# one fact with the closest memories. In a smaller window the start of it, or the
# answer, would be lost.
MIN_CONTEXT = 16384
# Memora allows an answer 200 to 600 tokens. A model that reasons first spends
# those before it answers, so it gets more; the length of the prompt's own
# answer does not change.
MIN_ANSWER_TOKENS = 4096
# A model the router does not list yet may be on a host that is still starting.
MODEL_WAIT_SECONDS = int(os.environ.get("AGENTIC_MEMORA_MODEL_WAIT_SECONDS") or 180)
MODEL_POLL_SECONDS = 10


def json_content(content):
    """The JSON object in a reply, also inside a Markdown code fence (Memora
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


class MemoraDispatcher(direct.Dispatcher):
    requires_tools = False

    def __init__(self, config, key, backend_keys):
        super().__init__(config["ROUTER_URL"], key, backend_keys, MIN_CONTEXT,
                         assumed_context=direct.AUTO_ASSUMED_CONTEXT)
        self.alias = config["AGENTIC_MEMORA_MODEL"]
        self.resolved_model = config.get("RESOLVED_MODEL", "")

    def usable(self, entry):
        # Memora calls no tools. The model's maximum is not enough when its
        # active server window is reported as smaller.
        context = direct.positive_int(entry.get("context_length"))
        served = entry.get("served_context_length")
        return (context is not None and context >= self.min_context
                and (served is None or (direct.positive_int(served) or 0) >= self.min_context))

    def candidates(self, body, unpinned=False):
        requested = body.get("model")
        if requested != self.alias:
            raise ValueError(f"Agentic Memora proxy is configured for {self.alias!r}, not {requested!r}")
        ranked = super().candidates(dict(body, model=self.resolved_model or self.alias), unpinned)
        if not self.resolved_model:
            return ranked
        # The tested model or a replica of it, never another one.
        matches = direct.Candidates(entry for entry in ranked
                                    if entry["name"].lower() == self.resolved_model.lower())
        matches.pinned = ranked.pinned
        matches.reservation = ranked.reservation
        return matches

    def open_backend(self, entry, body):
        allowed = direct.positive_int(body.get("max_tokens"))
        if allowed is not None and allowed < MIN_ANSWER_TOKENS:
            body = dict(body, max_tokens=MIN_ANSWER_TOKENS)
        return super().open_backend(entry, body)

    def model_list(self):
        return {"object": "list", "data": [{"id": self.alias, "object": "model"}]}

    def usable_names(self):
        return sorted({m["name"] for m in self.inventory().get("models", [])
                       if isinstance(m, dict) and m.get("name") and not m.get("is_embedding") and self.usable(m)})


def settings(directory):
    values = direct.read_env(os.path.join(directory, "proxy.settings"))
    missing = [name for name in ("ROUTER_URL", "AGENTIC_MEMORA_MODEL") if not values.get(name)]
    if missing:
        raise ValueError("missing proxy settings: " + ", ".join(missing))
    return values


def dispatcher_for(directory):
    config = settings(directory)
    with open(os.path.join(directory, "router-api-key"), encoding="utf-8") as source:
        key = source.read().strip()
    return config, MemoraDispatcher(config, "" if key == "no-key" else key,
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
                "Start that host, or set AGENTIC_MEMORA_MODEL to a tier such as small, or to a model Memora can use now: "
                + (", ".join(names[:8]) or "none is listed"))
        if not noted:
            print(f"Agentic Memora proxy: the router does not list {model!r} yet; asking it to poll its servers again "
                  f"for up to {wait} s.", file=sys.stderr)
            noted = True
        try:
            direct.request_json(dispatcher.router_url + "/routing/refresh?probe=false",
                                dispatcher.router_key, {}, timeout=60)
        except (HTTPError, URLError, OSError, ValueError):
            pass
        sleep(poll)


def json_probe(dispatcher, entry, model):
    """The model sorts a fact as memory_absorb asks it to. Memora takes an answer
    it cannot read for "nothing known about this" and stores a duplicate."""
    body = {"model": model, "messages": [
        {"role": "system", "content": "You classify relationships between text entries. Always respond with valid JSON only."},
        {"role": "user", "content": 'New fact: "The boat is called Marlin"\nExisting memory: [#7] "The boat is named Marlin"\n'
                                    "Is it DUPLICATE, UPDATE, CONTRADICT, RELATED or UNRELATED? Respond with JSON only: "
                                    '{"classifications": [{"memory_id": 7, "relationship": "<type>", "reason": "<brief reason>"}]}'}],
            "temperature": 0.1, "max_tokens": 600, "stream": False}
    advice = "choose another AGENTIC_MEMORA_MODEL, or set AGENTIC_MEMORA_SKIP_CHAT_PROBE=true if you have checked this one"
    try:
        with dispatcher.open_backend(entry, body) as response:
            result = json.load(response)
    except HTTPError as exc:
        raise ValueError(f"{entry['name']} refused a request (HTTP {exc.code}); {advice}") from exc
    reply = json_content(result["choices"][0]["message"].get("content"))
    found = reply.get("classifications") if reply else None
    if not isinstance(found, list) or not found or not isinstance(found[0], dict) or "relationship" not in found[0]:
        raise ValueError(f"{entry['name']} did not return the JSON object it was asked for; {advice}")


def probe(directory):
    config, dispatcher = dispatcher_for(directory)
    model = dispatcher.alias
    wait_for_model(dispatcher, model)
    candidates = dispatcher.candidates({"model": model, "messages": []})
    if not candidates:
        raise ValueError(f"no reachable model for {model!r} reports a model and active context window of {MIN_CONTEXT} tokens or more, "
                         "which Memora's prompts need. Serve one, or load the model with a larger window")
    entry = candidates[0]
    if config.get("AGENTIC_MEMORA_SKIP_CHAT_PROBE") != "true":
        json_probe(dispatcher, entry, model)
    print(entry["name"])


def serve(directory):
    config, dispatcher = dispatcher_for(directory)
    if not config.get("RESOLVED_MODEL"):
        raise ValueError("RESOLVED_MODEL missing: run the provisioner to choose a model")
    direct.Handler.dispatcher = dispatcher
    logging.basicConfig(level=logging.INFO)
    port = int(os.environ.get("AGENTIC_MEMORA_PROXY_PORT", "8765"))
    direct.DispatchServer(("127.0.0.1", port), direct.Handler).serve_forever()


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3 or sys.argv[1] not in ("--probe", "--serve"):
            raise ValueError("Usage: agentic-memora-proxy.py --probe|--serve CONFIG_DIR")
        (probe if sys.argv[1] == "--probe" else serve)(sys.argv[2])
    except (ValueError, KeyError, IndexError, TypeError, OSError, HTTPError, URLError) as exc:
        raise SystemExit("Agentic Memora proxy: " + str(exc)) from None
