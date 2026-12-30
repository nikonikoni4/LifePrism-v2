-- Phase 3 Object Storage Sync local-only state, WAL, explicit-partition blob tasks/pins,
-- and cryptographically bound backup completeness verification tables.

ALTER TABLE sync_deferred_rows ADD COLUMN peer_instance_id TEXT DEFAULT NULL CHECK (
    peer_instance_id IS NULL
    OR (length(trim(peer_instance_id)) > 0 AND peer_instance_id = trim(peer_instance_id))
);

CREATE TABLE IF NOT EXISTS s3_sync_state (
    id                                INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
    config_revision                   INTEGER NOT NULL DEFAULT 0 CHECK (config_revision >= 0),
    bucket_fingerprint                TEXT DEFAULT NULL CHECK (
        bucket_fingerprint IS NULL
        OR (length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
    ),
    vault_id                          TEXT DEFAULT NULL CHECK (
        vault_id IS NULL
        OR (length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*')
    ),
    local_slot_id                     TEXT DEFAULT NULL CHECK (
        local_slot_id IS NULL
        OR (length(local_slot_id) = 32 AND local_slot_id NOT GLOB '*[^0-9a-f]*')
    ),
    local_role                        TEXT NOT NULL DEFAULT 'windows_primary' CHECK (
        local_role IN ('windows_primary', 'mobile_client')
    ),
    primary_term                      INTEGER NOT NULL DEFAULT 1 CHECK (primary_term >= 1),
    init_state                        TEXT NOT NULL DEFAULT 'UNCONFIGURED' CHECK (
        init_state IN (
            'UNCONFIGURED',
            'VAULT_PREPARED',
            'VAULT_CREATED',
            'ROSTER_PREPARED',
            'ROSTER_CREATED',
            'READY'
        )
    ),
    key_ref                           TEXT DEFAULT NULL CHECK (
        key_ref IS NULL OR (length(trim(key_ref)) > 0 AND key_ref = trim(key_ref))
    ),
    local_last_pushed_seq             INTEGER NOT NULL DEFAULT 0 CHECK (local_last_pushed_seq >= 0),
    local_manifest_generation         INTEGER NOT NULL DEFAULT 0 CHECK (local_manifest_generation >= 0),
    local_manifest_etag               TEXT DEFAULT NULL CHECK (
        local_manifest_etag IS NULL OR length(trim(local_manifest_etag)) > 0
    ),
    local_manifest_bytes_sha256       TEXT DEFAULT NULL CHECK (
        local_manifest_bytes_sha256 IS NULL
        OR (length(local_manifest_bytes_sha256) = 64 AND local_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*')
    ),
    local_last_commit_id              TEXT DEFAULT NULL CHECK (
        local_last_commit_id IS NULL
        OR (length(trim(local_last_commit_id)) > 0 AND local_last_commit_id = trim(local_last_commit_id))
    ),
    local_last_commit_digest          TEXT DEFAULT NULL CHECK (
        local_last_commit_digest IS NULL
        OR (length(local_last_commit_digest) = 64 AND local_last_commit_digest NOT GLOB '*[^0-9a-f]*')
    ),
    local_device_name_synced          TEXT DEFAULT NULL CHECK (
        local_device_name_synced IS NULL OR length(trim(local_device_name_synced)) > 0
    ),
    windows_primary_first_published   INTEGER NOT NULL DEFAULT 0 CHECK (windows_primary_first_published IN (0, 1)),
    frozen_init_vault_rel_path        TEXT DEFAULT NULL,
    frozen_init_vault_sha256          TEXT DEFAULT NULL CHECK (
        frozen_init_vault_sha256 IS NULL
        OR (length(frozen_init_vault_sha256) = 64 AND frozen_init_vault_sha256 NOT GLOB '*[^0-9a-f]*')
    ),
    frozen_init_roster_rel_path       TEXT DEFAULT NULL,
    frozen_init_roster_sha256         TEXT DEFAULT NULL CHECK (
        frozen_init_roster_sha256 IS NULL
        OR (length(frozen_init_roster_sha256) = 64 AND frozen_init_roster_sha256 NOT GLOB '*[^0-9a-f]*')
    ),
    frozen_init_roster_digest         TEXT DEFAULT NULL CHECK (
        frozen_init_roster_digest IS NULL
        OR (length(frozen_init_roster_digest) = 64 AND frozen_init_roster_digest NOT GLOB '*[^0-9a-f]*')
    ),
    frozen_init_roster_etag           TEXT DEFAULT NULL,
    read_only_restore_only            INTEGER NOT NULL DEFAULT 1 CHECK (read_only_restore_only IN (0, 1)),
    probe_config_revision             INTEGER DEFAULT NULL CHECK (
        probe_config_revision IS NULL OR probe_config_revision >= 0
    ),
    probe_bucket_fingerprint          TEXT DEFAULT NULL CHECK (
        probe_bucket_fingerprint IS NULL
        OR (length(probe_bucket_fingerprint) = 64 AND probe_bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
    ),
    last_capability_probe_at          TEXT DEFAULT NULL CHECK (
        last_capability_probe_at IS NULL
        OR last_capability_probe_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    capability_report_json            TEXT DEFAULT NULL,
    remote_halt_reason                TEXT DEFAULT NULL CHECK (
        remote_halt_reason IS NULL OR length(trim(remote_halt_reason)) > 0
    ),
    backup_status                     TEXT NOT NULL DEFAULT 'unconfigured' CHECK (
        backup_status IN (
            'unconfigured',
            'metadata_published',
            'blobs_pending',
            'blobs_verified',
            'backup_complete',
            'halted'
        )
    ),
    updated_at                        TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (
        (local_last_commit_id IS NULL AND local_last_commit_digest IS NULL AND local_last_pushed_seq = 0)
        OR (local_last_commit_id IS NOT NULL AND local_last_commit_digest IS NOT NULL AND local_last_pushed_seq >= 1)
    ),
    CHECK (
        (local_manifest_generation = 0 AND local_manifest_etag IS NULL AND local_manifest_bytes_sha256 IS NULL)
        OR (local_manifest_generation >= 1 AND local_manifest_etag IS NOT NULL AND local_manifest_bytes_sha256 IS NOT NULL)
    ),
    CHECK (
        read_only_restore_only = 1
        OR (
            probe_config_revision IS NOT NULL
            AND probe_config_revision = config_revision
            AND probe_bucket_fingerprint IS NOT NULL
            AND bucket_fingerprint IS NOT NULL
            AND probe_bucket_fingerprint = bucket_fingerprint
        )
    ),
    CHECK (
        (init_state = 'UNCONFIGURED')
        OR (vault_id IS NOT NULL AND bucket_fingerprint IS NOT NULL AND config_revision >= 1)
    ),
    CHECK (
        read_only_restore_only = 1
        OR init_state = 'UNCONFIGURED'
        OR (local_slot_id IS NOT NULL AND key_ref IS NOT NULL)
    ),
    CHECK (
        init_state != 'VAULT_PREPARED'
        OR (
            local_slot_id IS NOT NULL
            AND key_ref IS NOT NULL
            AND frozen_init_vault_rel_path IS NOT NULL
            AND frozen_init_vault_sha256 IS NOT NULL
        )
    ),
    CHECK (
        init_state != 'VAULT_CREATED'
        OR (
            local_slot_id IS NOT NULL
            AND key_ref IS NOT NULL
            AND frozen_init_vault_sha256 IS NOT NULL
        )
    ),
    CHECK (
        init_state != 'ROSTER_PREPARED'
        OR (
            local_slot_id IS NOT NULL
            AND key_ref IS NOT NULL
            AND frozen_init_vault_sha256 IS NOT NULL
            AND frozen_init_roster_rel_path IS NOT NULL
            AND frozen_init_roster_sha256 IS NOT NULL
            AND frozen_init_roster_digest IS NOT NULL
        )
    ),
    CHECK (
        init_state != 'ROSTER_CREATED'
        OR (
            local_slot_id IS NOT NULL
            AND key_ref IS NOT NULL
            AND frozen_init_roster_sha256 IS NOT NULL
            AND frozen_init_roster_digest IS NOT NULL
        )
    ),
    CHECK (
        init_state != 'READY'
        OR key_ref IS NOT NULL
    )
);

CREATE TABLE IF NOT EXISTS s3_roster_checkpoints (
    vault_id                TEXT PRIMARY KEY NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint      TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    roster_generation       INTEGER NOT NULL CHECK (roster_generation >= 1),
    roster_digest           TEXT NOT NULL CHECK (
        length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    primary_term            INTEGER NOT NULL CHECK (primary_term >= 1),
    active_primary_slot_id  TEXT NOT NULL CHECK (
        length(active_primary_slot_id) = 32 AND active_primary_slot_id NOT GLOB '*[^0-9a-f]*'
    ),
    verified_roster_json    TEXT NOT NULL CHECK (length(verified_roster_json) > 2),
    roster_etag             TEXT DEFAULT NULL CHECK (
        roster_etag IS NULL OR length(trim(roster_etag)) > 0
    ),
    updated_at              TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    )
);

CREATE TABLE IF NOT EXISTS s3_device_cursors (
    vault_id                     TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    slot_id                      TEXT NOT NULL CHECK (
        length(slot_id) = 32 AND slot_id NOT GLOB '*[^0-9a-f]*'
    ),
    instance_id                  TEXT NOT NULL CHECK (
        length(trim(instance_id)) > 0 AND instance_id = trim(instance_id)
    ),
    observed_head_kind           TEXT NOT NULL DEFAULT 'none' CHECK (
        observed_head_kind IN ('none', 'manifest', 'final_checkpoint')
    ),
    observed_manifest_etag       TEXT DEFAULT NULL CHECK (
        observed_manifest_etag IS NULL OR length(trim(observed_manifest_etag)) > 0
    ),
    observed_manifest_generation INTEGER NOT NULL DEFAULT 0 CHECK (observed_manifest_generation >= 0),
    observed_manifest_digest     TEXT DEFAULT NULL CHECK (
        observed_manifest_digest IS NULL
        OR (length(observed_manifest_digest) = 64 AND observed_manifest_digest NOT GLOB '*[^0-9a-f]*')
    ),
    observed_through_seq         INTEGER NOT NULL DEFAULT 0 CHECK (observed_through_seq >= 0),
    observed_commit_id           TEXT DEFAULT NULL CHECK (
        observed_commit_id IS NULL
        OR (length(trim(observed_commit_id)) > 0 AND observed_commit_id = trim(observed_commit_id))
    ),
    observed_commit_digest       TEXT DEFAULT NULL CHECK (
        observed_commit_digest IS NULL
        OR (length(observed_commit_digest) = 64 AND observed_commit_digest NOT GLOB '*[^0-9a-f]*')
    ),
    cached_manifest_json         TEXT DEFAULT NULL,
    applied_through_seq          INTEGER NOT NULL DEFAULT 0 CHECK (applied_through_seq >= 0),
    applied_commit_id            TEXT DEFAULT NULL CHECK (
        applied_commit_id IS NULL
        OR (length(trim(applied_commit_id)) > 0 AND applied_commit_id = trim(applied_commit_id))
    ),
    applied_commit_digest        TEXT DEFAULT NULL CHECK (
        applied_commit_digest IS NULL
        OR (length(applied_commit_digest) = 64 AND applied_commit_digest NOT GLOB '*[^0-9a-f]*')
    ),
    device_name_cached           TEXT DEFAULT NULL,
    updated_at                   TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    PRIMARY KEY (vault_id, slot_id),
    CHECK (applied_through_seq <= observed_through_seq),
    CHECK (
        applied_through_seq < observed_through_seq
        OR (
            applied_commit_id IS observed_commit_id
            AND applied_commit_digest IS observed_commit_digest
        )
    ),
    CHECK (
        (observed_head_kind = 'none'
         AND observed_manifest_generation = 0
         AND observed_manifest_etag IS NULL
         AND observed_manifest_digest IS NULL
         AND cached_manifest_json IS NULL
         AND observed_through_seq = 0
         AND observed_commit_id IS NULL
         AND observed_commit_digest IS NULL)
        OR (observed_head_kind = 'manifest'
            AND observed_manifest_generation >= 1
            AND observed_manifest_digest IS NOT NULL
            AND cached_manifest_json IS NOT NULL)
        OR (observed_head_kind = 'final_checkpoint'
            AND observed_through_seq >= 1
            AND observed_commit_id IS NOT NULL
            AND observed_commit_digest IS NOT NULL)
    ),
    CHECK (
        (observed_commit_id IS NULL AND observed_commit_digest IS NULL AND observed_through_seq = 0)
        OR (observed_commit_id IS NOT NULL AND observed_commit_digest IS NOT NULL AND observed_through_seq >= 1)
    ),
    CHECK (
        (applied_commit_id IS NULL AND applied_commit_digest IS NULL AND applied_through_seq = 0)
        OR (applied_commit_id IS NOT NULL AND applied_commit_digest IS NOT NULL AND applied_through_seq >= 1)
    )
);

CREATE TABLE IF NOT EXISTS s3_outbox_commits (
    wal_id                         TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(wal_id)) > 0 AND wal_id = trim(wal_id)
    ),
    vault_id                       TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint             TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    slot_id                        TEXT NOT NULL CHECK (
        length(slot_id) = 32 AND slot_id NOT GLOB '*[^0-9a-f]*'
    ),
    primary_term                   INTEGER NOT NULL CHECK (primary_term >= 1),
    wal_kind                       TEXT NOT NULL CHECK (wal_kind IN ('data', 'metadata_only')),
    is_initial_manifest            INTEGER NOT NULL CHECK (is_initial_manifest IN (0, 1)),
    expected_manifest_etag         TEXT DEFAULT NULL CHECK (
        expected_manifest_etag IS NULL OR length(trim(expected_manifest_etag)) > 0
    ),
    expected_manifest_bytes_sha256 TEXT DEFAULT NULL CHECK (
        expected_manifest_bytes_sha256 IS NULL
        OR (length(expected_manifest_bytes_sha256) = 64 AND expected_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*')
    ),
    expected_manifest_generation   INTEGER NOT NULL CHECK (expected_manifest_generation >= 0),
    target_manifest_generation     INTEGER NOT NULL CHECK (target_manifest_generation >= 1),
    prev_commit_id                 TEXT DEFAULT NULL CHECK (
        prev_commit_id IS NULL
        OR (length(trim(prev_commit_id)) > 0 AND prev_commit_id = trim(prev_commit_id))
    ),
    prev_commit_digest             TEXT DEFAULT NULL CHECK (
        prev_commit_digest IS NULL
        OR (length(prev_commit_digest) = 64 AND prev_commit_digest NOT GLOB '*[^0-9a-f]*')
    ),
    target_commit_id               TEXT DEFAULT NULL CHECK (
        target_commit_id IS NULL
        OR (length(trim(target_commit_id)) > 0 AND target_commit_id = trim(target_commit_id))
    ),
    target_commit_digest           TEXT DEFAULT NULL CHECK (
        target_commit_digest IS NULL
        OR (length(target_commit_digest) = 64 AND target_commit_digest NOT GLOB '*[^0-9a-f]*')
    ),
    from_seq_exclusive             INTEGER NOT NULL CHECK (from_seq_exclusive >= 0),
    through_seq_inclusive          INTEGER NOT NULL CHECK (through_seq_inclusive >= from_seq_exclusive),
    frozen_device_name             TEXT NOT NULL CHECK (length(trim(frozen_device_name)) > 0),
    frozen_manifest_rel_path       TEXT NOT NULL CHECK (length(trim(frozen_manifest_rel_path)) > 0),
    frozen_manifest_bytes_sha256   TEXT NOT NULL CHECK (
        length(frozen_manifest_bytes_sha256) = 64 AND frozen_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    segments_manifest_json         TEXT NOT NULL,
    required_blobs_json            TEXT NOT NULL,
    state                          TEXT NOT NULL CHECK (
        state IN (
            'PREPARED',
            'UPLOADING_BLOBS',
            'UPLOADING_SEGMENTS',
            'COMMITTING_MANIFEST',
            'CONFIRMED',
            'HALTED',
            'ABANDONED'
        )
    ),
    created_at                     TEXT NOT NULL CHECK (
        created_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at                     TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (target_manifest_generation = expected_manifest_generation + 1),
    CHECK (
        (is_initial_manifest = 1
         AND expected_manifest_generation = 0
         AND expected_manifest_etag IS NULL
         AND expected_manifest_bytes_sha256 IS NULL
         AND prev_commit_id IS NULL
         AND prev_commit_digest IS NULL
         AND from_seq_exclusive = 0)
        OR (is_initial_manifest = 0
            AND expected_manifest_generation >= 1
            AND expected_manifest_etag IS NOT NULL
            AND expected_manifest_bytes_sha256 IS NOT NULL)
    ),
    CHECK (
        (prev_commit_id IS NULL AND prev_commit_digest IS NULL AND from_seq_exclusive = 0)
        OR (prev_commit_id IS NOT NULL AND prev_commit_digest IS NOT NULL AND from_seq_exclusive >= 1)
    ),
    CHECK (
        (target_commit_id IS NULL AND target_commit_digest IS NULL AND through_seq_inclusive = 0)
        OR (target_commit_id IS NOT NULL AND target_commit_digest IS NOT NULL AND through_seq_inclusive >= 1)
    ),
    CHECK (
        (wal_kind = 'data'
         AND through_seq_inclusive > from_seq_exclusive
         AND target_commit_id IS NOT NULL
         AND target_commit_digest IS NOT NULL)
        OR (wal_kind = 'metadata_only'
            AND through_seq_inclusive = from_seq_exclusive
            AND target_commit_id IS prev_commit_id
            AND target_commit_digest IS prev_commit_digest)
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_outbox_single_active
    ON s3_outbox_commits(vault_id, slot_id)
    WHERE state NOT IN ('CONFIRMED', 'ABANDONED');

CREATE TABLE IF NOT EXISTS s3_blob_tasks (
    task_id                TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(task_id)) > 0 AND task_id = trim(task_id)
    ),
    vault_id               TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint     TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    direction              TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
    partition              TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
    plain_sha256           TEXT NOT NULL CHECK (
        length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    expected_size          INTEGER NOT NULL CHECK (expected_size >= 0),
    blinded_rel_key        TEXT NOT NULL CHECK (length(trim(blinded_rel_key)) > 0),
    source_verified_sha256 TEXT DEFAULT NULL CHECK (
        source_verified_sha256 IS NULL
        OR (length(source_verified_sha256) = 64 AND source_verified_sha256 NOT GLOB '*[^0-9a-f]*')
    ),
    upload_id              TEXT DEFAULT NULL,
    lpb2_header_b64        TEXT DEFAULT NULL,
    part_layout_json       TEXT DEFAULT NULL,
    uploaded_parts_json    TEXT NOT NULL DEFAULT '[]',
    remote_etag            TEXT DEFAULT NULL,
    staged_rel_path        TEXT DEFAULT NULL,
    bytes_transferred      INTEGER NOT NULL DEFAULT 0 CHECK (bytes_transferred >= 0),
    state                  TEXT NOT NULL CHECK (
        state IN ('pending', 'in_progress', 'verified', 'installed', 'failed', 'corrupt')
    ),
    last_error             TEXT DEFAULT NULL,
    created_at             TEXT NOT NULL CHECK (
        created_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at             TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    UNIQUE (vault_id, bucket_fingerprint, direction, partition, plain_sha256)
);
CREATE INDEX IF NOT EXISTS idx_s3_blob_tasks_state
    ON s3_blob_tasks(vault_id, direction, state, updated_at);

CREATE TABLE IF NOT EXISTS s3_blob_pins (
    pin_id          TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(pin_id)) > 0 AND pin_id = trim(pin_id)
    ),
    vault_id        TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    direction       TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
    partition       TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
    plain_sha256    TEXT NOT NULL CHECK (
        length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    expected_size   INTEGER NOT NULL CHECK (expected_size >= 0),
    owner_kind      TEXT NOT NULL CHECK (owner_kind IN ('wal_staging', 'wal', 'business_row', 'snapshot')),
    owner_id        TEXT NOT NULL CHECK (length(trim(owner_id)) > 0 AND owner_id = trim(owner_id)),
    ref_version     TEXT NOT NULL CHECK (length(trim(ref_version)) > 0),
    local_sync_seq  INTEGER DEFAULT NULL CHECK (local_sync_seq IS NULL OR local_sync_seq >= 0),
    state           TEXT NOT NULL CHECK (state IN ('active', 'released')),
    created_at      TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at      TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    CHECK (
        (direction = 'upload' AND owner_kind IN ('wal_staging', 'wal', 'snapshot'))
        OR (direction = 'download' AND owner_kind = 'business_row')
    ),
    UNIQUE (vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
);
CREATE INDEX IF NOT EXISTS idx_s3_blob_pins_lease
    ON s3_blob_pins(direction, partition, plain_sha256, state);

CREATE TABLE IF NOT EXISTS s3_uploaded_blobs (
    vault_id               TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint     TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    partition              TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
    plain_sha256           TEXT NOT NULL CHECK (
        length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    blinded_rel_key        TEXT NOT NULL CHECK (length(trim(blinded_rel_key)) > 0),
    plain_size             INTEGER NOT NULL CHECK (plain_size >= 0),
    ciphertext_size        INTEGER NOT NULL CHECK (ciphertext_size >= 64),
    remote_etag            TEXT NOT NULL CHECK (length(trim(remote_etag)) > 0),
    full_verified          INTEGER NOT NULL DEFAULT 0 CHECK (full_verified IN (0, 1)),
    full_verified_at       TEXT DEFAULT NULL CHECK (
        full_verified_at IS NULL
        OR full_verified_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    last_verified_at       TEXT NOT NULL CHECK (
        last_verified_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    PRIMARY KEY (vault_id, bucket_fingerprint, partition, plain_sha256),
    CHECK (
        (full_verified = 0 AND full_verified_at IS NULL)
        OR (full_verified = 1 AND full_verified_at IS NOT NULL)
    )
);

CREATE TABLE IF NOT EXISTS s3_backup_verifications (
    verification_id           TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(verification_id)) > 0 AND verification_id = trim(verification_id)
    ),
    vault_id                  TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint        TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    roster_generation         INTEGER NOT NULL CHECK (roster_generation >= 1),
    roster_digest             TEXT NOT NULL CHECK (
        length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    checkpoint_kind           TEXT NOT NULL CHECK (checkpoint_kind IN ('commit', 'snapshot')),
    checkpoint_id             TEXT NOT NULL CHECK (length(trim(checkpoint_id)) > 0),
    commit_digest             TEXT NOT NULL CHECK (
        length(commit_digest) = 64 AND commit_digest NOT GLOB '*[^0-9a-f]*'
    ),
    slot_checkpoints_json     TEXT NOT NULL,
    history_segments_verified INTEGER NOT NULL DEFAULT 0 CHECK (history_segments_verified >= 0),
    history_chain_complete    INTEGER NOT NULL DEFAULT 0 CHECK (history_chain_complete IN (0, 1)),
    required_blobs_digest     TEXT NOT NULL CHECK (
        length(required_blobs_digest) = 64 AND required_blobs_digest NOT GLOB '*[^0-9a-f]*'
    ),
    required_blob_count       INTEGER NOT NULL CHECK (required_blob_count >= 0),
    verified_blob_count       INTEGER NOT NULL CHECK (verified_blob_count >= 0),
    missing_blob_count        INTEGER NOT NULL CHECK (missing_blob_count >= 0),
    corrupt_blob_count        INTEGER NOT NULL CHECK (corrupt_blob_count >= 0),
    missing_blobs_json        TEXT NOT NULL,
    is_complete               INTEGER NOT NULL CHECK (is_complete IN (0, 1)),
    invalidation_reason       TEXT DEFAULT NULL,
    verified_at               TEXT NOT NULL CHECK (
        verified_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (verified_blob_count + missing_blob_count + corrupt_blob_count <= required_blob_count),
    CHECK (
        (
            is_complete = 0
            AND invalidation_reason IS NOT NULL
            AND length(trim(invalidation_reason)) > 0
        )
        OR (
            is_complete = 1
            AND history_chain_complete = 1
            AND verified_blob_count = required_blob_count
            AND missing_blob_count = 0
            AND corrupt_blob_count = 0
            AND invalidation_reason IS NULL
        )
    )
);
CREATE INDEX IF NOT EXISTS idx_s3_backup_verifications_recent
    ON s3_backup_verifications(vault_id, verified_at DESC);
