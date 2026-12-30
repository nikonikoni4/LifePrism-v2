-- Phase 4 Object Storage Sync local-only schema evolution:
--   1. Persistent 4-state handover/retirement freeze barrier on s3_sync_state.
--   2. Recreate s3_device_cursors adding 'snapshot' observed_head_kind, paired
--      (frozen_manifest_generation, frozen_manifest_digest) with SQLite 3-valued-logic-safe
--      COALESCE CHECK, legacy final_checkpoint cache normalization, and instance index.
--   3. Recreate s3_blob_tasks adding 'obsolete' terminal state (reactivated in place on re-ref).
--   4. Recreate s3_backup_verifications adding dual recovery proof columns
--      (recovery_proof_kind, snapshot_baseline_ref_json).
--   5. Create s3_restore_state, s3_snapshot_state, s3_snapshot_publish_intents,
--      and s3_handover_intents.

ALTER TABLE s3_sync_state ADD COLUMN handover_freeze_state TEXT NOT NULL DEFAULT 'none' CHECK (
    handover_freeze_state IN (
        'none',
        'preparing_retirement',
        'frozen_for_retirement',
        'preparing_handover'
    )
);

ALTER TABLE s3_sync_state ADD COLUMN handover_freeze_ticket_json TEXT DEFAULT NULL;

