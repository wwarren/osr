#!/usr/bin/env python3
"""The RAG service against a real PostgreSQL with pgvector.

Covers the implementation gate of RAG_ARCHITECTURE.md: date precedence and
nulls, version transitions, ACL isolation on both search branches, MCP
authentication and session binding, sync deletion, dimension mismatch, failed
jobs and URL import restrictions.
"""

import dataclasses
import hashlib
import http.client
import importlib.util
import io
import json
import os
import subprocess
import sys
import threading
import time
import unittest
import zipfile
from pathlib import Path
from unittest import mock
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parent))
if missing := [name for name in ("psycopg", "psycopg_pool", "pypdf", "mcp") if importlib.util.find_spec(name) is None]:
    # tests/run-tests.sh --strict fails on this line.
    print("SKIP: the RAG service tests need RAG_PYTHON with services/rag/requirements.lock and tests/rag/requirements.txt "
          f"(missing: {', '.join(missing)})")
    sys.exit(0)

import psycopg  # noqa: E402
import support  # noqa: E402

if support.postgres_programs() is None:
    print("SKIP: the RAG service tests need PostgreSQL with pgvector (postgresql-17 and postgresql-17-pgvector)")
    sys.exit(0)

from osr_rag import chunking, dates, extract, sources, urlfetch, worker  # noqa: E402
from osr_rag.core import EXACT_LIMIT  # noqa: E402
from osr_rag.errors import Permanent, Transient  # noqa: E402
from osr_rag.migrate import migrate  # noqa: E402

DAY = 86400


def docx(created="2024-01-02T03:04:05Z", body="<w:p><w:r><w:t>Quarterly walrus report</w:t></w:r></w:p>", prefix=""):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        z.writestr("word/document.xml", prefix + '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>'
                   '<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Summary</w:t></w:r></w:p>' + body + "</w:body></w:document>")
        z.writestr("docProps/core.xml", '<cp:coreProperties xmlns:cp="c" xmlns:dcterms="d" xmlns:dc="e"><dc:title>Walrus</dc:title>'
                   f"<dcterms:created>{created}</dcterms:created></cp:coreProperties>")
    return out.getvalue()


