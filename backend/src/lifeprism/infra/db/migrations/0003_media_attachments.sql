-- 0003_media_attachments.sql
-- Independent shared media metadata table (syncable via LWW with delete-wins-on-tie).
-- Binary payloads live outside SQLite in content-addressed immutable SHA-256 blob storage.

CREATE TABLE IF NOT EXISTS media_attachments (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    owner_type         TEXT NOT NULL CHECK (
        length(trim(owner_type)) > 0 AND owner_type = trim(owner_type)
    ),
    owner_id           TEXT NOT NULL CHECK (
        length(trim(owner_id)) > 0 AND owner_id = trim(owner_id)
    ),
    sha256             TEXT NOT NULL CHECK (
        length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    media_kind         TEXT NOT NULL CHECK (media_kind IN ('image', 'video', 'audio', 'file')),
    ext                TEXT NOT NULL CHECK (
        length(ext) BETWEEN 1 AND 16 AND ext NOT GLOB '*[^0-9a-z]*'
    ),
    mime_type          TEXT NOT NULL CHECK (
        length(trim(mime_type)) > 0 AND mime_type = trim(mime_type)
    ),
    size_bytes         INTEGER NOT NULL CHECK (size_bytes >= 0),
    sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
    transcript_text    TEXT DEFAULT NULL,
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

CREATE INDEX IF NOT EXISTS idx_media_sync_seq ON media_attachments(sync_seq);
CREATE INDEX IF NOT EXISTS idx_media_owner ON media_attachments(owner_type, owner_id);
CREATE INDEX IF NOT EXISTS idx_media_sha256 ON media_attachments(sha256);
