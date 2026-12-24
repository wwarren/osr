"""Manage who may use this RAG service: client keys, groups and grants.

  rag-clients list
  rag-clients issue NAME [--surface mcp|api|metrics] [--admin] [--tools T,...]
        [--per-user] [--shared-collection COLLECTION]
        Create NAME or give it a new key (the old one stops working at once)
        and print the key, nothing else. A new client can read nothing until
        it is granted a collection. --admin (api only) administers everything.
  rag-clients import-key NAME FILE [the options of issue]
  rag-clients has NAME SHA256         exit 0 if NAME's key has that SHA-256
  rag-clients grant NAME COLLECTION [read|write|admin] [--if-none]
        --if-none keeps a grant that NAME already has on COLLECTION.
  rag-clients ungrant NAME COLLECTION
  rag-clients groups NAME [GROUP ...] set NAME's groups (none: clear them)
  rag-clients user-groups WEBUI_USER_ID [GROUP ...] set one user's document groups
  rag-clients user-collection WEBUI_USER_ID   make that user's private collection
        now and print its ID, for uploads before the user has used RAG
  rag-clients user-revoke WEBUI_USER_ID       refuse that user; keep their documents
  rag-clients user-restore WEBUI_USER_ID      admit the user again
  rag-clients user-remove WEBUI_USER_ID       refuse that user and DELETE their
        private collection and its documents
  rag-clients revoke NAME [--missing-ok]

clients.json holds SHA-256 hashes only; the services read it again on change.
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

from .auth import GROUP_RE, NAME_RE, SURFACES, USER_GROUP, USER_PREFIX, user_principal
from .config import MCP_TOOLS, USER_TOOLS, Settings
from .errors import RagError

KEY_RE = re.compile(r"[A-Za-z0-9._~+/=-]{24,512}")
ACCOUNT, KEY_GROUP = "osr-rag", "osr-rag-keys"
USER_COMMANDS = ("user-groups", "user-collection", "user-revoke", "user-restore", "user-remove")


def die(message):
    print(f"Error: {message}", file=sys.stderr)
    sys.exit(1)


def database(operation, **values):
    """Run a database change as the service account: root has no database role."""
    values = {"operation": operation, **values}
    try:
        pwd.getpwnam(ACCOUNT)
        as_account = os.geteuid() == 0
    except KeyError:
        as_account = False
    if not as_account:
        return change(values)
    done = subprocess.run(["runuser", "-u", ACCOUNT, "--", sys.executable, "-m", "osr_rag.clients", "_db"],
                          input=json.dumps(values), text=True, capture_output=True, cwd="/")
    if done.returncode:
        die(done.stderr.strip().removeprefix("Error: ") or "the database change failed")
    return json.loads(done.stdout)


def user_scope(v):
    """The same provisioning a user's first tool call does."""
    from .core import Core

    core = Core(Settings())
    core.db.open()
    try:
        core.ensure_user_scope(v["tenant"], v["name"])
    except RagError as exc:
        die(exc.message)
    finally:
        core.db.close()


