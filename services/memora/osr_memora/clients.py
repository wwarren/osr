"""Manage who may use this memory service: client keys and their memories.

  memora-clients list
  memora-clients issue NAME           create NAME or give it a new key (the old
        one stops working at once) and print the key, nothing else. The client
        gets a memory of its own, named NAME; "openwebui" gets one per user.
  memora-clients import-key NAME FILE
  memora-clients has NAME SHA256      exit 0 if NAME's key has that SHA-256
  memora-clients revoke NAME [--missing-ok]
        The key stops working; the memories stay for a later key of that name.
  memora-clients workspaces           every memory and its number of entries
  memora-clients forget NAME          DELETE all memories of client NAME
  memora-clients forget-user WEBUI_USER_ID    DELETE that Open WebUI user's

clients.json holds SHA-256 hashes only; the service reads it again on change.
"""

import argparse
import fcntl
import grp
import hashlib
import json
import os
import pwd
import re
import secrets
import subprocess
import sys

from .auth import NAME_RE, USER_PREFIX, WEBUI, user_workspace
from .config import Settings
from .errors import MemoraError
from .jobs import Jobs

KEY_RE = re.compile(r"[A-Za-z0-9._~+/=-]{24,512}")
ACCOUNT = "osr-memora"


def die(message):
    print(f"Error: {message}", file=sys.stderr)
    sys.exit(1)


def as_service(*args):
    """Run this program as the service account: files that root makes beside
    the queue's database would lock the service out."""
    try:
        pwd.getpwnam(ACCOUNT)
        switch = os.geteuid() == 0
    except KeyError:
        switch = False
    if not switch:
        return False
    done = subprocess.run(["runuser", "-u", ACCOUNT, "--", sys.executable, "-m", "osr_memora.clients", *args], cwd="/")
    sys.exit(done.returncode)


class Store:
    """clients.json, changed under a lock and replaced in one step."""

    def __init__(self, path):
        self.path = path

    def __enter__(self):
        self.lock = open(self.path + ".lock", "a")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        try:
            with open(self.path, encoding="utf-8") as f:
                self.data = json.load(f)
            self.clients = self.data["clients"]
        except FileNotFoundError:
            self.data = {"version": 1, "clients": {}}
            self.clients = self.data["clients"]
        except (ValueError, KeyError, TypeError):
            die(f"{self.path} is damaged; restore it before changing it")
        return self

    def save(self):
        tmp = f"{self.path}.tmp.{os.getpid()}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o640)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self.data, f, indent=2, sort_keys=True)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            try:
                if os.geteuid() == 0:
                    os.chown(tmp, 0, grp.getgrnam(ACCOUNT).gr_gid)
            except KeyError:
                pass
            os.chmod(tmp, 0o640)
            os.replace(tmp, self.path)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def __exit__(self, *_):
        self.lock.close()

    def set_key(self, name, key):
        entry = {"key_sha256": hashlib.sha256(key.encode()).hexdigest(), "per_user": name == WEBUI}
        if any(other != name and e.get("key_sha256") == entry["key_sha256"] for other, e in self.clients.items()):
            die("another client has this key")
        if self.clients.get(name) != entry:
            self.clients[name] = entry
            self.save()


def main():
    parser = argparse.ArgumentParser(prog="memora-clients", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("list")
    sub.add_parser("workspaces")
    for name in ("issue", "import-key", "has", "revoke", "forget", "forget-user"):
        command = sub.add_parser(name)
        command.add_argument("name")
        if name == "import-key":
            command.add_argument("file")
        elif name == "has":
            command.add_argument("sha256")
        elif name == "revoke":
            command.add_argument("--missing-ok", action="store_true")
    args = parser.parse_args()
    settings = Settings()

    if args.command == "workspaces":
        if os.path.exists(settings.jobs_file):
            as_service("workspaces")
            for row in Jobs(settings.jobs_file).workspaces():
                print(f"{row['name']}\t{row['memories']}")
        return
    if args.command == "forget-user":
        try:
            name = user_workspace(args.name)
        except MemoraError:
            die("WEBUI_USER_ID is missing or invalid")
    elif args.command != "list":
        name = args.name
        if not NAME_RE.fullmatch(name) or name.startswith(USER_PREFIX):
            die("a client name is 1-48 characters: a lowercase letter, then lowercase letters, digits or -")
    if args.command in ("forget", "forget-user"):
        if name == WEBUI:
            die("Open WebUI has a memory per user; use forget-user")
        if not os.path.exists(settings.jobs_file):
            die("the service has never run")
        as_service(args.command, args.name)
        jobs = Jobs(settings.jobs_file)
        if not jobs.known(name):
            die(f"{name} has no memories")
        jobs.clear(name)
        print(f"{name}: the service deletes its memories after the text it is working on", file=sys.stderr)
        return

    with Store(settings.clients_file) as store:
        entry = store.clients.get(args.name) if args.command != "list" else None
        if args.command == "list":
            for name, entry in sorted(store.clients.items()):
                print(name + "\t" + ("one memory per user" if entry.get("per_user") else "own memory"))
        elif args.command == "issue":
            key = secrets.token_urlsafe(32)
            store.set_key(name, key)
            print(key)
        elif args.command == "import-key":
            try:
                with open(args.file, encoding="utf-8") as f:
                    key = f.read().strip()
            except OSError as exc:
                die(f"cannot read {args.file}: {exc.strerror}")
            if not KEY_RE.fullmatch(key):
                die(f"{args.file} does not hold a usable key")
            store.set_key(name, key)
        elif args.command == "has":
            sys.exit(0 if entry and re.fullmatch("[0-9a-f]{64}", args.sha256) and entry.get("key_sha256") == args.sha256 else 1)
        elif entry is None:
            if not args.missing_ok:
                die(f"no client named {name}")
        else:
            del store.clients[name]
            store.save()
            print(f"{name}: revoked", file=sys.stderr)


if __name__ == "__main__":
    main()
