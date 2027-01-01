#!/usr/bin/env python3
"""Register the Memora target's MCP server in the router's Open WebUI, idempotently.

Open WebUI sends X-User-Id: {{USER_ID}} with its shared transport key. The
service keeps a separate memory for each user.

--access=keep (the default) leaves an existing connection's access alone; a new
one is admin-only until an administrator grants it. --access=all enables it for
every Open WebUI user.
"""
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
NAME = "Memora Memory"
OLD_NAME = "OSR Memory"     # an earlier default: renamed, unlike a name an administrator chose
USER_HEADER = "X-User-Id"
USER_TEMPLATE = "{{USER_ID}}"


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


def check_key(mcp_url, key):
    """Prove KEY against the service, and that it is Open WebUI's own: an agent's
    key would give every user that agent's memory."""
    try:
        body = request(mcp_url.rstrip("/") + "/osr/v1/whoami", key)
    except HTTPError as exc:
        if exc.code in (401, 403):
            raise ValueError("the Memora service rejected the key (/etc/osr-memora/openwebui-key and the key given here differ)") from exc
        raise
    if not isinstance(body, dict) or body.get("client") != "openwebui" or body.get("per_user") is not True:
        raise ValueError("the key does not belong to a per-user Memora client openwebui")


def connection_headers(previous):
    headers = {name: value for name, value in previous.items() if str(name).lower() != USER_HEADER.lower()} \
        if isinstance(previous, dict) else {}
    headers[USER_HEADER] = USER_TEMPLATE
    return headers


def is_memora(item):
    return isinstance(item, dict) and isinstance(item.get("info"), dict) and item["info"].get("id") == "osr-memora"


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
        raise ValueError("use --check BASE ADMIN_FILE, or [--access=all|keep] BASE ADMIN_FILE KEY_FILE SERVICE_URL")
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
        raise ValueError("missing Memora key")
    check_key(args[3], key)
    connection = {
        "type": "mcp", "url": args[3].rstrip("/") + "/mcp", "path": "/mcp", "auth_type": "bearer", "key": key,
        "headers": connection_headers(None),
        "config": {"enable": True},
        "info": {"id": "osr-memora", "name": NAME, "description": "Remember facts about you and your work across chats"}}
    existing = [item for item in connections if is_memora(item)]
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
        print(f"The Memora tools are already registered in Open WebUI ({access_label(connection)})")
    else:
        # In its own place; every other connection exactly as it was.
        position = next((i for i, item in enumerate(connections) if is_memora(item)), len(connections))
        updated = [item for item in connections if not is_memora(item)]
        updated.insert(position, connection)
        request(endpoint, admin, json.dumps({"TOOL_SERVER_CONNECTIONS": updated}).encode())
        print(f"The Memora tools are registered in Open WebUI ({access_label(connection)})")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, HTTPError, URLError, OSError, KeyError) as exc:
        print(f"Memora Open WebUI integration failed: {exc}", file=sys.stderr)
        sys.exit(1)