-- Recreate s3_device_cursors with 'snapshot' head kind + paired frozen manifest metadata.
CREATE TABLE s3_device_cursors_v4 (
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
        observed_head_kind IN ('none', 'manifest', 'final_checkpoint', 'snapshot')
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
    frozen_manifest_generation   INTEGER DEFAULT NULL CHECK (
        frozen_manifest_generation IS NULL OR frozen_manifest_generation >= 0
    ),
    frozen_manifest_digest       TEXT DEFAULT NULL CHECK (
        frozen_manifest_digest IS NULL
        OR (length(frozen_manifest_digest) = 64 AND frozen_manifest_digest NOT GLOB '*[^0-9a-f]*')
    ),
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
    CHECK (COALESCE((
        (frozen_manifest_generation IS NULL AND frozen_manifest_digest IS NULL)
        OR (frozen_manifest_generation = 0 AND frozen_manifest_digest IS NULL)
        OR (frozen_manifest_generation >= 1 AND frozen_manifest_digest IS NOT NULL)
    ), 0)),
    CHECK (
        (observed_head_kind = 'none'
         AND observed_manifest_generation = 0
         AND observed_manifest_etag IS NULL
         AND observed_manifest_digest IS NULL
         AND cached_manifest_json IS NULL
         AND frozen_manifest_generation IS NULL
         AND frozen_manifest_digest IS NULL
         AND observed_through_seq = 0
         AND observed_commit_id IS NULL
         AND observed_commit_digest IS NULL)
        OR (observed_head_kind = 'manifest'
            AND observed_manifest_generation >= 1
            AND observed_manifest_digest IS NOT NULL
            AND cached_manifest_json IS NOT NULL
            AND frozen_manifest_generation IS NULL
            AND frozen_manifest_digest IS NULL)
        OR (observed_head_kind = 'snapshot'
            AND observed_manifest_etag IS NULL
            AND cached_manifest_json IS NULL
            AND frozen_manifest_generation IS NULL
            AND frozen_manifest_digest IS NULL
            AND (
                (observed_manifest_generation >= 1 AND observed_manifest_digest IS NOT NULL)
                OR (observed_manifest_generation = 0 AND observed_manifest_digest IS NULL AND observed_through_seq >= 1)
            ))
        OR (observed_head_kind = 'final_checkpoint'
            AND observed_manifest_etag IS NULL
            AND observed_manifest_digest IS NULL
            AND cached_manifest_json IS NULL
            AND observed_manifest_generation = 0
            AND observed_through_seq >= 0)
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

INSERT INTO s3_device_cursors_v4 (
    vault_id,
    slot_id,
    instance_id,
    observed_head_kind,
    observed_manifest_etag,
    observed_manifest_generation,
    observed_manifest_digest,
    observed_through_seq,
    observed_commit_id,
    observed_commit_digest,
    cached_manifest_json,
    frozen_manifest_generation,
    frozen_manifest_digest,
    applied_through_seq,
    applied_commit_id,
    applied_commit_digest,
    device_name_cached,
    updated_at
)
SELECT
    vault_id,
    slot_id,
    instance_id,
    observed_head_kind,
    CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE observed_manifest_etag END,
    CASE WHEN observed_head_kind = 'final_checkpoint' THEN 0 ELSE observed_manifest_generation END,
    CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE observed_manifest_digest END,
    observed_through_seq,
    observed_commit_id,
    observed_commit_digest,
    CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE cached_manifest_json END,
    CASE
        WHEN observed_head_kind = 'final_checkpoint'
             AND observed_manifest_generation >= 1
             AND observed_manifest_digest IS NOT NULL
        THEN observed_manifest_generation
        WHEN observed_head_kind = 'final_checkpoint'
        THEN 0
        ELSE NULL
    END,
    CASE
        WHEN observed_head_kind = 'final_checkpoint'
             AND observed_manifest_generation >= 1
             AND observed_manifest_digest IS NOT NULL
        THEN observed_manifest_digest
        ELSE NULL
    END,
    applied_through_seq,
    applied_commit_id,
    applied_commit_digest,
    device_name_cached,
    updated_at
FROM s3_device_cursors;

DROP TABLE s3_device_cursors;
ALTER TABLE s3_device_cursors_v4 RENAME TO s3_device_cursors;
CREATE INDEX IF NOT EXISTS idx_s3_device_cursors_instance
    ON s3_device_cursors(vault_id, instance_id);

-- Recreate s3_blob_tasks adding 'obsolete' state (reactivated in place when active ref reappears).
CREATE TABLE s3_blob_tasks_v4 (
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
        state IN ('pending', 'in_progress', 'verified', 'installed', 'failed', 'corrupt', 'obsolete')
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

INSERT INTO s3_blob_tasks_v4 (
    task_id, vault_id, bucket_fingerprint, direction, partition, plain_sha256,
    expected_size, blinded_rel_key, source_verified_sha256, upload_id,
    lpb2_header_b64, part_layout_json, uploaded_parts_json, remote_etag,
    staged_rel_path, bytes_transferred, state, last_error, created_at, updated_at
)
SELECT
    task_id, vault_id, bucket_fingerprint, direction, partition, plain_sha256,
    expected_size, blinded_rel_key, source_verified_sha256, upload_id,
    lpb2_header_b64, part_layout_json, uploaded_parts_json, remote_etag,
    staged_rel_path, bytes_transferred, state, last_error, created_at, updated_at
FROM s3_blob_tasks;

DROP TABLE s3_blob_tasks;
ALTER TABLE s3_blob_tasks_v4 RENAME TO s3_blob_tasks;
CREATE INDEX IF NOT EXISTS idx_s3_blob_tasks_state
    ON s3_blob_tasks(vault_id, direction, state, updated_at);

-- Recreate s3_backup_verifications adding dual recovery proof kind ('genesis_chain' | 'snapshot_baseline').
CREATE TABLE s3_backup_verifications_v4 (
    verification_id            TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(verification_id)) > 0 AND verification_id = trim(verification_id)
    ),
    vault_id                   TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint         TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    roster_generation          INTEGER NOT NULL CHECK (roster_generation >= 1),
    roster_digest              TEXT NOT NULL CHECK (
        length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    checkpoint_kind            TEXT NOT NULL CHECK (checkpoint_kind IN ('commit', 'snapshot')),
    checkpoint_id              TEXT NOT NULL CHECK (length(trim(checkpoint_id)) > 0),
    commit_digest              TEXT NOT NULL CHECK (
        length(commit_digest) = 64 AND commit_digest NOT GLOB '*[^0-9a-f]*'
    ),
    slot_checkpoints_json      TEXT NOT NULL,
    recovery_proof_kind        TEXT NOT NULL DEFAULT 'genesis_chain' CHECK (
        recovery_proof_kind IN ('genesis_chain', 'snapshot_baseline')
    ),
    snapshot_baseline_ref_json TEXT DEFAULT NULL,
    history_segments_verified  INTEGER NOT NULL DEFAULT 0 CHECK (history_segments_verified >= 0),
    history_chain_complete     INTEGER NOT NULL DEFAULT 0 CHECK (history_chain_complete IN (0, 1)),
    required_blobs_digest      TEXT NOT NULL CHECK (
        length(required_blobs_digest) = 64 AND required_blobs_digest NOT GLOB '*[^0-9a-f]*'
    ),
    required_blob_count        INTEGER NOT NULL CHECK (required_blob_count >= 0),
    verified_blob_count        INTEGER NOT NULL CHECK (verified_blob_count >= 0),
    missing_blob_count         INTEGER NOT NULL CHECK (missing_blob_count >= 0),
    corrupt_blob_count         INTEGER NOT NULL CHECK (corrupt_blob_count >= 0),
    missing_blobs_json         TEXT NOT NULL,
    is_complete                INTEGER NOT NULL CHECK (is_complete IN (0, 1)),
    invalidation_reason        TEXT DEFAULT NULL,
    verified_at                TEXT NOT NULL CHECK (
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
            AND (
                (recovery_proof_kind = 'genesis_chain' AND history_chain_complete = 1)
                OR (
                    recovery_proof_kind = 'snapshot_baseline'
                    AND snapshot_baseline_ref_json IS NOT NULL
                    AND length(trim(snapshot_baseline_ref_json)) > 2
                )
            )
            AND verified_blob_count = required_blob_count
            AND missing_blob_count = 0
            AND corrupt_blob_count = 0
            AND invalidation_reason IS NULL
        )
    )
);

INSERT INTO s3_backup_verifications_v4 (
    verification_id, vault_id, bucket_fingerprint, roster_generation, roster_digest,
    checkpoint_kind, checkpoint_id, commit_digest, slot_checkpoints_json,
    recovery_proof_kind, snapshot_baseline_ref_json,
    history_segments_verified, history_chain_complete,
    required_blobs_digest, required_blob_count, verified_blob_count,
    missing_blob_count, corrupt_blob_count, missing_blobs_json,
    is_complete, invalidation_reason, verified_at
)
SELECT
    verification_id, vault_id, bucket_fingerprint, roster_generation, roster_digest,
    checkpoint_kind, checkpoint_id, commit_digest, slot_checkpoints_json,
    'genesis_chain', NULL,
    history_segments_verified, history_chain_complete,
    required_blobs_digest, required_blob_count, verified_blob_count,
    missing_blob_count, corrupt_blob_count, missing_blobs_json,
    is_complete, invalidation_reason, verified_at
FROM s3_backup_verifications;

DROP TABLE s3_backup_verifications;
ALTER TABLE s3_backup_verifications_v4 RENAME TO s3_backup_verifications;
CREATE INDEX IF NOT EXISTS idx_s3_backup_verifications_recent
    ON s3_backup_verifications(vault_id, verified_at DESC);

-- Unified restart-safe restore phase tracker (synchronized in same tx as local_meta['bootstrap_state']).
CREATE TABLE IF NOT EXISTS s3_restore_state (
    id                   INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
    phase                TEXT NOT NULL DEFAULT 'idle' CHECK (
        phase IN ('idle', 'awaiting_snapshot', 'snapshot_applied_catching_up')
    ),
    vault_id             TEXT DEFAULT NULL CHECK (
        vault_id IS NULL OR (length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*')
    ),
    bucket_fingerprint   TEXT DEFAULT NULL CHECK (
        bucket_fingerprint IS NULL
        OR (length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
    ),
    snapshot_term        INTEGER DEFAULT NULL CHECK (snapshot_term IS NULL OR snapshot_term >= 1),
    snapshot_id          TEXT DEFAULT NULL CHECK (
        snapshot_id IS NULL OR (length(trim(snapshot_id)) > 0 AND snapshot_id = trim(snapshot_id))
    ),
    snapshot_meta_digest TEXT DEFAULT NULL CHECK (
        snapshot_meta_digest IS NULL
        OR (length(snapshot_meta_digest) = 64 AND snapshot_meta_digest NOT GLOB '*[^0-9a-f]*')
    ),
    started_at           TEXT DEFAULT NULL CHECK (
        started_at IS NULL OR started_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at           TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (
        (phase = 'idle'
         AND vault_id IS NULL
         AND bucket_fingerprint IS NULL
         AND snapshot_term IS NULL
         AND snapshot_id IS NULL
         AND snapshot_meta_digest IS NULL
         AND started_at IS NULL)
        OR (phase = 'awaiting_snapshot'
            AND vault_id IS NOT NULL
            AND bucket_fingerprint IS NOT NULL
            AND snapshot_term IS NULL
            AND snapshot_id IS NULL
            AND snapshot_meta_digest IS NULL
            AND started_at IS NOT NULL)
        OR (phase = 'snapshot_applied_catching_up'
            AND vault_id IS NOT NULL
            AND bucket_fingerprint IS NOT NULL
            AND started_at IS NOT NULL
            AND (
                (snapshot_term IS NULL AND snapshot_id IS NULL AND snapshot_meta_digest IS NULL)
                OR (snapshot_term IS NOT NULL AND snapshot_id IS NOT NULL AND snapshot_meta_digest IS NOT NULL)
            ))
    )
);

-- Per-vault snapshot publish/restore anti-rollback state.
CREATE TABLE IF NOT EXISTS s3_snapshot_state (
    vault_id                   TEXT PRIMARY KEY NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint         TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    last_published_term        INTEGER DEFAULT NULL CHECK (
        last_published_term IS NULL OR last_published_term >= 1
    ),
    last_published_snapshot_id TEXT DEFAULT NULL CHECK (
        last_published_snapshot_id IS NULL
        OR (length(trim(last_published_snapshot_id)) > 0 AND last_published_snapshot_id = trim(last_published_snapshot_id))
    ),
    last_published_meta_digest TEXT DEFAULT NULL CHECK (
        last_published_meta_digest IS NULL
        OR (length(last_published_meta_digest) = 64 AND last_published_meta_digest NOT GLOB '*[^0-9a-f]*')
    ),
    last_published_latest_etag TEXT DEFAULT NULL CHECK (
        last_published_latest_etag IS NULL OR length(trim(last_published_latest_etag)) > 0
    ),
    last_published_local_seq   INTEGER DEFAULT NULL CHECK (
        last_published_local_seq IS NULL OR last_published_local_seq >= 0
    ),
    last_published_at          TEXT DEFAULT NULL CHECK (
        last_published_at IS NULL OR last_published_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    last_restored_term         INTEGER DEFAULT NULL CHECK (
        last_restored_term IS NULL OR last_restored_term >= 1
    ),
    last_restored_snapshot_id  TEXT DEFAULT NULL CHECK (
        last_restored_snapshot_id IS NULL
        OR (length(trim(last_restored_snapshot_id)) > 0 AND last_restored_snapshot_id = trim(last_restored_snapshot_id))
    ),
    last_restored_meta_digest  TEXT DEFAULT NULL CHECK (
        last_restored_meta_digest IS NULL
        OR (length(last_restored_meta_digest) = 64 AND last_restored_meta_digest NOT GLOB '*[^0-9a-f]*')
    ),
    last_restored_at           TEXT DEFAULT NULL CHECK (
        last_restored_at IS NULL OR last_restored_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at                 TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (
        (last_published_term IS NULL
         AND last_published_snapshot_id IS NULL
         AND last_published_meta_digest IS NULL
         AND last_published_latest_etag IS NULL
         AND last_published_local_seq IS NULL
         AND last_published_at IS NULL)
        OR (last_published_term IS NOT NULL
            AND last_published_snapshot_id IS NOT NULL
            AND last_published_meta_digest IS NOT NULL
            AND last_published_latest_etag IS NOT NULL
            AND last_published_local_seq IS NOT NULL
            AND last_published_at IS NOT NULL)
    ),
    CHECK (
        (last_restored_term IS NULL
         AND last_restored_snapshot_id IS NULL
         AND last_restored_meta_digest IS NULL
         AND last_restored_at IS NULL)
        OR (last_restored_term IS NOT NULL
            AND last_restored_snapshot_id IS NOT NULL
            AND last_restored_meta_digest IS NOT NULL
            AND last_restored_at IS NOT NULL)
    )
);

-- Crash-recoverable snapshot publish intent WAL (independent cross-term prev_snapshot_ref & current-term latest ETag).
CREATE TABLE IF NOT EXISTS s3_snapshot_publish_intents (
    intent_id                        TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(intent_id)) > 0 AND intent_id = trim(intent_id)
    ),
    vault_id                         TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint               TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    primary_term                     INTEGER NOT NULL CHECK (primary_term >= 1),
    snapshot_id                      TEXT NOT NULL CHECK (
        length(trim(snapshot_id)) > 0 AND snapshot_id = trim(snapshot_id)
    ),
    roster_generation                INTEGER NOT NULL CHECK (roster_generation >= 1),
    roster_digest                    TEXT NOT NULL CHECK (
        length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    expected_current_term_latest_etag TEXT DEFAULT NULL CHECK (
        expected_current_term_latest_etag IS NULL
        OR length(trim(expected_current_term_latest_etag)) > 0
    ),
    prev_snapshot_ref_json           TEXT DEFAULT NULL,
    target_meta_digest               TEXT NOT NULL CHECK (
        length(target_meta_digest) = 64 AND target_meta_digest NOT GLOB '*[^0-9a-f]*'
    ),
    target_local_seq                 INTEGER NOT NULL CHECK (target_local_seq >= 0),
    frozen_dir_rel_path              TEXT NOT NULL CHECK (length(trim(frozen_dir_rel_path)) > 0),
    frozen_parts_manifest_json       TEXT NOT NULL,
    frozen_meta_sha256               TEXT NOT NULL CHECK (
        length(frozen_meta_sha256) = 64 AND frozen_meta_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    frozen_latest_sha256             TEXT NOT NULL CHECK (
        length(frozen_latest_sha256) = 64 AND frozen_latest_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    state                            TEXT NOT NULL CHECK (
        state IN (
            'PREPARED',
            'UPLOADING_PARTS',
            'UPLOADING_META',
            'COMMITTING_LATEST',
            'CONFIRMED',
            'HALTED',
            'ABANDONED'
        )
    ),
    created_at                       TEXT NOT NULL CHECK (
        created_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at                       TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_snapshot_publish_single_active
    ON s3_snapshot_publish_intents(vault_id)
    WHERE state NOT IN ('CONFIRMED', 'ABANDONED');

-- Crash-recoverable primary handover intent WAL (supports SUPERSEDED terminal adjudication).
CREATE TABLE IF NOT EXISTS s3_handover_intents (
    intent_id                        TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(intent_id)) > 0 AND intent_id = trim(intent_id)
    ),
    vault_id                         TEXT NOT NULL CHECK (
        length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
    ),
    bucket_fingerprint               TEXT NOT NULL CHECK (
        length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
    ),
    config_revision                  INTEGER NOT NULL CHECK (config_revision >= 1),
    initiator_instance_id            TEXT NOT NULL CHECK (
        length(trim(initiator_instance_id)) > 0 AND initiator_instance_id = trim(initiator_instance_id)
    ),
    mode                             TEXT NOT NULL CHECK (mode IN ('normal', 'emergency_revoke')),
    restore_mode                     TEXT NOT NULL CHECK (restore_mode IN ('empty', 'non_empty_merge')),
    pre_merge_backup_id              TEXT DEFAULT NULL CHECK (
        pre_merge_backup_id IS NULL
        OR (length(trim(pre_merge_backup_id)) > 0 AND pre_merge_backup_id = trim(pre_merge_backup_id))
    ),
    from_slot_id                     TEXT NOT NULL CHECK (
        length(from_slot_id) = 32 AND from_slot_id NOT GLOB '*[^0-9a-f]*'
    ),
    to_slot_id                       TEXT NOT NULL CHECK (
        length(to_slot_id) = 32 AND to_slot_id NOT GLOB '*[^0-9a-f]*'
    ),
    from_term                        INTEGER NOT NULL CHECK (from_term >= 1),
    to_term                          INTEGER NOT NULL CHECK (to_term = from_term + 1),
    expected_prev_roster_generation  INTEGER NOT NULL CHECK (expected_prev_roster_generation >= 1),
    expected_prev_roster_digest      TEXT NOT NULL CHECK (
        length(expected_prev_roster_digest) = 64 AND expected_prev_roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    expected_prev_roster_etag        TEXT NOT NULL CHECK (length(trim(expected_prev_roster_etag)) > 0),
    target_roster_generation         INTEGER NOT NULL CHECK (
        target_roster_generation = expected_prev_roster_generation + 1
    ),
    target_roster_digest             TEXT NOT NULL CHECK (
        length(target_roster_digest) = 64 AND target_roster_digest NOT GLOB '*[^0-9a-f]*'
    ),
    frozen_next_roster_rel_path      TEXT NOT NULL CHECK (length(trim(frozen_next_roster_rel_path)) > 0),
    frozen_next_roster_sha256        TEXT NOT NULL CHECK (
        length(frozen_next_roster_sha256) = 64 AND frozen_next_roster_sha256 NOT GLOB '*[^0-9a-f]*'
    ),
    key_ref                          TEXT NOT NULL CHECK (
        length(trim(key_ref)) > 0 AND key_ref = trim(key_ref)
    ),
    state                            TEXT NOT NULL CHECK (
        state IN ('PREPARED', 'ROSTER_COMMITTED', 'RESTORING', 'COMPLETED', 'SUPERSEDED', 'ABORTED')
    ),
    created_at                       TEXT NOT NULL CHECK (
        created_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at                       TEXT NOT NULL CHECK (
        updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    CHECK (from_slot_id <> to_slot_id),
    CHECK (
        (restore_mode = 'empty' AND pre_merge_backup_id IS NULL)
        OR (restore_mode = 'non_empty_merge' AND pre_merge_backup_id IS NOT NULL)
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_handover_single_active
    ON s3_handover_intents(vault_id)
    WHERE state NOT IN ('COMPLETED', 'SUPERSEDED', 'ABORTED');
