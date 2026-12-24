"""Checks the installer runs in the RAG CT.

  embedding   the configured endpoint returns vectors this index can hold
  collection  create the first collection, readable by Open WebUI users
  service     through the real ports: ingest a document, find and cite it, open
              an MCP session, make sure the Open WebUI client cannot reach the
              check's collection, and send a file as a user does
"""

import json
import secrets
import sys
import time
import urllib.error
import urllib.request

from .auth import user_principal
from .config import Settings
from .embedding import Embedder
from .errors import Permanent, Transient

ETC = "/etc/osr-rag"


class Failed(Exception):
    pass


def call(method, url, key, body=None, headers=None):
    data = body if isinstance(body, bytes) or body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data, {"Authorization": "Bearer " + key, "Content-Type": "application/json", **(headers or {})},
                                     method=method)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=120) as reply:
            raw, status, got = reply.read(), reply.status, reply.headers
    except urllib.error.HTTPError as exc:
        raw, status, got = exc.read(), exc.code, exc.headers
    except OSError as exc:
        raise Failed(f"{url} does not answer ({type(exc).__name__})") from exc
    return status, json.loads(raw) if raw else None, got


def expect(what, reply, *statuses):
    if reply[0] not in statuses:
        raise Failed(f"{what}: HTTP {reply[0]} {json.dumps(reply[1])[:300]}")
    return reply[1]


def collection(api, admin, name):
    status, reply, _ = call("POST", api + "/v1/collections", admin, {
        "collection_id": name, "description": "Shared documents",
        "acl": [{"grantee_type": "group", "grantee": "openwebui-users", "permission": "read"}]})
    # One that exists keeps the grants its administrator set.
    expect("creating the collection", (status, reply), 201, 409)
    return "created" if status == 201 else "kept"


def own_file(gateway, client, wait):
    """A user's file through the gateway, as the "Save to my documents" button sends it."""
    user = {"X-User-Id": "osr-install-check"}
    who = expect("asking who the Open WebUI key is", call("GET", gateway + "/osr/v1/whoami", client, headers=user), 200)
    if "knowledge_add_document" not in who.get("tools", []):
        return                      # an administrator narrowed the client's tools
    job = expect("sending a user's file", call("POST", gateway + "/osr/v1/documents?filename=check.txt", client,
                                               b"The installer sent this as a user's file.\n", user), 202)
    deadline = time.monotonic() + wait
    while job["state"] in ("queued", "running"):
        if time.monotonic() > deadline:
            raise Failed(f"a user's file is still {job['state']}: is osr-rag-worker running?")
        time.sleep(1)
        job = expect("reading a user's job", call("GET", f"{gateway}/osr/v1/jobs/{job['job_id']}", client, headers=user), 200)
    if job["state"] != "succeeded":
        raise Failed(f"a user's file was not indexed: {job['error']}")


def service(api, gateway, admin, client, wait=300):
    name, word = "osr-check-" + secrets.token_hex(4), "check" + secrets.token_hex(6)
    expect("creating a collection", call("POST", api + "/v1/collections", admin, {"collection_id": name}), 201)
    try:
        text = f"# Install check\n\nThe installer wrote the word {word} to test this index.\n".encode()
        job = expect("uploading a document", call("POST", f"{api}/v1/documents?collection_id={name}&filename=check.md", admin, text,
                                                  {"Content-Type": "text/markdown"}), 202)
        deadline = time.monotonic() + wait
        while job["state"] in ("queued", "running"):
            if time.monotonic() > deadline:
                raise Failed(f"the ingestion job is still {job['state']}: is osr-rag-worker running?")
            time.sleep(1)
            job = expect("reading the job", call("GET", f"{api}/v1/jobs/{job['job_id']}", admin), 200)
        if job["state"] != "succeeded":
            raise Failed(f"the ingestion job failed: {job['error']}")
        query = {"query": f"Which word did the installer write? {word}", "collection_ids": [name]}
        found = expect("searching", call("POST", api + "/v1/search", admin, query), 200)["results"]
        if not found or word not in found[0]["content"] or found[0]["citation"]["source_uri"] != "upload://check.md" or \
                found[0]["citation"]["section"] != "Install check":
            raise Failed("the search did not return the document with its citation")

        def rpc(method, params, session=None):
            headers = {"Accept": "application/json, text/event-stream", **({"Mcp-Session-Id": session} if session else {})}
            return call("POST", gateway + "/mcp", client, {"jsonrpc": "2.0", "id": 1, "method": method, "params": params},
                        {**headers, "X-User-Id": "osr-install-check"})

        reply = rpc("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "osr-check", "version": "1"}})
        expect("opening an MCP session", reply, 200)
        session = reply[2]["Mcp-Session-Id"]
        tools = expect("listing the MCP tools", rpc("tools/list", {}, session), 200)["result"]["tools"]
        if "knowledge_search" not in {tool["name"] for tool in tools}:
            raise Failed("the MCP server does not offer knowledge_search")
        for arguments in (query, {"query": query["query"]}):
            result = expect("searching over MCP", rpc("tools/call", {"name": "knowledge_search", "arguments": arguments}, session), 200)["result"]
            # Naming the collection must fail, and searching everything must not show it.
            if word in json.dumps(result) or ("collection_ids" in arguments and not result["isError"]):
                raise Failed("ISOLATION: the Open WebUI client reached a collection it has no grant for")
        call("DELETE", gateway + "/mcp", client, headers={"Mcp-Session-Id": session, "X-User-Id": "osr-install-check"})
        own_file(gateway, client, wait)
    finally:
        call("DELETE", f"{api}/v1/collections/{name}", admin)
        # The check's gateway calls made a private collection for its stand-in user.
        call("DELETE", f"{api}/v1/collections/{user_principal('openwebui', 'osr-install-check')}", admin)


def read_key(name):
    with open(f"{ETC}/{name}", encoding="utf-8") as f:
        return f.read().strip()


def main():
    settings = Settings()
    api, gateway = f"http://127.0.0.1:{settings.api_port}", f"http://127.0.0.1:{settings.gateway_port}"
    try:
        if sys.argv[1] == "embedding":
            Embedder(settings).query("OSR setup check")
            print(f"{settings.embedding_model} at {settings.embedding_url} returns usable vectors")
        elif sys.argv[1] == "collection":
            print(collection(api, read_key("admin-api-key"), sys.argv[2]))
        else:
            service(api, gateway, read_key("admin-api-key"), read_key("openwebui-key"))
            print("Ingest, search, citation, MCP session, isolation and user file checks passed")
    except (Failed, Transient, Permanent, OSError) as exc:
        sys.exit(f"Check failed: {exc}")


if __name__ == "__main__":
    main()
