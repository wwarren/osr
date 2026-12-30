#!/usr/bin/env python3
"""Memora's loopback OpenAI chat endpoint. The router supplies inventory and
ranking; chat payloads go to the model servers from this process only.

The HTTP relay is the one of Hermes and Honcho: the provisioner pushes
targets/honcho/direct_dispatch.py beside this file. Memora asks for JSON and
never for tool calls, so unlike there a model without tool support will do.
"""

import json
import logging
import os
import re
import sys
import time
from urllib.error import HTTPError, URLError

import direct_dispatch as direct

# A segment of text, Memora's prompt and the answer have to fit.
MIN_CONTEXT = 16384
# A model host may still be starting (an upgrade restarts it just before): the
# probe has the router poll its servers again for this long.
WAIT_SECONDS = int(os.environ.get("MEMORA_MODEL_WAIT_SECONDS") or 180)
POLL_SECONDS = 10


def settings(directory):
    values = direct.read_env(os.path.join(directory, "proxy.settings"))
    missing = [name for name in ("ROUTER_URL", "MEMORA_MODEL") if not values.get(name)]
    if missing:
        raise ValueError("missing proxy settings: " + ", ".join(missing))
    return values


def router_key(directory):
    with open(os.path.join(directory, "router-api-key"), encoding="utf-8") as source:
        key = source.read().strip()
    return "" if key == "no-key" else key


class MemoraDispatcher(direct.Dispatcher):
    requires_tools = False

    def __init__(self, config, key, backend_keys):
        super().__init__(config["ROUTER_URL"], key, backend_keys, MIN_CONTEXT)
        self.alias = config["MEMORA_MODEL"]
        self.resolved_model = config.get("RESOLVED_MODEL", "")

    def usable(self, entry):
        # An unknown context is not enough to trust a model with whole texts.
        # A reported active window can be smaller than the model's maximum.
        context = direct.positive_int(entry.get("context_length"))
        served = entry.get("served_context_length")
        return (context is not None and context >= self.min_context
                and (served is None or (direct.positive_int(served) or 0) >= self.min_context))

    def candidates(self, body, unpinned=False):
        if body.get("model") != self.alias:
            raise ValueError(f"Memora proxy is configured for {self.alias!r}, not {body.get('model')!r}")
        ranked = super().candidates(dict(body, model=self.resolved_model or self.alias), unpinned)
        if not self.resolved_model:
            return ranked
        # The model that passed the probe, on any server that has it.
        matches = direct.Candidates(e for e in ranked if e["name"].lower() == self.resolved_model.lower())
        matches.pinned, matches.reservation, matches.stopgap = ranked.pinned, ranked.reservation, ranked.stopgap
        return matches

    def model_list(self):
        return {"object": "list", "data": [{"id": self.alias, "object": "model"}]}


def wait_for_model(dispatcher, wait=None, poll=POLL_SECONDS):
    wait = WAIT_SECONDS if wait is None else wait
    deadline = time.monotonic() + wait
    while dispatcher.alias.lower() not in (name.lower() for name in dispatcher.router_models()):
        if time.monotonic() >= deadline:
            raise ValueError(f"the router does not list {dispatcher.alias!r} (waited {wait} s for it). Start its host, or choose "
                             "another model; a tier such as MEMORA_MODEL=small is recommended")
        try:
            direct.request_json(dispatcher.router_url + "/routing/refresh?probe=false", dispatcher.router_key, {}, timeout=60)
        except (HTTPError, URLError, OSError, ValueError):
            pass
        time.sleep(poll)


def answered_ready(content):
    text = re.sub(r"^\s*<think>.*?</think>", "", content if isinstance(content, str) else "", flags=re.S).strip()
    if text.startswith("```"):
        text = text.partition("\n")[2].rpartition("```")[0]
    try:
        value = json.loads(text)
    except ValueError:
        return False
    return isinstance(value, dict) and value.get("ready") is True


def probe(directory):
    """Print the model to use: the best ranked one that answers in JSON."""
    config = settings(directory)
    dispatcher = MemoraDispatcher(config, router_key(directory), direct.read_env(os.path.join(directory, "backend-keys")))
    wait_for_model(dispatcher)
    body = {"model": dispatcher.alias, "stream": False, "max_tokens": 2048, "messages": [
        {"role": "user", "content": 'Reply with this JSON object and nothing else: {"ready": true}'}]}
    ranked = dispatcher.candidates(body)
    if not ranked:
        raise ValueError(f"the router has no reachable model for {dispatcher.alias!r} that reports at least {MIN_CONTEXT} "
                         "tokens in its model and active context windows. Serve one, or choose another MEMORA_MODEL")
    if config.get("MEMORA_SKIP_CHAT_PROBE") == "true":
        print(ranked[0]["name"])
        return
    entry, shape = ranked[0], {"type": "json_object"}
    dispatcher.resolved_model = entry["name"]
    if config.get("MEMORA_STRUCTURED_OUTPUT_MODE") != "json_object":
        shape = {"type": "json_schema", "json_schema": {"name": "ready", "schema": {
            "type": "object", "properties": {"ready": {"type": "boolean"}}, "required": ["ready"]}}}
    try:
        with dispatcher.open_backend(entry, dict(body, response_format=shape)) as response:
            content = json.load(response)["choices"][0]["message"].get("content")
    except HTTPError as exc:
        raise ValueError(f"{entry['name']} rejected structured output (HTTP {exc.code}); "
                         "try MEMORA_STRUCTURED_OUTPUT_MODE=json_object or another MEMORA_MODEL") from exc
    if not answered_ready(content):
        raise ValueError(f"{entry['name']} did not return the requested JSON object; try MEMORA_STRUCTURED_OUTPUT_MODE=json_object "
                         "or another MEMORA_MODEL, or skip this check with MEMORA_SKIP_CHAT_PROBE=true")
    print(entry["name"])


def serve(directory):
    config = settings(directory)
    if not config.get("RESOLVED_MODEL"):
        raise ValueError("RESOLVED_MODEL missing: run the provisioner to select a model")
    direct.Handler.dispatcher = MemoraDispatcher(config, router_key(directory),
                                                 direct.read_env(os.path.join(directory, "backend-keys")))
    logging.basicConfig(level=logging.INFO)
    direct.DispatchServer(("127.0.0.1", 8765), direct.Handler).serve_forever()


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3 or sys.argv[1] not in ("--probe", "--serve"):
            raise ValueError("Usage: memora-proxy.py --probe|--serve CONFIG_DIR")
        (probe if sys.argv[1] == "--probe" else serve)(sys.argv[2])
    except (ValueError, KeyError, IndexError, TypeError, OSError, HTTPError, URLError) as exc:
        raise SystemExit("Memora proxy: " + str(exc)) from None
