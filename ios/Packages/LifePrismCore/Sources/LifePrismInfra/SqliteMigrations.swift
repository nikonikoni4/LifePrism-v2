import Foundation

public struct SqliteMigration: Sendable {
    public let version: Int64
    public let name: String
    public let sql: String
}

/// Complete checksummed SQLite migrations covering all syncable tables (zero SQLite FOREIGN KEYs)
/// plus iOS local-only projection and preference tables, aligned 1:1 with `contracts/sync-schema.v2.json`.
public enum SqliteMigrations {
    public static let schemaMigrationsTableSQL = """
    CREATE TABLE IF NOT EXISTS schema_migrations (
        version    INTEGER PRIMARY KEY NOT NULL,
        name       TEXT NOT NULL,
        checksum   TEXT NOT NULL,
        applied_at TEXT NOT NULL
    );
    """

    public static let all: [SqliteMigration] = [
        SqliteMigration(
            version: 1,
            name: "0001_sync_base",
            sql: """
            CREATE TABLE IF NOT EXISTS local_meta (
                key   TEXT PRIMARY KEY NOT NULL CHECK (length(trim(key)) > 0 AND key = trim(key)),
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sync_peer_cursors (
                peer_instance_id TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(peer_instance_id)) > 0 AND peer_instance_id = trim(peer_instance_id)
                ),
                last_pulled_seq  INTEGER NOT NULL DEFAULT 0 CHECK (last_pulled_seq >= 0),
                last_pushed_seq  INTEGER NOT NULL DEFAULT 0 CHECK (last_pushed_seq >= 0),
                last_synced_at   TEXT DEFAULT NULL
            );
            """
        ),
        SqliteMigration(
            version: 2,
            name: "0002_diary",
            sql: """
            CREATE TABLE IF NOT EXISTS diary (
                date               TEXT PRIMARY KEY NOT NULL CHECK (length(date) = 10),
                content_md         TEXT NOT NULL DEFAULT '',
                content_hash       TEXT NOT NULL,
                word_count         INTEGER NOT NULL DEFAULT 0 CHECK (word_count >= 0),
                dot_actor          TEXT NOT NULL DEFAULT '',
                dot_seq            INTEGER NOT NULL DEFAULT 0 CHECK (dot_seq >= 0),
                version_json       TEXT NOT NULL DEFAULT '{}',
                created_at         TEXT NOT NULL,
                updated_at         TEXT NOT NULL,
                updated_by         TEXT NOT NULL CHECK (length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)),
                deleted_at         TEXT DEFAULT NULL,
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0),
                CHECK (
                    (
                        deleted_at IS NULL
                        AND length(trim(dot_actor)) > 0
                        AND dot_actor = trim(dot_actor)
                        AND dot_seq >= 1
                        AND length(content_hash) = 64
                        AND content_hash NOT GLOB '*[^0-9a-f]*'
                    )
                    OR
                    (
                        deleted_at IS NOT NULL
                        AND content_md = ''
                        AND content_hash = ''
                        AND word_count = 0
                        AND dot_actor = ''
                        AND dot_seq = 0
                    )
                )
            );

            CREATE INDEX IF NOT EXISTS idx_diary_sync_seq ON diary(sync_seq);

            CREATE TABLE IF NOT EXISTS diary_conflict_copies (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                diary_date         TEXT NOT NULL CHECK (length(diary_date) = 10),
                content_md         TEXT NOT NULL,
                content_hash       TEXT NOT NULL CHECK (
                    length(content_hash) = 64 AND content_hash NOT GLOB '*[^0-9a-f]*'
                ),
                source_device      TEXT NOT NULL CHECK (
                    length(trim(source_device)) > 0 AND source_device = trim(source_device)
                ),
                source_updated_at  TEXT NOT NULL,
                resolved_at        TEXT DEFAULT NULL,
                created_at         TEXT NOT NULL,
                updated_at         TEXT NOT NULL,
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL,
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_diary_conflicts_date ON diary_conflict_copies(diary_date);
            CREATE INDEX IF NOT EXISTS idx_diary_conflicts_sync_seq ON diary_conflict_copies(sync_seq);
            """
        ),
        SqliteMigration(
            version: 3,
            name: "0003_media_attachments",
            sql: """
            CREATE TABLE IF NOT EXISTS media_attachments (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                owner_type         TEXT NOT NULL CHECK (
                    length(trim(owner_type)) > 0 AND owner_type = trim(owner_type)
                ),
                owner_id           TEXT NOT NULL CHECK (
                    length(trim(owner_id)) > 0 AND owner_id = trim(owner_id)
                ),
                sha256             TEXT NOT NULL CHECK (
                    length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                media_kind         TEXT NOT NULL CHECK (media_kind IN ('image', 'video', 'audio', 'file')),
                ext                TEXT NOT NULL CHECK (
                    length(ext) BETWEEN 1 AND 16 AND ext NOT GLOB '*[^0-9a-z]*'
                ),
                mime_type          TEXT NOT NULL CHECK (
                    length(trim(mime_type)) > 0 AND mime_type = trim(mime_type)
                ),
                size_bytes         INTEGER NOT NULL CHECK (size_bytes >= 0),
                sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
                transcript_text    TEXT DEFAULT NULL,
                created_at         TEXT NOT NULL,
                updated_at         TEXT NOT NULL,
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL,
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_media_sync_seq ON media_attachments(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_media_owner ON media_attachments(owner_type, owner_id);
            CREATE INDEX IF NOT EXISTS idx_media_sha256 ON media_attachments(sha256);
            """
        ),
        SqliteMigration(
            version: 4,
            name: "0004_mood",
            sql: """
            CREATE TABLE IF NOT EXISTS mood_entries (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                score              INTEGER NOT NULL CHECK (score >= 0 AND score <= 100),
                mood_words_json    TEXT NOT NULL DEFAULT '[]',
                factors_json       TEXT NOT NULL DEFAULT '[]',
                content            TEXT NOT NULL DEFAULT '',
                occurred_at        TEXT NOT NULL CHECK (length(occurred_at) = 27),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_mood_entries_sync_seq ON mood_entries(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_mood_entries_occurred_at ON mood_entries(occurred_at);

            CREATE TABLE IF NOT EXISTS mood_words (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                name               TEXT NOT NULL CHECK (
                    length(trim(name)) > 0 AND name = trim(name) AND length(name) <= 32
                ),
                icon               TEXT NOT NULL DEFAULT 'Sparkles' CHECK (
                    length(trim(icon)) > 0 AND icon = trim(icon) AND length(icon) <= 32
                ),
                color              TEXT NOT NULL DEFAULT '#94a3b8' CHECK (
                    length(color) = 7 AND substr(color, 1, 1) = '#'
                ),
                suggested_score    INTEGER NOT NULL DEFAULT 50 CHECK (
                    suggested_score >= 0 AND suggested_score <= 100
                ),
                sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_mood_words_sync_seq ON mood_words(sync_seq);

            CREATE TABLE IF NOT EXISTS mood_factors (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                name               TEXT NOT NULL CHECK (
                    length(trim(name)) > 0 AND name = trim(name) AND length(name) <= 32
                ),
                sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_mood_factors_sync_seq ON mood_factors(sync_seq);
            """
        ),
        SqliteMigration(
            version: 5,
            name: "0005_values_commitments",
            sql: """
            CREATE TABLE IF NOT EXISTS core_values (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                roman              TEXT NOT NULL DEFAULT '' CHECK (length(roman) <= 16),
                keyword            TEXT NOT NULL CHECK (
                    length(trim(keyword)) > 0 AND keyword = trim(keyword) AND length(keyword) <= 32
                ),
                english            TEXT NOT NULL DEFAULT '' CHECK (length(english) <= 48),
                essence            TEXT NOT NULL DEFAULT '' CHECK (length(essence) <= 400),
                accent             TEXT NOT NULL DEFAULT '#2B4C6F' CHECK (
                    length(accent) = 7 AND substr(accent, 1, 1) = '#'
                ),
                halo_rgb           TEXT NOT NULL DEFAULT '43, 76, 111' CHECK (
                    length(trim(halo_rgb)) > 0 AND length(halo_rgb) <= 32
                ),
                world_x            REAL NOT NULL DEFAULT 0.0,
                world_y            REAL NOT NULL DEFAULT 0.0,
                world_z            REAL NOT NULL DEFAULT 1.0,
                mobile_x           REAL NOT NULL DEFAULT 0.0,
                mobile_y           REAL NOT NULL DEFAULT 0.0,
                sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_core_values_sync_seq ON core_values(sync_seq);

            CREATE TABLE IF NOT EXISTS value_scenarios (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                value_id           TEXT NOT NULL CHECK (length(trim(value_id)) > 0 AND value_id = trim(value_id)),
                kind               TEXT NOT NULL CHECK (kind IN ('situation', 'role')),
                context            TEXT NOT NULL CHECK (
                    length(trim(context)) > 0 AND context = trim(context) AND length(context) <= 200
                ),
                commitment         TEXT NOT NULL CHECK (
                    length(trim(commitment)) > 0 AND commitment = trim(commitment) AND length(commitment) <= 400
                ),
                practice           TEXT NOT NULL DEFAULT '' CHECK (length(practice) <= 1000),
                quadrant           INTEGER NOT NULL DEFAULT 0 CHECK (quadrant >= 0 AND quadrant <= 3),
                sort_order         INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_value_scenarios_sync_seq ON value_scenarios(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_value_scenarios_value_id ON value_scenarios(value_id);

            CREATE TABLE IF NOT EXISTS value_filaments (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                from_value_id      TEXT NOT NULL CHECK (
                    length(trim(from_value_id)) > 0 AND from_value_id = trim(from_value_id)
                ),
                to_value_id        TEXT NOT NULL CHECK (
                    length(trim(to_value_id)) > 0 AND to_value_id = trim(to_value_id)
                ),
                tension            REAL NOT NULL DEFAULT 0.75 CHECK (tension >= 0.0 AND tension <= 1.0),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_value_filaments_sync_seq ON value_filaments(sync_seq);

            CREATE TABLE IF NOT EXISTS commitments (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                content            TEXT NOT NULL CHECK (
                    length(trim(content)) > 0 AND content = trim(content) AND length(content) <= 500
                ),
                value_label        TEXT NOT NULL DEFAULT '' CHECK (length(value_label) <= 120),
                status             TEXT NOT NULL DEFAULT 'active' CHECK (
                    status IN ('active', 'completed', 'archived')
                ),
                status_note        TEXT NOT NULL DEFAULT '' CHECK (length(status_note) <= 300),
                created_at         TEXT NOT NULL CHECK (length(created_at) = 27),
                updated_at         TEXT NOT NULL CHECK (length(updated_at) = 27),
                updated_by         TEXT NOT NULL CHECK (
                    length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)
                ),
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR length(deleted_at) = 27),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_commitments_sync_seq ON commitments(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_commitments_status ON commitments(status);
            """
        ),
        SqliteMigration(
            version: 6,
            name: "0006_custom_records",
            sql: """
            CREATE TABLE IF NOT EXISTS custom_record_types (
                id                 TEXT PRIMARY KEY NOT NULL,
                name               TEXT NOT NULL,
                description        TEXT NOT NULL,
                icon               TEXT NOT NULL,
                color              TEXT NOT NULL,
                source_kind        TEXT NOT NULL CHECK (source_kind IN ('manual', 'external')),
                archived           INTEGER NOT NULL CHECK (archived IN (0, 1)),
                sort_order         INTEGER NOT NULL CHECK (sort_order >= 0),
                fields_json        TEXT NOT NULL CHECK (json_valid(fields_json)),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_custom_record_types_seq ON custom_record_types(sync_seq);

            CREATE TABLE IF NOT EXISTS custom_records (
                id                 TEXT PRIMARY KEY NOT NULL,
                type_id            TEXT NOT NULL,
                source_kind        TEXT NOT NULL CHECK (source_kind IN ('manual', 'external')),
                occurred_at        TEXT NOT NULL CHECK (occurred_at GLOB '????-??-??T??:??:??.??????Z'),
                content_md         TEXT NOT NULL,
                value_snapshot     TEXT NOT NULL,
                fields_json        TEXT NOT NULL CHECK (json_valid(fields_json)),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_custom_records_seq ON custom_records(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_custom_records_time ON custom_records(occurred_at DESC, id DESC) WHERE deleted_at IS NULL;
            CREATE INDEX IF NOT EXISTS idx_custom_records_type ON custom_records(type_id) WHERE deleted_at IS NULL;
            """
        ),
        SqliteMigration(
            version: 7,
            name: "0007_activity",
            sql: """
            CREATE TABLE IF NOT EXISTS window_activity (
                id                 TEXT PRIMARY KEY NOT NULL,
                app                TEXT NOT NULL CHECK (length(app) BETWEEN 1 AND 260),
                title              TEXT NOT NULL CHECK (length(title) <= 4096),
                started_at         TEXT NOT NULL CHECK (started_at GLOB '????-??-??T??:??:??.??????Z'),
                ended_at           TEXT NOT NULL CHECK (ended_at GLOB '????-??-??T??:??:??.??????Z' AND ended_at > started_at),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_window_activity_seq ON window_activity(sync_seq);
            CREATE INDEX IF NOT EXISTS idx_window_activity_time ON window_activity(started_at, ended_at) WHERE deleted_at IS NULL;

            CREATE TABLE IF NOT EXISTS activity_categories (
                id                 TEXT PRIMARY KEY NOT NULL,
                parent_id          TEXT DEFAULT NULL,
                name               TEXT NOT NULL,
                color              TEXT NOT NULL,
                enabled            INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_activity_categories_seq ON activity_categories(sync_seq);

            CREATE TABLE IF NOT EXISTS activity_labels (
                id                 TEXT PRIMARY KEY NOT NULL,
                category_id        TEXT NOT NULL,
                subcategory_id     TEXT DEFAULT NULL,
                source             TEXT NOT NULL CHECK (source IN ('model', 'cache', 'manual')),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_activity_labels_seq ON activity_labels(sync_seq);
            """
        ),
        SqliteMigration(
            version: 8,
            name: "0008_chat",
            sql: """
            CREATE TABLE IF NOT EXISTS chat_session_files (
                id                 TEXT PRIMARY KEY NOT NULL,
                trace_id           TEXT NOT NULL,
                sha256             TEXT NOT NULL CHECK (length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'),
                size_bytes         INTEGER NOT NULL CHECK (size_bytes > 0),
                format_version     INTEGER NOT NULL CHECK (format_version = 1),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL,
                deleted_at         TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS chat_session_changes ON chat_session_files(sync_seq);
            CREATE INDEX IF NOT EXISTS chat_session_sha ON chat_session_files(sha256);

            -- Device-local projection tables rebuilt from installed JSONL files (never synced directly).
            CREATE TABLE IF NOT EXISTS chat_sessions (
                id            TEXT PRIMARY KEY NOT NULL,
                name          TEXT NOT NULL,
                trace_id      TEXT DEFAULT NULL,
                installed_sha TEXT DEFAULT NULL,
                generation    INTEGER NOT NULL DEFAULT 0
            );

            CREATE UNIQUE INDEX IF NOT EXISTS chat_trace_identity ON chat_sessions(trace_id);

            CREATE TABLE IF NOT EXISTS chat_turns (
                seq         INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id  TEXT NOT NULL REFERENCES chat_sessions(id) ON DELETE CASCADE,
                created_at  TEXT NOT NULL,
                question    TEXT NOT NULL,
                reference   TEXT DEFAULT NULL,
                current_run TEXT NOT NULL
            );

            CREATE INDEX IF NOT EXISTS chat_history ON chat_turns(session_id, seq);

            CREATE TABLE IF NOT EXISTS chat_runs (
                id            TEXT PRIMARY KEY NOT NULL,
                turn_seq      INTEGER NOT NULL REFERENCES chat_turns(seq) ON DELETE CASCADE,
                retry_of      TEXT DEFAULT NULL,
                input_tokens  INTEGER DEFAULT NULL,
                output_tokens INTEGER DEFAULT NULL,
                state         TEXT NOT NULL CHECK (state IN ('running', 'completed', 'cancelled', 'interrupted', 'failed')),
                answer        TEXT NOT NULL DEFAULT '',
                error         TEXT NOT NULL DEFAULT '',
                trace_turn    INTEGER DEFAULT NULL CHECK (trace_turn IS NULL OR trace_turn > 0),
                archived      INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1))
            );

            CREATE INDEX IF NOT EXISTS chat_attempts ON chat_runs(turn_seq);
            """
        ),
        SqliteMigration(
            version: 9,
            name: "0009_local_preferences",
            sql: """
            CREATE TABLE IF NOT EXISTS app_preferences (
                key        TEXT PRIMARY KEY NOT NULL CHECK (length(trim(key)) > 0 AND key = trim(key)),
                value      TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            """
        ),
        SqliteMigration(
            version: 10,
            name: "0010_time_blocks",
            sql: """
            CREATE TABLE IF NOT EXISTS time_blocks (
                id                 TEXT PRIMARY KEY NOT NULL CHECK (length(trim(id)) > 0 AND id = trim(id)),
                content            TEXT NOT NULL CHECK (
                    length(trim(content)) >= 1
                    AND content = trim(content)
                    AND length(content) <= 200
                ),
                started_at         TEXT NOT NULL CHECK (started_at GLOB '????-??-??T??:??:??.??????Z'),
                ended_at           TEXT NOT NULL CHECK (
                    ended_at GLOB '????-??-??T??:??:??.??????Z'
                    AND ended_at > started_at
                ),
                color              TEXT NOT NULL CHECK (
                    length(color) = 7
                    AND substr(color, 1, 1) = '#'
                    AND substr(color, 2) NOT GLOB '*[^0-9a-f]*'
                ),
                created_at         TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at         TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by         TEXT NOT NULL CHECK (length(trim(updated_by)) > 0 AND updated_by = trim(updated_by)),
                deleted_at         TEXT DEFAULT NULL CHECK (
                    deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                received_from_peer TEXT DEFAULT NULL CHECK (
                    received_from_peer IS NULL
                    OR (length(trim(received_from_peer)) > 0 AND received_from_peer = trim(received_from_peer))
                ),
                sync_seq           INTEGER NOT NULL CHECK (sync_seq >= 0)
            );

            CREATE INDEX IF NOT EXISTS idx_time_blocks_range ON time_blocks(started_at, ended_at);
            CREATE INDEX IF NOT EXISTS idx_time_blocks_sync_seq ON time_blocks(sync_seq);
            """
        ),
        SqliteMigration(
            version: 11,
            name: "0011_chat_images",
            sql: """
            ALTER TABLE chat_turns ADD COLUMN image_ids TEXT NOT NULL DEFAULT '';
            ALTER TABLE chat_turns ADD COLUMN image_scope TEXT NOT NULL DEFAULT '';
            """
        ),
        SqliteMigration(
            version: 12,
            name: "0012_local_chat_tool_actions",
            sql: """
            CREATE TABLE chat_tool_actions (
                id TEXT PRIMARY KEY NOT NULL,
                session_id TEXT NOT NULL,
                run_id TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                name TEXT NOT NULL,
                source TEXT NOT NULL,
                status TEXT NOT NULL,
                preview TEXT NOT NULL,
                args TEXT NOT NULL,
                baseline TEXT NOT NULL,
                result TEXT NOT NULL,
                UNIQUE(session_id, run_id, fingerprint)
            );
            """
        ),
        SqliteMigration(
            version: 13,
            name: "0013_agent_documents",
            sql: """
            -- Only the shared prompt and preserved concurrent revisions. Empty content clears the prompt.
            CREATE TABLE agent_documents (
                id TEXT PRIMARY KEY NOT NULL,
                content_md TEXT NOT NULL,
                version_json TEXT NOT NULL,
                created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by TEXT NOT NULL,
                deleted_at TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z') CHECK (deleted_at IS NULL),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
            );
            CREATE INDEX agent_document_changes ON agent_documents(sync_seq);
            """
        ),
        SqliteMigration(
            version: 14,
            name: "0014_habit_facts",
            sql: """
            -- One LWW register per independent profile, dated plan, civil day, chain or zone.
            CREATE TABLE habit_facts (
                id TEXT PRIMARY KEY NOT NULL,
                body TEXT NOT NULL,
                created_at TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_by TEXT NOT NULL,
                deleted_at TEXT DEFAULT NULL CHECK (deleted_at IS NULL OR deleted_at GLOB '????-??-??T??:??:??.??????Z'),
                received_from_peer TEXT DEFAULT NULL,
                sync_seq INTEGER NOT NULL CHECK (sync_seq >= 0)
            );
            CREATE INDEX habit_fact_changes ON habit_facts(sync_seq);
            """
        ),
        SqliteMigration(
            version: 15,
            name: "0015_sync_device_identity",
            sql: """
            -- Local-only known device directory for human-readable names & scope isolation.
            CREATE TABLE IF NOT EXISTS sync_known_devices (
                scope         TEXT NOT NULL CHECK (
                    length(trim(scope)) > 0 AND scope = trim(scope) AND length(scope) <= 128
                ),
                instance_id   TEXT NOT NULL CHECK (
                    length(trim(instance_id)) > 0
                    AND instance_id = trim(instance_id)
                    AND length(instance_id) <= 128
                ),
                display_name  TEXT NOT NULL CHECK (
                    length(trim(display_name)) > 0
                    AND display_name = trim(display_name)
                    AND length(display_name) <= 128
                ),
                platform      TEXT NOT NULL CHECK (platform IN ('windows', 'ios', 'unknown')),
                last_seen_at  TEXT DEFAULT NULL CHECK (
                    last_seen_at IS NULL OR last_seen_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at    TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                PRIMARY KEY (scope, instance_id)
            );
            CREATE INDEX IF NOT EXISTS idx_sync_known_devices_instance
                ON sync_known_devices (instance_id, updated_at DESC);
            """
        ),
        SqliteMigration(
            version: 16,
            name: "0016_sync_phase1_semantics",
            sql: """
            -- Phase 1 Object Storage Sync Foundation local-only tables.
            CREATE TABLE IF NOT EXISTS sync_inbound_watermarks (
                source_scope         TEXT NOT NULL CHECK (
                    length(trim(source_scope)) > 0 AND source_scope = trim(source_scope)
                ),
                source_actor_id      TEXT NOT NULL CHECK (
                    length(trim(source_actor_id)) > 0 AND source_actor_id = trim(source_actor_id)
                ),
                received_through_seq INTEGER NOT NULL DEFAULT 0 CHECK (received_through_seq >= 0),
                resolved_through_seq INTEGER NOT NULL DEFAULT 0 CHECK (
                    resolved_through_seq >= 0 AND resolved_through_seq <= received_through_seq
                ),
                updated_at           TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                PRIMARY KEY (source_scope, source_actor_id)
            );

            CREATE TABLE IF NOT EXISTS mobile_type_creations (
                type_pk             TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(type_pk)) > 0 AND type_pk = trim(type_pk)
                ),
                creator_instance_id TEXT NOT NULL CHECK (
                    length(trim(creator_instance_id)) > 0 AND creator_instance_id = trim(creator_instance_id)
                ),
                original_sync_seq   INTEGER NOT NULL UNIQUE CHECK (original_sync_seq >= 1),
                original_row_json   TEXT NOT NULL,
                event_digest        TEXT NOT NULL CHECK (
                    length(event_digest) = 64 AND event_digest NOT GLOB '*[^0-9a-f]*'
                ),
                created_at          TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z')
            );
            CREATE INDEX IF NOT EXISTS idx_mobile_type_creations_seq
                ON mobile_type_creations(original_sync_seq);

            CREATE TABLE IF NOT EXISTS accepted_mobile_type_creations (
                type_pk             TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(type_pk)) > 0 AND type_pk = trim(type_pk)
                ),
                creator_instance_id TEXT NOT NULL CHECK (
                    length(trim(creator_instance_id)) > 0 AND creator_instance_id = trim(creator_instance_id)
                ),
                event_digest        TEXT NOT NULL CHECK (
                    length(event_digest) = 64 AND event_digest NOT GLOB '*[^0-9a-f]*'
                ),
                accepted_at         TEXT NOT NULL CHECK (accepted_at GLOB '????-??-??T??:??:??.??????Z')
            );

            CREATE TABLE IF NOT EXISTS local_placeholder_seeds (
                table_name           TEXT NOT NULL CHECK (
                    length(trim(table_name)) > 0 AND table_name = trim(table_name)
                ),
                pk                   TEXT NOT NULL CHECK (
                    length(trim(pk)) > 0 AND pk = trim(pk)
                ),
                initial_updated_at   TEXT NOT NULL CHECK (
                    initial_updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                initial_payload_hash TEXT NOT NULL CHECK (
                    length(initial_payload_hash) = 64 AND initial_payload_hash NOT GLOB '*[^0-9a-f]*'
                ),
                created_at           TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                PRIMARY KEY (table_name, pk)
            );

            CREATE TABLE IF NOT EXISTS sync_deferred_rows (
                deferred_id              TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(deferred_id)) > 0 AND deferred_id = trim(deferred_id)
                ),
                source_scope             TEXT NOT NULL CHECK (
                    length(trim(source_scope)) > 0 AND source_scope = trim(source_scope)
                ),
                source_actor_id          TEXT NOT NULL CHECK (
                    length(trim(source_actor_id)) > 0 AND source_actor_id = trim(source_actor_id)
                ),
                commit_id                TEXT DEFAULT NULL,
                table_name               TEXT NOT NULL CHECK (
                    length(trim(table_name)) > 0 AND table_name = trim(table_name)
                ),
                pk                       TEXT NOT NULL CHECK (
                    length(trim(pk)) > 0 AND pk = trim(pk)
                ),
                row_sync_seq             INTEGER NOT NULL CHECK (row_sync_seq >= 1),
                raw_row_json             TEXT NOT NULL,
                raw_row_digest           TEXT NOT NULL CHECK (
                    length(raw_row_digest) = 64 AND raw_row_digest NOT GLOB '*[^0-9a-f]*'
                ),
                trusted_role             TEXT NOT NULL CHECK (
                    trusted_role IN ('windows_primary', 'mobile_client')
                ),
                channel_peer_id          TEXT NOT NULL CHECK (
                    length(trim(channel_peer_id)) > 0 AND channel_peer_id = trim(channel_peer_id)
                ),
                auth_proof_json          TEXT NOT NULL,
                depends_on_table         TEXT NOT NULL CHECK (
                    length(trim(depends_on_table)) > 0 AND depends_on_table = trim(depends_on_table)
                ),
                depends_on_pk            TEXT NOT NULL CHECK (
                    length(trim(depends_on_pk)) > 0 AND depends_on_pk = trim(depends_on_pk)
                ),
                required_type_updated_at TEXT DEFAULT NULL CHECK (
                    required_type_updated_at IS NULL
                    OR required_type_updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                required_type_deleted_at TEXT DEFAULT NULL CHECK (
                    required_type_deleted_at IS NULL
                    OR required_type_deleted_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                required_type_updated_by TEXT DEFAULT NULL,
                required_type_digest     TEXT DEFAULT NULL CHECK (
                    required_type_digest IS NULL
                    OR (length(required_type_digest) = 64 AND required_type_digest NOT GLOB '*[^0-9a-f]*')
                ),
                reason_code              TEXT NOT NULL CHECK (
                    reason_code IN (
                        'MISSING_TYPE',
                        'STALE_TYPE_SCHEMA',
                        'INVALID_FIELD_VALUE',
                        'IMMUTABLE_FIELD_VIOLATION',
                        'UNVERIFIED_LEGACY_TYPE_CREATION'
                    )
                ),
                status                   TEXT NOT NULL CHECK (
                    status IN ('pending', 'resolved', 'quarantined')
                ),
                last_error               TEXT DEFAULT NULL,
                created_at               TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at               TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                UNIQUE (source_scope, source_actor_id, table_name, pk, row_sync_seq, raw_row_digest)
            );
            CREATE INDEX IF NOT EXISTS idx_sync_deferred_pending_dep
                ON sync_deferred_rows(status, depends_on_table, depends_on_pk, created_at);
            CREATE INDEX IF NOT EXISTS idx_sync_deferred_scope_status_seq
                ON sync_deferred_rows(source_scope, source_actor_id, status, row_sync_seq);

            CREATE TABLE IF NOT EXISTS sync_publish_outbox (
                destination_key TEXT NOT NULL CHECK (
                    length(trim(destination_key)) > 0 AND destination_key = trim(destination_key)
                ),
                table_name      TEXT NOT NULL CHECK (
                    length(trim(table_name)) > 0 AND table_name = trim(table_name)
                ),
                pk              TEXT NOT NULL CHECK (
                    length(trim(pk)) > 0 AND pk = trim(pk)
                ),
                sync_seq        INTEGER NOT NULL CHECK (sync_seq >= 1),
                priority        TEXT NOT NULL CHECK (
                    priority IN ('interactive', 'background_activity', 'merge', 'lan_relay')
                ),
                created_at      TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                PRIMARY KEY (destination_key, table_name, pk, sync_seq)
            );
            CREATE INDEX IF NOT EXISTS idx_sync_publish_outbox_dest_seq
                ON sync_publish_outbox(destination_key, sync_seq);
            """
        ),
        SqliteMigration(
            version: 17,
            name: "0017_sync_phase3_s3_state",
            sql: """
            ALTER TABLE sync_deferred_rows
                ADD COLUMN peer_instance_id TEXT DEFAULT NULL CHECK (
                    peer_instance_id IS NULL
                    OR (length(trim(peer_instance_id)) > 0 AND peer_instance_id = trim(peer_instance_id))
                );

            CREATE TABLE IF NOT EXISTS s3_sync_state (
                id                                INTEGER PRIMARY KEY CHECK (id = 1),
                config_revision                   INTEGER NOT NULL DEFAULT 0 CHECK (config_revision >= 0),
                bucket_fingerprint                TEXT DEFAULT NULL CHECK (
                    bucket_fingerprint IS NULL
                    OR (length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
                ),
                vault_id                          TEXT DEFAULT NULL CHECK (
                    vault_id IS NULL
                    OR (length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*')
                ),
                local_slot_id                     TEXT DEFAULT NULL CHECK (
                    local_slot_id IS NULL
                    OR (length(local_slot_id) = 32 AND local_slot_id NOT GLOB '*[^0-9a-f]*')
                ),
                local_role                        TEXT NOT NULL DEFAULT 'mobile_client' CHECK (
                    local_role IN ('windows_primary', 'mobile_client')
                ),
                primary_term                      INTEGER NOT NULL DEFAULT 1 CHECK (primary_term >= 1),
                init_state                        TEXT NOT NULL DEFAULT 'UNCONFIGURED' CHECK (
                    init_state IN (
                        'UNCONFIGURED',
                        'VAULT_PREPARED',
                        'VAULT_CREATED',
                        'ROSTER_PREPARED',
                        'ROSTER_CREATED',
                        'READY'
                    )
                ),
                key_ref                           TEXT DEFAULT NULL CHECK (
                    key_ref IS NULL OR (length(trim(key_ref)) > 0 AND key_ref = trim(key_ref))
                ),
                local_last_pushed_seq             INTEGER NOT NULL DEFAULT 0 CHECK (local_last_pushed_seq >= 0),
                local_manifest_generation         INTEGER NOT NULL DEFAULT 0 CHECK (local_manifest_generation >= 0),
                local_manifest_etag               TEXT DEFAULT NULL CHECK (
                    local_manifest_etag IS NULL OR length(trim(local_manifest_etag)) > 0
                ),
                local_manifest_bytes_sha256       TEXT DEFAULT NULL CHECK (
                    local_manifest_bytes_sha256 IS NULL
                    OR (length(local_manifest_bytes_sha256) = 64 AND local_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                local_last_commit_id              TEXT DEFAULT NULL CHECK (
                    local_last_commit_id IS NULL
                    OR (length(trim(local_last_commit_id)) > 0 AND local_last_commit_id = trim(local_last_commit_id))
                ),
                local_last_commit_digest          TEXT DEFAULT NULL CHECK (
                    local_last_commit_digest IS NULL
                    OR (length(local_last_commit_digest) = 64 AND local_last_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                local_device_name_synced          TEXT DEFAULT NULL CHECK (
                    local_device_name_synced IS NULL OR length(trim(local_device_name_synced)) > 0
                ),
                windows_primary_first_published   INTEGER NOT NULL DEFAULT 0 CHECK (windows_primary_first_published IN (0, 1)),
                frozen_init_vault_rel_path        TEXT DEFAULT NULL,
                frozen_init_vault_sha256          TEXT DEFAULT NULL CHECK (
                    frozen_init_vault_sha256 IS NULL
                    OR (length(frozen_init_vault_sha256) = 64 AND frozen_init_vault_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                frozen_init_roster_rel_path       TEXT DEFAULT NULL,
                frozen_init_roster_sha256         TEXT DEFAULT NULL CHECK (
                    frozen_init_roster_sha256 IS NULL
                    OR (length(frozen_init_roster_sha256) = 64 AND frozen_init_roster_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                frozen_init_roster_digest         TEXT DEFAULT NULL CHECK (
                    frozen_init_roster_digest IS NULL
                    OR (length(frozen_init_roster_digest) = 64 AND frozen_init_roster_digest NOT GLOB '*[^0-9a-f]*')
                ),
                frozen_init_roster_etag           TEXT DEFAULT NULL,
                read_only_restore_only            INTEGER NOT NULL DEFAULT 1 CHECK (read_only_restore_only IN (0, 1)),
                probe_config_revision             INTEGER DEFAULT NULL CHECK (
                    probe_config_revision IS NULL OR probe_config_revision >= 0
                ),
                probe_bucket_fingerprint          TEXT DEFAULT NULL CHECK (
                    probe_bucket_fingerprint IS NULL
                    OR (length(probe_bucket_fingerprint) = 64 AND probe_bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
                ),
                last_capability_probe_at          TEXT DEFAULT NULL CHECK (
                    last_capability_probe_at IS NULL
                    OR last_capability_probe_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                capability_report_json            TEXT DEFAULT NULL,
                remote_halt_reason                TEXT DEFAULT NULL CHECK (
                    remote_halt_reason IS NULL OR length(trim(remote_halt_reason)) > 0
                ),
                backup_status                     TEXT NOT NULL DEFAULT 'unconfigured' CHECK (
                    backup_status IN (
                        'unconfigured',
                        'metadata_published',
                        'blobs_pending',
                        'blobs_verified',
                        'backup_complete',
                        'halted'
                    )
                ),
                updated_at                        TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (
                    (local_last_commit_id IS NULL AND local_last_commit_digest IS NULL AND local_last_pushed_seq = 0)
                    OR (local_last_commit_id IS NOT NULL AND local_last_commit_digest IS NOT NULL AND local_last_pushed_seq >= 1)
                ),
                CHECK (
                    (local_manifest_generation = 0 AND local_manifest_etag IS NULL AND local_manifest_bytes_sha256 IS NULL)
                    OR (local_manifest_generation >= 1 AND local_manifest_etag IS NOT NULL AND local_manifest_bytes_sha256 IS NOT NULL)
                ),
                CHECK (
                    read_only_restore_only = 1
                    OR (
                        probe_config_revision IS NOT NULL
                        AND probe_config_revision = config_revision
                        AND probe_bucket_fingerprint IS NOT NULL
                        AND bucket_fingerprint IS NOT NULL
                        AND probe_bucket_fingerprint = bucket_fingerprint
                    )
                ),
                CHECK (
                    read_only_restore_only = 1
                    OR init_state = 'UNCONFIGURED'
                    OR (local_slot_id IS NOT NULL AND key_ref IS NOT NULL)
                ),
                CHECK (
                    init_state = 'UNCONFIGURED'
                    OR (bucket_fingerprint IS NOT NULL AND vault_id IS NOT NULL)
                ),
                CHECK (
                    init_state != 'VAULT_PREPARED'
                    OR (
                        local_slot_id IS NOT NULL
                        AND key_ref IS NOT NULL
                        AND frozen_init_vault_rel_path IS NOT NULL
                        AND frozen_init_vault_sha256 IS NOT NULL
                    )
                ),
                CHECK (
                    init_state != 'VAULT_CREATED'
                    OR (
                        local_slot_id IS NOT NULL
                        AND key_ref IS NOT NULL
                        AND frozen_init_vault_sha256 IS NOT NULL
                    )
                ),
                CHECK (
                    init_state != 'ROSTER_PREPARED'
                    OR (
                        local_slot_id IS NOT NULL
                        AND key_ref IS NOT NULL
                        AND frozen_init_vault_sha256 IS NOT NULL
                        AND frozen_init_roster_rel_path IS NOT NULL
                        AND frozen_init_roster_sha256 IS NOT NULL
                        AND frozen_init_roster_digest IS NOT NULL
                    )
                ),
                CHECK (
                    init_state != 'ROSTER_CREATED'
                    OR (
                        local_slot_id IS NOT NULL
                        AND key_ref IS NOT NULL
                        AND frozen_init_roster_sha256 IS NOT NULL
                        AND frozen_init_roster_digest IS NOT NULL
                    )
                ),
                CHECK (
                    init_state != 'READY'
                    OR key_ref IS NOT NULL
                )
            );

            CREATE TABLE IF NOT EXISTS s3_roster_checkpoints (
                vault_id                TEXT PRIMARY KEY NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint      TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                roster_generation       INTEGER NOT NULL CHECK (roster_generation >= 1),
                roster_digest           TEXT NOT NULL CHECK (
                    length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                primary_term            INTEGER NOT NULL CHECK (primary_term >= 1),
                active_primary_slot_id  TEXT NOT NULL CHECK (
                    length(active_primary_slot_id) = 32 AND active_primary_slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                verified_roster_json    TEXT NOT NULL CHECK (length(verified_roster_json) > 2),
                roster_etag             TEXT DEFAULT NULL CHECK (
                    roster_etag IS NULL OR length(trim(roster_etag)) > 0
                ),
                updated_at              TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                )
            );

            CREATE TABLE IF NOT EXISTS s3_device_cursors (
                vault_id                     TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                slot_id                      TEXT NOT NULL CHECK (
                    length(slot_id) = 32 AND slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                instance_id                  TEXT NOT NULL CHECK (
                    length(trim(instance_id)) > 0 AND instance_id = trim(instance_id)
                ),
                observed_head_kind           TEXT NOT NULL DEFAULT 'none' CHECK (
                    observed_head_kind IN ('none', 'manifest', 'final_checkpoint')
                ),
                observed_manifest_etag       TEXT DEFAULT NULL CHECK (
                    observed_manifest_etag IS NULL OR length(trim(observed_manifest_etag)) > 0
                ),
                observed_manifest_generation INTEGER NOT NULL DEFAULT 0 CHECK (observed_manifest_generation >= 0),
                observed_manifest_digest     TEXT DEFAULT NULL CHECK (
                    observed_manifest_digest IS NULL
                    OR (length(observed_manifest_digest) = 64 AND observed_manifest_digest NOT GLOB '*[^0-9a-f]*')
                ),
                observed_through_seq         INTEGER NOT NULL DEFAULT 0 CHECK (observed_through_seq >= 0),
                observed_commit_id           TEXT DEFAULT NULL CHECK (
                    observed_commit_id IS NULL
                    OR (length(trim(observed_commit_id)) > 0 AND observed_commit_id = trim(observed_commit_id))
                ),
                observed_commit_digest       TEXT DEFAULT NULL CHECK (
                    observed_commit_digest IS NULL
                    OR (length(observed_commit_digest) = 64 AND observed_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                cached_manifest_json         TEXT DEFAULT NULL,
                applied_through_seq          INTEGER NOT NULL DEFAULT 0 CHECK (applied_through_seq >= 0),
                applied_commit_id            TEXT DEFAULT NULL CHECK (
                    applied_commit_id IS NULL
                    OR (length(trim(applied_commit_id)) > 0 AND applied_commit_id = trim(applied_commit_id))
                ),
                applied_commit_digest        TEXT DEFAULT NULL CHECK (
                    applied_commit_digest IS NULL
                    OR (length(applied_commit_digest) = 64 AND applied_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                device_name_cached           TEXT DEFAULT NULL CHECK (
                    device_name_cached IS NULL OR length(trim(device_name_cached)) > 0
                ),
                updated_at                   TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                PRIMARY KEY (vault_id, slot_id),
                CHECK (applied_through_seq <= observed_through_seq),
                CHECK (
                    (observed_head_kind = 'none'
                     AND observed_manifest_generation = 0
                     AND observed_manifest_etag IS NULL
                     AND observed_manifest_digest IS NULL
                     AND observed_through_seq = 0
                     AND observed_commit_id IS NULL
                     AND observed_commit_digest IS NULL)
                    OR (observed_head_kind = 'manifest'
                        AND observed_manifest_generation >= 1
                        AND observed_manifest_etag IS NOT NULL
                        AND observed_manifest_digest IS NOT NULL
                        AND cached_manifest_json IS NOT NULL)
                    OR (observed_head_kind = 'final_checkpoint'
                        AND observed_through_seq >= 1
                        AND observed_commit_id IS NOT NULL
                        AND observed_commit_digest IS NOT NULL)
                ),
                CHECK (
                    (observed_through_seq = 0 AND observed_commit_id IS NULL AND observed_commit_digest IS NULL)
                    OR (observed_through_seq >= 1 AND observed_commit_id IS NOT NULL AND observed_commit_digest IS NOT NULL)
                ),
                CHECK (
                    (applied_through_seq = 0 AND applied_commit_id IS NULL AND applied_commit_digest IS NULL)
                    OR (applied_through_seq >= 1 AND applied_commit_id IS NOT NULL AND applied_commit_digest IS NOT NULL)
                ),
                CHECK (
                    applied_through_seq < observed_through_seq
                    OR applied_through_seq = 0
                    OR (applied_commit_id = observed_commit_id AND applied_commit_digest = observed_commit_digest)
                )
            );
            CREATE INDEX IF NOT EXISTS idx_s3_device_cursors_instance
                ON s3_device_cursors(vault_id, instance_id);

            CREATE TABLE IF NOT EXISTS s3_outbox_commits (
                wal_id                        TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(wal_id)) > 0 AND wal_id = trim(wal_id)
                ),
                vault_id                      TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint            TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                slot_id                       TEXT NOT NULL CHECK (
                    length(slot_id) = 32 AND slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                primary_term                  INTEGER NOT NULL CHECK (primary_term >= 1),
                wal_kind                      TEXT NOT NULL CHECK (wal_kind IN ('data', 'metadata_only')),
                is_initial_manifest           INTEGER NOT NULL CHECK (is_initial_manifest IN (0, 1)),
                expected_manifest_etag        TEXT DEFAULT NULL CHECK (
                    expected_manifest_etag IS NULL OR length(trim(expected_manifest_etag)) > 0
                ),
                expected_manifest_bytes_sha256 TEXT DEFAULT NULL CHECK (
                    expected_manifest_bytes_sha256 IS NULL
                    OR (length(expected_manifest_bytes_sha256) = 64 AND expected_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                expected_manifest_generation  INTEGER NOT NULL CHECK (expected_manifest_generation >= 0),
                target_manifest_generation    INTEGER NOT NULL CHECK (target_manifest_generation >= 1),
                prev_commit_id                TEXT DEFAULT NULL CHECK (
                    prev_commit_id IS NULL
                    OR (length(trim(prev_commit_id)) > 0 AND prev_commit_id = trim(prev_commit_id))
                ),
                prev_commit_digest            TEXT DEFAULT NULL CHECK (
                    prev_commit_digest IS NULL
                    OR (length(prev_commit_digest) = 64 AND prev_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                target_commit_id              TEXT DEFAULT NULL CHECK (
                    target_commit_id IS NULL
                    OR (length(trim(target_commit_id)) > 0 AND target_commit_id = trim(target_commit_id))
                ),
                target_commit_digest          TEXT DEFAULT NULL CHECK (
                    target_commit_digest IS NULL
                    OR (length(target_commit_digest) = 64 AND target_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                from_seq_exclusive            INTEGER NOT NULL CHECK (from_seq_exclusive >= 0),
                through_seq_inclusive         INTEGER NOT NULL CHECK (through_seq_inclusive >= 0),
                frozen_device_name            TEXT NOT NULL CHECK (length(trim(frozen_device_name)) > 0),
                frozen_manifest_rel_path      TEXT NOT NULL CHECK (length(trim(frozen_manifest_rel_path)) > 0),
                frozen_manifest_bytes_sha256  TEXT NOT NULL CHECK (
                    length(frozen_manifest_bytes_sha256) = 64 AND frozen_manifest_bytes_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                segments_manifest_json        TEXT NOT NULL,
                required_blobs_json           TEXT NOT NULL,
                state                         TEXT NOT NULL CHECK (
                    state IN (
                        'PREPARED',
                        'UPLOADING_BLOBS',
                        'UPLOADING_SEGMENTS',
                        'COMMITTING_MANIFEST',
                        'CONFIRMED',
                        'HALTED',
                        'ABANDONED'
                    )
                ),
                created_at                    TEXT NOT NULL CHECK (
                    created_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at                    TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (target_manifest_generation = expected_manifest_generation + 1),
                CHECK (
                    (is_initial_manifest = 1
                     AND expected_manifest_generation = 0
                     AND expected_manifest_etag IS NULL
                     AND expected_manifest_bytes_sha256 IS NULL)
                    OR (is_initial_manifest = 0
                        AND expected_manifest_generation >= 1
                        AND expected_manifest_etag IS NOT NULL
                        AND expected_manifest_bytes_sha256 IS NOT NULL)
                ),
                CHECK (
                    (from_seq_exclusive = 0 AND prev_commit_id IS NULL AND prev_commit_digest IS NULL)
                    OR (from_seq_exclusive >= 1 AND prev_commit_id IS NOT NULL AND prev_commit_digest IS NOT NULL)
                ),
                CHECK (
                    (through_seq_inclusive = 0 AND target_commit_id IS NULL AND target_commit_digest IS NULL)
                    OR (through_seq_inclusive >= 1 AND target_commit_id IS NOT NULL AND target_commit_digest IS NOT NULL)
                ),
                CHECK (
                    (wal_kind = 'data' AND through_seq_inclusive > from_seq_exclusive)
                    OR (wal_kind = 'metadata_only'
                        AND through_seq_inclusive = from_seq_exclusive
                        AND ((prev_commit_id IS NULL AND target_commit_id IS NULL)
                             OR (prev_commit_id = target_commit_id AND prev_commit_digest = target_commit_digest)))
                )
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_outbox_one_active_per_slot
                ON s3_outbox_commits(vault_id, slot_id)
                WHERE state NOT IN ('CONFIRMED', 'ABANDONED');
            CREATE INDEX IF NOT EXISTS idx_s3_outbox_state
                ON s3_outbox_commits(vault_id, state, updated_at);

            CREATE TABLE IF NOT EXISTS s3_blob_tasks (
                task_id                TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(task_id)) > 0 AND task_id = trim(task_id)
                ),
                vault_id               TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint     TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                direction              TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
                partition              TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
                plain_sha256           TEXT NOT NULL CHECK (
                    length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                expected_size          INTEGER NOT NULL CHECK (expected_size >= 0),
                blinded_rel_key        TEXT NOT NULL CHECK (length(trim(blinded_rel_key)) > 0),
                source_verified_sha256 TEXT DEFAULT NULL CHECK (
                    source_verified_sha256 IS NULL
                    OR (length(source_verified_sha256) = 64 AND source_verified_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                upload_id              TEXT DEFAULT NULL,
                lpb2_header_b64        TEXT DEFAULT NULL,
                part_layout_json       TEXT DEFAULT NULL,
                uploaded_parts_json    TEXT NOT NULL DEFAULT '[]',
                remote_etag            TEXT DEFAULT NULL,
                staged_rel_path        TEXT DEFAULT NULL,
                bytes_transferred      INTEGER NOT NULL DEFAULT 0 CHECK (bytes_transferred >= 0),
                state                  TEXT NOT NULL CHECK (
                    state IN ('pending', 'in_progress', 'verified', 'installed', 'failed', 'corrupt')
                ),
                last_error             TEXT DEFAULT NULL,
                created_at             TEXT NOT NULL CHECK (
                    created_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at             TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                UNIQUE (vault_id, bucket_fingerprint, direction, partition, plain_sha256)
            );
            CREATE INDEX IF NOT EXISTS idx_s3_blob_tasks_state
                ON s3_blob_tasks(vault_id, direction, state, updated_at);

            CREATE TABLE IF NOT EXISTS s3_blob_pins (
                pin_id          TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(pin_id)) > 0 AND pin_id = trim(pin_id)
                ),
                vault_id        TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                direction       TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
                partition       TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
                plain_sha256    TEXT NOT NULL CHECK (
                    length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                expected_size   INTEGER NOT NULL CHECK (expected_size >= 0),
                owner_kind      TEXT NOT NULL CHECK (owner_kind IN ('wal_staging', 'wal', 'business_row', 'snapshot')),
                owner_id        TEXT NOT NULL CHECK (length(trim(owner_id)) > 0 AND owner_id = trim(owner_id)),
                ref_version     TEXT NOT NULL CHECK (length(trim(ref_version)) > 0),
                local_sync_seq  INTEGER DEFAULT NULL CHECK (local_sync_seq IS NULL OR local_sync_seq >= 0),
                state           TEXT NOT NULL CHECK (state IN ('active', 'released')),
                created_at      TEXT NOT NULL CHECK (created_at GLOB '????-??-??T??:??:??.??????Z'),
                updated_at      TEXT NOT NULL CHECK (updated_at GLOB '????-??-??T??:??:??.??????Z'),
                CHECK (
                    (direction = 'upload' AND owner_kind IN ('wal_staging', 'wal', 'snapshot'))
                    OR (direction = 'download' AND owner_kind = 'business_row')
                ),
                UNIQUE (vault_id, direction, partition, plain_sha256, owner_kind, owner_id)
            );
            CREATE INDEX IF NOT EXISTS idx_s3_blob_pins_lease
                ON s3_blob_pins(direction, partition, plain_sha256, state);

            CREATE TABLE IF NOT EXISTS s3_uploaded_blobs (
                vault_id               TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint     TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                partition              TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
                plain_sha256           TEXT NOT NULL CHECK (
                    length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                blinded_rel_key        TEXT NOT NULL CHECK (length(trim(blinded_rel_key)) > 0),
                plain_size             INTEGER NOT NULL CHECK (plain_size >= 0),
                ciphertext_size        INTEGER NOT NULL CHECK (ciphertext_size >= 64),
                remote_etag            TEXT NOT NULL CHECK (length(trim(remote_etag)) > 0),
                full_verified          INTEGER NOT NULL DEFAULT 0 CHECK (full_verified IN (0, 1)),
                full_verified_at       TEXT DEFAULT NULL CHECK (
                    full_verified_at IS NULL
                    OR full_verified_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                last_verified_at       TEXT NOT NULL CHECK (
                    last_verified_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                PRIMARY KEY (vault_id, bucket_fingerprint, partition, plain_sha256),
                CHECK (
                    (full_verified = 0 AND full_verified_at IS NULL)
                    OR (full_verified = 1 AND full_verified_at IS NOT NULL)
                )
            );

            CREATE TABLE IF NOT EXISTS s3_backup_verifications (
                verification_id           TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(verification_id)) > 0 AND verification_id = trim(verification_id)
                ),
                vault_id                  TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint        TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                roster_generation         INTEGER NOT NULL CHECK (roster_generation >= 1),
                roster_digest             TEXT NOT NULL CHECK (
                    length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                checkpoint_kind           TEXT NOT NULL CHECK (checkpoint_kind IN ('commit', 'snapshot')),
                checkpoint_id             TEXT NOT NULL CHECK (length(trim(checkpoint_id)) > 0),
                commit_digest             TEXT NOT NULL CHECK (
                    length(commit_digest) = 64 AND commit_digest NOT GLOB '*[^0-9a-f]*'
                ),
                slot_checkpoints_json     TEXT NOT NULL,
                history_segments_verified INTEGER NOT NULL DEFAULT 0 CHECK (history_segments_verified >= 0),
                history_chain_complete    INTEGER NOT NULL DEFAULT 0 CHECK (history_chain_complete IN (0, 1)),
                required_blobs_digest     TEXT NOT NULL CHECK (
                    length(required_blobs_digest) = 64 AND required_blobs_digest NOT GLOB '*[^0-9a-f]*'
                ),
                required_blob_count       INTEGER NOT NULL CHECK (required_blob_count >= 0),
                verified_blob_count       INTEGER NOT NULL CHECK (verified_blob_count >= 0),
                missing_blob_count        INTEGER NOT NULL CHECK (missing_blob_count >= 0),
                corrupt_blob_count        INTEGER NOT NULL CHECK (corrupt_blob_count >= 0),
                missing_blobs_json        TEXT NOT NULL,
                is_complete               INTEGER NOT NULL CHECK (is_complete IN (0, 1)),
                invalidation_reason       TEXT DEFAULT NULL,
                verified_at               TEXT NOT NULL CHECK (
                    verified_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (verified_blob_count + missing_blob_count + corrupt_blob_count <= required_blob_count),
                CHECK (
                    (
                        is_complete = 0
                        AND invalidation_reason IS NOT NULL
                        AND length(trim(invalidation_reason)) > 0
                    )
                    OR (
                        is_complete = 1
                        AND history_chain_complete = 1
                        AND verified_blob_count = required_blob_count
                        AND missing_blob_count = 0
                        AND corrupt_blob_count = 0
                        AND invalidation_reason IS NULL
                    )
                )
            );
            CREATE INDEX IF NOT EXISTS idx_s3_backup_verifications_recent
                ON s3_backup_verifications(vault_id, verified_at DESC);
            """
        ),
        SqliteMigration(
            version: 18,
            name: "sync_phase4_snapshots_and_handover",
            sql: """
            ALTER TABLE s3_sync_state ADD COLUMN handover_freeze_state TEXT NOT NULL DEFAULT 'none' CHECK (
                handover_freeze_state IN (
                    'none',
                    'preparing_retirement',
                    'frozen_for_retirement',
                    'preparing_handover'
                )
            );

            ALTER TABLE s3_sync_state ADD COLUMN handover_freeze_ticket_json TEXT DEFAULT NULL;

            CREATE TABLE s3_device_cursors_v4 (
                vault_id                     TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                slot_id                      TEXT NOT NULL CHECK (
                    length(slot_id) = 32 AND slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                instance_id                  TEXT NOT NULL CHECK (
                    length(trim(instance_id)) > 0 AND instance_id = trim(instance_id)
                ),
                observed_head_kind           TEXT NOT NULL DEFAULT 'none' CHECK (
                    observed_head_kind IN ('none', 'manifest', 'final_checkpoint', 'snapshot')
                ),
                observed_manifest_etag       TEXT DEFAULT NULL CHECK (
                    observed_manifest_etag IS NULL OR length(trim(observed_manifest_etag)) > 0
                ),
                observed_manifest_generation INTEGER NOT NULL DEFAULT 0 CHECK (observed_manifest_generation >= 0),
                observed_manifest_digest     TEXT DEFAULT NULL CHECK (
                    observed_manifest_digest IS NULL
                    OR (length(observed_manifest_digest) = 64 AND observed_manifest_digest NOT GLOB '*[^0-9a-f]*')
                ),
                observed_through_seq         INTEGER NOT NULL DEFAULT 0 CHECK (observed_through_seq >= 0),
                observed_commit_id           TEXT DEFAULT NULL CHECK (
                    observed_commit_id IS NULL
                    OR (length(trim(observed_commit_id)) > 0 AND observed_commit_id = trim(observed_commit_id))
                ),
                observed_commit_digest       TEXT DEFAULT NULL CHECK (
                    observed_commit_digest IS NULL
                    OR (length(observed_commit_digest) = 64 AND observed_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                cached_manifest_json         TEXT DEFAULT NULL,
                frozen_manifest_generation   INTEGER DEFAULT NULL CHECK (
                    frozen_manifest_generation IS NULL OR frozen_manifest_generation >= 0
                ),
                frozen_manifest_digest       TEXT DEFAULT NULL CHECK (
                    frozen_manifest_digest IS NULL
                    OR (length(frozen_manifest_digest) = 64 AND frozen_manifest_digest NOT GLOB '*[^0-9a-f]*')
                ),
                applied_through_seq          INTEGER NOT NULL DEFAULT 0 CHECK (applied_through_seq >= 0),
                applied_commit_id            TEXT DEFAULT NULL CHECK (
                    applied_commit_id IS NULL
                    OR (length(trim(applied_commit_id)) > 0 AND applied_commit_id = trim(applied_commit_id))
                ),
                applied_commit_digest        TEXT DEFAULT NULL CHECK (
                    applied_commit_digest IS NULL
                    OR (length(applied_commit_digest) = 64 AND applied_commit_digest NOT GLOB '*[^0-9a-f]*')
                ),
                device_name_cached           TEXT DEFAULT NULL,
                updated_at                   TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                PRIMARY KEY (vault_id, slot_id),
                CHECK (applied_through_seq <= observed_through_seq),
                CHECK (
                    applied_through_seq < observed_through_seq
                    OR (
                        applied_commit_id IS observed_commit_id
                        AND applied_commit_digest IS observed_commit_digest
                    )
                ),
                CHECK (COALESCE((
                    (frozen_manifest_generation IS NULL AND frozen_manifest_digest IS NULL)
                    OR (frozen_manifest_generation = 0 AND frozen_manifest_digest IS NULL)
                    OR (frozen_manifest_generation >= 1 AND frozen_manifest_digest IS NOT NULL)
                ), 0)),
                CHECK (
                    (observed_head_kind = 'none'
                     AND observed_manifest_generation = 0
                     AND observed_manifest_etag IS NULL
                     AND observed_manifest_digest IS NULL
                     AND cached_manifest_json IS NULL
                     AND frozen_manifest_generation IS NULL
                     AND frozen_manifest_digest IS NULL
                     AND observed_through_seq = 0
                     AND observed_commit_id IS NULL
                     AND observed_commit_digest IS NULL)
                    OR (observed_head_kind = 'manifest'
                        AND observed_manifest_generation >= 1
                        AND observed_manifest_digest IS NOT NULL
                        AND cached_manifest_json IS NOT NULL
                        AND frozen_manifest_generation IS NULL
                        AND frozen_manifest_digest IS NULL)
                    OR (observed_head_kind = 'snapshot'
                        AND observed_manifest_etag IS NULL
                        AND cached_manifest_json IS NULL
                        AND frozen_manifest_generation IS NULL
                        AND frozen_manifest_digest IS NULL
                        AND (
                            (observed_manifest_generation >= 1 AND observed_manifest_digest IS NOT NULL)
                            OR (observed_manifest_generation = 0 AND observed_manifest_digest IS NULL AND observed_through_seq >= 1)
                        ))
                    OR (observed_head_kind = 'final_checkpoint'
                        AND observed_manifest_etag IS NULL
                        AND observed_manifest_digest IS NULL
                        AND cached_manifest_json IS NULL
                        AND observed_manifest_generation = 0
                        AND observed_through_seq >= 0)
                ),
                CHECK (
                    (observed_commit_id IS NULL AND observed_commit_digest IS NULL AND observed_through_seq = 0)
                    OR (observed_commit_id IS NOT NULL AND observed_commit_digest IS NOT NULL AND observed_through_seq >= 1)
                ),
                CHECK (
                    (applied_commit_id IS NULL AND applied_commit_digest IS NULL AND applied_through_seq = 0)
                    OR (applied_commit_id IS NOT NULL AND applied_commit_digest IS NOT NULL AND applied_through_seq >= 1)
                )
            );

            INSERT INTO s3_device_cursors_v4 (
                vault_id, slot_id, instance_id, observed_head_kind,
                observed_manifest_etag, observed_manifest_generation, observed_manifest_digest,
                observed_through_seq, observed_commit_id, observed_commit_digest,
                cached_manifest_json, frozen_manifest_generation, frozen_manifest_digest,
                applied_through_seq, applied_commit_id, applied_commit_digest,
                device_name_cached, updated_at
            )
            SELECT
                vault_id, slot_id, instance_id, observed_head_kind,
                CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE observed_manifest_etag END,
                CASE WHEN observed_head_kind = 'final_checkpoint' THEN 0 ELSE observed_manifest_generation END,
                CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE observed_manifest_digest END,
                observed_through_seq, observed_commit_id, observed_commit_digest,
                CASE WHEN observed_head_kind = 'final_checkpoint' THEN NULL ELSE cached_manifest_json END,
                CASE
                    WHEN observed_head_kind = 'final_checkpoint'
                         AND observed_manifest_generation >= 1
                         AND observed_manifest_digest IS NOT NULL
                    THEN observed_manifest_generation
                    WHEN observed_head_kind = 'final_checkpoint'
                    THEN 0
                    ELSE NULL
                END,
                CASE
                    WHEN observed_head_kind = 'final_checkpoint'
                         AND observed_manifest_generation >= 1
                         AND observed_manifest_digest IS NOT NULL
                    THEN observed_manifest_digest
                    ELSE NULL
                END,
                applied_through_seq, applied_commit_id, applied_commit_digest,
                device_name_cached, updated_at
            FROM s3_device_cursors;

            DROP TABLE s3_device_cursors;
            ALTER TABLE s3_device_cursors_v4 RENAME TO s3_device_cursors;
            CREATE INDEX IF NOT EXISTS idx_s3_device_cursors_instance
                ON s3_device_cursors(vault_id, instance_id);

            CREATE TABLE s3_blob_tasks_v4 (
                task_id                TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(task_id)) > 0 AND task_id = trim(task_id)
                ),
                vault_id               TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint     TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                direction              TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
                partition              TEXT NOT NULL CHECK (partition IN ('media', 'session_snapshot')),
                plain_sha256           TEXT NOT NULL CHECK (
                    length(plain_sha256) = 64 AND plain_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                expected_size          INTEGER NOT NULL CHECK (expected_size >= 0),
                blinded_rel_key        TEXT NOT NULL CHECK (length(trim(blinded_rel_key)) > 0),
                source_verified_sha256 TEXT DEFAULT NULL CHECK (
                    source_verified_sha256 IS NULL
                    OR (length(source_verified_sha256) = 64 AND source_verified_sha256 NOT GLOB '*[^0-9a-f]*')
                ),
                upload_id              TEXT DEFAULT NULL,
                lpb2_header_b64        TEXT DEFAULT NULL,
                part_layout_json       TEXT DEFAULT NULL,
                uploaded_parts_json    TEXT NOT NULL DEFAULT '[]',
                remote_etag            TEXT DEFAULT NULL,
                staged_rel_path        TEXT DEFAULT NULL,
                bytes_transferred      INTEGER NOT NULL DEFAULT 0 CHECK (bytes_transferred >= 0),
                state                  TEXT NOT NULL CHECK (
                    state IN ('pending', 'in_progress', 'verified', 'installed', 'failed', 'corrupt', 'obsolete')
                ),
                last_error             TEXT DEFAULT NULL,
                created_at             TEXT NOT NULL CHECK (
                    created_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at             TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                UNIQUE (vault_id, bucket_fingerprint, direction, partition, plain_sha256)
            );

            INSERT INTO s3_blob_tasks_v4 (
                task_id, vault_id, bucket_fingerprint, direction, partition, plain_sha256,
                expected_size, blinded_rel_key, source_verified_sha256, upload_id,
                lpb2_header_b64, part_layout_json, uploaded_parts_json, remote_etag,
                staged_rel_path, bytes_transferred, state, last_error, created_at, updated_at
            )
            SELECT
                task_id, vault_id, bucket_fingerprint, direction, partition, plain_sha256,
                expected_size, blinded_rel_key, source_verified_sha256, upload_id,
                lpb2_header_b64, part_layout_json, uploaded_parts_json, remote_etag,
                staged_rel_path, bytes_transferred, state, last_error, created_at, updated_at
            FROM s3_blob_tasks;

            DROP TABLE s3_blob_tasks;
            ALTER TABLE s3_blob_tasks_v4 RENAME TO s3_blob_tasks;
            CREATE INDEX IF NOT EXISTS idx_s3_blob_tasks_state
                ON s3_blob_tasks(vault_id, direction, state, updated_at);

            CREATE TABLE s3_backup_verifications_v4 (
                verification_id            TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(verification_id)) > 0 AND verification_id = trim(verification_id)
                ),
                vault_id                   TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint         TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                roster_generation          INTEGER NOT NULL CHECK (roster_generation >= 1),
                roster_digest              TEXT NOT NULL CHECK (
                    length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                checkpoint_kind            TEXT NOT NULL CHECK (checkpoint_kind IN ('commit', 'snapshot')),
                checkpoint_id              TEXT NOT NULL CHECK (length(trim(checkpoint_id)) > 0),
                commit_digest              TEXT NOT NULL CHECK (
                    length(commit_digest) = 64 AND commit_digest NOT GLOB '*[^0-9a-f]*'
                ),
                slot_checkpoints_json      TEXT NOT NULL,
                recovery_proof_kind        TEXT NOT NULL DEFAULT 'genesis_chain' CHECK (
                    recovery_proof_kind IN ('genesis_chain', 'snapshot_baseline')
                ),
                snapshot_baseline_ref_json TEXT DEFAULT NULL,
                history_segments_verified  INTEGER NOT NULL DEFAULT 0 CHECK (history_segments_verified >= 0),
                history_chain_complete     INTEGER NOT NULL DEFAULT 0 CHECK (history_chain_complete IN (0, 1)),
                required_blobs_digest      TEXT NOT NULL CHECK (
                    length(required_blobs_digest) = 64 AND required_blobs_digest NOT GLOB '*[^0-9a-f]*'
                ),
                required_blob_count        INTEGER NOT NULL CHECK (required_blob_count >= 0),
                verified_blob_count        INTEGER NOT NULL CHECK (verified_blob_count >= 0),
                missing_blob_count         INTEGER NOT NULL CHECK (missing_blob_count >= 0),
                corrupt_blob_count         INTEGER NOT NULL CHECK (corrupt_blob_count >= 0),
                missing_blobs_json         TEXT NOT NULL,
                is_complete                INTEGER NOT NULL CHECK (is_complete IN (0, 1)),
                invalidation_reason        TEXT DEFAULT NULL,
                verified_at                TEXT NOT NULL CHECK (
                    verified_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (verified_blob_count + missing_blob_count + corrupt_blob_count <= required_blob_count),
                CHECK (
                    (
                        is_complete = 0
                        AND invalidation_reason IS NOT NULL
                        AND length(trim(invalidation_reason)) > 0
                    )
                    OR (
                        is_complete = 1
                        AND (
                            (recovery_proof_kind = 'genesis_chain' AND history_chain_complete = 1)
                            OR (
                                recovery_proof_kind = 'snapshot_baseline'
                                AND snapshot_baseline_ref_json IS NOT NULL
                                AND length(trim(snapshot_baseline_ref_json)) > 2
                            )
                        )
                        AND verified_blob_count = required_blob_count
                        AND missing_blob_count = 0
                        AND corrupt_blob_count = 0
                        AND invalidation_reason IS NULL
                    )
                )
            );

            INSERT INTO s3_backup_verifications_v4 (
                verification_id, vault_id, bucket_fingerprint, roster_generation, roster_digest,
                checkpoint_kind, checkpoint_id, commit_digest, slot_checkpoints_json,
                recovery_proof_kind, snapshot_baseline_ref_json,
                history_segments_verified, history_chain_complete,
                required_blobs_digest, required_blob_count, verified_blob_count,
                missing_blob_count, corrupt_blob_count, missing_blobs_json,
                is_complete, invalidation_reason, verified_at
            )
            SELECT
                verification_id, vault_id, bucket_fingerprint, roster_generation, roster_digest,
                checkpoint_kind, checkpoint_id, commit_digest, slot_checkpoints_json,
                'genesis_chain', NULL,
                history_segments_verified, history_chain_complete,
                required_blobs_digest, required_blob_count, verified_blob_count,
                missing_blob_count, corrupt_blob_count, missing_blobs_json,
                is_complete, invalidation_reason, verified_at
            FROM s3_backup_verifications;

            DROP TABLE s3_backup_verifications;
            ALTER TABLE s3_backup_verifications_v4 RENAME TO s3_backup_verifications;
            CREATE INDEX IF NOT EXISTS idx_s3_backup_verifications_recent
                ON s3_backup_verifications(vault_id, verified_at DESC);

            CREATE TABLE IF NOT EXISTS s3_restore_state (
                id                   INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
                phase                TEXT NOT NULL DEFAULT 'idle' CHECK (
                    phase IN ('idle', 'awaiting_snapshot', 'snapshot_applied_catching_up')
                ),
                vault_id             TEXT DEFAULT NULL CHECK (
                    vault_id IS NULL OR (length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*')
                ),
                bucket_fingerprint   TEXT DEFAULT NULL CHECK (
                    bucket_fingerprint IS NULL
                    OR (length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*')
                ),
                snapshot_term        INTEGER DEFAULT NULL CHECK (snapshot_term IS NULL OR snapshot_term >= 1),
                snapshot_id          TEXT DEFAULT NULL CHECK (
                    snapshot_id IS NULL OR (length(trim(snapshot_id)) > 0 AND snapshot_id = trim(snapshot_id))
                ),
                snapshot_meta_digest TEXT DEFAULT NULL CHECK (
                    snapshot_meta_digest IS NULL
                    OR (length(snapshot_meta_digest) = 64 AND snapshot_meta_digest NOT GLOB '*[^0-9a-f]*')
                ),
                started_at           TEXT DEFAULT NULL CHECK (
                    started_at IS NULL OR started_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at           TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (
                    (phase = 'idle'
                     AND vault_id IS NULL
                     AND bucket_fingerprint IS NULL
                     AND snapshot_term IS NULL
                     AND snapshot_id IS NULL
                     AND snapshot_meta_digest IS NULL
                     AND started_at IS NULL)
                    OR (phase = 'awaiting_snapshot'
                        AND vault_id IS NOT NULL
                        AND bucket_fingerprint IS NOT NULL
                        AND snapshot_term IS NULL
                        AND snapshot_id IS NULL
                        AND snapshot_meta_digest IS NULL
                        AND started_at IS NOT NULL)
                    OR (phase = 'snapshot_applied_catching_up'
                        AND vault_id IS NOT NULL
                        AND bucket_fingerprint IS NOT NULL
                        AND started_at IS NOT NULL
                        AND (
                            (snapshot_term IS NULL AND snapshot_id IS NULL AND snapshot_meta_digest IS NULL)
                            OR (snapshot_term IS NOT NULL AND snapshot_id IS NOT NULL AND snapshot_meta_digest IS NOT NULL)
                        ))
                )
            );

            CREATE TABLE IF NOT EXISTS s3_snapshot_state (
                vault_id                   TEXT PRIMARY KEY NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint         TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                last_published_term        INTEGER DEFAULT NULL CHECK (
                    last_published_term IS NULL OR last_published_term >= 1
                ),
                last_published_snapshot_id TEXT DEFAULT NULL CHECK (
                    last_published_snapshot_id IS NULL
                    OR (length(trim(last_published_snapshot_id)) > 0 AND last_published_snapshot_id = trim(last_published_snapshot_id))
                ),
                last_published_meta_digest TEXT DEFAULT NULL CHECK (
                    last_published_meta_digest IS NULL
                    OR (length(last_published_meta_digest) = 64 AND last_published_meta_digest NOT GLOB '*[^0-9a-f]*')
                ),
                last_published_latest_etag TEXT DEFAULT NULL CHECK (
                    last_published_latest_etag IS NULL OR length(trim(last_published_latest_etag)) > 0
                ),
                last_published_local_seq   INTEGER DEFAULT NULL CHECK (
                    last_published_local_seq IS NULL OR last_published_local_seq >= 0
                ),
                last_published_at          TEXT DEFAULT NULL CHECK (
                    last_published_at IS NULL OR last_published_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                last_restored_term         INTEGER DEFAULT NULL CHECK (
                    last_restored_term IS NULL OR last_restored_term >= 1
                ),
                last_restored_snapshot_id  TEXT DEFAULT NULL CHECK (
                    last_restored_snapshot_id IS NULL
                    OR (length(trim(last_restored_snapshot_id)) > 0 AND last_restored_snapshot_id = trim(last_restored_snapshot_id))
                ),
                last_restored_meta_digest  TEXT DEFAULT NULL CHECK (
                    last_restored_meta_digest IS NULL
                    OR (length(last_restored_meta_digest) = 64 AND last_restored_meta_digest NOT GLOB '*[^0-9a-f]*')
                ),
                last_restored_at           TEXT DEFAULT NULL CHECK (
                    last_restored_at IS NULL OR last_restored_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at                 TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (
                    (last_published_term IS NULL
                     AND last_published_snapshot_id IS NULL
                     AND last_published_meta_digest IS NULL
                     AND last_published_latest_etag IS NULL
                     AND last_published_local_seq IS NULL
                     AND last_published_at IS NULL)
                    OR (last_published_term IS NOT NULL
                        AND last_published_snapshot_id IS NOT NULL
                        AND last_published_meta_digest IS NOT NULL
                        AND last_published_latest_etag IS NOT NULL
                        AND last_published_local_seq IS NOT NULL
                        AND last_published_at IS NOT NULL)
                ),
                CHECK (
                    (last_restored_term IS NULL
                     AND last_restored_snapshot_id IS NULL
                     AND last_restored_meta_digest IS NULL
                     AND last_restored_at IS NULL)
                    OR (last_restored_term IS NOT NULL
                        AND last_restored_snapshot_id IS NOT NULL
                        AND last_restored_meta_digest IS NOT NULL
                        AND last_restored_at IS NOT NULL)
                )
            );

            CREATE TABLE IF NOT EXISTS s3_snapshot_publish_intents (
                intent_id                         TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(intent_id)) > 0 AND intent_id = trim(intent_id)
                ),
                vault_id                          TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint                TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                primary_term                      INTEGER NOT NULL CHECK (primary_term >= 1),
                snapshot_id                       TEXT NOT NULL CHECK (
                    length(trim(snapshot_id)) > 0 AND snapshot_id = trim(snapshot_id)
                ),
                roster_generation                 INTEGER NOT NULL CHECK (roster_generation >= 1),
                roster_digest                     TEXT NOT NULL CHECK (
                    length(roster_digest) = 64 AND roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                expected_current_term_latest_etag TEXT DEFAULT NULL CHECK (
                    expected_current_term_latest_etag IS NULL
                    OR length(trim(expected_current_term_latest_etag)) > 0
                ),
                prev_snapshot_ref_json            TEXT DEFAULT NULL,
                target_meta_digest                TEXT NOT NULL CHECK (
                    length(target_meta_digest) = 64 AND target_meta_digest NOT GLOB '*[^0-9a-f]*'
                ),
                target_local_seq                  INTEGER NOT NULL CHECK (target_local_seq >= 0),
                frozen_dir_rel_path               TEXT NOT NULL CHECK (length(trim(frozen_dir_rel_path)) > 0),
                frozen_parts_manifest_json        TEXT NOT NULL,
                frozen_meta_sha256                TEXT NOT NULL CHECK (
                    length(frozen_meta_sha256) = 64 AND frozen_meta_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                frozen_latest_sha256              TEXT NOT NULL CHECK (
                    length(frozen_latest_sha256) = 64 AND frozen_latest_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                state                             TEXT NOT NULL CHECK (
                    state IN (
                        'PREPARED',
                        'UPLOADING_PARTS',
                        'UPLOADING_META',
                        'COMMITTING_LATEST',
                        'CONFIRMED',
                        'HALTED',
                        'ABANDONED'
                    )
                ),
                created_at                        TEXT NOT NULL CHECK (
                    created_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at                        TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                )
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_snapshot_publish_single_active
                ON s3_snapshot_publish_intents(vault_id)
                WHERE state NOT IN ('CONFIRMED', 'ABANDONED');

            CREATE TABLE IF NOT EXISTS s3_handover_intents (
                intent_id                        TEXT PRIMARY KEY NOT NULL CHECK (
                    length(trim(intent_id)) > 0 AND intent_id = trim(intent_id)
                ),
                vault_id                         TEXT NOT NULL CHECK (
                    length(vault_id) = 32 AND vault_id NOT GLOB '*[^0-9a-f]*'
                ),
                bucket_fingerprint               TEXT NOT NULL CHECK (
                    length(bucket_fingerprint) = 64 AND bucket_fingerprint NOT GLOB '*[^0-9a-f]*'
                ),
                config_revision                  INTEGER NOT NULL CHECK (config_revision >= 1),
                initiator_instance_id            TEXT NOT NULL CHECK (
                    length(trim(initiator_instance_id)) > 0 AND initiator_instance_id = trim(initiator_instance_id)
                ),
                mode                             TEXT NOT NULL CHECK (mode IN ('normal', 'emergency_revoke')),
                restore_mode                     TEXT NOT NULL CHECK (restore_mode IN ('empty', 'non_empty_merge')),
                pre_merge_backup_id              TEXT DEFAULT NULL CHECK (
                    pre_merge_backup_id IS NULL
                    OR (length(trim(pre_merge_backup_id)) > 0 AND pre_merge_backup_id = trim(pre_merge_backup_id))
                ),
                from_slot_id                     TEXT NOT NULL CHECK (
                    length(from_slot_id) = 32 AND from_slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                to_slot_id                       TEXT NOT NULL CHECK (
                    length(to_slot_id) = 32 AND to_slot_id NOT GLOB '*[^0-9a-f]*'
                ),
                from_term                        INTEGER NOT NULL CHECK (from_term >= 1),
                to_term                          INTEGER NOT NULL CHECK (to_term = from_term + 1),
                expected_prev_roster_generation  INTEGER NOT NULL CHECK (expected_prev_roster_generation >= 1),
                expected_prev_roster_digest      TEXT NOT NULL CHECK (
                    length(expected_prev_roster_digest) = 64 AND expected_prev_roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                expected_prev_roster_etag        TEXT NOT NULL CHECK (length(trim(expected_prev_roster_etag)) > 0),
                target_roster_generation         INTEGER NOT NULL CHECK (
                    target_roster_generation = expected_prev_roster_generation + 1
                ),
                target_roster_digest             TEXT NOT NULL CHECK (
                    length(target_roster_digest) = 64 AND target_roster_digest NOT GLOB '*[^0-9a-f]*'
                ),
                frozen_next_roster_rel_path      TEXT NOT NULL CHECK (length(trim(frozen_next_roster_rel_path)) > 0),
                frozen_next_roster_sha256        TEXT NOT NULL CHECK (
                    length(frozen_next_roster_sha256) = 64 AND frozen_next_roster_sha256 NOT GLOB '*[^0-9a-f]*'
                ),
                key_ref                          TEXT NOT NULL CHECK (
                    length(trim(key_ref)) > 0 AND key_ref = trim(key_ref)
                ),
                state                            TEXT NOT NULL CHECK (
                    state IN ('PREPARED', 'ROSTER_COMMITTED', 'RESTORING', 'COMPLETED', 'SUPERSEDED', 'ABORTED')
                ),
                created_at                       TEXT NOT NULL CHECK (
                    created_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                updated_at                       TEXT NOT NULL CHECK (
                    updated_at GLOB '????-??-??T??:??:??.??????Z'
                ),
                CHECK (from_slot_id <> to_slot_id),
                CHECK (
                    (restore_mode = 'empty' AND pre_merge_backup_id IS NULL)
                    OR (restore_mode = 'non_empty_merge' AND pre_merge_backup_id IS NOT NULL)
                )
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_s3_handover_single_active
                ON s3_handover_intents(vault_id)
                WHERE state NOT IN ('COMPLETED', 'SUPERSEDED', 'ABORTED');
            """
        ),
    ]
}
