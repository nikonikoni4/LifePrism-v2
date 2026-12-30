-- 0024_sync_device_identity.sql
-- Local-only known device directory for human-readable names & scope isolation.
-- NEVER synced across devices as a business table.

CREATE TABLE IF NOT EXISTS sync_known_devices (
    scope         TEXT NOT NULL CHECK (
        length(trim(scope)) > 0 AND scope = trim(scope) AND length(scope) <= 128
    ),
    instance_id   TEXT NOT NULL CHECK (
        length(trim(instance_id)) > 0
        AND instance_id = trim(instance_id)
        AND length(instance_id) <= 128
    ),
    display_name  TEXT NOT NULL CHECK (
        length(trim(display_name)) > 0
        AND display_name = trim(display_name)
        AND length(display_name) <= 128
    ),
    platform      TEXT NOT NULL CHECK (platform IN ('windows', 'ios', 'unknown')),
    last_seen_at  TEXT DEFAULT NULL CHECK (
        last_seen_at IS NULL OR last_seen_at GLOB '????-??-??T??:??:??.??????Z'
    ),
    updated_at    TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    PRIMARY KEY (scope, instance_id)
);

CREATE INDEX IF NOT EXISTS idx_sync_known_devices_instance
    ON sync_known_devices (instance_id, updated_at DESC);
