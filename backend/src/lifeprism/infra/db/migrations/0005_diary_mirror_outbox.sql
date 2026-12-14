-- 0005_diary_mirror_outbox.sql
-- Windows local-only Transactional Outbox for crash-safe Markdown mirroring (never synced).
-- Separates latest business demand (desired_diary_sync_seq) from the active execution plan
-- (op_id, phase, target_diary_sync_seq, expected disk fingerprints, conflict & backup receipts)
-- so newer writes can coalesce without overwriting in-flight recovery evidence.

CREATE TABLE IF NOT EXISTS diary_mirror_outbox (
    diary_date                 TEXT PRIMARY KEY NOT NULL CHECK (length(diary_date) = 10),
    desired_diary_sync_seq     INTEGER NOT NULL CHECK (desired_diary_sync_seq >= 0),
    phase                      TEXT NOT NULL CHECK (
        phase IN (
            'RECONCILE',
            'PREPARED',
            'CAPTURED',
            'APPLIED',
            'CLEANUP_PENDING',
            'NEEDS_REVIEW'
        )
    ),
    op_id                      TEXT DEFAULT NULL,
    op_type                    TEXT DEFAULT NULL CHECK (
        op_type IS NULL OR op_type IN ('write', 'delete')
    ),
    source_action              TEXT DEFAULT NULL,
    target_diary_sync_seq      INTEGER DEFAULT NULL CHECK (
        target_diary_sync_seq IS NULL OR target_diary_sync_seq >= 0
    ),
    target_content_md          TEXT NOT NULL DEFAULT '',
    target_content_hash        TEXT NOT NULL DEFAULT '',
    expected_disk_exists       INTEGER NOT NULL DEFAULT 0 CHECK (expected_disk_exists IN (0, 1)),
    expected_disk_content_hash TEXT NOT NULL DEFAULT '',
    expected_disk_raw_sha256   TEXT NOT NULL DEFAULT '',
    expected_disk_mtime_ns     INTEGER NOT NULL DEFAULT 0,
    expected_disk_size         INTEGER NOT NULL DEFAULT 0 CHECK (expected_disk_size >= 0),
    source_updated_at          TEXT DEFAULT NULL,
    conflict_id                TEXT DEFAULT NULL,
    backup_filename            TEXT DEFAULT NULL,
    absorbed_disk_raw_sha256   TEXT NOT NULL DEFAULT '',
    absorbed_disk_content_hash TEXT NOT NULL DEFAULT '',
    absorbed_source_updated_at TEXT DEFAULT NULL,
    absorbed_conflict_id       TEXT DEFAULT NULL,
    attempts                   INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    last_error_code            TEXT DEFAULT NULL,
    last_error                 TEXT DEFAULT NULL,
    next_retry_at              TEXT DEFAULT NULL,
    created_at                 TEXT NOT NULL,
    updated_at                 TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_diary_mirror_outbox_phase_retry
    ON diary_mirror_outbox(phase, next_retry_at);
