-- Phase 1 Object Storage Sync Foundation:
-- 1. Drop SQLite activity queue triggers so pure-sync restore has zero queue side effects.
-- 2. Add local-only tables for inbound dual watermarks, immutable mobile type creation proofs,
--    recoverable accepted mobile type creations, unedited placeholder seed markers,
--    immutable deferred dependency rows, and versioned publish outbox.

DROP TRIGGER IF EXISTS queue_new_activity;
DROP TRIGGER IF EXISTS queue_changed_activity;

CREATE TABLE IF NOT EXISTS sync_inbound_watermarks (
    source_scope         TEXT NOT NULL CHECK (
        length(trim(source_scope)) > 0 AND source_scope = trim(source_scope)
    ),
    source_actor_id      TEXT NOT NULL CHECK (
        length(trim(source_actor_id)) > 0 AND source_actor_id = trim(source_actor_id)
    ),
    received_through_seq INTEGER NOT NULL DEFAULT 0 CHECK (received_through_seq >= 0),
    resolved_through_seq INTEGER NOT NULL DEFAULT 0 CHECK (
        resolved_through_seq >= 0 AND resolved_through_seq <= received_through_seq
    ),
    updated_at           TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    PRIMARY KEY (source_scope, source_actor_id)
);

CREATE TABLE IF NOT EXISTS mobile_type_creations (
    type_pk             TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(type_pk)) > 0 AND type_pk = trim(type_pk)
    ),
    creator_instance_id TEXT NOT NULL CHECK (
        length(trim(creator_instance_id)) > 0 AND creator_instance_id = trim(creator_instance_id)
    ),
    original_sync_seq   INTEGER NOT NULL UNIQUE CHECK (original_sync_seq >= 1),
    original_row_json   TEXT NOT NULL,
    event_digest        TEXT NOT NULL CHECK (
        length(event_digest) = 64 AND event_digest NOT GLOB '*[^0-9a-f]*'
    ),
    created_at          TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z')
);
CREATE INDEX IF NOT EXISTS idx_mobile_type_creations_seq
    ON mobile_type_creations(original_sync_seq);

CREATE TABLE IF NOT EXISTS accepted_mobile_type_creations (
    type_pk             TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(type_pk)) > 0 AND type_pk = trim(type_pk)
    ),
    creator_instance_id TEXT NOT NULL CHECK (
        length(trim(creator_instance_id)) > 0 AND creator_instance_id = trim(creator_instance_id)
    ),
    event_digest        TEXT NOT NULL CHECK (
        length(event_digest) = 64 AND event_digest NOT GLOB '*[^0-9a-f]*'
    ),
    accepted_at         TEXT NOT NULL CHECK (accepted_at GLOB '????-??-??T??:??:??.??????Z')
);

