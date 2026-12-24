"""Apply migrations/*.sql once each, then grant the service role its rights.

Run as the database owner (the installer uses the postgres account), never as
the service: osr-rag may change rows, not the schema.
"""

import argparse
import hashlib
import sys
import time
from pathlib import Path

import psycopg
from psycopg import sql

MIGRATIONS = Path(__file__).resolve().parent / "migrations"


def migrate(conninfo, role=None, tenant="default", directory=MIGRATIONS):
    files = {path.name: path.read_text(encoding="utf-8") for path in sorted(Path(directory).glob("*.sql"))}
    applied = []
    with psycopg.connect(conninfo) as conn:
        conn.execute("SELECT pg_advisory_xact_lock(hashtext('osr-rag-migrate'))")
        conn.execute("""CREATE TABLE IF NOT EXISTS schema_migrations (
            name text PRIMARY KEY, sha256 text NOT NULL, applied_at bigint NOT NULL)""")
        done = dict(conn.execute("SELECT name, sha256 FROM schema_migrations").fetchall())
        unknown = sorted(set(done) - set(files))
        if unknown:
            raise RuntimeError(f"the database has migrations this release does not know: {', '.join(unknown)}")
        for name, text in files.items():
            digest = hashlib.sha256(text.encode()).hexdigest()
            if name in done:
                if done[name] != digest:
                    raise RuntimeError(f"{name} was changed after it was applied; add a new migration instead")
                continue
            conn.execute(text)
            conn.execute("INSERT INTO schema_migrations VALUES (%s, %s, %s)", (name, digest, int(time.time())))
            applied.append(name)
        conn.execute("INSERT INTO tenants VALUES (%s, %s) ON CONFLICT DO NOTHING", (tenant, int(time.time())))
        if role:
            name = sql.Identifier(role)
            conn.execute(sql.SQL("GRANT USAGE ON SCHEMA public TO {}").format(name))
            conn.execute(sql.SQL("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO {}").format(name))
            conn.execute(sql.SQL("GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO {}").format(name))
            # The service adds to the audit trail; it cannot rewrite it.
            conn.execute(sql.SQL("REVOKE UPDATE, DELETE ON audit_events FROM {}").format(name))
            conn.execute(sql.SQL("REVOKE INSERT, UPDATE, DELETE ON schema_migrations FROM {}").format(name))
    return applied


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--database", required=True)
    parser.add_argument("--role")
    parser.add_argument("--tenant", default="default")
    args = parser.parse_args()
    try:
        applied = migrate(args.database, args.role, args.tenant)
    except (psycopg.Error, RuntimeError) as exc:
        sys.exit(f"Migration failed; nothing was changed: {exc}")
    print("Applied: " + ", ".join(applied) if applied else "Schema is current")


if __name__ == "__main__":
    main()