def change(v):
    import psycopg

    from .db import now
    if v["operation"] == "user_scope":
        return user_scope(v)
    try:
        with psycopg.connect(Settings().database, connect_timeout=10) as conn:
            who = (v["tenant"], v.get("name"))
            if v["operation"] == "principal":
                conn.execute("INSERT INTO tenants VALUES (%s, %s) ON CONFLICT DO NOTHING", (v["tenant"], now()))
                conn.execute("""INSERT INTO principals VALUES (%s, %s, %s, false, %s) ON CONFLICT (tenant_id, principal_id)
                    DO UPDATE SET is_admin = excluded.is_admin, disabled = false""", (*who, v["admin"], now()))
            elif v["operation"] == "disable":
                # A later client of the same name must not inherit the grants.
                conn.execute("DELETE FROM collection_acl WHERE tenant_id = %s AND grantee_type = 'principal' AND grantee = %s", who)
                conn.execute("DELETE FROM principal_groups WHERE tenant_id = %s AND principal_id = %s", who)
                conn.execute("UPDATE principals SET disabled = true, is_admin = false WHERE tenant_id = %s AND principal_id = %s", who)
            elif v["operation"] == "groups":
                conn.execute("DELETE FROM principal_groups WHERE tenant_id = %s AND principal_id = %s", who)
                for group in v["groups"]:
                    conn.execute("INSERT INTO principal_groups VALUES (%s, %s, %s)", (*who, group))
            elif v["operation"] == "user_groups":
                conn.execute("INSERT INTO principals (tenant_id, principal_id, created_at) VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                             (*who, now()))
                conn.execute("DELETE FROM principal_groups WHERE tenant_id = %s AND principal_id = %s AND group_name != %s",
                             (*who, USER_GROUP))
                for group in v["groups"]:
                    conn.execute("INSERT INTO principal_groups VALUES (%s, %s, %s) ON CONFLICT DO NOTHING", (*who, group))
            elif v["operation"] == "user_state":
                conn.execute("INSERT INTO tenants VALUES (%s, %s) ON CONFLICT DO NOTHING", (v["tenant"], now()))
                # A row even for a user who never came: the refusal must hold.
                conn.execute("INSERT INTO principals (tenant_id, principal_id, created_at) VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                             (*who, now()))
                conn.execute("UPDATE principals SET disabled = %s WHERE tenant_id = %s AND principal_id = %s", (v["disabled"], *who))
                if v["remove"]:
                    conn.execute("DELETE FROM collections WHERE tenant_id = %s AND collection_id = %s", who)
                    conn.execute("DELETE FROM principal_groups WHERE tenant_id = %s AND principal_id = %s", who)
                conn.execute("INSERT INTO audit_events (at, tenant_id, principal_id, action, subject) VALUES (%s, %s, 'rag-clients', %s, %s)",
                             (now(), v["tenant"], v["action"], v["name"]))
            elif v["operation"] == "grant" and v.get("if_none") and conn.execute(
                    "SELECT 1 FROM collection_acl WHERE tenant_id = %s AND grantee_type = 'principal' AND grantee = %s"
                    " AND collection_id = %s", (*who, v["collection"])).fetchone():
                pass
            elif v["operation"] == "grant":
                conn.execute("DELETE FROM collection_acl WHERE tenant_id = %s AND grantee_type = 'principal' AND grantee = %s"
                             " AND collection_id = %s", (*who, v["collection"]))
                if v["permission"]:
                    conn.execute("INSERT INTO collection_acl VALUES (%s, %s, 'principal', %s, %s)",
                                 (v["tenant"], v["collection"], v["name"], v["permission"]))
            elif v["operation"] == "per_user":
                # Only the explicitly designated shared collection moves to
                # all users. Other old grants await an administrator's review.
                if v["collection"]:
                    conn.execute("""INSERT INTO collection_acl (tenant_id, collection_id, grantee_type, grantee, permission)
                        SELECT tenant_id, collection_id, 'group', %s, 'read' FROM collection_acl
                        WHERE tenant_id = %s AND collection_id = %s AND grantee_type = 'principal' AND grantee = 'openwebui'
                        ON CONFLICT DO NOTHING""", (USER_GROUP, v["tenant"], v["collection"]))
                    conn.execute("""DELETE FROM collection_acl WHERE tenant_id = %s AND collection_id = %s
                        AND grantee_type = 'principal' AND grantee = 'openwebui'""", (v["tenant"], v["collection"]))
            elif v["operation"] == "describe":
                rows = conn.execute(
                    """SELECT p.principal_id, p.is_admin,
                         (SELECT string_agg(collection_id || ':' || permission, ' ' ORDER BY collection_id) FROM collection_acl a
                          WHERE a.tenant_id = p.tenant_id AND a.grantee_type = 'principal' AND a.grantee = p.principal_id),
                         (SELECT string_agg(group_name, ' ' ORDER BY group_name) FROM principal_groups g
                          WHERE g.tenant_id = p.tenant_id AND g.principal_id = p.principal_id)
                       FROM principals p WHERE tenant_id = %s""", (v["tenant"],)).fetchall()
                return {name: ["administrator" if admin else grants or "no collections", groups or ""] for name, admin, grants, groups in rows}
    except psycopg.errors.ForeignKeyViolation:
        die("no such client or collection")
    except psycopg.Error as exc:
        die(f"the database refused the change ({type(exc).__name__})")
    return {}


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
                group = grp.getgrnam(KEY_GROUP).gr_gid
                if os.geteuid() == 0:
                    os.chown(tmp, 0, group)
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


def set_key(settings, args, key):
    allowed = MCP_TOOLS + USER_TOOLS if args.per_user else MCP_TOOLS
    tools = [t for t in (args.tools or ",".join(allowed)).split(",") if t]
    if not set(tools) <= set(allowed):
        die("--tools takes: " + ", ".join(allowed))
    if args.admin and args.surface != "api":
        # An agent's key must not carry rights that a prompt could misuse.
        die("--admin needs --surface api")
    if args.per_user and (args.name != "openwebui" or args.surface != "mcp" or args.admin):
        die("--per-user is only for the openwebui MCP client")
    if args.shared_collection and (not args.per_user or not re.fullmatch("[a-z0-9][a-z0-9._-]{0,62}", args.shared_collection)):
        die("--shared-collection needs --per-user and a valid collection ID")
    entry = {"key_sha256": hashlib.sha256(key.encode()).hexdigest(), "surface": args.surface, "tenant": settings.tenant}
    if args.surface == "mcp":
        entry["tools"] = tools
    if args.per_user:
        entry["per_user"] = True
    with Store(settings.clients_file) as store:
        old = store.clients.get(args.name)
        if old and old.get("surface") != args.surface:
            die(f"{args.name} is an {old.get('surface')} client; revoke it first or use another name")
        if old and old.get("per_user") and not args.per_user:
            die("a per-user client cannot become shared; revoke it first")
        if any(other != args.name and e.get("key_sha256") == entry["key_sha256"] for other, e in store.clients.items()):
            die("another client has this key")
        database("principal", tenant=settings.tenant, name=args.name, admin=args.admin)
        if args.per_user:
            database("per_user", tenant=settings.tenant, collection=args.shared_collection)
        if old != entry:
            store.clients[args.name] = entry
            store.save()


def main():
    if sys.argv[1:] == ["_db"]:
        print(json.dumps(change(json.load(sys.stdin))))
        return
    parser = argparse.ArgumentParser(prog="rag-clients", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("list")
    for name in ("issue", "import-key", "has", "grant", "ungrant", "groups", "revoke", *USER_COMMANDS):
        command = sub.add_parser(name)
        command.add_argument("name")
        if name in ("issue", "import-key"):
            if name == "import-key":
                command.add_argument("file")
            command.add_argument("--surface", choices=SURFACES, default="mcp")
            command.add_argument("--admin", action="store_true")
            command.add_argument("--tools")
            command.add_argument("--per-user", action="store_true")
            command.add_argument("--shared-collection")
        elif name == "has":
            command.add_argument("sha256")
        elif name in ("grant", "ungrant"):
            command.add_argument("collection")
            if name == "grant":
                command.add_argument("permission", nargs="?", default="read", choices=("read", "write", "admin"))
                command.add_argument("--if-none", action="store_true")
        elif name in ("groups", "user-groups"):
            command.add_argument("groups", nargs="*")
        elif name == "revoke":
            command.add_argument("--missing-ok", action="store_true")
    args = parser.parse_args()
    settings = Settings()
    if args.command not in ("list", *USER_COMMANDS) and not NAME_RE.fullmatch(args.name):
        die("a client name is 1-48 characters: a lowercase letter, then lowercase letters, digits or -")
    if args.command in USER_COMMANDS:
        try:
            name = user_principal("openwebui", args.name)
        except RagError:
            die("WEBUI_USER_ID is missing or invalid")
    if args.command == "user-collection":
        database("user_scope", tenant=settings.tenant, name=name)
        print(name)
        return
    if args.command in ("user-revoke", "user-restore", "user-remove"):
        database("user_state", tenant=settings.tenant, name=name, disabled=args.command != "user-restore",
                 remove=args.command == "user-remove", action=args.command.replace("-", "."))
        print(f"{name}: {args.command.removeprefix('user-')}d", file=sys.stderr)
        return
    if args.command == "user-groups":
        if not all(GROUP_RE.fullmatch(g) and g != USER_GROUP for g in args.groups):
            die("group names are letters, digits, dot, _ or -; the shared group is automatic")
        database("user_groups", tenant=settings.tenant, name=name, groups=sorted(set(args.groups)))
        return

    if args.command == "list":
        described = database("describe", tenant=settings.tenant)
        with Store(settings.clients_file) as store:
            for name, entry in sorted(store.clients.items()):
                grants, groups = described.get(name, ["no principal", ""])
                print("\t".join([name, entry.get("surface", "?"), grants] + ([f"groups: {groups}"] if groups else [])))
        return
    if args.command == "issue":
        key = secrets.token_urlsafe(32)
        set_key(settings, args, key)
        print(key)
        return
    if args.command == "import-key":
        try:
            with open(args.file, encoding="utf-8") as f:
                key = f.read().strip()
        except OSError as exc:
            die(f"cannot read {args.file}: {exc.strerror}")
        if not KEY_RE.fullmatch(key):
            die(f"{args.file} does not hold a usable key")
        set_key(settings, args, key)
        return
    with Store(settings.clients_file) as store:
        entry = store.clients.get(args.name)
        if args.command == "has":
            sys.exit(0 if entry and re.fullmatch("[0-9a-f]{64}", args.sha256) and entry.get("key_sha256") == args.sha256 else 1)
        if entry is None:
            if args.command == "revoke" and args.missing_ok:
                return
            die(f"no client named {args.name}")
        if entry.get("per_user") and args.command in ("grant", "ungrant", "groups"):
            die("manage Open WebUI users through collection ACLs and user-groups")
        if args.command == "revoke":
            del store.clients[args.name]
            store.save()                        # the key first: it must stop even if the database is down
            database("disable", tenant=settings.tenant, name=args.name)
            print(f"{args.name}: revoked", file=sys.stderr)
        elif args.command == "groups":
            if not all(GROUP_RE.fullmatch(g) for g in args.groups):
                die("group names are letters, digits, dot, _ or -")
            database("groups", tenant=settings.tenant, name=args.name, groups=sorted(set(args.groups)))
        else:
            if args.collection.startswith(USER_PREFIX):
                die("private Open WebUI collections cannot be granted through rag-clients")
            database("grant", tenant=settings.tenant, name=args.name, collection=args.collection,
                     permission=args.permission if args.command == "grant" else None,
                     if_none=args.command == "grant" and args.if_none)


if __name__ == "__main__":
    main()
