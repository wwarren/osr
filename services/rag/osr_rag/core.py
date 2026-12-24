"""Application services shared by REST and MCP: authorization, search, documents.

Every read is scoped the same way: the principal's tenant, then the collection
ACL, then the document's access groups, all in SQL and before any ranking.
"""

import hashlib
import json
import math
import re
from urllib.parse import quote

import psycopg
from psycopg.types.json import Jsonb

from . import sources
from .auth import GROUP_RE, NAME_RE, USER_GROUP, USER_PREFIX, Principal
from .chunking import truncate_tokens
from .config import VECTOR_DIMENSIONS
from .db import Database, audit, new_id, now
from .embedding import Embedder, literal
from .errors import Permanent, RagError, Transient, bad_request, not_found
from .extract import MIME_TYPES, mime_of, one_line

RANKS = {"read": 1, "write": 2, "admin": 3}
COLLECTION_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,62}")
CANDIDATES, RRF_K, DEFAULT_TOP_K = 30, 60, 8
MAX_QUERY = 4000
# Up to this many chunks a collection is searched exactly (about 0.2 s at 1024
# dimensions). An HNSW scan filters after it walks the graph, which suits only
# a collection that is a large part of the table.
EXACT_LIMIT = 20000
FRESH_SECONDS = 180 * 86400
DATE_FILTERS = {
    "source_modified": "d.source_modified_date", "source_creation": "d.source_creation_date",
    "retrieved": "d.retrieval_date", "last_verified": "d.last_verified_date",
}
# {bypass}: only the tenant's administrator sees past access_groups.
VISIBLE = "(%(bypass)s OR cardinality({t}.access_groups) = 0 OR {t}.access_groups && %(groups)s::text[])"
DOCUMENT_FIELDS = (
    "document_id", "tenant_id", "collection_id", "source", "source_uri", "path", "title", "retrieval_date",
    "source_creation_date", "source_modified_date", "ingestion_date", "last_verified_date",
    "source_creation_date_type", "source_modified_date_type", "access_groups", "metadata")
DOCUMENT_COLUMNS = ", ".join("d." + name for name in DOCUMENT_FIELDS) + ", d.version"


def document_metadata(row):
    return {name: row[name] for name in DOCUMENT_FIELDS}


def citation(row, section=None, chunk_id=None):
    return {"source_uri": row["source_uri"], "path": row["path"], "section": section,
            "version": row["version"], "chunk_id": chunk_id}


# -- request checks -----------------------------------------------------------
def only(body, *names):
    if not isinstance(body, dict):
        raise bad_request("The body must be a JSON object")
    extra = sorted(set(body) - set(names))
    if extra:
        # tenant_id and principal land here: a caller cannot choose either.
        raise bad_request(f"Unknown field: {one_line(extra[0], 60)}")


def text(value, name, limit, required=True):
    if value is None and not required:
        return None
    if not isinstance(value, str) or (required and not value.strip()) or len(value) > limit:
        raise bad_request(f"{name} must be text of at most {limit} characters")
    if "\0" in value or any("\ud800" <= c <= "\udfff" for c in value):
        raise bad_request(f"{name} has characters that cannot be stored")
    return value


def integer(value, name, low, high):
    if type(value) is not int or not low <= value <= high:
        raise bad_request(f"{name} must be a whole number from {low} to {high}")
    return value


def names(value, name, pattern, limit=50):
    if not isinstance(value, list) or len(value) > limit or \
            not all(isinstance(v, str) and pattern.fullmatch(v) for v in value):
        raise bad_request(f"{name} must be a list of up to {limit} valid names")
    return sorted(set(value))


