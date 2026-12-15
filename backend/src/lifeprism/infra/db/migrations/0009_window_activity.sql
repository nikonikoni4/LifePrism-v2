-- Half-open UTC intervals. Idle, locked and unobserved time have no rows.
CREATE TABLE window_activity (
    id TEXT PRIMARY KEY NOT NULL,
    app TEXT NOT NULL CHECK (length(app) BETWEEN 1 AND 260),
    title TEXT NOT NULL CHECK (length(title) <= 4096),
    started_at TEXT NOT NULL,
    ended_at TEXT NOT NULL CHECK (ended_at > started_at),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    updated_by TEXT NOT NULL,
    deleted_at TEXT,
    received_from_peer TEXT,
    sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
);
CREATE INDEX idx_window_activity_seq ON window_activity(sync_seq);
CREATE INDEX idx_window_activity_time ON window_activity(started_at, ended_at)
    WHERE deleted_at IS NULL;
