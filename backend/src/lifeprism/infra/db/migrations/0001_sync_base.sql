-- 0001_sync_base.sql
-- Base local-only tables required by the database & sync infrastructure.
-- These tables are NEVER synced across devices.

CREATE TABLE IF NOT EXISTS local_meta (
    key   TEXT PRIMARY KEY NOT NULL CHECK (length(trim(key)) > 0 AND key = trim(key)),
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_peer_cursors (
    peer_instance_id TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(peer_instance_id)) > 0 AND peer_instance_id = trim(peer_instance_id)
    ),
    last_pulled_seq  INTEGER NOT NULL DEFAULT 0 CHECK (last_pulled_seq >= 0),
    last_pushed_seq  INTEGER NOT NULL DEFAULT 0 CHECK (last_pushed_seq >= 0),
    last_synced_at   TEXT DEFAULT NULL
);
