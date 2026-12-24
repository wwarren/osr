-- OSR RAG schema. All dates are UTC Unix seconds; an unknown source date is NULL.
CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE tenants (
  tenant_id text PRIMARY KEY,
  created_at bigint NOT NULL
);

CREATE TABLE principals (
  tenant_id text NOT NULL REFERENCES tenants ON DELETE CASCADE,
  principal_id text NOT NULL,
  is_admin boolean NOT NULL DEFAULT false,
  disabled boolean NOT NULL DEFAULT false,
  created_at bigint NOT NULL,
  PRIMARY KEY (tenant_id, principal_id)
);

CREATE TABLE principal_groups (
  tenant_id text NOT NULL,
  principal_id text NOT NULL,
  group_name text NOT NULL,
  PRIMARY KEY (tenant_id, principal_id, group_name),
  FOREIGN KEY (tenant_id, principal_id) REFERENCES principals ON DELETE CASCADE
);

CREATE TABLE collections (
  tenant_id text NOT NULL REFERENCES tenants ON DELETE CASCADE,
  collection_id text NOT NULL,
  description text NOT NULL DEFAULT '',
  -- Pinned when the collection is made: vectors of two models are never
  -- compared, and the column's size is fixed by this schema.
  embedding_model text NOT NULL,
  embedding_dimensions integer NOT NULL CHECK (embedding_dimensions = 1024),
  distance_metric text NOT NULL DEFAULT 'cosine' CHECK (distance_metric = 'cosine'),
  chunk_target integer NOT NULL,
  chunk_max integer NOT NULL,
  chunk_overlap integer NOT NULL,
  mime_allowlist text[] NOT NULL,
  max_top_k integer NOT NULL DEFAULT 20 CHECK (max_top_k BETWEEN 1 AND 50),
  freshness_weight real NOT NULL DEFAULT 0 CHECK (freshness_weight BETWEEN 0 AND 1),
  created_at bigint NOT NULL,
  PRIMARY KEY (tenant_id, collection_id)
);

CREATE TABLE collection_acl (
  tenant_id text NOT NULL,
  collection_id text NOT NULL,
  grantee_type text NOT NULL CHECK (grantee_type IN ('principal', 'group')),
  grantee text NOT NULL,
  permission text NOT NULL CHECK (permission IN ('read', 'write', 'admin')),
  PRIMARY KEY (tenant_id, collection_id, grantee_type, grantee),
  FOREIGN KEY (tenant_id, collection_id) REFERENCES collections ON DELETE CASCADE
);

CREATE TABLE source_connections (
  source_id text PRIMARY KEY,
  tenant_id text NOT NULL,
  collection_id text NOT NULL,
  name text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('gitea', 'git', 'filesystem', 'url')),
  uri text NOT NULL,
  branch text,
  include_globs text[] NOT NULL DEFAULT '{}',
  credential text,
  access_groups text[] NOT NULL DEFAULT '{}',
  sync_interval_seconds integer CHECK (sync_interval_seconds >= 300),
  last_sync_at bigint,
  last_attempt_at bigint,
  last_error text,
  created_at bigint NOT NULL,
  UNIQUE (tenant_id, name),
  UNIQUE (tenant_id, collection_id, source_id),
  FOREIGN KEY (tenant_id, collection_id) REFERENCES collections ON DELETE CASCADE
);

CREATE TABLE documents (
  document_id text PRIMARY KEY,
  tenant_id text NOT NULL,
  collection_id text NOT NULL,
  source text NOT NULL CHECK (source IN ('gitea', 'git', 'upload', 'filesystem', 'url')),
  source_id text,
  source_uri text NOT NULL,
  path text,
  title text NOT NULL,
  access_groups text[] NOT NULL DEFAULT '{}',
  retrieval_date bigint NOT NULL,
  source_creation_date bigint,
  source_modified_date bigint,
  ingestion_date bigint NOT NULL,
  last_verified_date bigint,
  source_creation_date_type text CHECK (source_creation_date_type IN
    ('git_history', 'document_metadata', 'html_metadata', 'http_header', 'filesystem_mtime', 'source_api')),
  source_modified_date_type text CHECK (source_modified_date_type IN
    ('git_history', 'document_metadata', 'html_metadata', 'http_header', 'filesystem_mtime', 'source_api')),
  metadata jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(metadata) = 'object'),
  content_hash text NOT NULL,
  index_revision text NOT NULL,
  version integer NOT NULL,
  current_version_id text NOT NULL,
  -- Tombstone: set when the source dropped the document or someone deleted it.
  deleted_at bigint,
  -- Deleted by a person: a sync does not bring it back; an upload does.
  suppressed boolean NOT NULL DEFAULT false,
  CHECK ((source_creation_date IS NULL) = (source_creation_date_type IS NULL)),
  CHECK ((source_modified_date IS NULL) = (source_modified_date_type IS NULL)),
  UNIQUE (tenant_id, collection_id, source_uri),
  UNIQUE (tenant_id, collection_id, document_id),
  FOREIGN KEY (tenant_id, collection_id) REFERENCES collections ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, collection_id, source_id)
    REFERENCES source_connections (tenant_id, collection_id, source_id)
);

