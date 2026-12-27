"""The queue of texts to remember, in SQLite.

Extracting facts takes several answers of a chat model, so a caller's text is
stored here and a single worker takes it from there. A text is erased from the
queue as soon as its job is over. memora-clients opens the same file.
"""

import datetime
import logging
import os
import secrets
import sqlite3
import threading
import time

from .errors import MemoraError, Permanent, Transient, trace

log = logging.getLogger("osr-memora.jobs")
KEEP_SECONDS = 7 * 86400        # how long a finished job can be asked about
SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
  id TEXT PRIMARY KEY, workspace TEXT NOT NULL, kind TEXT NOT NULL, state TEXT NOT NULL, content TEXT, said_on TEXT,
  done_parts INTEGER NOT NULL DEFAULT 0, new INTEGER NOT NULL DEFAULT 0, updated INTEGER NOT NULL DEFAULT 0,
  known INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0, error TEXT,
  created REAL NOT NULL, due REAL NOT NULL, finished REAL);
CREATE INDEX IF NOT EXISTS jobs_due ON jobs (state, due);
CREATE TABLE IF NOT EXISTS workspaces (name TEXT PRIMARY KEY, memories INTEGER NOT NULL DEFAULT 0, changed REAL NOT NULL);
"""


class Jobs:
    def __init__(self, path, max_pending=100):
        self.max_pending = max_pending
        self.lock = threading.RLock()
        self.db = sqlite3.connect(path, timeout=30, isolation_level=None, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode = WAL")
        self.db.execute("PRAGMA synchronous = FULL")
        self.db.execute("PRAGMA secure_delete = ON")
        self.db.executescript(SCHEMA)

    def close(self):
        with self.lock:
            self.db.close()

    def run(self, sql, *values):
        with self.lock:
            return self.db.execute(sql, values).fetchall()

    def add(self, workspace, content, said_on):
        job, now = "job_" + secrets.token_hex(12), time.time()
        with self.lock:
            if self.pending(workspace) >= self.max_pending:
                raise MemoraError(429, "queue_full", "Too many texts are waiting to be remembered; try again later")
            self.run("INSERT INTO workspaces VALUES (?, 0, ?) ON CONFLICT DO NOTHING", workspace, now)
            self.run("INSERT INTO jobs (id, workspace, kind, state, content, said_on, created, due) VALUES (?, ?, 'remember', 'queued', ?, ?, ?, ?)",
                     job, workspace, content, said_on, now, now)
        return job

    def clear(self, workspace):
        """Forget WORKSPACE: what waits for it now, its memories next."""
        with self.lock:
            self.run("DELETE FROM jobs WHERE workspace = ? AND state != 'running'", workspace)
            self.run("INSERT INTO jobs (id, workspace, kind, state, created, due) VALUES (?, ?, 'clear', 'queued', ?, 0)",
                     "job_" + secrets.token_hex(12), workspace, time.time())

    def pending(self, workspace):
        return self.run("SELECT count(*) FROM jobs WHERE workspace = ? AND kind = 'remember' AND state IN ('queued', 'running')", workspace)[0][0]

    def get(self, workspace, job):
        rows = self.run("SELECT * FROM jobs WHERE id = ? AND workspace = ? AND kind = 'remember'", job, workspace)
        if not rows:
            raise MemoraError(404, "not_found", "No such job")
        row = rows[0]
        return {"job_id": row["id"], "state": row["state"], "new": row["new"], "updated": row["updated"],
                "already_known": row["known"], "error": row["error"]}

    def known(self, workspace):
        return bool(self.run("SELECT 1 FROM workspaces WHERE name = ?", workspace))

    def count(self, workspace, memories):
        self.run("UPDATE workspaces SET memories = ?, changed = ? WHERE name = ?", memories, time.time(), workspace)

    def workspaces(self):
        return self.run("SELECT * FROM workspaces ORDER BY name")


class Worker(threading.Thread):
    def __init__(self, jobs, engine, settings):
        super().__init__(name="worker", daemon=True)
        self.jobs, self.engine, self.settings = jobs, engine, settings
        self.wake, self.stopping = threading.Event(), threading.Event()
        jobs.run("UPDATE jobs SET state = 'queued' WHERE state = 'running'")

    def stop(self):
        self.stopping.set()
        self.wake.set()

    def run(self):
        while not self.stopping.is_set():
            try:
                busy = self.step()
            except Exception as exc:
                # SQLite or Chroma itself: end the service, so that systemd starts it afresh.
                log.critical("the worker failed\n%s", trace(exc))
                logging.shutdown()
                os._exit(1)
            if not busy:
                self.wake.wait(2)
                self.wake.clear()

    def step(self):
        """Do the next due job. False when there is none."""
        with self.jobs.lock:
            rows = self.jobs.run("SELECT * FROM jobs WHERE state = 'queued' AND due <= ? ORDER BY due, created LIMIT 1", time.time())
            if not rows:
                self.jobs.run("DELETE FROM jobs WHERE finished < ?", time.time() - KEEP_SECONDS)
                return False
            job = rows[0]
            self.jobs.run("UPDATE jobs SET state = 'running', attempts = attempts + 1 WHERE id = ?", job["id"])
        if job["kind"] == "clear":
            self.engine.drop(job["workspace"])
            with self.jobs.lock:
                # A text sent since the request counts as new.
                if not self.jobs.pending(job["workspace"]):
                    self.jobs.run("DELETE FROM workspaces WHERE name = ?", job["workspace"])
                else:
                    self.jobs.count(job["workspace"], 0)
                self.jobs.run("DELETE FROM jobs WHERE id = ?", job["id"])
            log.info("workspace=%s forgotten", job["workspace"])
            return True
        self.remember(job)
        return True

    def remember(self, job):
        from .engine import segments
        parts, attempts = segments(job["content"], self.settings.segment), job["attempts"] + 1
        try:
            for number in range(job["done_parts"], len(parts)):
                new, updated, known = self.engine.remember(job["workspace"], parts[number], job["said_on"])
                # One part at a time: a retry goes on where this one stops.
                self.jobs.run("UPDATE jobs SET done_parts = ?, new = new + ?, updated = updated + ?, known = known + ? WHERE id = ?",
                              number + 1, new, updated, known, job["id"])
        except Transient as exc:
            if attempts < self.settings.job_attempts:
                wait = min(self.settings.job_retry * 2 ** (attempts - 1), 3600)
                self.jobs.run("UPDATE jobs SET state = 'queued', due = ?, error = ? WHERE id = ?", time.time() + wait, str(exc), job["id"])
                log.warning("job=%s attempt=%d: %s; next try in %d s", job["id"], attempts, exc, wait)
            else:
                self.finish(job, "failed", str(exc))
        except Permanent as exc:
            self.finish(job, "failed", str(exc))
        except Exception as exc:
            log.error("job=%s failed\n%s", job["id"], trace(exc))
            self.finish(job, "failed", "internal error")
        else:
            self.finish(job, "succeeded", None)
        self.jobs.count(job["workspace"], self.engine.memory(job["workspace"]).count())

    def finish(self, job, state, error):
        self.jobs.run("UPDATE jobs SET state = ?, error = ?, content = NULL, finished = ? WHERE id = ?", state, error, time.time(), job["id"])
        log.info("job=%s workspace=%s state=%s%s", job["id"], job["workspace"], state, f" ({error})" if error else "")


def today():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%d %B, %Y")
