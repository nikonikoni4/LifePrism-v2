-- Local UI receipts and idempotency keys, never a source for chat replay or sync.
CREATE TABLE chat_record_actions (
    id TEXT PRIMARY KEY NOT NULL,
    run_id TEXT NOT NULL REFERENCES chat_runs(id) ON DELETE CASCADE,
    turn_seq INTEGER NOT NULL REFERENCES chat_turns(seq) ON DELETE CASCADE,
    fingerprint TEXT,
    name TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('read','pending','saved','unchanged','cancelled','conflict')),
    targets TEXT NOT NULL,
    pending TEXT,
    result TEXT,
    UNIQUE(turn_seq, fingerprint)
);
CREATE INDEX chat_record_run ON chat_record_actions(run_id);
