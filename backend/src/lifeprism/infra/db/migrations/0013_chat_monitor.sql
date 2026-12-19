-- Local-only diagnostics. The conversation owns the final state and token counts.
CREATE TABLE chat_diagnostics (
    run_id TEXT PRIMARY KEY NOT NULL REFERENCES chat_runs(id) ON DELETE CASCADE,
    started_at TEXT NOT NULL CHECK(started_at GLOB '????-??-??T??:??:??.??????Z'),
    model TEXT NOT NULL,
    duration_ms INTEGER,
    failure TEXT,
    requests INTEGER NOT NULL DEFAULT 0,
    reported INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX chat_diagnostics_time ON chat_diagnostics(started_at DESC);

CREATE TABLE chat_tool_calls (
    run_id TEXT NOT NULL REFERENCES chat_diagnostics(run_id) ON DELETE CASCADE,
    ordinal INTEGER NOT NULL,
    name TEXT NOT NULL,
    outcome TEXT CHECK(outcome IN ('success', 'failed', 'denied', 'interrupted')),
    duration_ms INTEGER,
    failure TEXT,
    PRIMARY KEY(run_id, ordinal)
);
CREATE INDEX chat_tool_name ON chat_tool_calls(name, run_id);
