#!/usr/bin/env python3
"""Run in the router CT: switch the Honcho, RAG, Memora, Mem0 and Agentic Memora tools on, in Open WebUI, for
the router's models that support tool calling.

  webui-model-tools.py [--dry-run] WEBUI_URL ADMIN_TOKEN_FILE [honcho|osr-rag|osr-memora|mem0|agentic-memora ...]

Open WebUI starts a chat with the tools its model lists; registering a tool
server only makes it available. Without names, all are switched on, as far as
they are registered.

Which models: those the router's inventory reports as tool-capable, the cloud
models, and the router's own names (auto and the tiers) while it has a
tool-capable model for them; also Open WebUI's presets based on any of these.
Agents (Hermes, OpenClaw, ...) are other connections, with RAG, Honcho, Memora, Mem0 and Agentic Memora
connections of their own, and are left alone. So is a model served with too
small a context for the tools.

A tool is offered to a model once, which is noted in the model's metadata, so
one that an administrator switches off afterwards stays off.
"""
import json
import os
import sys
from collections import Counter
from http.client import HTTPException
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import ProxyHandler, Request, build_opener

# Tool server -> its name, and the smallest served context to switch it on for:
# the descriptions of its tools (Honcho has over 40) go into every request.
SERVERS = {"honcho": ("Honcho Memory", 32768), "osr-rag": ("OSR Knowledge", 16384), "osr-memora": ("OSR Memory", 16384), "mem0": ("Mem0 Memory", 16384),
           "agentic-memora": ("Agentic Memora", 32768)}
CLOUD = ("openai", "anthropic", "gemini")
OFFERED = "osr_tools_offered"
ROUTER_DIR = Path(os.environ.get("OSR_ROUTER_DIR", "/app/router"))
OPENER = build_opener(ProxyHandler({}))


def request(url, token="", body=None):
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = json.dumps(body).encode()
    with OPENER.open(Request(url, data=body, headers=headers), timeout=60) as response:
        return json.load(response)


def setting(path, name):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return ""
    return next((line.partition("=")[2].strip().strip("'\"") for line in lines if line.startswith(name + "=")), "")


def router_models():
    """{model: (tool support, served context)} and {server: error} for the
    servers the router cannot read. Support is True, False, or None when the
    server does not say; the context is None when it does not."""
    base = f"http://127.0.0.1:{setting(ROUTER_DIR / '.env', 'ROUTER_PORT') or 8000}"
    key = setting(ROUTER_DIR / "secrets.env", "ROUTER_API_KEY")
    reported, inventory = {}, request(base + "/routing/inventory", key)
    for entry in inventory.get("models") or []:
        if not entry.get("is_embedding"):
            reported.setdefault(entry["name"], []).append(entry.get("tools"))
    # On several servers: the router sends a tool request to one that takes it.
    support = {name: True if True in values else None if None in values else False
               for name, values in reported.items()}
    found = {}
    for item in request(base + "/v1/models", key).get("data") or []:
        owner = item.get("owned_by")
        tools = True in support.values() if owner == "router" else owner in CLOUD or support.get(item["id"])
        found[item["id"]] = (tools, item.get("context_length"))
    if not support and not any(tools for tools, _ in found.values()):
        raise ValueError("the router lists no models now, so which ones take tools is not known")
    return found, inventory.get("errors") or {}


def names(models, most=10):
    """MODELS for a line of output; many from one provider only as a number."""
    def group(model):
        return model.partition("/")[0] + "/*" if "/" in model else model
    count = Counter(map(group, models))
    return ", ".join(dict.fromkeys(f"{group(m)} ({count[group(m)]} models)" if count[group(m)] > most else m
                                   for m in models))


def registered(webui, admin):
    """The tool servers of SERVERS that Open WebUI has, enabled."""
    connections = request(webui + "/api/v1/configs/tool_servers", admin).get("TOOL_SERVER_CONNECTIONS") or []
    return [name for name in SERVERS if any(
        (item.get("info") or {}).get("id") == name and (item.get("config") or {}).get("enable") for item in connections)]


