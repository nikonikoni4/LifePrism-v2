-- Device-local diagnostics. Deleting a run expires its activity links and model metrics.
CREATE TABLE classification_runs (
    id TEXT PRIMARY KEY NOT NULL,
    started_at TEXT NOT NULL CHECK(started_at GLOB '????-??-??T??:??:??.??????Z'),
    trigger TEXT NOT NULL,
    status TEXT NOT NULL,
    total INTEGER NOT NULL,
    cached INTEGER NOT NULL,
    classified INTEGER NOT NULL,
    failed INTEGER NOT NULL,
    abstained INTEGER NOT NULL,
    requests INTEGER NOT NULL,
    summary TEXT NOT NULL
);
CREATE INDEX classification_time ON classification_runs(started_at DESC);
CREATE TABLE classification_run_items (
    run_id TEXT NOT NULL REFERENCES classification_runs(id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    activity_id TEXT NOT NULL,
    result TEXT NOT NULL,
    PRIMARY KEY(run_id, position)
);
CREATE TABLE classification_model_calls (
    run_id TEXT NOT NULL REFERENCES classification_runs(id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    metrics TEXT NOT NULL,
    PRIMARY KEY(run_id, position)
);
