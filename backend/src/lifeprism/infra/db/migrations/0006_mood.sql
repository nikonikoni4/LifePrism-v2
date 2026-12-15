-- 0006_mood.sql
-- Mood bounded context tables (all syncable via standard LWW + soft delete, zero cross-table FKs):
--   1. mood_entries: score (0-100) + hard-copied mood_words_json & factors_json snapshots + note + occurred_at
--   2. mood_words: personal mood word lexicon (zero-blocking edit/delete/reorder)
--   3. mood_factors: personal impact factor lexicon (zero-blocking edit/delete/reorder)

CREATE TABLE IF NOT EXISTS mood_entries (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    score              INTEGER NOT NULL CHECK (score >= 0 AND score <= 100),
    mood_words_json    TEXT NOT NULL DEFAULT '[]',
    factors_json       TEXT NOT NULL DEFAULT '[]',
    content            TEXT NOT NULL DEFAULT '',
    occurred_at        TEXT NOT NULL CHECK (length(occurred_at) = 27),
    created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
    updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
    updated_by         TEXT NOT NULL CHECK (
        length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
    ),
    deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_mood_entries_sync_seq ON mood_entries(sync_seq);
CREATE INDEX IF NOT EXISTS idx_mood_entries_occurred_at ON mood_entries(occurred_at);

CREATE TABLE IF NOT EXISTS mood_words (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    name               TEXT NOT NULL CHECK (
        length(trim(name)) > 0 AND name = trim(name) AND length(name) <= 32
    ),
    icon               TEXT NOT NULL DEFAULT 'Sparkles' CHECK (
        length(trim(icon)) > 0 AND icon = trim(icon) AND length(icon) <= 32
    ),
    color              TEXT NOT NULL DEFAULT '#94a3b8' CHECK (
        length(color) = 7 AND substr(color, 1, 1) = '#'
    ),
    suggested_score    INTEGER NOT NULL DEFAULT 50 CHECK (
        suggested_score >= 0 AND suggested_score <= 100
    ),
    sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
    created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
    updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
    updated_by         TEXT NOT NULL CHECK (
        length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
    ),
    deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_mood_words_sync_seq ON mood_words(sync_seq);

CREATE TABLE IF NOT EXISTS mood_factors (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    name               TEXT NOT NULL CHECK (
        length(trim(name)) > 0 AND name = trim(name) AND length(name) <= 32
    ),
    sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
    created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
    updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
    updated_by         TEXT NOT NULL CHECK (
        length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
    ),
    deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
    received_from_peer TEXT DEFAULT NULL CHECK (
        received_from_peer IS NULL
        OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
    ),
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_mood_factors_sync_seq ON mood_factors(sync_seq);
