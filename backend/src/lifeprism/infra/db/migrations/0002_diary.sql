-- 0002_diary.sql
-- Diary bounded context tables:
--   1. diary (syncable, natural YYYY-MM-DD primary key, DVV + HLC + soft delete)
--   2. diary_conflict_copies (syncable, deterministic ID, zero-loss concurrent fallback)
--   3. diary_file_mirror_state (Windows local-only, never synced)

CREATE TABLE IF NOT EXISTS diary (
    date               TEXT PRIMARY KEY NOT NULL CHECK (length(date) = 10),
    content_md         TEXT NOT NULL DEFAULT '',
    content_hash       TEXT NOT NULL,
    word_count         INTEGER NOT NULL DEFAULT 0 CHECK (word_count >= 0),
    dot_actor          TEXT NOT NULL DEFAULT '',
    dot_seq            INTEGER NOT NULL DEFAULT 0 CHECK (dot_seq >= 0),
    version_json       TEXT NOT NULL DEFAULT '{}',
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    updated_by         TEXT NOT NULL CHECK (length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)),
    deleted_at         TEXT DEFAULT NULL,
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0),
    CHECK (
        (
            deleted_at IS NULL
            AND length(trim(dot_actor)) > 0
            AND dot_actor = trim(dot_actor)
            AND dot_seq >= 1
            AND length(content_hash) = 64
            AND content_hash NOT GLOB '*[^0-9a-f]*'
        )
        OR
        (
            deleted_at IS NOT NULL
            AND content_md = ''
            AND content_hash = ''
            AND word_count = 0
            AND dot_actor = ''
            AND dot_seq = 0
        )
    )
);

CREATE INDEX IF NOT EXISTS idx_diary_sync_seq ON diary(sync_seq);

CREATE TABLE IF NOT EXISTS diary_conflict_copies (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    diary_date         TEXT NOT NULL CHECK (length(diary_date) = 10),
    content_md         TEXT NOT NULL,
    content_hash       TEXT NOT NULL CHECK (
        length(content_hash) = 64 AND content_hash NOT GLOB '*[^0-9a-f]*'
    ),
    source_device      TEXT NOT NULL CHECK (
        length(trim(source_device)) > 0 AND source_device = trim(source_device)
    ),
    source_updated_at  TEXT NOT NULL,
    resolved_at        TEXT DEFAULT NULL,
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    updated_by         TEXT NOT NULL CHECK (
        length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
    ),
    deleted_at         TEXT DEFAULT NULL,
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_diary_conflicts_date ON diary_conflict_copies(diary_date);
CREATE INDEX IF NOT EXISTS idx_diary_conflicts_sync_seq ON diary_conflict_copies(sync_seq);

CREATE TABLE IF NOT EXISTS diary_file_mirror_state (
    diary_date         TEXT PRIMARY KEY NOT NULL CHECK (length(diary_date) = 10),
    file_mtime_ns      INTEGER NOT NULL,
    file_size          INTEGER NOT NULL DEFAULT 0 CHECK (file_size >= 0),
    last_mirrored_hash TEXT NOT NULL,
    mirrored_exists    INTEGER NOT NULL CHECK (mirrored_exists IN (0, 1)),
    last_synced_at     TEXT NOT NULL
);
