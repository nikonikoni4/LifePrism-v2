-- 0003_media_attachments.sql
-- Independent shared media metadata table (syncable via LWW with delete-wins-on-tie).
-- Binary payloads live outside SQLite in content-addressed immutable SHA-256 blob storage.

CREATE TABLE IF NOT EXISTS media_attachments (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(id) > 0),
    owner_type         TEXT NOT NULL CHECK (length(owner_type) > 0),
    owner_id           TEXT NOT NULL CHECK (length(owner_id) > 0),
    sha256             TEXT NOT NULL CHECK (length(sha256) = 64),
    media_kind         TEXT NOT NULL CHECK (media_kind IN ('image', 'video', 'audio', 'file')),
    ext                TEXT NOT NULL CHECK (length(ext) > 0),
    mime_type          TEXT NOT NULL CHECK (length(mime_type) > 0),
    size_bytes         INTEGER NOT NULL CHECK (size_bytes >= 0),
    sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
    transcript_text    TEXT DEFAULT NULL,
    created_at         TEXT NOT NULL,
    updated_at         TEXT NOT NULL,
    updated_by         TEXT NOT NULL CHECK (length(updated_by) > 0),
    deleted_at         TEXT DEFAULT NULL,
    received_from_peer TEXT DEFAULT NULL,
    sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
);

CREATE INDEX IF NOT EXISTS idx_media_sync_seq ON media_attachments(sync_seq);
CREATE INDEX IF NOT EXISTS idx_media_owner ON media_attachments(owner_type, owner_id);
CREATE INDEX IF NOT EXISTS idx_media_sha256 ON media_attachments(sha256);
