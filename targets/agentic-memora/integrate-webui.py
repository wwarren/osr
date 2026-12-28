#!/usr/bin/env python3
"""Register Agentic Memora's MCP endpoint in the router's Open WebUI, idempotently.

The connection carries Open WebUI's gateway key and X-User-Id: {{USER_ID}},
which Open WebUI fills in with the user's ID on every request; the Agentic Memora
gateway gives each user a memory of their own.

--access=all (the default) enables the connection for every Open WebUI user;
--access=keep leaves an existing connection's access alone (a new one is
admin-only until an admin grants it).
"""
import json
import sys
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def request(url, token, payload=None):
    headers = {"Authorization": "Bearer " + token}
    if payload is not None:
        headers["Content-Type"] = "application/json"
    req = Request(url, data=payload, headers=headers,
                  method="POST" if payload is not None else "GET")
    with urlopen(req, timeout=20) as response:
        return json.load(response)


USER_HEADER = "X-User-Id"
USER_TEMPLATE = "{{USER_ID}}"
# Open WebUI's grant for every signed-in user (what "Public" saves in its
# access dialog). Without any grant a connection is admin-only.
ALL_USERS = {"principal_type": "user", "principal_id": "*", "permission": "read"}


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
    """Prove KEY against the Agentic Memora gateway before Open WebUI stores it.

    GET /osr/v1/whoami answers 401 to a wrong key and names its client, which
    must be openwebui with a memory per user (not an agent's key, which
    would put every user in the agents' shared memory).
    """
    try:
        body = request(mcp_url.rstrip("/") + "/osr/v1/whoami", key)
    except HTTPError as exc:
        if exc.code in (401, 403):
            raise ValueError("the Agentic Memora gateway rejected the key (/etc/agentic-memora-target/openwebui-key "
                             "and the key given here differ)") from exc
        raise
    if not isinstance(body, dict) or body.get("client") != "openwebui" or body.get("per_user") is not True:
        raise ValueError(f"the key belongs to Agentic Memora client {body.get('client') if isinstance(body, dict) else body!r}, "
                         "not openwebui with a memory per user")


def connection_headers(previous):
    """PREVIOUS headers an admin added, with the user header the gateway needs."""
    headers = {}
    if isinstance(previous, dict):
        headers = {name: value for name, value in previous.items()
                   if str(name).lower() != USER_HEADER.lower()}
    headers[USER_HEADER] = USER_TEMPLATE
    return headers


def is_agentic_memora(item):
    return (isinstance(item, dict) and isinstance(item.get("info"), dict)
            and item["info"].get("id") == "agentic-memora")


def main():
    args = sys.argv[1:]
    access = "all"
    for arg in [arg for arg in args if arg.startswith("--access=")]:
        access = arg.split("=", 1)[1]
        args.remove(arg)
    if access not in ("all", "keep"):
        raise ValueError("--access must be all or keep")
    mode = "--check" if args and args[0] == "--check" else "register"
    if mode == "--check" and len(args) == 3:
        base, admin_file = args[1:]
    elif mode == "register" and len(args) == 4:
        base, admin_file, key_file, mcp_url = args
    else:
        raise ValueError("use --check BASE ADMIN_FILE, or [--access=all|keep] BASE ADMIN_FILE KEY_FILE MCP_URL")
    admin = Path(admin_file).read_text(encoding="utf-8").strip()
    if not admin:
        raise ValueError("missing Open WebUI admin token")
    endpoint = base.rstrip("/") + "/api/v1/configs/tool_servers"
    response = request(endpoint, admin)
    if not isinstance(response, dict):
        raise ValueError("Open WebUI returned an invalid tool server response")
    connections = response.get("TOOL_SERVER_CONNECTIONS")
    if not isinstance(connections, list):
        raise ValueError("Open WebUI returned an invalid tool server list")
    if mode == "--check":
        print("Open WebUI admin access verified")
        return
    gateway_key = Path(key_file).read_text(encoding="utf-8").strip()
    if not gateway_key:
        raise ValueError("missing Agentic Memora gateway key")
    check_gateway_key(mcp_url, gateway_key)
    connection = {
        "type": "mcp", "url": mcp_url.rstrip("/") + "/mcp", "path": "/mcp",
        "auth_type": "bearer", "key": gateway_key,
        "headers": connection_headers(None),
        "config": {"enable": True},
        "info": {"id": "agentic-memora", "name": "Agentic Memora",
                 "description": "Memory tools; every user has a memory of their own"},
    }
    existing = [item for item in connections if is_agentic_memora(item)]
    if existing:
        previous = existing[0]
        updated = dict(previous)
        updated.update({key: connection[key] for key in
                        ("type", "url", "path", "auth_type", "key")})
        updated["config"] = dict(previous.get("config") or connection["config"])
        updated["info"] = dict(previous.get("info") or connection["info"])
        updated["headers"] = connection_headers(previous.get("headers"))
        connection = updated
    if access == "all":
        connection["config"] = open_to_all_users(connection["config"])
    if len(existing) == 1 and existing[0] == connection:
        print(f"Agentic Memora MCP is already registered in Open WebUI ({access_label(connection)})")
        return
    next_connections = [item for item in connections if not is_agentic_memora(item)]
    next_connections.append(connection)
    if next_connections != connections:
        request(endpoint, admin, json.dumps(
            {"TOOL_SERVER_CONNECTIONS": next_connections}).encode())
    print(f"Agentic Memora MCP registered in Open WebUI ({access_label(connection)})")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, HTTPError, URLError, OSError, KeyError) as exc:
        print(f"Agentic Memora Open WebUI integration failed: {exc}", file=sys.stderr)
        sys.exit(1)