class Case(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.s = support.Stack()

    @classmethod
    def tearDownClass(cls):
        cls.s.close()

    def collection(self, name, **body):
        return self.s.ok("POST", "/v1/collections", {"collection_id": name, **body})

    def agent(self, name, *collections, surface="mcp", permission="read", groups=()):
        self.s.keys[name] = self.s.client(name, "issue", "--surface", surface)
        for collection in collections:
            self.s.client(name, "grant", collection, permission)
        if groups:
            self.s.client(name, "groups", *groups)


class Text(unittest.TestCase):
    def test_dates_are_parsed_or_unknown(self):
        self.assertEqual(dates.parse("2024-01-02T03:04:05Z"), 1704164645)
        self.assertEqual(dates.parse("D:20240102050405+02'00'"), 1704164645)
        self.assertEqual(dates.parse("Tue, 02 Jan 2024 03:04:05 GMT"), 1704164645)
        for bad in (None, "", "yesterday", "D:20241399", "9999-01-01", "0001-01-01T00:00:00Z", "x" * 500):
            self.assertIsNone(dates.parse(bad), bad)

    def test_the_first_usable_candidate_wins(self):
        self.assertEqual(dates.choose((None, "git_history"), (5, "document_metadata")), (5, "document_metadata"))
        self.assertEqual(dates.choose((time.time() + 9 * DAY, "git_history"), (None, None)), (None, None))

    def test_chunks_follow_headings_and_fences(self):
        text = "intro\n\n# A\n\npara one\n\n```\n# not a heading\n\ncode\n```\n\n## B\n\npara two\n"
        chunks = chunking.chunk(text, True)
        self.assertEqual([c.section for c in chunks], [None, "A", "A > B"])
        self.assertIn("# not a heading\n\ncode", text[chunks[1].start:chunks[1].end])

    def test_chunks_stay_in_budget_overlap_and_lose_nothing(self):
        words = [f"w{chr(97 + i % 26)}ord" for i in range(6000)]
        text = "# T\n\n" + "\n\n".join(" ".join(words[i:i + 45]) for i in range(0, 6000, 45)) + "\n\n" + "x1" * 9000
        chunks = chunking.chunk(text, True)
        self.assertGreater(len(chunks), 5)
        covered = 0
        for chunk in chunks:
            self.assertLessEqual(chunk.tokens, 1000)
            self.assertEqual(text[covered:chunk.start].strip(), "")
            covered = max(covered, chunk.end)
        self.assertEqual(text[covered:].strip(), "")
        self.assertLess(chunks[1].start, chunks[0].end)

    def test_html_dates_titles_and_scripts(self):
        page = extract.extract("a.html", extract.HTML, b'<html><head><title>T &amp; U</title><meta property="article:published_time" '
                               b'content="2024-01-02T03:04:05Z"></head><body><script>evil()</script><h2>Head</h2><p>Body  text</p></body>')
        self.assertEqual((page.title, page.created, page.modified), ("T & U", 1704164645, None))
        self.assertIn("## Head", page.text)
        self.assertNotIn("evil", page.text)

    def test_docx_text_and_refusals(self):
        page = extract.extract("a.docx", extract.DOCX, docx())
        self.assertEqual((page.title, page.created, page.modified), ("Walrus", 1704164645, None))
        self.assertIn("# Summary", page.text)
        for bad in (b"not a zip", docx(prefix='<!DOCTYPE x [<!ENTITY a "b">]>')):
            with self.assertRaises(Permanent):
                extract.extract("a.docx", extract.DOCX, bad)

    def test_pdf_text_dates_and_refusals(self):
        def pdf(info):
            stream = b"BT /F1 12 Tf 10 100 Td (Pelican migration notes) Tj ET"
            parts = [b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
                     b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 200]/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>",
                     b"<</Length %d>>stream\n%s\nendstream" % (len(stream), stream),
                     b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>", info]
            out, at = b"%PDF-1.4\n", []
            for i, part in enumerate(parts, 1):
                at.append(len(out))
                out += b"%d 0 obj%s\nendobj\n" % (i, part)
            table = b"".join(b"%010d 00000 n \n" % a for a in at)
            return out + b"xref\n0 7\n0000000000 65535 f \n" + table + b"trailer<</Size 7/Root 1 0 R/Info 6 0 R>>\nstartxref\n%d\n%%%%EOF" % len(out)

        page = extract.extract("a.pdf", extract.PDF, pdf(b"<</Title(Birds)/CreationDate(D:20240102030405Z)>>"))
        self.assertEqual((page.title, page.created, page.modified), ("Birds", 1704164645, None))
        self.assertIn("Pelican migration notes", page.text)
        self.assertEqual(chunking.sections(page.text, True)[0]["section"], "Page 1")
        with self.assertRaises(Permanent):
            extract.extract("a.pdf", extract.PDF, b"%PDF-1.4 broken")

    def test_binary_and_empty_files_are_refused(self):
        for data in (b"\0\1\2", b"  \n"):
            with self.assertRaises(Permanent):
                extract.extract("a.txt", extract.TEXT, data)


class Urls(unittest.TestCase):
    def test_refused_urls(self):
        for url in ("ftp://example.com/", "file:///etc/passwd", "http://user:pw@example.com/", "http://example.com:8080/",
                    "http:///x", "http://exa mple.com/", "http://example.com/\r\nX: y"):
            with self.assertRaises(Permanent, msg=url):
                urlfetch.check_url(url)
        with self.assertRaises(Permanent):
            urlfetch.check_url("https://evil.example/", ("docs.example",))
        urlfetch.check_url("https://a.docs.example/", (".docs.example",))

    def test_private_addresses(self):
        for address in ("127.0.0.1", "10.1.2.3", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "::1", "fe80::1",
                        "fd00::1", "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:a00:1::1"):
            self.assertFalse(urlfetch.public_address(address), address)
        self.assertTrue(urlfetch.public_address("1.1.1.1"))
        self.assertTrue(urlfetch.public_address("2606:4700::1111"))

    def test_the_checked_address_is_the_one_connected_to(self):
        with mock.patch.object(urlfetch, "resolve", return_value=["1.1.1.1", "10.0.0.1"]), \
                mock.patch("socket.create_connection") as connected:
            with self.assertRaises(Permanent):          # one private answer spoils the name
                urlfetch.fetch("http://example.com/")
            connected.assert_not_called()
        with mock.patch.object(urlfetch, "resolve", return_value=["1.1.1.1"]), \
                mock.patch("socket.create_connection", side_effect=OSError) as connected:
            with self.assertRaises(Transient):
                urlfetch.fetch("http://example.com/")
            self.assertEqual(connected.call_args.args[0], ("1.1.1.1", 80))

    def test_every_redirect_is_checked(self):
        hops = []

        def connect(scheme, host, port, timeout):
            hops.append(host)
            reply = mock.Mock(status=302)
            reply.getheader = lambda name, default=None: "http://metadata.example:8080/" if name == "Location" else default
            return mock.Mock(getresponse=lambda: reply)

        with self.assertRaises(Permanent):
            urlfetch.fetch("http://example.com/", connect=connect)
        self.assertEqual(hops, ["example.com"])
        with mock.patch.object(urlfetch, "resolve", side_effect=lambda host, port: ["169.254.169.254"]), self.assertRaises(Permanent):
            urlfetch.fetch("http://looks-fine.example/")

    def test_size_limit(self):
        reply = mock.Mock(status=200, read1=lambda n: b"x" * n)
        with self.assertRaises(Permanent):
            urlfetch.fetch("http://example.com/", limit=100000, connect=lambda *a: mock.Mock(getresponse=lambda: reply))


class Documents(Case):
    def test_upload_search_and_citation(self):
        self.collection("birds")
        job = self.s.upload("birds", "notes.md", "# Pelicans\n\nThe pelican dives for herring.\n\n# Owls\n\nOwls hunt at night.")
        self.assertEqual((job["state"], job["payload"]), ("succeeded", None))
        hit = self.s.search("pelican herring", collection_ids=["birds"])[0]
        self.assertEqual(hit["section"], "Pelicans")
        self.assertEqual(hit["citation"]["source_uri"], "upload://notes.md")
        self.assertEqual((hit["citation"]["version"], hit["citation"]["path"]), (1, "notes.md"))
        meta = hit["document_metadata"]
        self.assertIsNone(meta["source_creation_date"])
        self.assertIsNone(meta["source_modified_date_type"])
        for name in ("retrieval_date", "ingestion_date", "last_verified_date"):
            self.assertIs(type(meta[name]), int)
        document = self.s.ok("GET", f"/v1/documents/{meta['document_id']}?section=Owls")
        self.assertEqual(document["content"].strip(), "# Owls\n\nOwls hunt at night.")
        # The query, and only the query, carries the model's instruction.
        self.assertTrue(self.s.embeddings.calls[-1][1]["input"][0].startswith("Instruct: "))

    def test_embedded_dates_have_provenance(self):
        self.collection("dated")
        self.s.upload("dated", "w.docx", docx())
        row = self.s.document("upload://w.docx")
        self.assertEqual((row["source_creation_date"], row["source_creation_date_type"]), (1704164645, "document_metadata"))
        self.assertIsNone(row["source_modified_date"])

    def test_version_transitions(self):
        self.collection("versions")
        uri = "upload://v.md"
        self.s.upload("versions", "v.md", "first aardvark text")
        self.s.sql("UPDATE documents SET retrieval_date = 1000, ingestion_date = 1001, last_verified_date = 1002 WHERE source_uri = %s", uri)
        one = self.s.document(uri)
        self.s.upload("versions", "v.md", "first aardvark text")
        same = self.s.document(uri)
        changed = {k for k in one if one[k] != same[k]}
        self.assertEqual(changed, {"last_verified_date"})
        # The same bytes through another pipeline: a new version, the old retrieval date.
        self.s.sql("UPDATE collections SET chunk_target = 600 WHERE collection_id = 'versions'")
        job = self.s.job(self.s.ok("POST", "/v1/jobs", {"kind": "reindex", "collection_id": "versions"}))
        self.assertEqual(job["result"]["published"], 1)
        again = self.s.document(uri)
        self.assertEqual((again["version"], again["retrieval_date"], again["content_hash"]), (2, 1000, one["content_hash"]))
        self.assertGreater(again["ingestion_date"], 1001)
        self.assertNotEqual(again["index_revision"], one["index_revision"])
        # New bytes: a new retrieval date, and only the new text is searchable.
        self.s.upload("versions", "v.md", "second buffalo text")
        new = self.s.document(uri)
        self.assertEqual((new["version"], new["document_id"]), (3, one["document_id"]))
        self.assertGreater(new["retrieval_date"], 1000)
        self.assertEqual(self.s.sql("SELECT count(*) AS n FROM chunks WHERE document_id = %s", one["document_id"])[0]["n"], 1)
        self.assertNotIn("aardvark", json.dumps(self.s.search("aardvark", collection_ids=["versions"])))
        history = self.s.sql("SELECT version, retrieval_date, superseded_at, content FROM document_versions WHERE document_id = %s ORDER BY 1",
                             one["document_id"])
        self.assertEqual([(h["version"], h["superseded_at"] is None, h["content"] is None) for h in history],
                         [(1, False, True), (2, False, True), (3, True, False)])

    def test_a_failed_job_keeps_the_last_version(self):
        self.collection("steady")
        self.s.upload("steady", "s.md", "stable capybara text")
        before = self.s.document("upload://s.md")
        self.s.embeddings.size = 768
        try:
            job = self.s.upload("steady", "s.md", "replacement dingo text")
            self.assertEqual(job["state"], "failed")
            self.assertIn("768 dimensions", job["error"])
            self.assertEqual(self.s.request("POST", "/v1/search", {"query": "x"})[0], 503)
        finally:
            self.s.embeddings.size = 1024
        self.assertEqual(self.s.document("upload://s.md"), before)
        # A failure in the middle of publication leaves nothing half done.
        with mock.patch("osr_rag.worker.literal", side_effect=["[1]"]):
            self.assertEqual(self.s.upload("steady", "s.md", "another emu text")["state"], "failed")
        self.assertEqual(self.s.document("upload://s.md"), before)
        self.assertIn("capybara", self.s.search("capybara", collection_ids=["steady"])[0]["content"])

    def test_an_endpoint_that_is_down_is_tried_again(self):
        self.collection("retry")
        self.s.embeddings.status = 503
        try:
            job = self.s.upload("retry", "r.md", "patient text")
            self.assertEqual((job["state"], job["attempts"]), ("queued", 1))
            self.assertGreater(job["run_after"], time.time())
        finally:
            self.s.embeddings.status = 200
        self.s.sql("UPDATE ingestion_jobs SET run_after = 0 WHERE job_id = %s", job["job_id"])
        self.assertEqual(self.s.job(job)["state"], "succeeded")

    def test_jobs_of_a_stopped_worker_resume(self):
        self.collection("resume")
        job = self.s.ok("POST", "/v1/documents?collection_id=resume&filename=a.md", b"resumed text")
        self.assertEqual(self.s.worker.claim()["job_id"], job["job_id"])
        self.assertFalse(self.s.worker.run_one())
        self.s.worker.recover()
        self.assertEqual(self.s.job(job)["state"], "succeeded")

    def test_idempotency_key(self):
        self.collection("once")
        path = "/v1/documents?collection_id=once&filename=a.md"
        first = self.s.ok("POST", path, b"one", headers={"Idempotency-Key": "k1"})
        self.assertEqual(self.s.ok("POST", path, b"one", headers={"Idempotency-Key": "k1"})["job_id"], first["job_id"])
        self.assertEqual(self.s.request("POST", path, b"two", headers={"Idempotency-Key": "k1"})[0], 409)
        self.s.drain()

    def test_date_filters(self):
        self.collection("filters")
        for name, stamp in (("old", 1000), ("new", 5000), ("none", None)):
            self.s.upload("filters", name + ".md", f"filterable {name}")
            self.s.sql("UPDATE documents SET source_modified_date = %s, source_modified_date_type = %s WHERE source_uri = %s",
                       stamp, stamp and "source_api", f"upload://{name}.md")

        def found(**filters):
            return {h["document_metadata"]["path"] for h in self.s.search("filterable", collection_ids=["filters"], filters=filters)}
        self.assertEqual(found(), {"old.md", "new.md", "none.md"})
        self.assertEqual(found(source_modified_after=2000), {"new.md"})
        self.assertEqual(found(source_modified_before=2000), {"old.md"})
        self.assertEqual(found(source_modified_after=2000, include_unknown_dates=True), {"new.md", "none.md"})
        self.assertEqual(found(path_prefix="o"), {"old.md"})
        self.assertEqual(self.s.request("POST", "/v1/search", {"query": "x", "filters": {"tenant_id": "other"}})[0], 400)

    def test_delete_and_upload_again(self):
        self.collection("gone")
        self.s.upload("gone", "g.md", "vanishing gecko")
        document = self.s.document("upload://g.md")["document_id"]
        self.s.ok("DELETE", f"/v1/documents/{document}")
        self.assertEqual(self.s.request("GET", f"/v1/documents/{document}")[0], 404)
        self.assertEqual(self.s.search("gecko", collection_ids=["gone"]), [])
        self.assertEqual(self.s.sql("SELECT count(*) AS n FROM document_versions WHERE document_id = %s", document)[0]["n"], 1)
        self.s.upload("gone", "g.md", "vanishing gecko")
        row = self.s.document("upload://g.md")
        self.assertEqual((row["document_id"], row["version"], row["deleted_at"]), (document, 2, None))

    def test_limits_and_types(self):
        self.collection("limits", mime_allowlist=["text/markdown"], max_top_k=2)
        for i in range(4):
            self.s.upload("limits", f"{i}.md", f"plentiful item number {i}")
        self.assertEqual(len(self.s.search("plentiful item", collection_ids=["limits"], top_k=50)), 2)
        for path, body, status in (("filename=a.pdf", b"x", 415), ("filename=a.exe", b"x", 415), ("filename=../a.md", b"x", 400),
                                   ("filename=a.md", b"", 400), ("filename=a.md&tenant_id=x", b"x", 400)):
            self.assertEqual(self.s.request("POST", "/v1/documents?collection_id=limits&" + path, body)[0], status, path)
        with mock.patch.object(self.s.settings, "max_document", 10):
            self.assertEqual(self.s.request("POST", "/v1/documents?collection_id=limits&filename=a.md", b"x" * 11)[0], 413)
        for body in ({"query": ""}, {"query": "x" * 5000}, {"query": "x", "top_k": 51}, {"query": "x", "top_k": True}, {"query": "a\0"}, []):
            self.assertEqual(self.s.request("POST", "/v1/search", body)[0], 400, body)

    def test_the_context_budget(self):
        self.collection("budget")
        for i in range(6):
            self.s.upload("budget", f"{i}.md", f"lengthy{i} " + f"passage about llamas number{i} " * 60)
        with mock.patch.object(self.s.settings, "context_tokens", 1000):
            reply = self.s.ok("POST", "/v1/search", {"query": "llamas passage", "collection_ids": ["budget"]})
        self.assertTrue(reply["truncated"])
        self.assertLess(len(reply["results"]), 4)

    def test_pagination(self):
        self.collection("pages")
        for i in range(5):
            self.s.upload("pages", f"{i}.md", f"page {i}")
        seen, cursor = [], ""
        while cursor is not None:
            page = self.s.ok("GET", f"/v1/documents?collection_id=pages&limit=2&cursor={cursor}")
            seen += [d["path"] for d in page["documents"]]
            cursor = page["next_cursor"]
        self.assertEqual(sorted(seen), [f"{i}.md" for i in range(5)])

    def test_freshness_is_opt_in(self):
        for name, weight in (("plain", 0), ("fresh", 1)):
            self.collection(name, freshness_weight=weight)
            self.s.upload(name, "old.md", "release notes release notes for the product")
            self.s.upload(name, "new.md", "release notes for the other product line")
            self.s.sql("""UPDATE documents SET source_modified_date_type = 'source_api', source_modified_date =
                CASE path WHEN 'old.md' THEN 1000 ELSE %s END WHERE collection_id = %s""", int(time.time()), name)
        self.assertEqual(self.s.search("release notes", collection_ids=["plain"])[0]["document_metadata"]["path"], "old.md")
        self.assertEqual(self.s.search("release notes", collection_ids=["fresh"])[0]["document_metadata"]["path"], "new.md")

    def test_another_embedding_model_is_never_mixed_in(self):
        self.collection("model")
        self.s.upload("model", "m.md", "model text")
        with mock.patch.object(self.s.settings, "embedding_model", "other"):
            self.assertEqual(self.s.request("POST", "/v1/search", {"query": "x", "collection_ids": ["model"]})[0], 409)
            self.assertEqual(self.s.upload("model", "n.md", "x")["state"], "failed")


class Isolation(Case):
    """Two tenants, collection grants and document groups."""

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        s = cls.s
        for name in ("public", "private"):
            s.ok("POST", "/v1/collections", {"collection_id": name})
        s.upload("public", "open.md", "shared zebra knowledge")
        s.upload("public", "secret.md", "restricted zebra knowledge", access_groups="ops")
        s.upload("private", "hidden.md", "hidden zebra knowledge")
        with mock.patch.dict(os.environ, {"RAG_TENANT": "other"}):
            s.keys["other-admin"] = s.client("other-admin", "issue", "--surface", "api", "--admin")
        s.ok("POST", "/v1/collections", {"collection_id": "public"}, who="other-admin")
        s.upload("public", "theirs.md", "foreign zebra knowledge", who="other-admin")
        for name, groups in (("reader", ()), ("operator", ("ops",))):
            s.keys[name] = s.client(name, "issue", "--surface", "api")
            s.client(name, "grant", "public", "read")
            if groups:
                s.client(name, "groups", *groups)

    def paths(self, who, **body):
        return {h["document_metadata"]["path"] for h in self.s.search("zebra knowledge", who, **body)}

    def test_search_is_scoped_on_both_branches(self):
        expected = {"reader": {"open.md"}, "operator": {"open.md", "secret.md"}, "admin": {"open.md", "secret.md", "hidden.md"},
                    "other-admin": {"theirs.md"}}
        for who, paths in expected.items():
            self.assertEqual(self.paths(who), paths, who)
        core = self.s.core
        from osr_rag.auth import load_principal
        from osr_rag.embedding import literal
        for who, paths in expected.items():
            tenant = "other" if who == "other-admin" else "default"
            principal = load_principal(core.db, tenant, who)
            for exact in (EXACT_LIMIT, 0):          # 0: the HNSW index
                with mock.patch("osr_rag.core.EXACT_LIMIT", exact), core.db.tx() as conn:
                    near, words = core._candidates(conn, principal, "public", literal(support.vector("zebra knowledge")), "zebra", "", {})
                for branch, rows in (("vector", near), ("words", words)):
                    self.assertEqual({r["path"] for r in rows}, paths - {"hidden.md"}, (who, branch, exact))

    def test_a_filtered_index_scan_still_fills_its_answer(self):
        """Many nearer chunks the caller may not see do not crowd out theirs."""
        self.s.sql("""INSERT INTO chunks (chunk_id, tenant_id, collection_id, document_id, version_id, ordinal, section, char_start,
              char_end, token_count, content, content_hash, embedding)
            SELECT 'chk_x' || i, c.tenant_id, c.collection_id, c.document_id, c.version_id, 100 + i, c.section, 0, 1, 1, 'crowd ' || i,
              md5(i::text), c.embedding FROM chunks c JOIN documents d USING (document_id), generate_series(1, 3000) i
            WHERE d.path = 'secret.md'""")
        self.s.sql("ANALYZE chunks")
        try:
            real, seen = self.s.core._near, []

            def near(conn, columns, base, scope, indexed):
                rows = real(conn, columns, base, scope, indexed)
                seen.append((indexed, {r["path"] for r in rows}))
                return rows

            for exact in (EXACT_LIMIT, 0):          # 0: the HNSW index
                with mock.patch("osr_rag.core.EXACT_LIMIT", exact), mock.patch.object(self.s.core, "_near", near):
                    # Only the hidden document has this word, so the word branch
                    # finds nothing and the answer is the vector branch's.
                    self.assertEqual({h["document_metadata"]["path"] for h in self.s.search("restricted", "reader")}, {"open.md"})
            # The index alone can come back short, as with these equal vectors;
            # then the exact scan answers.
            self.assertEqual([indexed for indexed, _ in seen], [False, True, False])
        finally:
            self.s.sql("DELETE FROM chunks WHERE chunk_id LIKE 'chk_x%%'")

    def test_what_is_not_yours_does_not_exist(self):
        ids = {r["path"]: r["document_id"] for r in self.s.sql("SELECT path, document_id FROM documents")}
        missing = self.s.request("GET", "/v1/documents/doc_nothing", who="reader")
        for path in ("secret.md", "hidden.md", "theirs.md"):
            reply = self.s.request("GET", f"/v1/documents/{ids[path]}", who="reader")
            self.assertEqual(reply[0], 404)
            self.assertEqual(reply[1]["error"]["message"], missing[1]["error"]["message"])
        self.assertEqual(self.s.request("POST", "/v1/search", {"query": "x", "collection_ids": ["private"]}, who="reader")[0], 404)
        self.assertEqual(self.s.request("GET", "/v1/collections/private", who="reader")[0], 404)
        listed = self.s.ok("GET", "/v1/documents?collection_id=public", who="reader")["documents"]
        self.assertEqual([d["path"] for d in listed], ["open.md"])
        self.assertEqual([c["collection_id"] for c in self.s.ok("GET", "/v1/collections", who="reader")["collections"]], ["public"])

    def test_readers_change_nothing(self):
        document = self.s.document("upload://open.md")["document_id"]
        for method, path, body in (
                ("POST", "/v1/documents?collection_id=public&filename=x.md", b"x"), ("DELETE", f"/v1/documents/{document}", None),
                ("PATCH", "/v1/collections/public", {"description": "x"}), ("DELETE", "/v1/collections/public", None),
                ("POST", "/v1/collections", {"collection_id": "mine"}), ("POST", "/v1/jobs", {"kind": "reindex", "collection_id": "public"}),
                ("POST", "/v1/sources", {"collection_id": "public", "name": "n", "kind": "filesystem", "uri": "/"})):
            self.assertEqual(self.s.request(method, path, body, who="reader")[0], 403, path)

    def test_a_writer_cannot_overwrite_what_it_cannot_see(self):
        self.s.keys["writer"] = self.s.client("writer", "issue", "--surface", "api")
        self.s.client("writer", "grant", "public", "write")
        self.assertEqual(self.s.upload("public", "secret.md", "defaced", who="writer")["state"], "failed")
        self.assertEqual(self.s.document("upload://secret.md")["version"], 1)
        # A right withdrawn while the job waits counts.
        job = self.s.ok("POST", "/v1/documents?collection_id=public&filename=late.md", b"late", who="writer")
        self.s.client("writer", "ungrant", "public")
        self.assertEqual(self.s.job(job)["state"], "failed")

    def test_groups_grants_and_revocation_apply_at_once(self):
        self.s.keys["temp"] = self.s.client("temp", "issue", "--surface", "api")
        self.assertEqual(self.paths("temp"), set())
        self.s.ok("PATCH", "/v1/collections/private", {"acl": [{"grantee_type": "group", "grantee": "crew", "permission": "read"}]})
        self.s.client("temp", "groups", "crew")
        self.assertEqual(self.paths("temp"), {"hidden.md"})
        self.s.client("temp", "groups")
        self.assertEqual(self.paths("temp"), set())
        old = self.s.keys["temp"]
        self.s.keys["temp"] = self.s.client("temp", "issue", "--surface", "api")
        self.assertEqual(self.s.request("GET", "/v1/collections", key=old)[0], 401)
        self.s.client("temp", "grant", "private", "read")
        self.s.client("temp", "revoke")
        self.assertEqual(self.s.request("GET", "/v1/collections", who="temp")[0], 401)
        self.s.keys["temp"] = self.s.client("temp", "issue", "--surface", "api")
        self.assertEqual(self.paths("temp"), set())     # a new client of that name inherits nothing

    def test_jobs_are_private(self):
        job = self.s.upload("public", "own.md", "own text")["job_id"]
        self.assertEqual(self.s.request("GET", f"/v1/jobs/{job}", who="reader")[0], 404)
        self.assertEqual(self.s.ok("GET", f"/v1/jobs/{job}")["state"], "succeeded")
        self.s.ok("DELETE", f"/v1/documents/{self.s.document('upload://own.md')['document_id']}")

    def test_the_service_role_cannot_rewrite_the_audit_trail(self):
        self.assertTrue(self.s.sql("SELECT 1 FROM audit_events WHERE action = 'collection.create'"))
        with self.assertRaises(psycopg.errors.InsufficientPrivilege), self.s.core.db.tx() as conn:
            conn.execute("DELETE FROM audit_events")


class Sync(Case):
    def repo(self, name):
        path = Path(self.s.dir) / name
        path.mkdir()
        self.git(path, 1000, "init", "-q", "-b", "main")
        return path

    @staticmethod
    def git(path, stamp, *args):
        env = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_COMMITTER_DATE": f"{1700000000 + stamp} +0000",
               "GIT_AUTHOR_DATE": f"{1700000000 + stamp} +0000"}
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=path, env=env, check=True, capture_output=True)

    def commit(self, path, stamp, **files):
        for name, content in files.items():
            name = name.replace("__", ".")
            (path / name).unlink() if content is None else (path / name).write_text(content)
        self.git(path, stamp, "add", "-A")
        self.git(path, stamp, "commit", "-qm", "c")

    def sync(self, source):
        return self.s.job(self.s.ok("POST", f"/v1/sources/{source['source_id']}/sync"))

    def test_git_history_changes_and_deletions(self):
        repo = self.repo("repo")
        self.commit(repo, 1, a__md="alpha antelope guide\n" * 20, b__md="beta badger guide")
        self.commit(repo, 2, b__md="beta badger guide, revised", run__sh="touch /tmp/never")
        (repo / "link.md").symlink_to("/etc/passwd")
        self.commit(repo, 3, junk__bin="x")
        self.collection("code")
        with mock.patch.object(sources, "GIT_PROTOCOLS", "file"):
            source = self.s.ok("POST", "/v1/sources", {"collection_id": "code", "name": "osr", "kind": "gitea", "uri": f"file://{repo}",
                                                      "access_groups": ["dev"]})
            job = self.sync(source)
            self.assertEqual(job["state"], "succeeded", job)
            self.assertEqual({k: job["result"][k] for k in ("published", "skipped", "deleted", "failed")},
                             {"published": 3, "skipped": 1, "deleted": 0, "failed": 0})
            row = self.s.document("gitea://osr/b.md")
            self.assertEqual((row["source_creation_date"], row["source_modified_date"]), (1700000001, 1700000002))
            self.assertEqual((row["source_creation_date_type"], row["source_modified_date_type"]), ("git_history",) * 2)
            self.assertEqual((row["metadata"]["branch"], row["access_groups"]), ("main", ["dev"]))
            self.assertIsNone(self.s.document("gitea://osr/link.md"))
            self.assertEqual(self.s.document("gitea://osr/run.sh")["metadata"]["language"], "shell")
            before = self.s.document("gitea://osr/a.md")
            # A rename keeps its first date; a deleted file leaves the index.
            self.git(repo, 4, "mv", "a.md", "c.md")
            self.commit(repo, 4, b__md=None)
            job = self.sync(source)
            self.assertEqual((job["result"]["published"], job["result"]["unchanged"], job["result"]["deleted"]), (1, 1, 2))
            self.assertEqual(self.s.document("gitea://osr/c.md")["source_creation_date"], 1700000001)
            gone = self.s.document("gitea://osr/a.md")
            self.assertIsNotNone(gone["deleted_at"])
            self.assertEqual(gone["retrieval_date"], before["retrieval_date"])
            self.assertNotIn("badger", json.dumps(self.s.search("badger", collection_ids=["code"])))
            # Deleted by a person: a sync leaves it out.
            self.s.ok("DELETE", f"/v1/documents/{self.s.document('gitea://osr/c.md')['document_id']}")
            self.assertEqual(self.sync(source)["result"]["published"], 0)
            # A branch that is gone fails the job and deletes nothing.
            self.git(repo, 5, "branch", "-m", "trunk")
            job = self.sync(source)
            self.assertEqual(job["state"], "failed")
            self.assertIsNone(self.s.document("gitea://osr/run.sh")["deleted_at"])
            self.assertIn("no branch", self.s.sql("SELECT last_error FROM source_connections")[0]["last_error"])

    def test_sync_uses_current_policy_and_refreshes_unchanged_source_metadata(self):
        repo = self.repo("policy")
        self.commit(repo, 1, note__md="a small document about weasels")
        self.collection("policy")
        files = mock.patch.object(sources, "GIT_PROTOCOLS", "file")
        files.start()
        self.addCleanup(files.stop)
        source = self.s.ok("POST", "/v1/sources", {"collection_id": "policy", "name": "policy", "kind": "git",
                                                   "uri": f"file://{repo}", "access_groups": ["old"]})
        ingest = worker.Ingest(self.s.core, "default", "policy")
        uri = "git://policy/manual.md"

        def item(body, stamp, commit):
            data = body.encode()
            return sources.Item("git", uri, "manual.md", "manual.md", lambda: data, len(data), "text/markdown",
                                (1700000001, dates.GIT), (stamp, dates.GIT), facts={"commit": commit})

        self.assertEqual(ingest.item(item("weasel facts", 1700000002, "first"), ["old"], source["source_id"]), "published")
        self.s.ok("POST", "/v1/sources", {"collection_id": "policy", "name": "policy", "kind": "git",
                                            "uri": f"file://{repo}", "access_groups": ["new"]})
        self.assertEqual(ingest.item(item("weasel facts", 1700000003, "second"), ["old"], source["source_id"]), "unchanged")
        current = self.s.document(uri)
        self.assertEqual((current["access_groups"], current["source_modified_date"], current["metadata"]["commit"]),
                         (["new"], 1700000003, "second"))
        original_index = ingest.index

        def policy_changes_during_embedding(*args):
            self.s.ok("POST", "/v1/sources", {"collection_id": "policy", "name": "policy", "kind": "git",
                                                "uri": f"file://{repo}", "access_groups": ["newer"]})
            return original_index(*args)

        with mock.patch.object(ingest, "index", side_effect=policy_changes_during_embedding):
            self.assertEqual(ingest.item(item("weasel facts revised", 1700000004, "third"), ["old"], source["source_id"]),
                             "published")
        self.assertEqual(self.s.document(uri)["access_groups"], ["newer"])

    def test_shallow_history_leaves_creation_unknown(self):
        repo = self.repo("deep")
        self.commit(repo, 1, a__md="one")
        self.commit(repo, 2, b__md="two")
        clone = Path(self.s.dir) / "shallow"
        subprocess.run(["git", "clone", "-q", "--depth", "1", f"file://{repo}", str(clone)], check=True, capture_output=True)
        self.collection("shallow")
        with mock.patch.object(sources, "GIT_PROTOCOLS", "file"):
            source = self.s.ok("POST", "/v1/sources", {"collection_id": "shallow", "name": "shallow", "kind": "git", "uri": f"file://{clone}"})
            self.assertEqual(self.sync(source)["state"], "succeeded")
        row = self.s.document("git://shallow/a.md")
        self.assertEqual((row["source_creation_date"], row["source_creation_date_type"]), (None, None))

    def test_filesystem(self):
        root = Path(self.s.settings.import_root) / "docs"
        root.mkdir()
        (root / "a.md").write_text("folder flamingo")
        os.utime(root / "a.md", (1700000000, 1700000000))
        (root / "evil.md").symlink_to("/etc/passwd")
        (root / ".env").write_text("SECRET=1")
        (root / "bad.txt").write_bytes(b"\0\1")
        self.collection("folder")
        source = self.s.ok("POST", "/v1/sources", {"collection_id": "folder", "name": "folder", "kind": "filesystem", "uri": "docs"})
        job = self.sync(source)
        self.assertEqual((job["state"], job["result"]["published"], job["result"]["failed"]), ("succeeded", 1, 1))
        row = self.s.document("file://folder/a.md")
        self.assertEqual((row["source_modified_date"], row["source_modified_date_type"], row["source_creation_date"]),
                         (1700000000, "filesystem_mtime", None))
        # A policy change on the source holds at once.
        self.s.ok("POST", "/v1/sources", {"collection_id": "folder", "name": "folder", "kind": "filesystem", "uri": "docs", "access_groups": ["x"]})
        self.assertEqual(self.s.document("file://folder/a.md")["access_groups"], ["x"])
        # An unmounted folder is not an empty one.
        root.rename(root.with_name("away"))
        self.assertEqual(self.sync(source)["state"], "failed")
        self.assertIsNone(self.s.document("file://folder/a.md")["deleted_at"])
        self.s.ok("DELETE", f"/v1/sources/{source['source_id']}")
        self.assertIsNotNone(self.s.document("file://folder/a.md")["deleted_at"])

    def test_url_dates(self):
        self.collection("web")
        page = urlfetch.Fetched("https://example.com/new", b'<title>Page</title><meta name="date" content="2024-01-02T03:04:05Z"><p>urban heron</p>',
                                "text/html", "Wed, 03 Jan 2024 03:04:05 GMT")
        source = self.s.ok("POST", "/v1/sources", {"collection_id": "web", "name": "page", "kind": "url", "uri": "https://example.com/old#x"})
        with mock.patch.object(urlfetch, "fetch", return_value=page):
            self.assertEqual(self.sync(source)["state"], "succeeded")
        row = self.s.document("https://example.com/old")
        self.assertEqual((row["source_creation_date"], row["source_creation_date_type"]), (1704164645, "html_metadata"))
        self.assertEqual((row["source_modified_date"], row["source_modified_date_type"]), (1704251045, "http_header"))
        later = dataclasses.replace(page, last_modified="Thu, 04 Jan 2024 03:04:05 GMT")
        with mock.patch.object(urlfetch, "fetch", return_value=later):
            self.assertEqual(self.sync(source)["result"]["unchanged"], 1)
        row = self.s.document("https://example.com/old")
        self.assertEqual((row["source_creation_date"], row["source_modified_date"]), (1704164645, 1704337445))

    def test_source_registration_is_checked(self):
        self.collection("sources")
        base = {"collection_id": "sources", "name": "x", "kind": "git"}
        for extra in ({"uri": "https://user:pw@h/r"}, {"uri": "ssh://h/r"}, {"uri": "ext::sh -c id"}, {"uri": "https://h/r", "branch": "--upload-pack=x"},
                      {"uri": "https://h/r", "credential": "../secrets"}, {"uri": "/", "kind": "filesystem", "branch": "x"},
                      {"uri": "../..", "kind": "filesystem"}, {"uri": "http://h:22/", "kind": "url"}, {"uri": "https://h/r", "sync_interval_seconds": 1}):
            self.assertEqual(self.s.request("POST", "/v1/sources", {**base, **extra})[0], 400, extra)

    def test_a_credential_only_goes_to_its_server(self):
        path = Path(self.s.settings.credentials_dir) / "forge"
        path.write_text(json.dumps({"origin": "https://git.example", "username": "bot", "token": "sekrit"}))
        source = {"source_id": "s", "kind": "git", "credential": "forge", "branch": "main", "uri": "https://git.example/a.git"}
        git = sources.Git(source, self.s.settings)
        self.assertIn("Authorization: Basic", " ".join(git.env.values()))
        with self.assertRaises(Permanent):
            sources.Git({**source, "uri": "https://evil.example/a.git"}, self.s.settings)

    def test_scheduled_syncs(self):
        self.collection("timed")
        (Path(self.s.settings.import_root) / "timed").mkdir()
        self.s.ok("POST", "/v1/sources", {"collection_id": "timed", "name": "timed", "kind": "filesystem", "uri": "timed", "sync_interval_seconds": 300})
        for _ in range(2):
            self.s.worker.schedule()
        self.assertEqual(self.s.sql("SELECT count(*) AS n FROM ingestion_jobs WHERE collection_id = 'timed'")[0]["n"], 1)
        self.s.drain()
        self.s.worker.schedule()
        self.assertEqual(self.s.sql("SELECT count(*) AS n FROM ingestion_jobs WHERE collection_id = 'timed'")[0]["n"], 1)


