-- Windows owns the hierarchy and labels. Never modify raw activity for classification.
CREATE TABLE activity_categories (
    id TEXT PRIMARY KEY NOT NULL,
    parent_id TEXT REFERENCES activity_categories(id),
    name TEXT NOT NULL,
    color TEXT NOT NULL,
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL, updated_by TEXT NOT NULL,
    deleted_at TEXT, received_from_peer TEXT, sync_seq INTEGER NOT NULL
);
CREATE INDEX idx_activity_categories_seq ON activity_categories(sync_seq);

CREATE TABLE activity_labels (
    id TEXT PRIMARY KEY NOT NULL REFERENCES window_activity(id),
    category_id TEXT NOT NULL REFERENCES activity_categories(id),
    subcategory_id TEXT REFERENCES activity_categories(id),
    source TEXT NOT NULL CHECK (source IN ('model','cache','manual')),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL, updated_by TEXT NOT NULL,
    deleted_at TEXT, received_from_peer TEXT, sync_seq INTEGER NOT NULL
);
CREATE INDEX idx_activity_labels_seq ON activity_labels(sync_seq);

-- Device-local inference state. An empty title key is reserved for single-purpose apps.
CREATE TABLE activity_mappings (
    app TEXT NOT NULL, title TEXT NOT NULL,
    category_id TEXT NOT NULL REFERENCES activity_categories(id),
    subcategory_id TEXT REFERENCES activity_categories(id),
    PRIMARY KEY (app, title)
) WITHOUT ROWID;
CREATE TABLE activity_descriptions (
    app TEXT PRIMARY KEY NOT NULL, description TEXT NOT NULL
);
CREATE TABLE activity_queue (
    id TEXT PRIMARY KEY NOT NULL REFERENCES window_activity(id) ON DELETE CASCADE,
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','filtered','waiting','failed')),
    attempts INTEGER NOT NULL DEFAULT 0,
    due TEXT NOT NULL DEFAULT ''
);
CREATE INDEX idx_activity_due ON activity_queue(state, due);
INSERT INTO activity_queue(id) SELECT id FROM window_activity
    WHERE deleted_at IS NULL AND received_from_peer IS NULL;

-- A checkpoint and its work item are committed together, including after a crash.
CREATE TRIGGER queue_new_activity AFTER INSERT ON window_activity
WHEN NEW.deleted_at IS NULL AND NEW.received_from_peer IS NULL
BEGIN
    INSERT INTO activity_queue(id) VALUES (NEW.id);
END;
CREATE TRIGGER queue_changed_activity AFTER UPDATE ON window_activity
BEGIN
    DELETE FROM activity_queue WHERE id = NEW.id;
    INSERT INTO activity_queue(id) SELECT NEW.id
        WHERE NEW.deleted_at IS NULL AND NEW.received_from_peer IS NULL
        AND NOT EXISTS (SELECT 1 FROM activity_labels WHERE id=NEW.id AND deleted_at IS NULL AND source='manual');
END;