class Core:
    def __init__(self, settings, db=None, embedder=None):
        self.settings = settings
        self.db = db or Database(settings.database, settings.max_connections)
        self.embedder = embedder or Embedder(settings)

    # -- authorization --------------------------------------------------------
    def _scope(self, principal):
        return {"tenant": principal.tenant, "principal": principal.id, "groups": list(principal.groups),
                "bypass": principal.is_admin}

    def ensure_user_scope(self, tenant, principal_id):
        """Provision an Open WebUI user's private collection without broad grants."""
        if not re.fullmatch(USER_PREFIX + r"[0-9a-f]{32}", principal_id or ""):
            raise RagError(400, "invalid_user", "Invalid per-user principal")
        s = self.settings
        with self.db.tx() as conn:
            conn.execute("INSERT INTO principals (tenant_id, principal_id, created_at) VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                         (tenant, principal_id, now()))
            principal = conn.execute("SELECT is_admin, disabled FROM principals WHERE tenant_id = %s AND principal_id = %s FOR UPDATE",
                                     (tenant, principal_id)).fetchone()
            if principal["is_admin"] or principal["disabled"]:
                raise RagError(403, "forbidden", "This user is disabled or has conflicting rights")
            conn.execute("INSERT INTO principal_groups VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                         (tenant, principal_id, USER_GROUP))
            conn.execute("""INSERT INTO collections (tenant_id, collection_id, description, embedding_model, embedding_dimensions,
                         chunk_target, chunk_max, chunk_overlap, mime_allowlist, max_top_k, freshness_weight, created_at)
                       VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, 20, 0, %s) ON CONFLICT DO NOTHING""",
                         (tenant, principal_id, "Private Open WebUI documents", self.embedder.model, VECTOR_DIMENSIONS,
                          s.chunk_target, s.chunk_max, s.chunk_overlap, list(MIME_TYPES), now()))
            conn.execute("""INSERT INTO collection_acl VALUES (%s, %s, 'principal', %s, 'write')
                         ON CONFLICT (tenant_id, collection_id, grantee_type, grantee) DO UPDATE SET permission = 'write'""",
                         (tenant, principal_id, principal_id))
            acl = conn.execute("SELECT grantee_type, grantee, permission FROM collection_acl WHERE tenant_id = %s AND collection_id = %s",
                               (tenant, principal_id)).fetchall()
            if len(acl) != 1 or any(acl[0][key] != value for key, value in
                                    (("grantee_type", "principal"), ("grantee", principal_id), ("permission", "write"))):
                raise RagError(403, "forbidden", "The private collection has conflicting grants")

    def _first_document_call(self, principal, collection_id):
        """An administrator may reach a user's private collection before that
        user has used RAG: make it on the first document call. A removed user
        stays removed (ensure_user_scope refuses)."""
        if principal.is_admin and isinstance(collection_id, str) and \
                re.fullmatch(USER_PREFIX + r"[0-9a-f]{32}", collection_id):
            self.ensure_user_scope(principal.tenant, collection_id)

    @staticmethod
    def _own(principal):
        """PRINCIPAL with no rights but the user's own, whatever its row says."""
        if not principal.id.startswith(USER_PREFIX):
            raise RagError(403, "forbidden", "Only a signed-in Open WebUI user can add documents")
        return Principal(principal.tenant, principal.id, False, (), principal.request_id)

    def _own_source_uri(self, owner, legacy, current, digest):
        """Keep an existing short-hash upload only when its full hash matches."""
        with self.db.tx() as conn:
            old = conn.execute(
                """SELECT content_hash FROM documents WHERE tenant_id = %s AND collection_id = %s
                   AND source_uri = %s AND deleted_at IS NULL""",
                (owner.tenant, owner.id, legacy)).fetchone()
        return legacy if old is not None and old["content_hash"] == digest else current

    def add_own_file(self, principal, filename, data):
        """A file the signed-in user saves into their own collection.

        It only ever adds, as add_own_document does: the source URI carries the
        content's hash, so another file of the same name is another document.
        """
        owner = self._own(principal)
        name = text(filename, "filename", 300)
        # Names from phones and Macs carry spaces that are not "printable".
        name = one_line("".join(c if c.isprintable() else " " for c in name))
        if not name or "/" in name or "\\" in name or name in (".", ".."):
            raise bad_request("filename must be a plain file name")
        if mime_of(name) is None:
            raise RagError(415, "unsupported_type", "This kind of file cannot be read; PDF, .docx, text and Markdown can")
        digest = hashlib.sha256(data).hexdigest()
        suffix = re.sub(r"[\s@%]", lambda m: quote(m[0], safe=""), name)
        uri = self._own_source_uri(owner, f"upload://{digest[:8]}/{suffix}", f"upload://{digest}/{suffix}", digest)
        return self.upload(owner, {"collection_id": owner.id, "filename": name, "title": name[:300], "source_uri": uri[:2000]}, data)

    def own_job(self, principal, job_id):
        """The state of a job in the signed-in user's own collection."""
        return self.get_job(self._own(principal), job_id)

    def add_own_document(self, principal, title, content):
        """knowledge_add_document: a note in the signed-in user's own collection.

        It only ever adds: the file name carries the content's hash, so another
        text under the same title becomes another document.
        """
        owner = self._own(principal)
        title = one_line(text(title, "title", 200))
        data = text(content, "content", self.settings.max_document).encode()
        slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:60] or "note"
        digest = hashlib.sha256(data).hexdigest()
        legacy = f"{slug}-{digest[:8]}.md"
        uri = self._own_source_uri(owner, f"upload://{legacy}", f"upload://{slug}-{digest}.md", digest)
        filename = uri.removeprefix("upload://")
        return self.upload(owner, {"collection_id": owner.id, "filename": filename, "title": title,
                                   "mime_type": "text/markdown"}, data)

    def _collections(self, conn, principal):
        """collection_id -> its row with the caller's permission."""
        rows = conn.execute(
            """SELECT c.*, CASE WHEN %(bypass)s THEN 3 ELSE max(CASE a.permission
                 WHEN 'admin' THEN 3 WHEN 'write' THEN 2 WHEN 'read' THEN 1 END) END AS rank
               FROM collections c LEFT JOIN collection_acl a ON a.tenant_id = c.tenant_id
                 AND a.collection_id = c.collection_id
                 AND ((a.grantee_type = 'principal' AND a.grantee = %(principal)s)
                   OR (a.grantee_type = 'group' AND a.grantee = ANY(%(groups)s::text[])))
               WHERE c.tenant_id = %(tenant)s
               GROUP BY c.tenant_id, c.collection_id ORDER BY c.collection_id""", self._scope(principal)).fetchall()
        return {row["collection_id"]: row for row in rows if row["rank"]}

    def _collection(self, conn, principal, collection_id, permission="read"):
        row = self._collections(conn, principal).get(collection_id) if isinstance(collection_id, str) else None
        if row is None:
            raise not_found("collection")
        if row["rank"] < RANKS[permission]:
            raise RagError(403, "forbidden", f"This needs {permission} permission on the collection")
        return row

    @staticmethod
    def _admin(principal):
        if not principal.is_admin:
            raise RagError(403, "forbidden", "This needs an administrator key")

    # -- collections ----------------------------------------------------------
    @staticmethod
    def _collection_out(row):
        permission = {v: k for k, v in RANKS.items()}[row["rank"]]
        return {**{k: v for k, v in row.items() if k != "rank"}, "permission": permission}

    def list_collections(self, principal):
        with self.db.tx() as conn:
            return [self._collection_out(row) for row in self._collections(conn, principal).values()]

    def get_collection(self, principal, collection_id):
        with self.db.tx() as conn:
            row = self._collection(conn, principal, collection_id)
            out = self._collection_out(row)
            if row["rank"] == RANKS["admin"]:
                out["acl"] = conn.execute(
                    "SELECT grantee_type, grantee, permission FROM collection_acl WHERE tenant_id = %s AND collection_id = %s"
                    " ORDER BY 1, 2", (principal.tenant, collection_id)).fetchall()
            return out

    def _collection_settings(self, body):
        out = {}
        if "description" in body:
            out["description"] = one_line(text(body["description"], "description", 1000, False), 1000)
        if "mime_allowlist" in body:
            value = body["mime_allowlist"]
            if not isinstance(value, list) or not value or not set(map(str, value)) <= set(MIME_TYPES):
                raise bad_request("mime_allowlist takes one or more of: " + ", ".join(MIME_TYPES))
            out["mime_allowlist"] = sorted(set(value))
        if "max_top_k" in body:
            out["max_top_k"] = integer(body["max_top_k"], "max_top_k", 1, 50)
        if "freshness_weight" in body:
            weight = body["freshness_weight"]
            if isinstance(weight, bool) or not isinstance(weight, (int, float)) or not 0 <= weight <= 1:
                raise bad_request("freshness_weight must be from 0 (off) to 1")
            out["freshness_weight"] = weight
        return out

    def _set_acl(self, conn, principal, collection_id, acl):
        if not isinstance(acl, list) or len(acl) > 500:
            raise bad_request("acl must be a list")
        rows = {}
        for entry in acl:
            only(entry, "grantee_type", "grantee", "permission")
            kind, grantee = entry.get("grantee_type"), entry.get("grantee")
            pattern = {"principal": NAME_RE, "group": GROUP_RE}.get(kind) if isinstance(kind, str) else None
            if pattern is None or not isinstance(grantee, str) or not pattern.fullmatch(grantee) or \
                    entry.get("permission") not in tuple(RANKS):
                raise bad_request("acl entries have grantee_type (principal, group), grantee and permission (read, write, admin)")
            rows[kind, grantee] = entry["permission"]
        conn.execute("DELETE FROM collection_acl WHERE tenant_id = %s AND collection_id = %s", (principal.tenant, collection_id))
        for (kind, grantee), permission in rows.items():
            conn.execute("INSERT INTO collection_acl VALUES (%s, %s, %s, %s, %s)",
                         (principal.tenant, collection_id, kind, grantee, permission))

    def create_collection(self, principal, body):
        self._admin(principal)
        only(body, "collection_id", "description", "mime_allowlist", "max_top_k", "freshness_weight", "acl")
        collection_id = body.get("collection_id")
        if not isinstance(collection_id, str) or not COLLECTION_RE.fullmatch(collection_id):
            raise bad_request("collection_id is 1-63 characters: a-z, 0-9, dot, _ or -")
        if collection_id.startswith(USER_PREFIX):
            raise bad_request("This collection ID is reserved for Open WebUI users")
        values = {"description": "", "mime_allowlist": list(MIME_TYPES), "max_top_k": 20, "freshness_weight": 0,
                  **self._collection_settings(body)}
        s = self.settings
        with self.db.tx() as conn:
            made = conn.execute(
                """INSERT INTO collections (tenant_id, collection_id, description, embedding_model, embedding_dimensions,
                     chunk_target, chunk_max, chunk_overlap, mime_allowlist, max_top_k, freshness_weight, created_at)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s) ON CONFLICT DO NOTHING RETURNING 1""",
                (principal.tenant, collection_id, values["description"], self.embedder.model, VECTOR_DIMENSIONS,
                 s.chunk_target, s.chunk_max, s.chunk_overlap, values["mime_allowlist"], values["max_top_k"],
                 values["freshness_weight"], now())).fetchone()
            if not made:
                raise RagError(409, "conflict", "A collection with this ID exists")
            if "acl" in body:
                self._set_acl(conn, principal, collection_id, body["acl"])
            audit(conn, principal, "collection.create", collection_id)
        return self.get_collection(principal, collection_id)

    def update_collection(self, principal, collection_id, body):
        only(body, "description", "mime_allowlist", "max_top_k", "freshness_weight", "acl")
        if collection_id.startswith(USER_PREFIX) and "acl" in body:
            raise bad_request("Private collection grants cannot be changed")
        values = self._collection_settings(body)
        with self.db.tx() as conn:
            self._collection(conn, principal, collection_id, "admin")
            for name, value in values.items():      # names come from _collection_settings
                conn.execute(f"UPDATE collections SET {name} = %s WHERE tenant_id = %s AND collection_id = %s",
                             (value, principal.tenant, collection_id))
            if "acl" in body:
                self._set_acl(conn, principal, collection_id, body["acl"])
            audit(conn, principal, "collection.update", collection_id, fields=sorted(body))
        # The change may have taken the caller's own access away.
        with self.db.tx() as conn:
            row = self._collections(conn, principal).get(collection_id)
        return self._collection_out(row) if row else {"collection_id": collection_id, "permission": None}

    def delete_collection(self, principal, collection_id):
        with self.db.tx() as conn:
            self._collection(conn, principal, collection_id, "admin")
            conn.execute("DELETE FROM collections WHERE tenant_id = %s AND collection_id = %s", (principal.tenant, collection_id))
            audit(conn, principal, "collection.delete", collection_id)
        return {"deleted": collection_id}

    # -- documents ------------------------------------------------------------
    def list_documents(self, principal, collection_id, limit=50, cursor=None):
        limit = integer(limit, "limit", 1, 200)
        self._first_document_call(principal, collection_id)
        with self.db.tx() as conn:
            self._collection(conn, principal, collection_id)
            rows = conn.execute(
                f"""SELECT {DOCUMENT_COLUMNS} FROM documents d WHERE d.tenant_id = %(tenant)s
                    AND d.collection_id = %(collection)s AND d.deleted_at IS NULL AND {VISIBLE.format(t="d")}
                    AND d.document_id > %(cursor)s ORDER BY d.document_id LIMIT %(limit)s""",
                {**self._scope(principal), "collection": collection_id, "cursor": text(cursor or "", "cursor", 100, False),
                 "limit": limit + 1}).fetchall()
        more = len(rows) > limit
        rows = rows[:limit]
        return {"documents": [{**document_metadata(r), "version": r["version"]} for r in rows],
                "next_cursor": rows[-1]["document_id"] if more else None}

    def _document(self, conn, principal, document_id, permission="read"):
        row = conn.execute(
            f"""SELECT {DOCUMENT_COLUMNS}, d.current_version_id FROM documents d WHERE d.tenant_id = %(tenant)s
                AND d.document_id = %(id)s AND d.collection_id = ANY(%(collections)s) AND d.deleted_at IS NULL
                AND {VISIBLE.format(t="d")}""",
            {**self._scope(principal), "id": text(document_id, "document_id", 100),
             "collections": list(self._collections(conn, principal))}).fetchone()
        if row is None:
            raise not_found("document")
        self._collection(conn, principal, row["collection_id"], permission)
        return row

    def get_document(self, principal, document_id, section=None, offset=0):
        """The document's text, at most the context budget at a time."""
        offset = integer(offset, "offset", 0, 2 ** 31)
        section = text(section, "section", 1300, False)
        with self.db.tx() as conn:
            row = self._document(conn, principal, document_id)
            version = conn.execute("SELECT content, sections FROM document_versions WHERE version_id = %s",
                                   (row["current_version_id"],)).fetchone()
        content, found = version["content"] or "", version["sections"] or []
        start, end = 0, len(content)
        if section:
            spans = [s for s in found if s["section"] == section] or \
                    [s for s in found if s["section"].rsplit(" > ", 1)[-1].lower() == section.lower()]
            if not spans:
                raise not_found("section")
            section, start = spans[0]["section"], spans[0]["start"]
            # A heading's text includes the headings below it.
            end = max(s["end"] for s in found if s["start"] >= start and
                      (s is spans[0] or s["section"].startswith(section + " > ")))
        body = truncate_tokens(content[start + offset:end], self.settings.context_tokens)
        after = offset + len(body)
        return {"document_metadata": document_metadata(row), "version": row["version"], "section": section,
                "content": body, "next_offset": after if start + after < end and body else None,
                "sections": list(dict.fromkeys(s["section"] for s in found))[:200],
                "citation": citation(row, section)}

    def delete_document(self, principal, document_id):
        with self.db.tx() as conn:
            row = self._document(conn, principal, document_id, "write")
            tombstone(conn, [document_id], suppressed=True)
            audit(conn, principal, "document.delete", row["collection_id"], document_id)
        return {"deleted": document_id}

    # -- jobs and sources -----------------------------------------------------
    def _enqueue(self, conn, principal, collection_id, kind, request, digest, key=None, payload=None, source_id=None):
        """(job row, created): the job of an earlier request with the same key, or a new one."""
        if key is not None:
            text(key, "Idempotency-Key", 200)
        row = conn.execute(
            """INSERT INTO ingestion_jobs (job_id, tenant_id, collection_id, principal_id, kind, source_id, request,
                 request_hash, idempotency_key, payload, run_after, created_at)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s) ON CONFLICT DO NOTHING RETURNING *""",
            (new_id("job"), principal.tenant, collection_id, principal.id, kind, source_id, Jsonb(request), digest, key,
             payload, now(), now())).fetchone()
        if row:
            audit(conn, principal, f"job.{kind}", collection_id, row["job_id"])
            return row, True
        if key is not None:
            row = conn.execute("SELECT * FROM ingestion_jobs WHERE tenant_id = %s AND principal_id = %s AND idempotency_key = %s",
                               (principal.tenant, principal.id, key)).fetchone()
            if row and (row["request_hash"] != digest or row["collection_id"] != collection_id):
                raise RagError(409, "conflict", "This Idempotency-Key was used for another request")
        if not row:
            row = conn.execute("SELECT * FROM ingestion_jobs WHERE source_id = %s AND kind = 'sync' AND state = 'queued'",
                               (source_id,)).fetchone()
        if not row:
            raise RagError(409, "conflict", "The job could not be queued; try again")
        return row, False

    @staticmethod
    def _job_out(row):
        return {k: row[k] for k in ("job_id", "collection_id", "kind", "source_id", "state", "attempts", "created_at",
                                    "started_at", "finished_at", "result", "error")}

    def upload(self, principal, meta, data, key=None):
        only(meta, "collection_id", "filename", "title", "source_uri", "access_groups", "mime_type")
        filename = one_line(text(meta.get("filename"), "filename", 300))
        if not filename.isprintable() or filename.startswith("/") or ".." in filename.split("/"):
            raise bad_request("filename must be a plain or relative file name")
        mime = meta.get("mime_type") or mime_of(filename)
        if not data:
            raise bad_request("The document is empty")
        if len(data) > self.settings.max_document:
            raise RagError(413, "too_large", "The document is over the size limit")
        title = one_line(text(meta.get("title"), "title", 300, False)) or None
        uri = text(meta.get("source_uri"), "source_uri", 2000, False)
        if uri and not re.fullmatch(r"upload://[^\s@\x00-\x1f\x7f]+", uri):
            raise bad_request("source_uri must start with upload:// and carry no credentials")
        groups = meta.get("access_groups")
        groups = names(groups, "access_groups", GROUP_RE) if groups is not None else None
        self._first_document_call(principal, meta.get("collection_id"))
        with self.db.tx() as conn:
            row = self._collection(conn, principal, meta.get("collection_id"), "write")
            if mime not in row["mime_allowlist"]:
                raise RagError(415, "unsupported_type", "This collection does not take this kind of file")
            request = {"filename": filename, "title": title, "mime": mime, "access_groups": groups,
                       "source_uri": uri or f"upload://{filename}", "retrieved_at": now()}
            digest = hashlib.sha256(json.dumps({**request, "retrieved_at": 0}, sort_keys=True).encode() + data).hexdigest()
            job, _ = self._enqueue(conn, principal, row["collection_id"], "upload", request, digest, key, data)
        return self._job_out(job)

    def create_job(self, principal, body, key=None):
        only(body, "kind", "source_id", "collection_id")
        if body.get("kind") == "sync" and "collection_id" not in body:
            return self.sync_source(principal, body.get("source_id"), key)
        if body.get("kind") != "reindex" or "source_id" in body:
            raise bad_request("A job is {kind: sync, source_id} or {kind: reindex, collection_id}")
        with self.db.tx() as conn:
            row = self._collection(conn, principal, body.get("collection_id"), "admin")
            job, _ = self._enqueue(conn, principal, row["collection_id"], "reindex", {}, "reindex", key)
        return self._job_out(job)

    def get_job(self, principal, job_id):
        with self.db.tx() as conn:
            row = conn.execute("SELECT * FROM ingestion_jobs WHERE tenant_id = %s AND job_id = %s",
                               (principal.tenant, text(job_id, "job_id", 100))).fetchone()
            mine = self._collections(conn, principal)
        # The result names files, so it is for whoever asked and for administrators.
        if row is None or row["collection_id"] not in mine or \
                (row["principal_id"] != principal.id and mine[row["collection_id"]]["rank"] < RANKS["admin"]):
            raise not_found("job")
        return self._job_out(row)

    def create_source(self, principal, body):
        """Register a connector, or change the one with the same name."""
        self._admin(principal)
        only(body, "collection_id", "name", "kind", "uri", "branch", "include_globs", "credential", "access_groups",
             "sync_interval_seconds")
        name, kind = body.get("name"), body.get("kind")
        if not isinstance(name, str) or not sources.NAME_RE.fullmatch(name):
            raise bad_request("name is 1-63 characters: a-z, 0-9, dot, _ or -")
        try:
            uri, branch = sources.check_source(kind, text(body.get("uri"), "uri", 2000), text(body.get("branch"), "branch", 200, False),
                                               self.settings)
        except ValueError as exc:
            raise bad_request(str(exc)) from None
        globs = body.get("include_globs", [])
        if not isinstance(globs, list) or len(globs) > 50 or not all(isinstance(g, str) and 0 < len(g) <= 200 for g in globs):
            raise bad_request("include_globs must be a list of up to 50 patterns")
        credential = body.get("credential")
        if credential is not None and (kind not in ("git", "gitea") or not isinstance(credential, str) or
                                       not sources.NAME_RE.fullmatch(credential)):
            raise bad_request("credential names a file in /etc/osr-rag/credentials, for git sources")
        groups = names(body.get("access_groups", []), "access_groups", GROUP_RE)
        self._first_document_call(principal, body.get("collection_id"))
        interval = body.get("sync_interval_seconds")
        if interval is not None:
            integer(interval, "sync_interval_seconds", 300, 31536000)
        with self.db.tx() as conn:
            self._collection(conn, principal, body.get("collection_id"), "admin")
            old = conn.execute("SELECT * FROM source_connections WHERE tenant_id = %s AND name = %s FOR UPDATE",
                               (principal.tenant, name)).fetchone()
            if old and (old["collection_id"], old["kind"]) != (body["collection_id"], kind):
                raise RagError(409, "conflict", "A source with this name has another collection or kind")
            row = conn.execute(
                """INSERT INTO source_connections (source_id, tenant_id, collection_id, name, kind, uri, branch, include_globs,
                     credential, access_groups, sync_interval_seconds, created_at)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                   ON CONFLICT (tenant_id, name) DO UPDATE SET uri = excluded.uri, branch = excluded.branch,
                     include_globs = excluded.include_globs, credential = excluded.credential,
                     access_groups = excluded.access_groups, sync_interval_seconds = excluded.sync_interval_seconds
                   RETURNING *""",
                (new_id("src"), principal.tenant, body["collection_id"], name, kind, uri, branch, globs, credential, groups,
                 interval, now())).fetchone()
            if old:
                # A tighter policy holds now, not after the next sync.
                conn.execute("UPDATE documents SET access_groups = %s WHERE source_id = %s", (groups, row["source_id"]))
            audit(conn, principal, "source.update" if old else "source.create", body["collection_id"], row["source_id"])
        return {k: v for k, v in row.items() if k != "tenant_id"}

    def delete_source(self, principal, source_id):
        self._admin(principal)
        with self.db.tx() as conn:
            row = self._source(conn, principal, source_id)
            ids = [r["document_id"] for r in conn.execute(
                "UPDATE documents SET source_id = NULL WHERE source_id = %s RETURNING document_id", (source_id,)).fetchall()]
            tombstone(conn, ids)
            conn.execute("DELETE FROM source_connections WHERE source_id = %s", (source_id,))
            audit(conn, principal, "source.delete", row["collection_id"], source_id, documents=len(ids))
        return {"deleted": source_id}

    @staticmethod
    def _source(conn, principal, source_id):
        row = conn.execute("SELECT * FROM source_connections WHERE tenant_id = %s AND source_id = %s",
                           (principal.tenant, text(source_id, "source_id", 100))).fetchone()
        if row is None:
            raise not_found("source")
        return row

    def sync_source(self, principal, source_id, key=None):
        self._admin(principal)
        with self.db.tx() as conn:
            row = self._source(conn, principal, source_id)
            job, _ = self._enqueue(conn, principal, row["collection_id"], "sync", {}, "sync:" + source_id, key, source_id=source_id)
        return self._job_out(job)

    def list_sources(self, principal, collection_id):
        with self.db.tx() as conn:
            self._collection(conn, principal, collection_id)
            # Uploads have no connection. Counts cover only what the caller may
            # read; addresses, credentials and errors are the administrator's.
            return conn.execute(
                f"""SELECT s.source_id, s.name, s.kind, s.branch, s.last_sync_at,
                      (SELECT count(*) FROM documents d WHERE d.source_id = s.source_id AND d.deleted_at IS NULL
                        AND {VISIBLE.format(t="d")}) AS documents
                    FROM source_connections s WHERE s.tenant_id = %(tenant)s AND s.collection_id = %(collection)s
                      AND {VISIBLE.format(t="s")} ORDER BY s.name""",
                {**self._scope(principal), "collection": collection_id}).fetchall()

    # -- search ---------------------------------------------------------------
    @staticmethod
    def _filters(filters):
        """SQL and parameters for a request's filters."""
        only(filters, *(f"{n}_{side}" for n in DATE_FILTERS for side in ("after", "before")),
             "include_unknown_dates", "source", "path_prefix")
        unknown = filters.get("include_unknown_dates", False)
        if type(unknown) is not bool:
            raise bad_request("include_unknown_dates must be true or false")
        clauses, params = [], {}
        for name, column in DATE_FILTERS.items():
            for side, operator in (("after", ">="), ("before", "<")):
                key = f"{name}_{side}"
                if key in filters:
                    params[key] = integer(filters[key], key, -2 ** 62, 2 ** 62)
                    # A comparison with NULL is not true, so unknown dates drop out.
                    clauses.append(f"({column} {operator} %({key})s" + (f" OR {column} IS NULL)" if unknown else ")"))
        if "source" in filters:
            params["source"] = text(filters["source"], "source", 20)
            clauses.append("d.source = %(source)s")
        if "path_prefix" in filters:
            params["path_prefix"] = text(filters["path_prefix"], "path_prefix", 1000)
            clauses.append("starts_with(d.path, %(path_prefix)s)")
        return "".join(" AND " + c for c in clauses), params

    @staticmethod
    def _near(conn, columns, base, scope, indexed):
        """The nearest chunks, through the HNSW index or exactly."""
        if not indexed:
            # "+ 0" keeps the planner off the index.
            return conn.execute(f"SELECT {columns} {base} ORDER BY (c.embedding <=> %(vector)s::vector) + 0 LIMIT %(limit)s", scope).fetchall()
        # Keep walking the graph until enough authorized rows are found. The
        # planner underrates the cost of reading vectors to sort them.
        conn.execute("SET LOCAL hnsw.iterative_scan = strict_order")
        conn.execute("SET LOCAL hnsw.ef_search = 100")
        conn.execute("SET LOCAL enable_sort = off")
        rows = conn.execute(f"SELECT {columns} {base} ORDER BY c.embedding <=> %(vector)s::vector LIMIT %(limit)s", scope).fetchall()
        conn.execute("SET LOCAL enable_sort = on")
        return rows

    def _candidates(self, conn, principal, collection_id, vector, query, where, params):
        scope = {**self._scope(principal), **params, "collection": collection_id, "vector": vector, "query": query,
                 "limit": CANDIDATES}
        # The authorization predicates of both branches, applied before ranking.
        base = f"""FROM chunks c JOIN documents d ON d.document_id = c.document_id AND d.current_version_id = c.version_id
            WHERE c.tenant_id = %(tenant)s AND d.tenant_id = %(tenant)s AND c.collection_id = %(collection)s
            AND d.deleted_at IS NULL AND {VISIBLE.format(t="d")}{where}"""
        columns = f"c.chunk_id, c.section, c.content, c.content_hash, c.token_count, {DOCUMENT_COLUMNS}"
        count = conn.execute("SELECT count(*) AS n FROM (SELECT 1 FROM chunks WHERE tenant_id = %s AND collection_id = %s LIMIT %s) x",
                             (principal.tenant, collection_id, EXACT_LIMIT + 1)).fetchone()["n"]
        near = self._near(conn, columns, base, scope, count > EXACT_LIMIT)
        if count > EXACT_LIMIT and len(near) < CANDIDATES:
            # The caller may see too little of what the index offers first; the
            # exact scan then has few rows to compare.
            near = self._near(conn, columns, base, scope, False)
        # Any word may match and the rank rewards more of them: a question
        # rarely has all its words in the passage that answers it.
        words = conn.execute(
            f"""WITH q AS (SELECT replace(plainto_tsquery('english', %(query)s)::text, '&', '|')::tsquery AS q)
                SELECT {columns} {base} AND c.search @@ (SELECT q FROM q)
                ORDER BY ts_rank_cd(c.search, (SELECT q FROM q), 1) DESC, c.chunk_id LIMIT %(limit)s""", scope).fetchall()
        return near, words

    def search(self, principal, body):
        only(body, "query", "collection_ids", "filters", "top_k")
        query = text(body.get("query"), "query", MAX_QUERY)
        where, params = self._filters(body.get("filters") or {})
        wanted = body.get("collection_ids")
        if wanted is not None:
            wanted = names(wanted, "collection_ids", COLLECTION_RE, 20)
        with self.db.tx() as conn:
            mine = self._collections(conn, principal)
        if wanted and not set(wanted) <= set(mine):
            raise not_found("collection")
        chosen = [mine[c] for c in (wanted or mine)]
        top_k = integer(body.get("top_k", DEFAULT_TOP_K), "top_k", 1, 50)
        top_k = min([top_k] + [c["max_top_k"] for c in chosen])
        if not chosen:
            return {"results": [], "truncated": False}
        if any(c["embedding_model"] != self.embedder.model for c in chosen):
            raise RagError(409, "embedding_model_mismatch",
                           "A collection was indexed with another embedding model than the one configured")
        try:
            vector = literal(self.embedder.query(query))
        except (Transient, Permanent) as exc:
            raise RagError(503, "embedding_unavailable", "The embedding endpoint is unavailable") from exc
        scores, rows = {}, {}
        with self.db.tx() as conn:
            conn.execute("SET LOCAL statement_timeout = '20s'")
            # The grants again: one may have been withdrawn while the query was embedded.
            allowed = self._collections(conn, principal)
            for collection in chosen:
                name = collection["collection_id"]
                if name not in allowed:
                    continue
                for branch in self._candidates(conn, principal, name, vector, query, where, params):
                    for rank, row in enumerate(branch, 1):
                        rows[row["chunk_id"]] = row
                        scores[row["chunk_id"]] = scores.get(row["chunk_id"], 0) + 1 / (RRF_K + rank)
        weights = {c["collection_id"]: c["freshness_weight"] for c in chosen}
        for chunk_id, row in rows.items():
            if weights[row["collection_id"]] and row["source_modified_date"]:
                age = max(0, now() - row["source_modified_date"])
                scores[chunk_id] *= 1 + weights[row["collection_id"]] * math.exp(-age / FRESH_SECONDS)
        results, seen, used, truncated = [], set(), 0, False
        for chunk_id in sorted(scores, key=lambda c: (-scores[c], c)):
            row = rows[chunk_id]
            if row["content_hash"] in seen:
                continue
            if len(results) == top_k:
                break
            if results and used + row["token_count"] > self.settings.context_tokens:
                truncated = True
                break
            seen.add(row["content_hash"])
            used += row["token_count"]
            results.append({"rank": len(results) + 1, "score": round(scores[chunk_id], 6), "content": row["content"],
                            "section": row["section"], "citation": citation(row, row["section"], chunk_id),
                            "document_metadata": document_metadata(row)})
        return {"results": results, "truncated": truncated}

    # -- health ---------------------------------------------------------------
    def ready(self):
        checks = {"database": False, "pgvector": False, "embedding": False}
        try:
            with self.db.tx() as conn:
                row = conn.execute("SELECT extversion FROM pg_extension WHERE extname = 'vector'").fetchone()
                conn.execute("SELECT 1 FROM documents LIMIT 1")
                checks["database"] = True
                # 0.8 brought the iterative scans filtered search relies on.
                checks["pgvector"] = bool(row) and tuple(map(int, row["extversion"].split(".")[:2])) >= (0, 8)
        except (psycopg.Error, OSError):
            pass
        try:
            self.embedder.query("ready")
            checks["embedding"] = True
        except (Transient, Permanent):
            pass
        return checks

    def gauges(self):
        with self.db.tx() as conn:
            row = conn.execute(
                """SELECT (SELECT count(*) FROM documents WHERE deleted_at IS NULL) AS documents,
                     (SELECT count(*) FROM chunks) AS chunks,
                     (SELECT coalesce(max(%s - run_after), 0) FROM ingestion_jobs WHERE state = 'queued') AS wait""",
                (now(),)).fetchone()
            jobs = {r["state"]: r["n"] for r in conn.execute("SELECT state, count(*) AS n FROM ingestion_jobs GROUP BY state")}
        return row, jobs


def tombstone(conn, document_ids, suppressed=False):
    """Take documents out of search at once; their version metadata stays."""
    if not document_ids:
        return
    conn.execute("DELETE FROM chunks WHERE document_id = ANY(%s)", (document_ids,))
    conn.execute("UPDATE document_versions SET content = NULL, sections = NULL, superseded_at = coalesce(superseded_at, %s)"
                 " WHERE document_id = ANY(%s)", (now(), document_ids))
    conn.execute("UPDATE documents SET deleted_at = %s, suppressed = %s WHERE document_id = ANY(%s)",
                 (now(), suppressed, document_ids))
