-- 0001_sync_base.sql
-- Base local-only tables required by the database & sync infrastructure.
-- These tables are NEVER synced across devices.

CREATE TABLE IF NOT EXISTS local_meta (
    key   TEXT PRIMARY KEY NOT NULL,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_peer_cursors (
    peer_instance_id TEXT PRIMARY KEY NOT NULL,
    last_pulled_seq  INTEGER NOT NULL DEFAULT 0,
    last_pushed_seq  INTEGER NOT NULL DEFAULT 0,
    last_synced_at   TEXT DEFAULT NULL
);
