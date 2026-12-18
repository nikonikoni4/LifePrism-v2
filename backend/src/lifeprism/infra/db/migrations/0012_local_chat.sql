-- Device-local. A retry is another execution of the same user message.
CREATE TABLE chat_sessions (
    id TEXT PRIMARY KEY NOT NULL,
    name TEXT NOT NULL
);
CREATE TABLE chat_turns (
    seq INTEGER PRIMARY KEY,
    session_id TEXT NOT NULL REFERENCES chat_sessions(id) ON DELETE CASCADE,
    created_at TEXT NOT NULL,
    question TEXT NOT NULL,
    reference TEXT,
    current_run TEXT NOT NULL
);
CREATE INDEX chat_history ON chat_turns(session_id, seq);
CREATE TABLE chat_runs (
    id TEXT PRIMARY KEY NOT NULL,
    turn_seq INTEGER NOT NULL REFERENCES chat_turns(seq) ON DELETE CASCADE,
    retry_of TEXT,
    input_tokens INTEGER,
    output_tokens INTEGER,
    state TEXT NOT NULL CHECK(state IN ('running','completed','cancelled','interrupted','failed')),
    answer TEXT NOT NULL DEFAULT '',
    error TEXT NOT NULL DEFAULT ''
);
CREATE INDEX chat_attempts ON chat_runs(turn_seq);
