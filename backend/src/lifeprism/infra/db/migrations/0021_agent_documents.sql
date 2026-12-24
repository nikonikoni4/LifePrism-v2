-- Only the shared prompt and preserved concurrent revisions. Empty content clears the prompt.
CREATE TABLE agent_documents (
    id TEXT PRIMARY KEY NOT NULL,
    content_md TEXT NOT NULL,
    version_json TEXT NOT NULL,
    created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by TEXT NOT NULL,
    deleted_at TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z') CHECK (deleted_at IS NULL),
    received_from_peer TEXT DEFAULT NULL,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
CREATE INDEX agent_document_changes ON agent_documents(sync_seq);