class Mcp(Case):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        s = cls.s
        for name in ("team", "board"):
            s.ok("POST", "/v1/collections", {"collection_id": name, "description": "About " + name})
        s.upload("team", "t.md", "# Routing\n\nThe router picks a tier for every wombat request.")
        s.upload("board", "b.md", "confidential wombat minutes")
        for name in ("hermes", "opencode"):
            s.keys[name] = s.client(name, "issue")
            s.client(name, "grant", "team")

    LIST = {"jsonrpc": "2.0", "id": 5, "method": "tools/list"}

    def test_authentication(self):
        for key in ("wrong", self.s.keys["admin"]):         # an API key is no MCP key
            status, _, headers = self.s.request("POST", "/mcp", self.LIST, key=key, port=self.s.gateway.server_port)
            self.assertEqual((status, headers["WWW-Authenticate"]), (401, "Bearer"))
        self.assertEqual(self.s.request("POST", "/mcp", self.LIST, who=None, port=self.s.gateway.server_port)[0], 401)
        self.assertEqual(self.s.request("GET", "/v1/collections", who="hermes")[0], 401)    # nor the other way
        who = self.s.request("GET", "/osr/v1/whoami", who="hermes", port=self.s.gateway.server_port)[1]
        self.assertEqual(who["client"], "hermes")

    def test_sessions_belong_to_their_client(self):
        session = self.s.session("hermes")
        self.assertEqual(self.s.rpc(self.LIST, "hermes", session)[0], 200)
        self.assertEqual(self.s.rpc(self.LIST, "opencode", session)[0], 404)
        self.assertEqual(self.s.rpc(self.LIST, "hermes", "made-up")[0], 404)
        self.assertEqual(self.s.rpc(self.LIST, "hermes")[0], 400)
        delete = {"port": self.s.gateway.server_port, "headers": {"Mcp-Session-Id": session}}
        self.assertEqual(self.s.request("DELETE", "/mcp", who="opencode", **delete)[0], 404)
        self.assertEqual(self.s.request("DELETE", "/mcp", who="hermes", **delete)[0], 200)
        self.assertEqual(self.s.rpc(self.LIST, "hermes", session)[0], 404)

    def test_origin_size_version_and_methods(self):
        session = self.s.session("hermes")
        self.assertEqual(self.s.rpc(self.LIST, "hermes", session, {"Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.s.rpc(self.LIST, "hermes", session, {"MCP-Protocol-Version": "1999-01-01"})[0], 400)
        self.assertEqual(self.s.rpc(b"[" * 300000, "hermes", session)[0], 413)
        self.assertEqual(self.s.rpc(b"[" * 100000, "hermes", session)[0], 400)
        self.assertEqual(self.s.request("GET", "/mcp", who="hermes", port=self.s.gateway.server_port)[0], 405)
        self.assertEqual(self.s.rpc({"jsonrpc": "2.0", "method": "notifications/initialized"}, "hermes", session)[0], 202)

    def test_identity_headers_from_a_client_do_nothing(self):
        session = self.s.session("hermes")
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "knowledge_list_collections", "arguments": {}}}
        self.assertEqual(self.s.rpc(call, "hermes", session, {"X-User-Id": "root"})[0], 400)
        _, reply, _ = self.s.rpc(call, "hermes", session, {"X-OSR-RAG-Principal": "admin", "X-OSR-RAG-Tenant": "other"})
        self.assertEqual(reply["result"]["structuredContent"]["collections"], [{"collection_id": "team", "description": "About team"}])
        direct = http.client.HTTPConnection("127.0.0.1", self.s.mcp.server_port, timeout=5)
        direct.request("POST", "/mcp", json.dumps(call), {"X-OSR-RAG-Principal": "admin", "X-OSR-RAG-Tenant": "default"})
        self.assertEqual(direct.getresponse().status, 401)
        direct.close()

    def test_openwebui_users_have_private_principals_collections_and_sessions(self):
        self.collection("web-shared")
        self.s.client("openwebui", "issue")
        self.s.client("openwebui", "grant", "web-shared")
        self.s.keys["openwebui"] = self.s.client("openwebui", "issue", "--per-user", "--shared-collection", "web-shared")
        migrated = self.s.sql("SELECT grantee_type, grantee, permission FROM collection_acl WHERE collection_id = 'web-shared'")
        self.assertEqual([(r["grantee_type"], r["grantee"], r["permission"]) for r in migrated],
                         [("group", "openwebui-users", "read")])
        gateway = self.s.gateway.server_port
        self.assertTrue(self.s.request("GET", "/osr/v1/whoami", who="openwebui", port=gateway)[1]["per_user"])
        self.assertEqual(self.s.rpc(self.LIST, "openwebui")[0], 400)

        def web(user, message, session=None):
            return self.s.rpc(message, "openwebui", session, {"X-User-Id": user})

        initialize = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25"}}
        alice = web("alice@example.com", initialize)[2]["Mcp-Session-Id"]
        bob = web("bob@example.com", initialize)[2]["Mcp-Session-Id"]
        self.assertEqual(web("bob@example.com", self.LIST, alice)[0], 404)
        self.assertEqual(web("alice@example.com", self.LIST, alice)[0], 200)
        self.assertEqual(web("bad user", initialize)[0], 400)
        def who(user):
            return self.s.request("GET", "/osr/v1/whoami", who="openwebui", port=gateway,
                                  headers={"X-User-Id": user})[1]
        a, b = who("alice@example.com")["private_collection"], who("bob@example.com")["private_collection"]
        self.assertNotEqual(a, b)
        self.s.upload(a, "alice.md", "private ferret dossier")
        self.s.upload("web-shared", "restricted.md", "confidential otter project", access_groups="project")
        self.s.client("alice@example.com", "user-groups", "project")

        def tool(user, session, name, **arguments):
            call = {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
            return web(user, call, session)[1]["result"]

        listed_a = tool("alice@example.com", alice, "knowledge_list_collections")["structuredContent"]["collections"]
        listed_b = tool("bob@example.com", bob, "knowledge_list_collections")["structuredContent"]["collections"]
        self.assertEqual({x["collection_id"] for x in listed_a}, {a, "web-shared"})
        self.assertEqual({x["collection_id"] for x in listed_b}, {b, "web-shared"})
        self.assertTrue(tool("alice@example.com", alice, "knowledge_search", query="ferret")["structuredContent"]["results"])
        self.assertEqual(tool("bob@example.com", bob, "knowledge_search", query="ferret")["structuredContent"]["results"], [])
        self.assertTrue(tool("bob@example.com", bob, "knowledge_search", query="ferret", collection_ids=[a])["isError"])
        self.assertTrue(tool("alice@example.com", alice, "knowledge_search", query="otter")["structuredContent"]["results"])
        self.assertEqual(tool("bob@example.com", bob, "knowledge_search", query="otter")["structuredContent"]["results"], [])

    def per_user_client(self):
        """The Open WebUI client; call(user, tool, **arguments) -> the MCP result."""
        self.s.keys["openwebui"] = self.s.client("openwebui", "issue", "--per-user")
        self.addCleanup(self.s.client, "openwebui", "revoke")

        def rpc(user, message, session=None):
            return self.s.rpc(message, "openwebui", session, {"X-User-Id": user})

        def opened(user):
            status, _, headers = rpc(user, {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                            "params": {"protocolVersion": "2025-11-25"}})
            return status, headers.get("Mcp-Session-Id")

        def call(user, name, **arguments):
            message = {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
            return rpc(user, message, opened(user)[1])[1]

        return rpc, opened, call

    def private_collection(self, user):
        return self.s.request("GET", "/osr/v1/whoami", who="openwebui", port=self.s.gateway.server_port,
                              headers={"X-User-Id": user})[1]["private_collection"]

    def test_a_user_adds_documents_to_their_own_collection_only(self):
        rpc, opened, call = self.per_user_client()
        self.s.settings.add_wait = 0
        offered = rpc("dana@example.com", self.LIST, opened("dana@example.com")[1])[1]["result"]["tools"]
        add = next(tool for tool in offered if tool["name"] == "knowledge_add_document")
        self.assertFalse(add["annotations"]["readOnlyHint"])
        self.assertEqual(set(add["inputSchema"]["properties"]), {"title", "content"})
        mine = self.private_collection("dana@example.com")

        def add_note(content, user="dana@example.com"):
            return call(user, "knowledge_add_document", title="Travel notes", content=content)["result"]

        first = add_note("The narwhal ferry leaves at noon")
        self.assertEqual((first["structuredContent"]["collection_id"], first["structuredContent"]["state"]), (mine, "queued"))
        add_note("A second narwhal note")               # the same title does not replace the first
        add_note("The narwhal ferry leaves at noon")    # the same text is not stored twice
        self.s.drain()
        self.assertEqual(len(self.s.ok("GET", f"/v1/documents?collection_id={mine}")["documents"]), 2)
        found = call("dana@example.com", "knowledge_search", query="narwhal ferry")["result"]["structuredContent"]["results"]
        self.assertIn("leaves at noon", found[0]["content"])
        self.assertEqual(call("erin@example.com", "knowledge_search", query="narwhal")["result"]["structuredContent"]["results"], [])
        # There is no way to name another collection.
        self.assertTrue(call("erin@example.com", "knowledge_add_document", title="x", content="y",
                             collection_id=mine)["result"]["isError"])
        self.assertTrue(add_note("")["isError"])

        # With the worker running, the reply waits for the document to be searchable.
        self.s.settings.add_wait = 30
        done = threading.Event()

        def work():
            while not done.wait(0.05):
                self.s.drain()

        thread = threading.Thread(target=work)
        thread.start()
        try:
            self.assertEqual(add_note("The narwhal returns at dusk")["structuredContent"]["state"], "succeeded")
        finally:
            done.set()
            thread.join()
            self.s.settings.add_wait = 0

        # No other client is offered the tool, even when its entry names it.
        self.s.keys["plain"] = self.s.client("plain", "issue")
        session = self.s.session("plain")
        self.assertNotIn("knowledge_add_document",
                         [t["name"] for t in self.s.rpc(self.LIST, "plain", session)[1]["result"]["tools"]])
        message = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                   "params": {"name": "knowledge_add_document", "arguments": {"title": "x", "content": "y"}}}
        self.assertIn("error", self.s.rpc(message, "plain", session)[1])
        with self.assertRaises(SystemExit):
            self.s.client("plain", "issue", "--tools", "knowledge_add_document")

    def send_file(self, user, name, data, who="openwebui", **headers):
        """(status, reply) of a file sent to the gateway as USER."""
        if user is not None:
            headers["X-User-Id"] = user
        status, reply, _ = self.s.request("POST", "/osr/v1/documents?filename=" + quote(name, safe=""), data, who=who,
                                          port=self.s.gateway.server_port, headers=headers)
        return status, reply

    def job_of(self, user, job_id):
        status, reply, _ = self.s.request("GET", "/osr/v1/jobs/" + job_id, who="openwebui", port=self.s.gateway.server_port,
                                          headers={"X-User-Id": user})
        return status, reply

    def test_a_user_sends_files_to_their_own_collection(self):
        _, _, call = self.per_user_client()
        mine = self.private_collection("judy@example.com")
        report = docx(body="<w:p><w:r><w:t>The pangolin budget grew</w:t></w:r></w:p>")
        status, job = self.send_file("judy@example.com", "Quarterly Report.docx", report)
        self.assertEqual((status, job["collection_id"], job["state"]), (202, mine, "queued"))
        self.send_file("judy@example.com", "Quarterly Report.docx", report)        # the same file is one document
        self.send_file("judy@example.com", "Quarterly Report.docx", docx(body="<w:p><w:r><w:t>Second draft</w:t></w:r></w:p>"))
        # A name from a Mac, with a narrow no-break space and an @.
        self.assertEqual(self.send_file("judy@example.com", "Shot\u202fat 9 @ home.txt", b"an okapi note")[0], 202)
        self.s.drain()
        self.assertEqual(self.job_of("judy@example.com", job["job_id"])[1]["state"], "succeeded")
        documents = self.s.ok("GET", f"/v1/documents?collection_id={mine}")["documents"]
        self.assertEqual(len(documents), 3)
        self.assertEqual({d["title"] for d in documents}, {"Quarterly Report.docx", "Shot at 9 @ home.txt"})

        def found(user, query):
            return call(user, "knowledge_search", query=query)["result"]["structuredContent"]["results"]

        self.assertTrue(any("pangolin budget" in hit["content"] for hit in found("judy@example.com", "pangolin budget")))
        self.assertEqual(found("karl@example.com", "pangolin budget"), [])
        # Another user cannot read the job, which names the file.
        self.assertEqual(self.job_of("karl@example.com", job["job_id"])[0], 404)
        # A file that cannot be read fails its job and says why.
        broken = self.send_file("judy@example.com", "broken.pdf", b"not a pdf")[1]
        self.s.drain()
        failed = self.job_of("judy@example.com", broken["job_id"])[1]
        self.assertEqual(failed["state"], "failed")
        self.assertTrue(failed["error"])

    def test_short_hash_collision_keeps_changed_files_separate(self):
        self.per_user_client()
        mine = self.private_collection("nina@example.com")
        first, second = b"draft-39537", b"draft-72795"
        self.assertEqual(hashlib.sha256(first).hexdigest()[:8], hashlib.sha256(second).hexdigest()[:8])
        jobs = [self.send_file("nina@example.com", "report.txt", data)[1] for data in (first, second)]
        self.s.drain()
        self.assertEqual([self.job_of("nina@example.com", job["job_id"])[1]["state"] for job in jobs],
                         ["succeeded", "succeeded"])
        documents = self.s.ok("GET", f"/v1/documents?collection_id={mine}")["documents"]
        self.assertEqual(len(documents), 2)
        self.assertEqual({d["source_uri"] for d in documents},
                         {f"upload://{hashlib.sha256(data).hexdigest()}/report.txt" for data in (first, second)})

    def test_resaving_a_legacy_short_hash_file_does_not_duplicate_it(self):
        self.per_user_client()
        mine = self.private_collection("olga@example.com")
        data = b"a legacy report about wombats"
        legacy = f"upload://{hashlib.sha256(data).hexdigest()[:8]}/report.txt"
        self.assertEqual(self.s.upload(mine, "report.txt", data, source_uri=legacy)["state"], "succeeded")
        job = self.send_file("olga@example.com", "report.txt", data)[1]
        self.s.drain()
        self.assertEqual(self.job_of("olga@example.com", job["job_id"])[1]["state"], "succeeded")
        documents = self.s.ok("GET", f"/v1/documents?collection_id={mine}")["documents"]
        self.assertEqual([d["source_uri"] for d in documents], [legacy])

    def test_who_may_send_a_file_and_what(self):
        self.per_user_client()
        self.assertEqual(self.send_file("lena@example.com", "a.txt", b"x", who="hermes")[0], 400)   # no user for an agent
        self.assertEqual(self.send_file(None, "a.txt", b"x", who="hermes")[0], 403)
        self.assertEqual(self.send_file(None, "a.txt", b"x")[0], 400)
        self.assertEqual(self.send_file("lena@example.com", "a.txt", b"x", who="admin")[0], 401)
        self.assertEqual(self.send_file("lena@example.com", "a.txt", b"x", Origin="https://evil.example")[0], 403)
        for name, data, expected in (("sheet.xlsx", b"x", 415), ("noext", b"x", 415), ("a.txt", b"", 400),
                                     ("../a.txt", b"x", 400), ("..", b"x", 400)):
            self.assertEqual(self.send_file("lena@example.com", name, data)[0], expected, name)
        gateway = {"port": self.s.gateway.server_port, "headers": {"X-User-Id": "lena@example.com"}}
        elsewhere = "/osr/v1/documents?filename=a.txt&collection_id=team"
        self.assertEqual(self.s.request("POST", elsewhere, b"x", who="openwebui", **gateway)[0], 400)
        self.assertEqual(self.s.request("GET", "/osr/v1/documents", who="openwebui", **gateway)[0], 404)
        with mock.patch.object(self.s.settings, "max_document", 10):
            self.assertEqual(self.send_file("lena@example.com", "a.txt", b"x" * 11)[0], 413)
        direct = http.client.HTTPConnection("127.0.0.1", self.s.mcp.server_port, timeout=5)
        direct.request("POST", "/osr/v1/documents?filename=a.txt", b"x", {"X-OSR-RAG-Principal": "admin"})
        self.assertEqual(direct.getresponse().status, 401)
        direct.close()
        self.s.client("lena@example.com", "user-revoke")
        self.assertEqual(self.send_file("lena@example.com", "a.txt", b"x")[0], 403)
        # A client without the tool that adds documents cannot send files either.
        self.s.client("openwebui", "revoke")
        self.s.keys["openwebui"] = self.s.client("openwebui", "issue", "--per-user", "--tools", "knowledge_search")
        self.assertEqual(self.send_file("mona@example.com", "a.txt", b"x")[0], 403)

    def test_an_administrator_reaches_a_user_collection_before_its_first_use(self):
        _, _, call = self.per_user_client()
        unseen = self.private_collection("frank@example.com")
        self.assertEqual(self.s.sql("SELECT 1 FROM collections WHERE collection_id = %s", unseen), [])

        # Only an administrator's call makes it: another client gets the usual 404.
        self.s.keys["reader"] = self.s.client("reader", "issue", "--surface", "api")
        status, _, _ = self.s.request("POST", f"/v1/documents?collection_id={unseen}&filename=a.md", b"text", who="reader")
        self.assertEqual(status, 404)
        self.assertEqual(self.s.sql("SELECT 1 FROM collections WHERE collection_id = %s", unseen), [])

        self.assertEqual(self.s.upload(unseen, "welcome.md", "a quokka welcome pack")["state"], "succeeded")
        found = call("frank@example.com", "knowledge_search", query="quokka")["result"]["structuredContent"]["results"]
        self.assertEqual([h["citation"]["source_uri"] for h in found], ["upload://welcome.md"])
        # Listing does the same, and so does rag-clients.
        other = self.private_collection("grace@example.com")
        self.assertEqual(self.s.ok("GET", f"/v1/documents?collection_id={other}")["documents"], [])
        printed = self.s.client("heidi@example.com", "user-collection")
        self.assertEqual(printed, self.private_collection("heidi@example.com"))
        self.assertEqual(len(self.s.sql("SELECT 1 FROM collections WHERE collection_id = %s", printed)), 1)
        # An ordinary missing collection is still missing.
        self.assertEqual(self.s.request("POST", "/v1/documents?collection_id=nowhere&filename=a.md", b"text")[0], 404)
        # A private collection made before users could write is upgraded on its next use.
        self.s.sql("UPDATE collection_acl SET permission = 'read' WHERE collection_id = %s", unseen)
        call("frank@example.com", "knowledge_list_collections")
        self.assertEqual([r["permission"] for r in
                          self.s.sql("SELECT permission FROM collection_acl WHERE collection_id = %s", unseen)], ["write"])

    def test_a_user_can_be_revoked_restored_and_removed(self):
        _, opened, call = self.per_user_client()
        # Refused even before the first visit.
        self.s.client("ivan@example.com", "user-revoke")
        self.assertEqual(opened("ivan@example.com")[0], 403)
        ivan = self.private_collection("ivan@example.com")
        self.assertEqual(self.s.request("POST", f"/v1/documents?collection_id={ivan}&filename=a.md", b"text")[0], 403)
        with self.assertRaises(SystemExit):
            self.s.client("ivan@example.com", "user-collection")

        self.s.client("ivan@example.com", "user-restore")
        mine = self.s.client("ivan@example.com", "user-collection")
        self.s.upload(mine, "keep.md", "an axolotl diary")

        def search():
            return call("ivan@example.com", "knowledge_search", query="axolotl")["result"]["structuredContent"]["results"]

        self.assertTrue(search())
        self.s.client("ivan@example.com", "user-revoke")
        self.assertEqual(opened("ivan@example.com")[0], 403)
        self.s.client("ivan@example.com", "user-restore")
        self.assertTrue(search())                       # revoking kept the documents

        self.s.client("ivan@example.com", "user-remove")
        self.assertEqual(opened("ivan@example.com")[0], 403)
        for table in ("collections", "documents", "chunks"):
            self.assertEqual(self.s.sql(f"SELECT count(*) AS n FROM {table} WHERE collection_id = %s", mine)[0]["n"], 0, table)

    def test_a_grant_can_leave_an_existing_one_alone(self):
        self.collection("ledger")
        self.s.client("keeper", "issue")
        self.s.client("keeper", "grant", "ledger", "write")
        self.s.client("keeper", "grant", "ledger", "read", "--if-none")

        def held():
            return [r["permission"] for r in self.s.sql(
                "SELECT permission FROM collection_acl WHERE collection_id = 'ledger' AND grantee = 'keeper'")]

        self.assertEqual(held(), ["write"])
        self.s.client("keeper", "ungrant", "ledger")
        self.s.client("keeper", "grant", "ledger", "read", "--if-none")
        self.assertEqual(held(), ["read"])

    def test_tools_are_read_only_and_scoped(self):
        _, reply, _ = self.s.rpc(self.LIST, "hermes", self.s.session("hermes"))
        tools = reply["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["knowledge_search", "knowledge_get_document", "knowledge_list_collections", "knowledge_list_sources"])
        self.assertTrue(all(t["annotations"]["readOnlyHint"] for t in tools))
        found = self.s.tool("hermes", "knowledge_search", query="wombat")["structuredContent"]["results"]
        self.assertEqual([h["citation"]["source_uri"] for h in found], ["upload://t.md"])
        document = self.s.tool("hermes", "knowledge_get_document", document_id=found[0]["document_metadata"]["document_id"], section="Routing")
        self.assertIn("picks a tier", document["structuredContent"]["content"])
        self.assertTrue(self.s.tool("hermes", "knowledge_search", query="wombat", collection_ids=["board"])["isError"])
        self.assertTrue(self.s.tool("hermes", "knowledge_search", query="wombat", tenant_id="other")["isError"])
        self.assertEqual(self.s.tool("hermes", "knowledge_list_sources", collection_id="team")["structuredContent"], {"sources": []})

    def test_a_client_with_fewer_tools(self):
        self.s.keys["narrow"] = self.s.client("narrow", "issue", "--tools", "knowledge_list_collections")
        session = self.s.session("narrow")
        self.assertEqual(len(self.s.rpc(self.LIST, "narrow", session)[1]["result"]["tools"]), 1)
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "knowledge_search", "arguments": {"query": "x"}}}
        self.assertIn("error", self.s.rpc(call, "narrow", session)[1])

    def test_a_backend_that_is_down_is_a_tool_error(self):
        self.s.embeddings.status = 500
        try:
            result = self.s.tool("hermes", "knowledge_search", query="wombat")
        finally:
            self.s.embeddings.status = 200
        self.assertTrue(result["isError"])
        self.assertIn("unavailable", result["content"][0]["text"])

    def test_the_official_client(self):
        """The mcp package: the client Open WebUI uses."""
        import asyncio

        import official_client
        found = asyncio.run(official_client.run(f"http://127.0.0.1:{self.s.gateway.server_port}/mcp", self.s.keys["hermes"], "wombat"))
        self.assertEqual(len(found["tools"]), 4)
        self.assertIn("picks a tier", found["text"])


class Operations(Case):
    def test_probes(self):
        self.assertEqual(self.s.request("GET", "/healthz", who=None)[0], 200)
        status, reply, _ = self.s.request("GET", "/readyz", who=None)
        self.assertEqual((status, reply["checks"]), (200, {"database": True, "pgvector": True, "embedding": True}))
        self.assertEqual(self.s.request("GET", "/health", who=None, port=self.s.gateway.server_port)[0], 200)

    def test_the_installers_own_check(self):
        from osr_rag import check
        api, gateway = (f"http://127.0.0.1:{x.server_port}" for x in (self.s.api, self.s.gateway))
        self.s.keys["openwebui"] = self.s.client("openwebui", "issue", "--per-user")
        self.assertEqual([check.collection(api, self.s.keys["admin"], "shared") for _ in range(2)], ["created", "kept"])
        done = threading.Event()

        def work():
            while not done.wait(0.1):
                self.s.drain()

        thread = threading.Thread(target=work)
        thread.start()
        try:
            check.service(api, gateway, self.s.keys["admin"], self.s.keys["openwebui"], wait=20)
            # It notices a client that can see everything.
            real = self.s.core._collections
            with mock.patch.object(self.s.core, "_collections", lambda conn, p: real(conn, dataclasses.replace(p, is_admin=True))):
                with self.assertRaisesRegex(check.Failed, "ISOLATION"):
                    check.service(api, gateway, self.s.keys["admin"], self.s.keys["openwebui"], wait=20)
        finally:
            done.set()
            thread.join()
        self.assertEqual(self.s.sql("SELECT 1 FROM collections WHERE collection_id LIKE 'osr-check-%%'"), [])
        self.assertEqual(self.s.sql("SELECT 1 FROM collections WHERE collection_id LIKE 'openwebui-u-%%'"), [])

    def test_metrics_need_a_key(self):
        self.assertEqual(self.s.request("GET", "/metrics", who=None)[0], 401)
        self.agent("prometheus", surface="metrics")
        self.assertIn("osr_rag_documents ", self.s.request("GET", "/metrics", who="prometheus")[1])
        self.assertEqual(self.s.request("GET", "/v1/collections", who="prometheus")[0], 401)
        self.agent("plain", surface="api")
        self.assertEqual(self.s.request("GET", "/metrics", who="plain")[0], 403)

    def test_client_list(self):
        self.collection("listed")
        self.agent("lister", "listed", groups=("g1",))
        self.assertIn("lister\tmcp\tlisted:read\tgroups: g1", self.s.client("", "list"))
        with open(self.s.settings.clients_file) as f:
            text = f.read()
        self.assertNotIn(self.s.keys["lister"], text)
        with self.assertRaises(SystemExit) as done:
            self.s.client("lister", "has", hashlib.sha256(self.s.keys["lister"].encode()).hexdigest())
        self.assertEqual(done.exception.code, 0)
        for command in (("issue", "--admin"), ("issue", "--tools", "upload"), ("grant", "nowhere")):
            with self.assertRaises(SystemExit):
                self.s.client("lister", *command)

    def test_a_damaged_client_list_admits_nobody(self):
        path = self.s.settings.clients_file
        with open(path) as f:
            good = f.read()
        try:
            with open(path, "w") as f:
                f.write("{")
            self.assertEqual(self.s.request("GET", "/v1/collections")[0], 503)
        finally:
            with open(path, "w") as f:
                f.write(good)
        self.assertEqual(self.s.request("GET", "/v1/collections")[0], 200)

    def test_logs_hold_no_query_key_or_text(self):
        self.collection("quiet")
        with self.assertLogs("osr-rag", "INFO") as logs:
            self.s.upload("quiet", "topsecretname.md", "topsecretbody")
            self.s.search("topsecretquery")
            deadline = time.monotonic() + 5
            while not any("route=/v1/search" in line for line in logs.output) and time.monotonic() < deadline:
                time.sleep(0.01)
        text = "\n".join(logs.output)
        self.assertIn("route=/v1/search", text)
        self.assertNotIn("topsecret", text)
        self.assertNotIn(self.s.keys["admin"], text)

    def test_migrations(self):
        self.assertEqual(migrate(self.s.owner, "osr-rag"), [])
        folder = Path(self.s.dir) / "migrations"
        folder.mkdir()
        text = (support.ROOT / "services/rag/osr_rag/migrations/0001_init.sql").read_text()
        (folder / "0001_init.sql").write_text(text + "\n-- edited")
        with self.assertRaisesRegex(RuntimeError, "changed after"):
            migrate(self.s.owner, directory=folder)
        (folder / "0001_init.sql").write_text(text)
        (folder / "0002_bad.sql").write_text("CREATE TABLE half (); SELECT broken;")
        with self.assertRaises(psycopg.Error):
            migrate(self.s.owner, directory=folder)
        self.assertIsNone(self.s.sql("SELECT to_regclass('half') AS t")[0]["t"])


if __name__ == "__main__":
    unittest.main(verbosity=1)
