#!/usr/bin/env python3
"""Register the RAG target's MCP gateway in the router's Open WebUI, idempotently.

Open WebUI sends X-User-Id: {{USER_ID}} with its shared transport key. The
gateway derives a separate principal and private collection for each user.

--access=keep (the default) leaves an existing connection's access alone; a new
one is admin-only until an administrator grants it. --access=all enables it for
every Open WebUI user.

It also adds the "Save to my documents" button (webui-save-action.py), which
follows the same access as the tools. Exit status 3: the tools are registered,
but the button is not set up.
"""
import http.client
import json
import sys
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def request(url, token, payload=None, method=None):
    headers = {"Authorization": "Bearer " + token}
    if payload is not None:
        headers["Content-Type"] = "application/json"
    req = Request(url, data=payload, headers=headers,
                  method=method or ("POST" if payload is not None else "GET"))
    with urlopen(req, timeout=20) as response:
        return json.load(response)


# Open WebUI's grant for every signed-in user (what "Public" saves in its
# access dialog). Without any grant a connection is admin-only.
ALL_USERS = {"principal_type": "user", "principal_id": "*", "permission": "read"}
NAME = "RAG Memory"
OLD_NAME = "OSR Knowledge"     # an earlier default: renamed, unlike a name an administrator chose
USER_HEADER = "X-User-Id"
USER_TEMPLATE = "{{USER_ID}}"
MANAGED_HEADERS = ("x-user-id", "x-osr-rag-principal", "x-osr-rag-tenant", "x-osr-rag-per-user")
ACTION_ID = "osr_rag_save"
ACTION_FILE = Path(__file__).with_name("webui-save-action.py")
SWITCHED_ON = "osr_switched_on"         # in the button's metadata: setup finished
BUTTON_MISSING = 3                      # exit status


def is_all_users(grant):
    return isinstance(grant, dict) and all(grant.get(key) == value for key, value in ALL_USERS.items())


def open_to_all_users(config):
    """CONFIG enabled, with the all-users grant beside the grants it has."""
    config = dict(config) if isinstance(config, dict) else {}
    grants = config.get("access_grants")
    grants = list(grants) if isinstance(grants, list) else []
    if not any(is_all_users(grant) for grant in grants):
        grants.append(dict(ALL_USERS))
    config["enable"] = True
    config["access_grants"] = grants
    return config


def access_label(connection):
    grants = (connection.get("config") or {}).get("access_grants") or []
    if any(is_all_users(grant) for grant in grants):
        return "enabled for all users"
    if grants:
        return "access limited to the users and groups granted in Open WebUI"
    return "admin-only"


def check_gateway_key(mcp_url, key):
    """Prove KEY against the gateway, and that it is Open WebUI's own: an agent's
    key would hand every user that agent's collections."""
    try:
        body = request(mcp_url.rstrip("/") + "/osr/v1/whoami", key)
    except HTTPError as exc:
        if exc.code in (401, 403):
            raise ValueError("the RAG gateway rejected the key (/etc/osr-rag/openwebui-key and the key given here differ)") from exc
        raise
    if not isinstance(body, dict) or body.get("client") != "openwebui" or body.get("per_user") is not True:
        raise ValueError("the key does not belong to a per-user RAG client openwebui")


def connection_headers(previous):
    headers = {name: value for name, value in previous.items() if str(name).lower() not in MANAGED_HEADERS} \
        if isinstance(previous, dict) else {}
    headers[USER_HEADER] = USER_TEMPLATE
    return headers


def is_rag(item):
    return isinstance(item, dict) and isinstance(item.get("info"), dict) and item["info"].get("id") == "osr-rag"


