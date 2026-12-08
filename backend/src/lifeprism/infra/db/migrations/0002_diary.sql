-- 0002_diary.sql
-- Diary bounded context tables:
--   1. diary (syncable, natural YYYY-MM-DD primary key, DVV + HLC + soft delete)
--   2. diary_conflict_copies (syncable, deterministic ID, zero-loss concurrent fallback)
--   3. diary_file_mirror_state (Windows local-only, never synced)

CREATE TABLE IF NOT EXISTS diary (
    date               TEXT PRIMARY KEY NOT NULL,
    content_md         TEXT NOT NULL DEFAULT '',
    content_hash       TEXT NOT NULL,
    word_count         INTEGER NOT NULL DEFAULT 0,
    dot_actor          TEXT NOT NULL DEFAULT '',
    dot_seq            INTEGER NOT NULL DEFAULT 0,
    version_json       TEXT NOT NULL DEFAULT '{}',
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    updated_by         TEXT NOT NULL,
    deleted_at         TEXT DEFAULT NULL,
    received_from_peer TEXT DEFAULT NULL,
    sync_seq           INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_diary_sync_seq ON diary(sync_seq);

CREATE TABLE IF NOT EXISTS diary_conflict_copies (
    id                 TEXT PRIMARY KEY NOT NULL,
    diary_date         TEXT NOT NULL,
    content_md         TEXT NOT NULL,
    content_hash       TEXT NOT NULL,
    source_device      TEXT NOT NULL,
    source_updated_at  TEXT NOT NULL,
    resolved_at        TEXT DEFAULT NULL,
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    updated_by         TEXT NOT NULL,
    deleted_at         TEXT DEFAULT NULL,
    received_from_peer TEXT DEFAULT NULL,
    sync_seq           INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_diary_conflicts_date ON diary_conflict_copies(diary_date);
CREATE INDEX IF NOT EXISTS idx_diary_conflicts_sync_seq ON diary_conflict_copies(sync_seq);

CREATE TABLE IF NOT EXISTS diary_file_mirror_state (
    diary_date         TEXT PRIMARY KEY NOT NULL,
    file_mtime_ns      INTEGER NOT NULL,
    last_mirrored_hash TEXT NOT NULL,
    mirrored_exists    INTEGER NOT NULL,
    last_synced_at     TEXT NOT NULL
);
