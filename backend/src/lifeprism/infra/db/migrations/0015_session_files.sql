-- Logical key "default" is shared even if both devices created a local UUID before pairing.
CREATE TABLE chat_session_files (
    id TEXT PRIMARY KEY NOT NULL,
    trace_id TEXT NOT NULL,
    sha256 TEXT NOT NULL CHECK(length(sha256)=64),
    size_bytes INTEGER NOT NULL CHECK(size_bytes > 0),
    format_version INTEGER NOT NULL CHECK(format_version=1),
    created_at TEXT NOT NULL CHECK(created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at TEXT NOT NULL CHECK(updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by TEXT NOT NULL,
    deleted_at TEXT CHECK(deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK(sync_seq>=0)
);
CREATE INDEX chat_session_changes ON chat_session_files(sync_seq);
CREATE INDEX chat_session_sha ON chat_session_files(sha256);
-- The currently installed file may lag behind the LWW winner while offline.
ALTER TABLE chat_sessions ADD COLUMN installed_sha TEXT;
ALTER TABLE chat_sessions ADD COLUMN generation INTEGER NOT NULL DEFAULT 0;
-- Preserve device-local counts for executions in a losing branch.
ALTER TABLE chat_runs ADD COLUMN archived INTEGER NOT NULL DEFAULT 0 CHECK(archived IN (0,1));
