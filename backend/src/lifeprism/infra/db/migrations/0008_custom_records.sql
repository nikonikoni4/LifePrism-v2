-- Keep the ordered field definitions together for atomic Windows schema edits.
CREATE TABLE custom_record_types (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL,
    icon TEXT NOT NULL,
    color TEXT NOT NULL,
    source_kind TEXT NOT NULL CHECK (source_kind IN ('manual','external')),
    archived INTEGER NOT NULL CHECK (archived IN (0,1)),
    sort_order INTEGER NOT NULL CHECK (sort_order >= 0),
    fields_json TEXT NOT NULL CHECK (json_valid(fields_json)),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    updated_by TEXT NOT NULL,
    deleted_at TEXT,
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
CREATE INDEX idx_custom_record_types_seq ON custom_record_types(sync_seq);

-- Soft references allow paged sync to deliver the type and its entries separately.
CREATE TABLE custom_records (
    id TEXT PRIMARY KEY NOT NULL,
    type_id TEXT NOT NULL,
    source_kind TEXT NOT NULL CHECK (source_kind IN ('manual','external')),
    occurred_at TEXT NOT NULL,
    content_md TEXT NOT NULL,
    value_snapshot TEXT NOT NULL,
    fields_json TEXT NOT NULL CHECK (json_valid(fields_json)),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    updated_by TEXT NOT NULL,
    deleted_at TEXT,
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
CREATE INDEX idx_custom_records_seq ON custom_records(sync_seq);
CREATE INDEX idx_custom_records_time ON custom_records(occurred_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX idx_custom_records_type ON custom_records(type_id) WHERE deleted_at IS NULL;
