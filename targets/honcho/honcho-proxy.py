#!/usr/bin/env python3
"""Honcho's loopback OpenAI chat endpoint. The router supplies inventory and
ranking; chat payloads go to model targets from this process only. Embeddings
do not pass through here: Honcho asks its own local model
(honcho-embedding.service) for them.

The HTTP relay is the same implementation used by Hermes and OpenClaw. Keep
direct_dispatch.py in this target synchronized when that relay is fixed.
"""

import json
import logging
import os
import sys
import time
from urllib.error import HTTPError, URLError

import direct_dispatch as direct


LOG = logging.getLogger("honcho-proxy")
TOOL_PROBE_ATTEMPTS = 2
NOOP_TOOL = {"type": "function", "function": {"name": "noop", "description": "Do nothing",
                                              "parameters": {"type": "object", "properties": {}}}}


def json_content(content):
    """The JSON object in a reply's content, also when wrapped in a Markdown
    code fence (Honcho repairs such replies itself), else None."""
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


# HONCHO_CONTEXT_TOKENS=auto: the least a model must report to be selected;
# the budgets then follow the window it is served with.
AUTO_MIN_CONTEXT = 32768
# The smallest served window budgets.py can fit them to, and the one that holds
# Honcho's own budgets, which never grow past it.
AUTO_MIN_SERVED = 8192
FULL_BUDGET_CONTEXT = 131072


def no_model_error(min_context, min_served):
    return ValueError(
        "router inventory has no reachable model that reports tool support and at least "
        f"{min_context} context tokens, and is not served with fewer than {min_served}. "
        "Choose another HONCHO_MODEL, set HONCHO_CONTEXT_TOKENS to auto or to the context window "
        "your model server gives the model (it is 131072 when unset), or serve a tool-capable model "
        "that reports its context (Ollama, the llama.cpp bridge with tools in "
        "MODEL_CAPABILITIES, or LM Studio)")


# A model the router does not list yet may be on a host that is still starting
# (an upgrade restarts the router and model targets just before Honcho): the
# probe asks the router to poll its servers again and waits this long.
MODEL_WAIT_SECONDS = int(os.environ.get("HONCHO_MODEL_WAIT_SECONDS") or 180)
MODEL_POLL_SECONDS = 10


def listed(models, name):
    """NAME as the router lists it (case-insensitively, as routing matches), else None."""
    lower = name.lower()
    return next((m for m in models if m.lower() == lower), None)


def missing_model_error(dispatcher, model, waited):
    try:
        inventory = dispatcher.inventory()
        usable = sorted({e["name"] for e in inventory.get("models", [])
                         if isinstance(e, dict) and isinstance(e.get("name"), str) and dispatcher.usable(e)})
    except (HTTPError, URLError, OSError, ValueError, KeyError, TypeError):
        usable = []
    choices = ("; models it lists that Honcho can use: " + ", ".join(usable[:8])
               + (" and %d more" % (len(usable) - 8) if len(usable) > 8 else "")) if usable else ""
    return (f"router does not advertise Honcho model {model!r} at /v1/models (waited {waited} s for it){choices}. "
            "The model is gone from the router's inventory or its host is down. Start that host, or choose "
            "another: a tier such as small is recommended (it picks a usable model again at each upgrade or "
            "reconfigure), or a model listed above, e.g. "
            "CT_ID=<Honcho CT> HONCHO_MODEL=small bash targets/honcho/provision-lxc.sh --reconfigure "
            "(an interactive --reconfigure lists the tiers and usable models)")


def wait_for_model(dispatcher, model, wait=None, poll=None, sleep=time.sleep, clock=time.monotonic):
    """Return once the router lists MODEL; ask it to poll its servers meanwhile."""
    wait = MODEL_WAIT_SECONDS if wait is None else wait
    poll = MODEL_POLL_SECONDS if poll is None else poll
    deadline = clock() + wait
    noted = False
    while True:
        if listed(dispatcher.router_models(), model):
            return
        if clock() >= deadline:
            raise ValueError(missing_model_error(dispatcher, model, wait))
        if not noted:
            print(f"Honcho proxy: the router does not list {model!r} yet; asking it to poll its servers "
                  f"again for up to {wait} s (a model host may still be starting).", file=sys.stderr)
            noted = True
        try:
            direct.request_json(dispatcher.router_url + "/routing/refresh?probe=false",
                                dispatcher.router_key, {}, timeout=60)
        except (HTTPError, URLError, OSError, ValueError):
            pass
        sleep(poll)