def switch_on(webui, admin, model, wanted, dry_run):
    """List WANTED (tool IDs) with MODEL, an entry of /api/models, except those
    offered to it before. Returns the ones switched on now."""
    saved = None
    if (model.get("info") or {}).get("id"):
        saved = request(webui + "/api/v1/models/model?id=" + quote(model["id"], safe=""), admin)
    meta = dict((saved or {}).get("meta") or {})
    meta.pop("chat_variables_schema", None)     # added by Open WebUI when it is read
    offered = list(meta.get(OFFERED) or [])
    new = [tool for tool in wanted if tool not in offered]
    if not new:
        return []
    tools = list(meta.get("toolIds") or [])
    added = [tool for tool in new if tool not in tools]
    meta["toolIds"], meta[OFFERED] = tools + added, offered + new
    if dry_run:
        return added
    form = {"id": model["id"], "meta": meta, "commit_message": "Open Smart Router: tools switched on"}
    if saved:
        # Access and the on/off state are not sent, so they stay.
        form.update(name=saved["name"], base_model_id=saved.get("base_model_id"), params=saved.get("params") or {})
        request(webui + "/api/v1/models/model/update?id=" + quote(model["id"], safe=""), admin, form)
    else:
        # Without an entry only administrators see a model; without grants too.
        form.update(name=model.get("name") or model["id"], base_model_id=None, params={}, access_grants=[])
        request(webui + "/api/v1/models/create", admin, form)
    return added


def main():
    args = sys.argv[1:]
    dry_run = "--dry-run" in args
    args = [arg for arg in args if arg != "--dry-run"]
    if len(args) < 2 or any(name not in SERVERS for name in args[2:]):
        raise ValueError("use [--dry-run] WEBUI_URL ADMIN_TOKEN_FILE [honcho|osr-rag|osr-memora|mem0|agentic-memora ...]")
    webui, admin = args[0].rstrip("/"), Path(args[1]).read_text(encoding="utf-8").strip()
    if not admin:
        raise ValueError("missing Open WebUI admin token")
    present = registered(webui, admin)
    servers = [name for name in args[2:] or present if name in present]
    for name in args[2:]:
        if name not in present:
            print(f"{SERVERS[name][0]} is not registered and enabled in Open WebUI: nothing to switch on.")
    if not servers:
        if not args[2:]:
            print("None of Honcho Memory, OSR Knowledge, OSR Memory, Mem0 Memory and Agentic Memora is registered and enabled in Open WebUI.")
        return 0
    known, errors = router_models()
    done, small = {name: [] for name in servers}, {name: [] for name in servers}
    unknown, without, before, failed, listed = [], [], [], [], set()
    for model in request(webui + "/api/models", admin).get("data") or []:
        base = (model.get("info") or {}).get("base_model_id") or model["id"]
        if base not in known:
            continue                            # an agent, or another connection's model
        listed.add(model["id"])
        tools, context = known[base]
        if not tools:
            (unknown if tools is None else without).append(model["id"])
            continue
        fits = [name for name in servers if not context or context >= SERVERS[name][1]]
        for name in servers:
            if name not in fits:
                small[name].append(model["id"])
        try:
            added = switch_on(webui, admin, model, ["server:mcp:" + name for name in fits], dry_run)
            for tool in added:
                done[tool.rpartition(":")[2]].append(model["id"])
            if fits and not added:
                before.append(model["id"])
        except (HTTPError, URLError, OSError, ValueError, KeyError, HTTPException) as exc:
            failed.append(f"{model['id']} ({exc})")
    for name in servers:
        label, least = SERVERS[name]
        if done[name]:
            print(f"{label} {'would be' if dry_run else 'is now'} on in new chats with: {names(done[name])}")
        else:
            print(f"{label}: no model to switch it on for that was not offered it before.")
        if small[name]:
            print(f"  Left off, served with a context under {least}: {names(small[name])}")
    # Every other model of the router, so that none is missing without a reason.
    hidden = [model for model in known if model not in listed]
    for models, reason in (
            (before, "Unchanged, on already or switched off by an administrator"),
            (without, "Left off, the router reports that they do not take tools"),
            (unknown, "Left alone, their servers do not say whether they take tools"),
            (hidden, "Not in Open WebUI's model list, so perhaps disabled there")):
        if models:
            print(f"{reason}: {names(models)}")
    for server, error in errors.items():
        print(f"The router cannot read {server}, so its models are missing here: {error}")
    if failed:
        print(f"Not changed, Open WebUI refused: {', '.join(failed)}", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, HTTPError, URLError, OSError, KeyError, HTTPException) as exc:
        print(f"Could not switch the tools on for Open WebUI's models: {exc}", file=sys.stderr)
        sys.exit(1)
