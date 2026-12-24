"""
title: Save to my documents
description: Saves the files attached to a message into your private OSR Knowledge collection.
version: 1.0.0
icon_url: data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgc3Ryb2tlPSIjODg4IiBzdHJva2Utd2lkdGg9IjIiIHN0cm9rZS1saW5lY2FwPSJyb3VuZCIgc3Ryb2tlLWxpbmVqb2luPSJyb3VuZCI+PHBhdGggZD0iTTE0IDNINnYxOGgxMlY3eiIvPjxwYXRoIGQ9Ik0xMiAxMXY2TTkgMTRoNiIvPjwvc3ZnPg==
"""

# Managed by targets/rag-mcp/integrate-webui.py: edits here are replaced on upgrade.
#
# An Open WebUI Action (the button under a reply). It takes the files attached to
# the message that reply answers, and sends them to the RAG gateway as the user
# who clicked. It uses the OSR Knowledge connection's address, key and access
# grants, so whoever may use the tools may use the button, and no one else.
#
# It reads Open WebUI's own models, which are not a stable interface: written
# for the pinned release, so test it when that pin moves.

import asyncio
import http.client
import json
import os
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import ProxyHandler, Request, build_opener

from open_webui.models.chats import Chats
from open_webui.models.config import Config
from open_webui.models.files import Files
from open_webui.models.users import Users
from open_webui.storage.provider import Storage
from open_webui.utils.access_control import has_connection_access

WAIT_SECONDS = 60       # for indexing, after the files are sent
POLL_SECONDS = 1.0
POLL_TIMEOUT = 10       # one status check, so that a stuck gateway cannot hold the button


class Refused(Exception):
    """A reason to show the user."""


async def rag_connection(user):
    """(gateway URL, key) of OSR Knowledge, when USER may use it."""
    connections = await Config.get("tool_server.connections", []) or []
    found = next((c for c in connections if (c.get("info") or {}).get("id") == "osr-rag"), None)
    if found is None or not found.get("url") or not found.get("key"):
        raise Refused("OSR Knowledge is not connected. Ask an administrator.")
    if not (found.get("config") or {}).get("enable") or not await has_connection_access(user, found):
        raise Refused("You have not been given access to OSR Knowledge. Ask an administrator.")
    return found["url"].rstrip("/").removesuffix("/mcp"), found["key"]


async def attached_files(chat_id, message_id, user):
    """The files of the nearest message of the user's, at or before this reply."""
    chat = await Chats.get_chat_by_id_and_user_id(chat_id, user.id)
    if chat is None:
        raise Refused("Files can be saved only from your own saved chats, not from a temporary one.")
    messages = (chat.chat.get("history") or {}).get("messages") or {}
    message, seen = messages.get(message_id), set()
    while message and message_id not in seen:
        seen.add(message_id)
        if message.get("role") == "user":
            files = [f for f in message.get("files") or [] if isinstance(f, dict) and f.get("type") == "file"]
            if files:
                return files
        message_id = message.get("parentId")
        message = messages.get(message_id)
    raise Refused("No attached file found. Attach a PDF, Word or text file, send the message, then use this button.")


async def read_file(entry, user, limit):
    """(name, bytes) of an attachment that belongs to USER."""
    file_id = entry.get("id") or (entry.get("file") or {}).get("id")
    record = await Files.get_file_by_id(file_id) if file_id else None
    label = entry.get("name") or "a file"
    if record is None or not record.path:
        raise Refused(f"{label}: the file is no longer stored")
    if record.user_id != user.id:
        raise Refused(f"{label}: it was uploaded by someone else")
    name = (record.meta or {}).get("name") or record.filename

    def load():
        path = Storage.get_file(record.path)
        if os.path.getsize(path) > limit:
            raise Refused(f"{name}: it is over the {limit // (1024 * 1024)} MB limit")
        with open(path, "rb") as handle:
            return handle.read()

    try:
        return name, await asyncio.to_thread(load)
    except OSError:
        raise Refused(f"{name}: the stored file could not be read") from None


