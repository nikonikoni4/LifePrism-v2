-- 0007_values_commitments.sql
-- Values & Commitments bounded context tables (all syncable via standard LWW + soft delete, zero cross-table FKs):
--   1. core_values: L1 personal core values with spatial anchors & pigment palette
--   2. value_scenarios: L2/Focus situation & role practices linked softly by value_id
--   3. value_filaments: optional tension links between two core values
--   4. commitments: standalone action commitments with optional value text snapshot

CREATE TABLE IF NOT EXISTS core_values (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    roman              TEXT NOT NULL DEFAULT '' CHECK (length(roman) <= 16),
    keyword            TEXT NOT NULL CHECK (
        length(trim(keyword)) > 0 AND keyword = trim(keyword) AND length(keyword) <= 32
    ),
    english            TEXT NOT NULL DEFAULT '' CHECK (length(english) <= 48),
    essence            TEXT NOT NULL DEFAULT '' CHECK (length(essence) <= 400),
    accent             TEXT NOT NULL DEFAULT '#2B4C6F' CHECK (
        length(accent) = 7 AND substr(accent, 1, 1) = '#'
    ),
    halo_rgb           TEXT NOT NULL DEFAULT '43, 76, 111' CHECK (
        length(trim(halo_rgb)) > 0 AND length(halo_rgb) <= 32
    ),
    world_x            REAL NOT NULL DEFAULT 0.0,
    world_y            REAL NOT NULL DEFAULT 0.0,
    world_z            REAL NOT NULL DEFAULT 1.0,
    mobile_x           REAL NOT NULL DEFAULT 0.0,
    mobile_y           REAL NOT NULL DEFAULT 0.0,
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

CREATE INDEX IF NOT EXISTS idx_core_values_sync_seq ON core_values(sync_seq);

CREATE TABLE IF NOT EXISTS value_scenarios (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    value_id           TEXT NOT NULL CHECK (length(trim(value_id)) > 0 AND value_id = trim(value_id)),
    kind               TEXT NOT NULL CHECK (kind IN ('situation', 'role')),
    context            TEXT NOT NULL CHECK (
        length(trim(context)) > 0 AND context = trim(context) AND length(context) <= 200
    ),
    commitment         TEXT NOT NULL CHECK (
        length(trim(commitment)) > 0 AND commitment = trim(commitment) AND length(commitment) <= 400
    ),
    practice           TEXT NOT NULL DEFAULT '' CHECK (length(practice) <= 1000),
    quadrant           INTEGER NOT NULL DEFAULT 0 CHECK (quadrant >= 0 AND quadrant <= 3),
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

CREATE INDEX IF NOT EXISTS idx_value_scenarios_sync_seq ON value_scenarios(sync_seq);
CREATE INDEX IF NOT EXISTS idx_value_scenarios_value_id ON value_scenarios(value_id);

CREATE TABLE IF NOT EXISTS value_filaments (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    from_value_id      TEXT NOT NULL CHECK (
        length(trim(from_value_id)) > 0 AND from_value_id = trim(from_value_id)
    ),
    to_value_id        TEXT NOT NULL CHECK (
        length(trim(to_value_id)) > 0 AND to_value_id = trim(to_value_id)
    ),
    tension            REAL NOT NULL DEFAULT 0.75 CHECK (tension >= 0.0 AND tension <= 1.0),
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

CREATE INDEX IF NOT EXISTS idx_value_filaments_sync_seq ON value_filaments(sync_seq);

CREATE TABLE IF NOT EXISTS commitments (
    id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
    content            TEXT NOT NULL CHECK (
        length(trim(content)) > 0 AND content = trim(content) AND length(content) <= 500
    ),
    value_label        TEXT NOT NULL DEFAULT '' CHECK (length(value_label) <= 120),
    status             TEXT NOT NULL DEFAULT 'active' CHECK (
        status IN ('active', 'completed', 'archived')
    ),
    status_note        TEXT NOT NULL DEFAULT '' CHECK (length(status_note) <= 300),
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

CREATE INDEX IF NOT EXISTS idx_commitments_sync_seq ON commitments(sync_seq);
CREATE INDEX IF NOT EXISTS idx_commitments_status ON commitments(status);
