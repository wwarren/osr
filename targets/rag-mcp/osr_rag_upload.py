#!/usr/bin/env python3
"""osr-rag-upload: add files to the shared document collection.

  osr-rag-upload FILE...                 add files, or update those added before
  osr-rag-upload --as docs/guide.md FILE   under a name of your choice
  osr-rag-upload --job JOB_ID            how an earlier upload went

Installed in an agent CT by connect-agent.sh, with the agent's upload key. A
file is known by its path here: the same path again replaces its document.
Prints one line per file. Exit status: 0 all indexed, 1 a file failed, 75 some
are still being indexed.
"""

import argparse
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SETTINGS = "/etc/osr-rag-upload.json"
PENDING = 75


class Failed(Exception):
    pass


class Api:
    def __init__(self, url, authorization):
        self.url, self.authorization = url + "/v1", authorization
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def call(self, path, data=None, attempts=4):
        request = urllib.request.Request(self.url + path, data=data, headers={
            "Authorization": self.authorization, "Content-Type": "application/octet-stream"})
        for attempt in range(1, attempts + 1):
            try:
                with self.opener.open(request, timeout=60) as response:
                    return json.load(response)
            except urllib.error.HTTPError as exc:
                if exc.code == 503 and attempt < attempts:      # busy
                    time.sleep(3)
                    continue
                try:
                    message = json.load(exc)["error"]["message"]
                except (ValueError, KeyError, TypeError):
                    message = "no reason given"
                raise Failed(f"{message} (HTTP {exc.code})") from None
            except OSError as exc:
                raise Failed(f"the RAG service at {self.url} cannot be reached ({exc})") from None


def writable(answer):
    return [c["collection_id"] for c in answer.get("collections", []) if c.get("permission") in ("write", "admin")]


def choose(collections, wanted):
    if wanted:
        if wanted not in collections:
            raise Failed(f"you may not add documents to {wanted}; you may to: {', '.join(collections) or 'none'}")
        return wanted
    if len(collections) != 1:
        raise Failed(f"name one with --collection: {', '.join(collections)}" if collections
                     else "this agent may not add documents to any collection")
    return collections[0]


def send(api, collection, agent, file, name=None):
    """Upload FILE; returns its job."""
    path = pathlib.Path(file).resolve()
    if pathlib.Path(file).name.startswith(".") or path.name.startswith("."):
        raise Failed("hidden files are not uploaded: they often hold keys or settings")
    if not path.is_file():
        raise Failed("no such file")
    name = name or path.as_posix()
    query = urllib.parse.urlencode({
        "collection_id": collection, "filename": pathlib.PurePosixPath(name).name,
        "source_uri": f"upload://{agent}/{urllib.parse.quote(name.lstrip('/'))}"})
    try:
        data = path.read_bytes()
    except OSError as exc:
        raise Failed(f"cannot be read ({exc.strerror})") from None
    return api.call("/documents?" + query, data)


def wait(api, jobs, seconds):
    """Report JOBS, label -> job, as they end. Returns the exit status."""
    status, deadline = 0, time.monotonic() + seconds
    while True:
        for label, job in list(jobs.items()):
            if job["state"] == "succeeded":
                print(f"indexed: {label}")
            elif job["state"] == "failed":
                print(f"failed: {label}: {job.get('error') or 'no reason given'}")
                status = 1
            else:
                continue
            del jobs[label]
        if not jobs:
            return status
        if time.monotonic() >= deadline:
            for label, job in jobs.items():
                print(f"still indexing: {label}; check later: osr-rag-upload --job {job['job_id']}")
            return status or PENDING
        time.sleep(2)
        for label, job in jobs.items():
            jobs[label] = api.call("/jobs/" + urllib.parse.quote(job["job_id"], safe=""))


def connect():
    try:
        settings = json.loads(pathlib.Path(SETTINGS).read_text(encoding="utf-8"))
        header = pathlib.Path(settings["key_file"]).read_text(encoding="utf-8")
    except PermissionError:
        raise Failed("only this CT's agent may add documents") from None
    except FileNotFoundError:
        raise Failed("this CT has no upload key; on the Proxmox host run targets/rag-mcp/connect-agent.sh") from None
    return Api(settings["url"], header.partition(":")[2].strip()), settings["agent"]


def main(argv=None):
    parser = argparse.ArgumentParser(prog="osr-rag-upload", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("files", nargs="*", metavar="FILE")
    parser.add_argument("--collection", help="needed only when you may write to several")
    parser.add_argument("--as", dest="name", metavar="NAME", help="name for a single file")
    parser.add_argument("--job", metavar="JOB_ID")
    parser.add_argument("--wait", type=int, default=100, metavar="SECONDS", help="for indexing (default: 100)")
    args = parser.parse_args(argv)
    if bool(args.files) == bool(args.job):
        parser.error("name files, or a --job")
    if args.name and len(args.files) != 1:
        parser.error("--as takes a single file")
    try:
        api, agent = connect()
        if args.job:
            return wait(api, {args.job: api.call("/jobs/" + urllib.parse.quote(args.job, safe=""))}, args.wait)
        collection = choose(writable(api.call("/collections")), args.collection)
    except Failed as exc:
        print(f"osr-rag-upload: {exc}", file=sys.stderr)
        return 1
    jobs, status = {}, 0
    for file in dict.fromkeys(args.files):
        try:
            jobs[f"{file} in {collection}"] = send(api, collection, agent, file, args.name)
        except Failed as exc:
            print(f"failed: {file}: {exc}")
            status = 1
    try:
        return max(status, wait(api, jobs, args.wait), key=lambda s: (s == 1, s))
    except Failed as exc:
        print(f"osr-rag-upload: uploaded, but indexing could not be followed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    os.umask(0o077)
    sys.exit(main())