def gateway_call(url, key, user_id, data=None, timeout=120):
    """The decoded reply of one gateway request; POSTs when DATA is given."""
    headers = {"Authorization": "Bearer " + key, "X-User-Id": user_id}
    if data is not None:
        headers["Content-Type"] = "application/octet-stream"
    request = Request(url, data=data, headers=headers, method="GET" if data is None else "POST")
    try:
        # The gateway is on the local network: no proxy.
        with build_opener(ProxyHandler({})).open(request, timeout=timeout) as reply:
            return json.load(reply)
    except HTTPError as exc:
        try:
            reason = json.load(exc)["error"]["message"]
        except (ValueError, KeyError, TypeError):
            reason = f"HTTP {exc.code}"
        finally:
            exc.close()
        raise Refused(reason) from None
    except (URLError, OSError, ValueError, http.client.HTTPException):
        raise Refused("The document service could not be reached. Try again later.") from None


class Action:
    async def action(self, body: dict, __user__: dict = None, __event_emitter__=None):
        async def emit(kind, data):
            if __event_emitter__:
                await __event_emitter__({"type": kind, "data": data})

        async def progress(text, done=False):
            await emit("status", {"description": text, "done": done})

        saved, waiting, unknown, problems = [], {}, [], []
        try:
            user = await Users.get_user_by_id((__user__ or {}).get("id", ""))
            if user is None:
                raise Refused("Sign in again.")
            url, key = await rag_connection(user)
            files = await attached_files(body.get("chat_id", ""), body.get("id", ""), user)
            limit = (await asyncio.to_thread(gateway_call, url + "/osr/v1/whoami", key, user.id)).get("max_document_bytes")
            for entry in files:
                try:
                    name, data = await read_file(entry, user, limit or 50 * 1024 * 1024)
                    await progress(f"Saving {name}")
                    job = await asyncio.to_thread(gateway_call, url + "/osr/v1/documents?filename=" + quote(name, safe=""),
                                                  key, user.id, data)
                    waiting[job["job_id"]] = name
                except Refused as exc:
                    text = str(exc)
                    named = entry.get("name") or "a file"
                    problems.append(text if text.startswith(named) else f"{named}: {text}")

            deadline = time.monotonic() + WAIT_SECONDS
            running = set()             # jobs whose latest check said "not finished"
            while waiting:
                for job_id, name in list(waiting.items()):
                    if time.monotonic() >= deadline:
                        break
                    try:
                        job = await asyncio.to_thread(gateway_call, f"{url}/osr/v1/jobs/{job_id}", key, user.id,
                                                      timeout=POLL_TIMEOUT)
                    except Refused:
                        running.discard(job_id)         # asked again until the deadline
                        continue
                    running.add(job_id)
                    if job["state"] == "succeeded":
                        saved.append(waiting.pop(job_id))
                    elif job["state"] == "failed":
                        waiting.pop(job_id)
                        problems.append(f"{name}: {job.get('error') or 'it could not be indexed'}")
                if not waiting or time.monotonic() >= deadline:
                    break
                await progress("Indexing " + ", ".join(waiting.values()))
                await asyncio.sleep(POLL_SECONDS)
            # Sent, but whether they were indexed cannot be told.
            unknown.extend(waiting.pop(job_id) for job_id in list(waiting) if job_id not in running)
        except Refused as exc:
            problems.append(str(exc))

        parts = []
        if saved:
            parts.append("Saved to your documents: " + ", ".join(saved) + ".")
        if waiting:
            parts.append("Still indexing: " + ", ".join(waiting.values()) + ".")
        if unknown:
            parts.append("Indexing status unknown: " + ", ".join(unknown) + ".")
        if waiting or unknown:
            parts.append("Click the button again in a minute to check; it will not add a second copy.")
        if problems:
            parts.append("Not saved: " + "; ".join(p.rstrip(".") for p in problems) + ".")
        summary = " ".join(parts) or "Nothing was saved."
        await progress(summary, done=True)
        if problems:
            kind = "warning" if saved or waiting or unknown else "error"
        else:
            kind = "warning" if unknown else "success"
        await emit("notification", {"type": kind, "content": summary})