CREATE TABLE IF NOT EXISTS local_placeholder_seeds (
    table_name           TEXT NOT NULL CHECK (
        length(trim(table_name)) > 0 AND table_name = trim(table_name)
    ),
    pk                   TEXT NOT NULL CHECK (
        length(trim(pk)) > 0 AND pk = trim(pk)
    ),
    initial_updated_at   TEXT NOT NULL CHECK (
        initial_updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    initial_payload_hash TEXT NOT NULL CHECK (
        length(initial_payload_hash) = 64 AND initial_payload_hash NOT GLOB '*[^0-9a-f]*'
    ),
    created_at           TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    PRIMARY KEY (table_name, pk)
);

CREATE TABLE IF NOT EXISTS sync_deferred_rows (
    deferred_id              TEXT PRIMARY KEY NOT NULL CHECK (
        length(trim(deferred_id)) > 0 AND deferred_id = trim(deferred_id)
    ),
    source_scope             TEXT NOT NULL CHECK (
        length(trim(source_scope)) > 0 AND source_scope = trim(source_scope)
    ),
    source_actor_id          TEXT NOT NULL CHECK (
        length(trim(source_actor_id)) > 0 AND source_actor_id = trim(source_actor_id)
    ),
    commit_id                TEXT DEFAULT NULL,
    table_name               TEXT NOT NULL CHECK (
        length(trim(table_name)) > 0 AND table_name = trim(table_name)
    ),
    pk                       TEXT NOT NULL CHECK (
        length(trim(pk)) > 0 AND pk = trim(pk)
    ),
    row_sync_seq             INTEGER NOT NULL CHECK (row_sync_seq >= 1),
    raw_row_json             TEXT NOT NULL,
    raw_row_digest           TEXT NOT NULL CHECK (
        length(raw_row_digest) = 64 AND raw_row_digest NOT GLOB '*[^0-9a-f]*'
    ),
    trusted_role             TEXT NOT NULL CHECK (
        trusted_role IN ('windows_primary', 'mobile_client')
    ),
    channel_peer_id          TEXT NOT NULL CHECK (
        length(trim(channel_peer_id)) > 0 AND channel_peer_id = trim(channel_peer_id)
    ),
    auth_proof_json          TEXT NOT NULL,
    depends_on_table         TEXT NOT NULL CHECK (
        length(trim(depends_on_table)) > 0 AND depends_on_table = trim(depends_on_table)
    ),
    depends_on_pk            TEXT NOT NULL CHECK (
        length(trim(depends_on_pk)) > 0 AND depends_on_pk = trim(depends_on_pk)
    ),
    required_type_updated_at TEXT DEFAULT NULL CHECK (
        required_type_updated_at IS NULL
        OR required_type_updated_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    required_type_deleted_at TEXT DEFAULT NULL CHECK (
        required_type_deleted_at IS NULL
        OR required_type_deleted_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    required_type_updated_by TEXT DEFAULT NULL,
    required_type_digest     TEXT DEFAULT NULL CHECK (
        required_type_digest IS NULL
        OR (length(required_type_digest) = 64 AND required_type_digest NOT GLOB '*[^0-9a-f]*')
    ),
    reason_code              TEXT NOT NULL CHECK (
        reason_code IN (
            'MISSING_TYPE',
            'STALE_TYPE_SCHEMA',
            'INVALID_FIELD_VALUE',
            'IMMUTABLE_FIELD_VIOLATION',
            'UNVERIFIED_LEGACY_TYPE_CREATION'
        )
    ),
    status                   TEXT NOT NULL CHECK (
        status IN ('pending', 'resolved', 'quarantined')
    ),
    last_error               TEXT DEFAULT NULL,
    created_at               TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at               TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    UNIQUE (source_scope, source_actor_id, table_name, pk, row_sync_seq, raw_row_digest)
);
CREATE INDEX IF NOT EXISTS idx_sync_deferred_pending_dep
    ON sync_deferred_rows(status, depends_on_table, depends_on_pk, created_at);
CREATE INDEX IF NOT EXISTS idx_sync_deferred_scope_status_seq
    ON sync_deferred_rows(source_scope, source_actor_id, status, row_sync_seq);

CREATE TABLE IF NOT EXISTS sync_publish_outbox (
    destination_key TEXT NOT NULL CHECK (
        length(trim(destination_key)) > 0 AND destination_key = trim(destination_key)
    ),
    table_name      TEXT NOT NULL CHECK (
        length(trim(table_name)) > 0 AND table_name = trim(table_name)
    ),
    pk              TEXT NOT NULL CHECK (
        length(trim(pk)) > 0 AND pk = trim(pk)
    ),
    sync_seq        INTEGER NOT NULL CHECK (sync_seq >= 1),
    priority        TEXT NOT NULL CHECK (
        priority IN ('interactive', 'background_activity', 'merge', 'lan_relay')
    ),
    created_at      TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    PRIMARY KEY (destination_key, table_name, pk, sync_seq)
);
CREATE INDEX IF NOT EXISTS idx_sync_publish_outbox_dest_seq
    ON sync_publish_outbox(destination_key, sync_seq);
