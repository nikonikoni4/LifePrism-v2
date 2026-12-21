-- Rebuildable local projection. Bytes live in the regular media partition.
ALTER TABLE chat_turns ADD COLUMN image_ids TEXT NOT NULL DEFAULT '';
ALTER TABLE chat_turns ADD COLUMN image_scope TEXT NOT NULL DEFAULT '';
