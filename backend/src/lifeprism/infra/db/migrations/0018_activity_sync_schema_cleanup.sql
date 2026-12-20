-- Syncable tables must never declare FOREIGN KEY constraints: Sync v2 paginates by global
-- sync_seq across all tables, so child/label rows can legitimately arrive before updated parents.
-- Rebuild activity_categories and activity_labels without hard foreign keys and with strict
-- 27-char canonical UTC GLOB checks while preserving all existing local rows and mappings.

CREATE TABLE activity_mappings_tmp (
    app TEXT NOT NULL,
    title TEXT NOT NULL,
    category_id TEXT NOT NULL,
    subcategory_id TEXT,
    PRIMARY KEY (app, title)
) WITHOUT ROWID;
INSERT INTO activity_mappings_tmp (app, title, category_id, subcategory_id)
SELECT app, title, category_id, subcategory_id FROM activity_mappings;
DROP TABLE activity_mappings;

CREATE TABLE activity_labels_new (
    id TEXT PRIMARY KEY NOT NULL,
    category_id TEXT NOT NULL,
    subcategory_id TEXT,
    source TEXT NOT NULL CHECK (source IN ('model', 'cache', 'manual')),
    created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by TEXT NOT NULL,
    deleted_at TEXT CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
INSERT INTO activity_labels_new (
    id, category_id, subcategory_id, source,
    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
)
SELECT
    id, category_id, subcategory_id, source,
    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
FROM activity_labels;
DROP TRIGGER IF EXISTS queue_changed_activity;
DROP TABLE activity_labels;
ALTER TABLE activity_labels_new RENAME TO activity_labels;
CREATE INDEX idx_activity_labels_seq ON activity_labels(sync_seq);
CREATE TRIGGER queue_changed_activity AFTER UPDATE ON window_activity
BEGIN
    DELETE FROM activity_queue WHERE id = NEW.id;
    INSERT INTO activity_queue(id) SELECT NEW.id
        WHERE NEW.deleted_at IS NULL AND NEW.received_from_peer IS NULL
        AND NOT EXISTS (SELECT 1 FROM activity_labels WHERE id=NEW.id AND deleted_at IS NULL AND source='manual');
END;

CREATE TABLE activity_categories_new (
    id TEXT PRIMARY KEY NOT NULL,
    parent_id TEXT,
    name TEXT NOT NULL,
    color TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
    created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
    updated_by TEXT NOT NULL,
    deleted_at TEXT CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
INSERT INTO activity_categories_new (
    id, parent_id, name, color, enabled,
    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
)
SELECT
    id, parent_id, name, color, enabled,
    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
FROM activity_categories;
UPDATE activity_categories SET parent_id = NULL WHERE parent_id IS NOT NULL;
DROP TABLE activity_categories;
ALTER TABLE activity_categories_new RENAME TO activity_categories;
CREATE INDEX idx_activity_categories_seq ON activity_categories(sync_seq);

CREATE TABLE activity_mappings (
    app TEXT NOT NULL,
    title TEXT NOT NULL,
    category_id TEXT NOT NULL REFERENCES activity_categories(id),
    subcategory_id TEXT REFERENCES activity_categories(id),
    PRIMARY KEY (app, title)
) WITHOUT ROWID;
INSERT INTO activity_mappings (app, title, category_id, subcategory_id)
SELECT app, title, category_id, subcategory_id FROM activity_mappings_tmp;
DROP TABLE activity_mappings_tmp;
