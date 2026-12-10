-- LifePrism v2 Sync Pairing Foundation (local-only table, never synced across devices)
-- Stores SHA-256 hashes of per-device Bearer credentials bound strongly to peer_instance_id.

CREATE TABLE IF NOT EXISTS sync_paired_peers (
    peer_id TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(peer_id)) > 0 AND peer_id = trim(peer_id)
    ),
    peer_instance_id TEXT NOT NULL CHECK (
        length(trim(peer_instance_id)) > 0 AND peer_instance_id = trim(peer_instance_id)
    ),
    display_name TEXT NOT NULL CHECK (
        length(trim(display_name)) > 0
        AND display_name = trim(display_name)
        AND length(display_name) <= 128
    ),
    token_hash TEXT NOT NULL UNIQUE CHECK (
        length(token_hash) = 64 AND token_hash NOT GLOB '*[^0-9a-f]*'
    ),
    created_at TEXT NOT NULL CHECK (length(created_at) = 27),
    last_seen_at TEXT CHECK (last_seen_at IS NULL OR length(last_seen_at) = 27),
    revoked_at TEXT CHECK (revoked_at IS NULL OR length(revoked_at) = 27)
);

CREATE INDEX IF NOT EXISTS idx_sync_paired_peers_active
    ON sync_paired_peers (revoked_at, created_at);

CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_paired_peers_active_instance
    ON sync_paired_peers (peer_instance_id)
    WHERE revoked_at IS NULL;
