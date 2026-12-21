-- Stage: Standalone bidirectional time_blocks (时段记录) table, fully decoupled from Windows activity monitoring.
-- Zero SQLite FOREIGN KEYs per Sync v2 invariant; strict 27-char canonical UTC GLOB checks on all *_at columns.

CREATE TABLE IF NOT EXISTS time_blocks (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    content            TEXT NOT NULL CHECK (
        length(trim(content)) >= 1
        AND content = trim(content)
        AND length(content) <= 200
    ),
    started_at         TEXT NOT NULL CHECK (started_at GLOB '????-??-??T??:??:??.??????Z'),
    ended_at           TEXT NOT NULL CHECK (
        ended_at GLOB '????-??-??T??:??:??.??????Z'
        AND ended_at > started_at
    ),
    color              TEXT NOT NULL CHECK (
        length(color) = 7
        AND substr(color, 1, 1) = '#'
        AND substr(color, 2) NOT GLOB '*[^0-9a-f]*'
    ),
    created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by         TEXT NOT NULL CHECK (length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)),
    deleted_at         TEXT DEFAULT NULL CHECK (
        deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_time_blocks_range ON time_blocks(started_at, ended_at);
CREATE INDEX IF NOT EXISTS idx_time_blocks_sync_seq ON time_blocks(sync_seq);
