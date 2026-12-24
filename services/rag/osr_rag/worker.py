"""Ingestion worker: takes queued jobs, one at a time, and publishes documents.

A document's new version becomes searchable in one transaction, after its text,
chunks and embeddings are ready. Until then, and after any failure, the last
published version stays the searchable one.
"""

import hashlib
import json
import logging
import signal
import threading

import psycopg
from psycopg.types.json import Jsonb

from . import chunking, dates, extract, sources
from .auth import load_principal
from .config import Settings
from .core import Core, tombstone
from .db import new_id, now
from .embedding import literal
from .errors import Permanent, RagError, Transient, trace

log = logging.getLogger("osr-rag.worker")
MAX_ATTEMPTS = 4
BACKOFF = (30, 120, 600)
MAX_ERRORS = 20
LOCK = "osr-rag-worker"


def index_revision(collection):
    """What, besides the source's bytes, decides the chunks and vectors."""
    parts = [extract.PARSER_REVISION, chunking.CHUNKER_REVISION, collection["embedding_model"],
             collection["embedding_dimensions"], collection["chunk_target"], collection["chunk_max"],
             collection["chunk_overlap"]]
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()[:16]


class Ingest:
    """Publishes documents into one collection."""

    def __init__(self, core, tenant, collection_id):
        self.core, self.tenant = core, tenant
        with core.db.tx() as conn:
            self.collection = conn.execute("SELECT * FROM collections WHERE tenant_id = %s AND collection_id = %s",
                                           (tenant, collection_id)).fetchone()
        if self.collection is None:
            raise Permanent("the collection was deleted")
        if self.collection["embedding_model"] != core.embedder.model:
            # Vectors of two models in one collection would rank as noise.
            raise Permanent("the collection was indexed with another embedding model")
        self.revision = index_revision(self.collection)

    def current(self, conn, uri, lock=False):
        return conn.execute(
            "SELECT * FROM documents WHERE tenant_id = %s AND collection_id = %s AND source_uri = %s" + (" FOR UPDATE" if lock else ""),
            (self.tenant, self.collection["collection_id"], uri)).fetchone()

    def source_policy(self, conn, source_id):
        """Lock the source before its document so policy updates cannot race a sync."""
        if source_id is None:
            return None
        row = conn.execute("""SELECT access_groups FROM source_connections WHERE tenant_id = %s
            AND collection_id = %s AND source_id = %s FOR SHARE""",
            (self.tenant, self.collection["collection_id"], source_id)).fetchone()
        if row is None:
            raise Permanent("the source was deleted during indexing")
        return row["access_groups"]

    def index(self, title, text, markdown):
        c = self.collection
        chunks = chunking.chunk(text, markdown, c["chunk_target"], c["chunk_max"], c["chunk_overlap"])
        if not chunks:
            raise Permanent("the document has only headings")
        # The title and heading give a passage the context its text leaves out.
        vectors = self.core.embedder.documents(
            ["\n".join(filter(None, (title, chunk.section))) + "\n\n" + text[chunk.start:chunk.end] for chunk in chunks])
        return chunks, vectors

    def item(self, item, access_groups=None, source_id=None, title=None, retrieved_at=None, uploader=None):
        """Bring ITEM's document up to date: 'published' or 'unchanged'."""
        limit = self.core.settings.max_document
        if item.size > limit:
            raise Permanent("the file is over the document limit")
        data = item.read()
        if len(data) > limit:
            raise Permanent("the file is over the document limit")
        digest = hashlib.sha256(data).hexdigest()
        with self.core.db.tx() as conn:
            if source_id is not None:
                access_groups = self.source_policy(conn, source_id)
            old = self.current(conn, item.source_uri, lock=True)
            self._may_replace(uploader, old)
            live = old is not None and old["deleted_at"] is None
            if live and old["content_hash"] == digest and old["index_revision"] == self.revision and \
                    (title is None or title == old["title"]):
                created = dates.choose(item.created, (old["source_creation_date"], old["source_creation_date_type"]))
                old_modified = (old["source_modified_date"], old["source_modified_date_type"])
                embedded_modified = old_modified if old_modified[1] in (dates.DOCUMENT, dates.HTML) else (None, None)
                modified = dates.choose(item.modified, embedded_modified, item.fallback_modified, old_modified)
                conn.execute("""UPDATE documents SET last_verified_date = %s, access_groups = %s, title = %s,
                    source_creation_date = %s, source_creation_date_type = %s,
                    source_modified_date = %s, source_modified_date_type = %s, metadata = %s WHERE document_id = %s""",
                             (now(), old["access_groups"] if access_groups is None else access_groups, title or old["title"],
                              *created, *modified, Jsonb({**old["metadata"], **item.facts}), old["document_id"]))
                conn.execute("""UPDATE document_versions SET title = %s, source_creation_date = %s,
                    source_creation_date_type = %s, source_modified_date = %s, source_modified_date_type = %s,
                    metadata = %s WHERE version_id = %s""",
                    (title or old["title"], *created, *modified, Jsonb({**old["metadata"], **item.facts}),
                     old["current_version_id"]))
                return "unchanged"
        found = extract.extract(item.name, item.mime, data, self.core.settings.extract_timeout)
        created, created_type = dates.choose(item.created, (found.created, found.date_type))
        modified, modified_type = dates.choose(item.modified, (found.modified, found.date_type), item.fallback_modified)
        fields = {
            "source": item.source, "source_id": source_id, "path": item.path, "title": title or found.title,
            "retrieval_date": retrieved_at or now(), "source_creation_date": created, "source_creation_date_type": created_type,
            "source_modified_date": modified, "source_modified_date_type": modified_type,
            "metadata": {**found.facts, **item.facts}, "content_hash": digest}
        chunks, vectors = self.index(fields["title"], found.text, found.markdown)
        self.publish(item.source_uri, fields, access_groups, found.text, found.markdown, chunks, vectors, uploader)
        return "published"

    @staticmethod
    def _may_replace(uploader, old):
        """An upload may not overwrite a document its sender cannot see."""
        if uploader is None or old is None or old["deleted_at"] is not None:
            return
        if old["access_groups"] and not uploader.is_admin and not set(old["access_groups"]) & set(uploader.groups):
            raise Permanent("this source_uri is taken")

    def reindex(self, document_id):
        """Chunk and embed the stored text again; the source is not read."""
        with self.core.db.tx() as conn:
            row = conn.execute("""SELECT d.*, v.content, v.markdown FROM documents d JOIN document_versions v
                ON v.version_id = d.current_version_id WHERE d.document_id = %s AND d.deleted_at IS NULL""", (document_id,)).fetchone()
        if row is None or row["index_revision"] == self.revision:
            return "unchanged"
        chunks, vectors = self.index(row["title"], row["content"], row["markdown"])
        self.publish(row["source_uri"], row, None, row["content"], row["markdown"], chunks, vectors, expect=row["current_version_id"])
        return "published"

    def publish(self, uri, f, access_groups, text, markdown, chunks, vectors, uploader=None, expect=None):
        moment, version_id = now(), new_id("ver")
        with self.core.db.tx() as conn:
            if f.get("source_id") is not None:
                access_groups = self.source_policy(conn, f["source_id"])
            old = self.current(conn, uri, lock=True)
            self._may_replace(uploader, old)
            live = old is not None and old["deleted_at"] is None
            if expect is not None and (not live or old["current_version_id"] != expect):
                return                          # changed or deleted meanwhile; that version is newer
            if live and old["content_hash"] == f["content_hash"]:
                # The same bytes through a changed pipeline: OSR still has the
                # copy it obtained then; the source's dates may have moved.
                f = {**f, "retrieval_date": old["retrieval_date"]}
            if access_groups is None:
                access_groups = old["access_groups"] if live else []
            document_id = old["document_id"] if old else new_id("doc")
            version = old["version"] + 1 if old else 1
            values = {**{k: f[k] for k in (
                "source", "source_id", "path", "title", "retrieval_date", "source_creation_date", "source_modified_date",
                "source_creation_date_type", "source_modified_date_type", "content_hash")},
                "metadata": Jsonb(f["metadata"]), "access_groups": access_groups, "index_revision": self.revision,
                "ingestion_date": moment, "last_verified_date": moment, "version": version, "current_version_id": version_id,
                "deleted_at": None, "suppressed": False}
            if old:
                conn.execute("DELETE FROM chunks WHERE document_id = %s", (document_id,))
                conn.execute("""UPDATE document_versions SET superseded_at = coalesce(superseded_at, %s), content = NULL, sections = NULL
                    WHERE document_id = %s""", (moment, document_id))
                conn.execute("UPDATE documents SET " + ", ".join(f"{k} = %({k})s" for k in values) + " WHERE document_id = %(id)s",
                             {**values, "id": document_id})
            else:
                values = {"document_id": document_id, "tenant_id": self.tenant,
                          "collection_id": self.collection["collection_id"], "source_uri": uri, **values}
                conn.execute(f"INSERT INTO documents ({', '.join(values)}) VALUES ({', '.join(f'%({k})s' for k in values)})", values)
            conn.execute(
                """INSERT INTO document_versions (version_id, document_id, version, content_hash, index_revision, title, retrieval_date,
                     source_creation_date, source_modified_date, source_creation_date_type, source_modified_date_type,
                     ingestion_date, metadata, content, markdown, sections)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                (version_id, document_id, version, f["content_hash"], self.revision, f["title"], f["retrieval_date"],
                 f["source_creation_date"], f["source_modified_date"], f["source_creation_date_type"], f["source_modified_date_type"],
                 moment, Jsonb(f["metadata"]), text, markdown, Jsonb(chunking.sections(text, markdown))))
            with conn.cursor() as cursor:
                cursor.executemany(
                    """INSERT INTO chunks (chunk_id, tenant_id, collection_id, document_id, version_id, ordinal, section, char_start,
                         char_end, token_count, content, content_hash, embedding)
                       VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s::vector)""",
                    [(new_id("chk"), self.tenant, self.collection["collection_id"], document_id, version_id, i, c.section,
                      c.start, c.end, c.tokens, text[c.start:c.end],
                      hashlib.sha256(text[c.start:c.end].encode()).hexdigest(), literal(v))
                     for i, (c, v) in enumerate(zip(chunks, vectors, strict=True))])


class Worker:
    def __init__(self, core):
        self.core = core
        self.stop = threading.Event()

    # -- job kinds --------------------------------------------------------------
    def upload(self, job):
        request = job["request"]
        # The grants of now, not of when the job was queued.
        try:
            uploader = load_principal(self.core.db, job["tenant_id"], job["principal_id"])
            with self.core.db.tx() as conn:
                self.core._collection(conn, uploader, job["collection_id"], "write")
        except RagError as exc:
            raise Permanent("the uploader may no longer write to this collection") from exc
        data = bytes(job["payload"] or b"")
        name = request["filename"]
        item = sources.Item("upload", request["source_uri"], name, name, lambda: data, len(data), request["mime"])
        state = Ingest(self.core, job["tenant_id"], job["collection_id"]).item(
            item, request["access_groups"], title=request["title"], retrieved_at=request["retrieved_at"], uploader=uploader)
        with self.core.db.tx() as conn:
            row = conn.execute("SELECT document_id, version FROM documents WHERE tenant_id = %s AND collection_id = %s AND source_uri = %s",
                               (job["tenant_id"], job["collection_id"], request["source_uri"])).fetchone()
        return {"status": state, **(row or {})}

    def reindex(self, job):
        ingest = Ingest(self.core, job["tenant_id"], job["collection_id"])
        with self.core.db.tx() as conn:
            ids = [r["document_id"] for r in conn.execute(
                "SELECT document_id FROM documents WHERE tenant_id = %s AND collection_id = %s AND deleted_at IS NULL ORDER BY 1",
                (job["tenant_id"], job["collection_id"]))]
        return self._each(ids, ingest.reindex, str)

    def _each(self, things, action, label, counts=None):
        counts = counts or {"published": 0, "unchanged": 0, "failed": 0, "errors": []}
        for thing in things:
            if self.stop.is_set():
                raise Transient("the worker is stopping")
            try:
                counts[action(thing)] += 1
            except Permanent as exc:
                counts["failed"] += 1
                if len(counts["errors"]) < MAX_ERRORS:
                    counts["errors"].append(f"{label(thing)}: {exc}")
        return counts

    def sync(self, job):
        with self.core.db.tx() as conn:
            source = conn.execute("UPDATE source_connections SET last_attempt_at = %s WHERE source_id = %s RETURNING *",
                                  (now(), job["source_id"])).fetchone()
        if source is None:
            raise Permanent("the source was deleted")
        ingest = Ingest(self.core, job["tenant_id"], job["collection_id"])
        allowed = set(ingest.collection["mime_allowlist"])
        with self.core.db.tx() as conn:
            suppressed = {r["source_uri"] for r in conn.execute(
                "SELECT source_uri FROM documents WHERE source_id = %s AND suppressed", (source["source_id"],))}
        seen, skipped = set(), 0

        def usable():
            nonlocal skipped
            for item in sources.connect(source, self.core.settings).items():
                # Seen even when it cannot be read: it still exists, so its last
                # good version is not a deleted file's.
                if item.source_uri in seen:
                    continue
                seen.add(item.source_uri)
                if item.source_uri in suppressed or item.mime not in allowed:
                    skipped += 1
                    continue
                yield item

        counts = self._each(usable(), lambda item: ingest.item(item, source["access_groups"], source["source_id"]),
                            lambda item: item.path or item.source_uri)
        # Reached only when the whole source was listed.
        with self.core.db.tx() as conn:
            gone = [r["document_id"] for r in conn.execute(
                "SELECT document_id FROM documents WHERE source_id = %s AND deleted_at IS NULL AND NOT source_uri = ANY(%s)",
                (source["source_id"], list(seen)))]
            tombstone(conn, gone)
            conn.execute("UPDATE source_connections SET last_sync_at = %s, last_error = %s WHERE source_id = %s",
                         (now(), f"{counts['failed']} files could not be indexed" if counts["failed"] else None, source["source_id"]))
        return {**counts, "skipped": skipped, "deleted": len(gone)}

    # -- the queue ----------------------------------------------------------------
    def recover(self):
        """Jobs a stopped worker left running go back to the queue."""
        with self.core.db.tx() as conn:
            conn.execute("""UPDATE ingestion_jobs SET state = 'failed', finished_at = %s, payload = NULL,
                error = 'the worker stopped each time it ran this job' WHERE state = 'running' AND attempts >= %s""", (now(), MAX_ATTEMPTS))
            # A sync queued meanwhile replaces the interrupted one.
            conn.execute("""UPDATE ingestion_jobs j SET state = 'failed', finished_at = %s, error = 'replaced by a later sync'
                WHERE state = 'running' AND kind = 'sync' AND EXISTS (SELECT 1 FROM ingestion_jobs q
                  WHERE q.source_id = j.source_id AND q.kind = 'sync' AND q.state = 'queued')""", (now(),))
            conn.execute("UPDATE ingestion_jobs SET state = 'queued' WHERE state = 'running'")

    def schedule(self):
        """Queue a sync for every source whose interval has passed."""
        with self.core.db.tx() as conn:
            for row in conn.execute(
                    """SELECT * FROM source_connections s WHERE sync_interval_seconds IS NOT NULL
                       AND coalesce(last_attempt_at, 0) + sync_interval_seconds <= %s AND NOT EXISTS (
                         SELECT 1 FROM ingestion_jobs j WHERE j.source_id = s.source_id AND j.state IN ('queued', 'running'))""",
                    (now(),)).fetchall():
                conn.execute(
                    """INSERT INTO ingestion_jobs (job_id, tenant_id, collection_id, principal_id, kind, source_id, request_hash,
                         run_after, created_at) VALUES (%s, %s, %s, 'scheduler', 'sync', %s, 'sync', %s, %s) ON CONFLICT DO NOTHING""",
                    (new_id("job"), row["tenant_id"], row["collection_id"], row["source_id"], now(), now()))

    def claim(self):
        with self.core.db.tx() as conn:
            return conn.execute(
                """UPDATE ingestion_jobs SET state = 'running', attempts = attempts + 1, started_at = %s WHERE job_id = (
                     SELECT job_id FROM ingestion_jobs WHERE state = 'queued' AND run_after <= %s
                     ORDER BY run_after, created_at FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING *""", (now(), now())).fetchone()

    def finish(self, job, state, result=None, error=None):
        with self.core.db.tx() as conn:
            conn.execute("UPDATE ingestion_jobs SET state = %s, result = %s, error = %s, finished_at = %s, payload = NULL WHERE job_id = %s",
                         (state, Jsonb(result) if result else None, error, now(), job["job_id"]))
            if job["kind"] == "sync" and error:
                conn.execute("UPDATE source_connections SET last_error = %s WHERE source_id = %s", (error, job["source_id"]))
        log.info("job=%s kind=%s collection=%s state=%s attempt=%d", job["job_id"], job["kind"], job["collection_id"], state, job["attempts"])

    def retry(self, job, error):
        """Queue JOB again after a wait, unless a newer sync already waits."""
        try:
            with self.core.db.tx() as conn:
                conn.execute("UPDATE ingestion_jobs SET state = 'queued', run_after = %s, error = %s WHERE job_id = %s",
                             (now() + BACKOFF[min(job["attempts"], len(BACKOFF)) - 1], error, job["job_id"]))
        except psycopg.errors.UniqueViolation:
            self.finish(job, "failed", error="replaced by a later sync")

    def run_one(self):
        job = self.claim()
        if job is None:
            return False
        try:
            self.finish(job, "succeeded", getattr(self, job["kind"])(job))
        except Transient as exc:
            if self.stop.is_set():
                return True                     # recover() queues it at the next start
            if job["attempts"] < MAX_ATTEMPTS:
                log.warning("job=%s retry: %s", job["job_id"], exc)
                self.retry(job, str(exc))
            else:
                self.finish(job, "failed", error=str(exc))
        except Permanent as exc:
            self.finish(job, "failed", error=str(exc))
        except psycopg.OperationalError:
            raise
        except Exception as exc:                # one bad document must not stop the queue
            log.error("job=%s failed\n%s", job["job_id"], trace(exc))
            self.finish(job, "failed", error=f"internal error ({type(exc).__name__})")
        return True

    def run(self):
        """Until stopped. A session lock keeps a second worker out."""
        with psycopg.connect(self.core.settings.database, autocommit=True) as guard:
            if not guard.execute("SELECT pg_try_advisory_lock(hashtext(%s))", (LOCK,)).fetchone()[0]:
                raise SystemExit("another worker holds the queue")
            self.recover()
            while not self.stop.is_set():
                guard.execute("SELECT 1")       # lost with its lock: stop, and let systemd restart
                self.schedule()
                if not self.run_one():
                    self.stop.wait(self.core.settings.worker_poll)


def main():
    logging.basicConfig(level="INFO", format="%(levelname)s %(name)s: %(message)s")
    core = Core(Settings())
    core.db.open()
    worker = Worker(core)
    for name in (signal.SIGTERM, signal.SIGINT):
        signal.signal(name, lambda *_: worker.stop.set())
    log.info("ready")
    worker.run()


if __name__ == "__main__":
    main()