def register_action(base, admin):
    """Add or update the "Save to my documents" button.

    A new one is switched on for every chat and then marked as set up. A run that
    stopped before the last switch leaves it unmarked and not on for every chat,
    and the next run finishes it. Otherwise an administrator's switches stay.
    """
    functions = base.rstrip("/") + "/api/v1/functions"
    listed = request(functions + "/export", admin)
    if not isinstance(listed, list):
        raise ValueError("Open WebUI returned an invalid function list")
    existing = next((f for f in listed if f.get("id") == ACTION_ID), None)
    code = ACTION_FILE.read_text(encoding="utf-8")
    one = f"{functions}/id/{ACTION_ID}"

    def form(*marks):
        meta = {"description": "Saves attached files into your private RAG Memory collection",
                **{mark: True for mark in marks}}
        return json.dumps({"id": ACTION_ID, "name": "Save to my documents", "content": code, "meta": meta}).encode()

    if existing is None:
        request(functions + "/create", admin, form())
        existing = {"content": code}
    marked = bool((existing.get("meta") or {}).get(SWITCHED_ON))
    unfinished = not marked and not existing.get("is_global")
    if unfinished:
        for field, switch in (("is_active", "/toggle"), ("is_global", "/toggle/global")):
            if not existing.get(field):
                request(one + switch, admin, method="POST")
    changed = existing.get("content") != code
    if changed or not marked:
        request(one + "/update", admin, form(SWITCHED_ON))
    if unfinished:
        print("The 'Save to my documents' button was added to Open WebUI")
        return
    state = "; an administrator has it switched off" if not existing.get("is_active") else \
        "" if existing.get("is_global") else "; it is not switched on for every chat"
    print(f"The 'Save to my documents' button {'was updated' if changed else 'is up to date'}{state}")


def main():
    args = sys.argv[1:]
    access = "keep"
    for arg in [arg for arg in args if arg.startswith("--access=")]:
        access = arg.split("=", 1)[1]
        args.remove(arg)
    if access not in ("all", "keep"):
        raise ValueError("--access must be all or keep")
    check = bool(args) and args[0] == "--check"
    if len(args) != (3 if check else 4):
        raise ValueError("use --check BASE ADMIN_FILE, or [--access=all|keep] BASE ADMIN_FILE KEY_FILE GATEWAY_URL")
    base, admin_file = args[1:] if check else args[:2]
    admin = Path(admin_file).read_text(encoding="utf-8").strip()
    if not admin:
        raise ValueError("missing Open WebUI admin token")
    endpoint = base.rstrip("/") + "/api/v1/configs/tool_servers"
    response = request(endpoint, admin)
    connections = response.get("TOOL_SERVER_CONNECTIONS") if isinstance(response, dict) else None
    if not isinstance(connections, list):
        raise ValueError("Open WebUI returned an invalid tool server list")
    if check:
        print("Open WebUI admin access verified")
        return
    key = Path(args[2]).read_text(encoding="utf-8").strip()
    if not key:
        raise ValueError("missing RAG gateway key")
    check_gateway_key(args[3], key)
    connection = {
        "type": "mcp", "url": args[3].rstrip("/") + "/mcp", "path": "/mcp", "auth_type": "bearer", "key": key,
        "headers": connection_headers(None),
        "config": {"enable": True},
        "info": {"id": "osr-rag", "name": NAME, "description": "Search shared and your own documents, and save your own"}}
    existing = [item for item in connections if is_rag(item)]
    if existing:
        # Preserve administrator additions and access grants.
        connection = {**existing[0], **{name: connection[name] for name in ("type", "url", "path", "auth_type", "key")}}
        connection["config"] = dict(connection.get("config") or {"enable": True})
        connection["headers"] = connection_headers(connection.get("headers"))
        if connection["info"].get("name") == OLD_NAME:
            connection["info"] = {**connection["info"], "name": NAME}
    if access == "all":
        connection["config"] = open_to_all_users(connection["config"])
    if existing == [connection]:
        print(f"The RAG tools are already registered in Open WebUI ({access_label(connection)})")
    else:
        # In its own place; every other connection exactly as it was.
        position = next((i for i, item in enumerate(connections) if is_rag(item)), len(connections))
        updated = [item for item in connections if not is_rag(item)]
        updated.insert(position, connection)
        request(endpoint, admin, json.dumps({"TOOL_SERVER_CONNECTIONS": updated}).encode())
        print(f"The RAG tools are registered in Open WebUI ({access_label(connection)})")
    try:
        register_action(base, admin)
    except (ValueError, HTTPError, URLError, OSError, KeyError, http.client.HTTPException) as exc:
        # The tools are registered and work, so this is not a failed install: the
        # provisioner carries on and says it again at the end.
        print(f"Warning: the 'Save to my documents' button was not set up: {exc}. Check that Functions are enabled "
              "in Open WebUI, then rerun the RAG provisioner with --reconfigure.", file=sys.stderr)
        sys.exit(BUTTON_MISSING)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, HTTPError, URLError, OSError, KeyError) as exc:
        print(f"RAG Open WebUI integration failed: {exc}", file=sys.stderr)
        sys.exit(1)
