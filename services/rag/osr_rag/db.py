"""Database access: a small pool whose connections return dict rows."""

import json
import secrets
import time

from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool


def now():
    return int(time.time())


def new_id(prefix):
    return f"{prefix}_{secrets.token_hex(12)}"


class Database:
    def __init__(self, conninfo, max_size=8):
        self.pool = ConnectionPool(conninfo, min_size=1, max_size=max_size, open=False, timeout=15,
                                   kwargs={"row_factory": dict_row, "connect_timeout": 10},
                                   check=ConnectionPool.check_connection)

    def open(self):
        self.pool.open()
        return self

    def close(self):
        self.pool.close()

    def tx(self):
        """A connection in one transaction: committed on success, else rolled back."""
        return self.pool.connection()


def audit(conn, principal, action, collection=None, subject=None, **detail):
    conn.execute(
        "INSERT INTO audit_events (at, tenant_id, principal_id, request_id, action, collection_id, subject, detail)"
        " VALUES (%s, %s, %s, %s, %s, %s, %s, %s)",
        (now(), principal.tenant, principal.id, principal.request_id, action, collection, subject, json.dumps(detail)))
