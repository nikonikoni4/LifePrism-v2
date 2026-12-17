-- Disabling automatic classification is a Windows-only preference.
ALTER TABLE activity_categories ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1));
CREATE INDEX idx_activity_live_time ON window_activity(started_at, ended_at) WHERE deleted_at IS NULL;