CREATE TABLE document_versions (
  version_id text PRIMARY KEY,
  document_id text NOT NULL REFERENCES documents ON DELETE CASCADE,
  version integer NOT NULL,
  content_hash text NOT NULL,
  index_revision text NOT NULL,
  title text NOT NULL,
  retrieval_date bigint NOT NULL,
  source_creation_date bigint,
  source_modified_date bigint,
  source_creation_date_type text,
  source_modified_date_type text,
  ingestion_date bigint NOT NULL,
  metadata jsonb NOT NULL DEFAULT '{}',
  superseded_at bigint,
  -- Extracted text and section offsets; NULL once the version is superseded.
  content text,
  markdown boolean NOT NULL DEFAULT false,
  sections jsonb,
  UNIQUE (document_id, version),
  UNIQUE (document_id, version_id)
);
ALTER TABLE documents ADD FOREIGN KEY (document_id, current_version_id)
  REFERENCES document_versions (document_id, version_id) DEFERRABLE INITIALLY DEFERRED;

CREATE TABLE chunks (
  chunk_id text PRIMARY KEY,
  tenant_id text NOT NULL,
  collection_id text NOT NULL,
  document_id text NOT NULL,
  version_id text NOT NULL,
  ordinal integer NOT NULL,
  section text,
  char_start integer NOT NULL,
  char_end integer NOT NULL,
  token_count integer NOT NULL,
  content text NOT NULL,
  content_hash text NOT NULL,
  search tsvector GENERATED ALWAYS AS
    (to_tsvector('english'::regconfig, coalesce(section, '') || ' ' || content)) STORED,
  embedding vector(1024) NOT NULL,
  UNIQUE (version_id, ordinal),
  FOREIGN KEY (tenant_id, collection_id, document_id)
    REFERENCES documents (tenant_id, collection_id, document_id) ON DELETE CASCADE,
  FOREIGN KEY (document_id, version_id)
    REFERENCES document_versions (document_id, version_id) ON DELETE CASCADE
);
CREATE INDEX chunks_scope ON chunks (tenant_id, collection_id);
CREATE INDEX chunks_document ON chunks (document_id);
CREATE INDEX chunks_search ON chunks USING gin (search);
CREATE INDEX chunks_embedding ON chunks USING hnsw (embedding vector_cosine_ops);
CREATE INDEX documents_modified ON documents (tenant_id, collection_id, source_modified_date);
CREATE INDEX documents_source ON documents (source_id) WHERE source_id IS NOT NULL;

CREATE TABLE ingestion_jobs (
  job_id text PRIMARY KEY,
  tenant_id text NOT NULL,
  collection_id text NOT NULL,
  principal_id text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('upload', 'sync', 'reindex')),
  source_id text REFERENCES source_connections ON DELETE CASCADE,
  state text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'running', 'succeeded', 'failed')),
  request jsonb NOT NULL DEFAULT '{}',
  request_hash text NOT NULL,
  idempotency_key text,
  payload bytea,
  attempts integer NOT NULL DEFAULT 0,
  run_after bigint NOT NULL,
  created_at bigint NOT NULL,
  started_at bigint,
  finished_at bigint,
  result jsonb,
  error text,
  UNIQUE (tenant_id, principal_id, idempotency_key),
  FOREIGN KEY (tenant_id, collection_id) REFERENCES collections ON DELETE CASCADE
);
CREATE INDEX ingestion_jobs_queue ON ingestion_jobs (run_after, created_at) WHERE state = 'queued';
-- One waiting sync per source is enough.
CREATE UNIQUE INDEX ingestion_jobs_one_sync ON ingestion_jobs (source_id)
  WHERE kind = 'sync' AND state = 'queued';

CREATE TABLE audit_events (
  event_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  at bigint NOT NULL,
  tenant_id text NOT NULL,
  principal_id text NOT NULL,
  request_id text,
  action text NOT NULL,
  collection_id text,
  subject text,
  detail jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX audit_events_at ON audit_events (tenant_id, at);
