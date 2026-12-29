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
    ]
}
