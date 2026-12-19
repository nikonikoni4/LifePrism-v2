-- Native JSONL is local to this device. Each manual retry gets its own native turn.
ALTER TABLE chat_sessions ADD COLUMN trace_id TEXT;
CREATE UNIQUE INDEX chat_trace_identity ON chat_sessions(trace_id);
ALTER TABLE chat_runs ADD COLUMN trace_turn INTEGER CHECK (trace_turn > 0);