def settings(directory):
    values = direct.read_env(os.path.join(directory, "proxy.settings"))
    required = ("ROUTER_URL", "HONCHO_MODEL", "HONCHO_CONTEXT_TOKENS")
    missing = [name for name in required if not values.get(name)]
    if missing:
        raise ValueError("missing proxy settings: " + ", ".join(missing))
    if values["HONCHO_CONTEXT_TOKENS"] != "auto":
        values["HONCHO_CONTEXT_TOKENS"] = int(values["HONCHO_CONTEXT_TOKENS"])
        if values["HONCHO_CONTEXT_TOKENS"] < 8192:
            raise ValueError("invalid model context")
    return values


def router_key(directory):
    with open(os.path.join(directory, "router-api-key"), encoding="utf-8") as source:
        key = source.read().strip()
    return "" if key == "no-key" else key


class HonchoDispatcher(direct.Dispatcher):
    def __init__(self, config, key, backend_keys):
        auto = config["HONCHO_CONTEXT_TOKENS"] == "auto"
        super().__init__(config["ROUTER_URL"], key, backend_keys,
                         AUTO_MIN_CONTEXT if auto else config["HONCHO_CONTEXT_TOKENS"],
                         assumed_context=direct.AUTO_ASSUMED_CONTEXT if auto else None)
        self.alias = config["HONCHO_MODEL"]
        self.resolved_model = config.get("RESOLVED_MODEL", "")
        # The window in use must hold the budgets: under auto those were sized
        # for RESOLVED_CONTEXT, which the installer records after the probe.
        self.min_served = self.min_context
        if auto:
            recorded = config.get("RESOLVED_CONTEXT", "")
            self.min_served = min(int(recorded), FULL_BUDGET_CONTEXT) if recorded.isdigit() else AUTO_MIN_SERVED

    def usable(self, entry):
        # Honcho's background jobs use tools even when one individual request
        # does not. Unknown capability/context is not enough to trust a target.
        # A reported active window can be smaller than the model's maximum.
        context = direct.positive_int(entry.get("context_length"))
        served = entry.get("served_context_length")
        return (entry.get("tools") is True and context is not None and context >= self.min_context
                and (served is None or (direct.positive_int(served) or 0) >= self.min_served))

    def candidates(self, body, unpinned=False):
        requested = body.get("model")
        if requested != self.alias:
            raise ValueError(f"Honcho proxy is configured for {self.alias!r}, not {requested!r}")
        chosen = self.resolved_model or self.alias
        ranked = super().candidates(dict(body, model=chosen), unpinned)
        if not self.resolved_model:
            return ranked
        # A pinned Honcho workload never silently changes model when a host
        # disappears. Replicas of the selected model remain eligible.
        matches = direct.Candidates(entry for entry in ranked
                                    if entry["name"].lower() == self.resolved_model.lower())
        matches.pinned = ranked.pinned
        matches.reservation = ranked.reservation
        return matches

    def resolved_context(self):
        """The window the resolved model is served with on every server that
        may get Honcho's requests (direct.Dispatcher.served_context)."""
        name = (self.resolved_model or "").lower()
        return self.served_context([m for m in self.inventory()["models"]
                                    if m.get("name", "").lower() == name and self.usable(m)])

    def model_list(self):
        # Honcho sees one stable chat name. The resolved host and chat model
        # stay in proxy settings, outside Honcho's environment.
        return {"object": "list", "data": [{"id": self.alias, "object": "model"}]}


def tool_probe(dispatcher, entry, model):
    """The model calls a tool when told to. Ollama ignores tool_choice, so the
    instruction is in the messages too, and a model gets a second, firmer try."""
    prompts = ("Call the noop tool now, with no arguments.",
               "You must respond only by calling the noop tool with no arguments. Do not write text.")
    for prompt in prompts[:TOOL_PROBE_ATTEMPTS]:
        body = {"model": model, "messages": [{"role": "system", "content": "Use the provided tools."},
                                             {"role": "user", "content": prompt}],
                "tools": [NOOP_TOOL], "tool_choice": "required", "max_tokens": 256, "stream": False}
        with dispatcher.open_backend(entry, body) as response:
            result = json.load(response)
        if result["choices"][0]["message"].get("tool_calls"):
            return
    raise ValueError(
        f"{entry['name']} answered in text instead of calling a tool in {TOOL_PROBE_ATTEMPTS} tries. "
        "Honcho's dialectic and dreams need tool calls: choose another HONCHO_MODEL, or, if you "
        "have checked that this model calls tools reliably, set HONCHO_SKIP_CHAT_PROBE=true")


def chat_probe(dispatcher, model, output_mode):
    if not dispatcher.resolved_model:
        body = {"model": model, "messages": [{"role": "user", "content": "Choose a model for Honcho."}],
                "tools": [NOOP_TOOL]}
        candidates = dispatcher.candidates(body)
        if not candidates:
            raise no_model_error(dispatcher.min_context, dispatcher.min_served)
        dispatcher.resolved_model = candidates[0]["name"]
    entry = dispatcher.candidates({"model": model, "messages": []})[0]
    tool_probe(dispatcher, entry, model)
    schema_body = {"model": model, "messages": [{"role": "user", "content": 'Return {"ready": true}.'}],
                   "max_tokens": 256, "stream": False}
    if output_mode == "json_object":
        schema_body["response_format"] = {"type": "json_object"}
    else:
        schema_body["response_format"] = {"type": "json_schema", "json_schema": {
            "name": "ready", "schema": {"type": "object", "properties": {"ready": {"type": "boolean"}},
                                        "required": ["ready"]}}}
    try:
        with dispatcher.open_backend(entry, schema_body) as response:
            result = json.load(response)
    except HTTPError as exc:
        hint = ("set HONCHO_STRUCTURED_OUTPUT_MODE=json_object if JSON-schema output is unsupported"
                if output_mode != "json_object" else "choose another HONCHO_MODEL")
        raise ValueError(f"{entry['name']} rejected structured output (HTTP {exc.code}); {hint}") from exc
    reply = json_content(result["choices"][0]["message"].get("content"))
    if not reply or reply.get("ready") is not True:
        hint = ("try HONCHO_STRUCTURED_OUTPUT_MODE=json_object" if output_mode != "json_object"
                else "choose another HONCHO_MODEL")
        raise ValueError(f"{entry['name']} did not return the requested JSON object; {hint}, or set "
                         "HONCHO_SKIP_CHAT_PROBE=true if the deriver's log shows it stores observations")


def probe(directory):
    config = settings(directory)
    dispatcher = HonchoDispatcher(config, router_key(directory),
                                  direct.read_env(os.path.join(directory, "backend-keys")))
    model = dispatcher.alias
    wait_for_model(dispatcher, model)
    if config.get("HONCHO_SKIP_CHAT_PROBE") == "true":
        candidates = dispatcher.candidates({"model": model, "messages": []})
        if not candidates:
            raise no_model_error(dispatcher.min_context, dispatcher.min_served)
        dispatcher.resolved_model = candidates[0]["name"]
    else:
        chat_probe(dispatcher, model, config.get("HONCHO_STRUCTURED_OUTPUT_MODE", ""))
    # Two lines: the model, then the context it is served with (the budgets'
    # window under HONCHO_CONTEXT_TOKENS=auto).
    print(dispatcher.resolved_model)
    print(dispatcher.resolved_context() or "")


def serve(directory):
    config = settings(directory)
    if not config.get("RESOLVED_MODEL"):
        raise ValueError("RESOLVED_MODEL missing: run the provisioner to select a model")
    direct.Handler.dispatcher = HonchoDispatcher(config, router_key(directory),
                                                 direct.read_env(os.path.join(directory, "backend-keys")))
    logging.basicConfig(level=logging.INFO)
    port = int(os.environ.get("HONCHO_PROXY_PORT", "8765"))
    direct.DispatchServer(("127.0.0.1", port), direct.Handler).serve_forever()


if __name__ == "__main__":
    try:
        if len(sys.argv) != 3 or sys.argv[1] not in ("--probe", "--serve"):
            raise ValueError("Usage: honcho-proxy.py --probe|--serve CONFIG_DIR")
        (probe if sys.argv[1] == "--probe" else serve)(sys.argv[2])
    except (ValueError, KeyError, IndexError, TypeError, OSError, HTTPError, URLError) as exc:
        raise SystemExit("Honcho proxy: " + str(exc)) from None
