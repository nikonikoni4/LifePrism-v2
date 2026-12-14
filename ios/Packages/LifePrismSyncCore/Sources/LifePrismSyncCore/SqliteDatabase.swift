import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SqliteValue: Sendable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

public final class SqliteStatement {
    fileprivate let stmt: OpaquePointer
    private var finalized = false

    fileprivate init(stmt: OpaquePointer) {
        self.stmt = stmt
    }

    fileprivate func invalidate() {
        finalized = true
    }

    private func requireActive() -> OpaquePointer {
        precondition(!finalized, "SqliteStatement must not be used after queryAll/queryOne returns")
        return stmt
    }

    public func isNull(_ col: Int32) -> Bool {
        sqlite3_column_type(requireActive(), col) == SQLITE_NULL
    }

    public func int64(_ col: Int32) -> Int64 {
        sqlite3_column_int64(requireActive(), col)
    }

    public func optionalInt64(_ col: Int32) -> Int64? {
        isNull(col) ? nil : sqlite3_column_int64(requireActive(), col)
    }

    public func text(_ col: Int32) -> String {
        let active = requireActive()
        guard let ptr = sqlite3_column_text(active, col) else { return "" }
        let len = Int(sqlite3_column_bytes(active, col))
        if len <= 0 { return "" }
        let data = Data(bytes: ptr, count: len)
        return String(decoding: data, as: UTF8.self)
    }

    public func optionalText(_ col: Int32) -> String? {
        isNull(col) ? nil : text(col)
    }
}

/// Streaming single-row SQLite cursor used inside `inRead`/`inTransaction` for bounded-memory pagination.
/// Callers MUST invoke `close()` (e.g. via `defer`) before the enclosing snapshot closes.
public final class SqliteQueryCursor<T> {
    private let db: SqliteDatabase
    private var stmt: OpaquePointer?
    private let handle: OpaquePointer
    private let wrapper: SqliteStatement
    private let map: (SqliteStatement) throws -> T

    fileprivate init(
        db: SqliteDatabase,
        stmt: OpaquePointer,
        handle: OpaquePointer,
        map: @escaping (SqliteStatement) throws -> T
    ) {
        self.db = db
        self.stmt = stmt
        self.handle = handle
        self.wrapper = SqliteStatement(stmt: stmt)
        self.map = map
    }

    deinit {
        close()
    }

    public func next() throws -> T? {
        try db.withLock {
            guard let prepared = stmt else { return nil }
            guard !db.isClosed else {
                closeUnlocked()
                throw SyncCoreError.storage(detail: "Database connection closed while streaming cursor")
            }
            let rc = sqlite3_step(prepared)
            if rc == SQLITE_ROW {
                return try map(wrapper)
            } else if rc == SQLITE_DONE {
                closeUnlocked()
                return nil
            } else {
                let msg = db.errorMessage(for: handle)
                closeUnlocked()
                throw SyncCoreError.storage(detail: "SQLite cursor step failed (\(rc)): \(msg)")
            }
        }
    }

    public func close() {
        db.withLock {
            closeUnlocked()
        }
    }

    private func closeUnlocked() {
        guard let prepared = stmt else { return }
        wrapper.invalidate()
        sqlite3_finalize(prepared)
        stmt = nil
    }
}

/// Thread-safe, explicit-SQL SQLite database matching Windows backend schema & WAL invariants.
public final class SqliteDatabase: @unchecked Sendable {
    public let path: String
    public let clock: any SyncClock
    public private(set) var instanceId: String = ""

    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private var txDepth: Int = 0
    private var readDepth: Int = 0
    private var closed: Bool = false

    public init(
        path: String,
        devicePrefix: String = "ios",
        clock: any SyncClock = SystemSyncClock()
    ) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_DB_PATH", detail: "Database path must not be empty")
        }
        let checkedPrefix = try requireAsciiDevicePrefix(devicePrefix)
        self.path = trimmed
        self.clock = clock

        if trimmed != ":memory:" {
            let parentURL = URL(fileURLWithPath: trimmed).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(trimmed, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle = handle { sqlite3_close(handle) }
            throw SyncCoreError.storage(detail: msg)
        }
        self.db = opened

        do {
            try configurePragmas()
            try applyMigrations()
            self.instanceId = try ensureInstanceMeta(devicePrefix: checkedPrefix)
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        if let handle = db {
            sqlite3_close_v2(handle)
        }
        db = nil
        closed = true
    }

    private func requireOpenHandle() throws -> OpaquePointer {
        guard !closed, let handle = db else {
            throw SyncCoreError.storage(detail: "Database connection is closed")
        }
        return handle
    }

    private func lastErrorMessage(_ handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }

    fileprivate var isClosed: Bool {
        closed
    }

    fileprivate func errorMessage(for handle: OpaquePointer) -> String {
        lastErrorMessage(handle)
    }

    fileprivate func withLock<R>(_ body: () throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func execRaw(_ sql: String) throws {
        let handle = try requireOpenHandle()
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? lastErrorMessage(handle)
            if let errMsg = errMsg { sqlite3_free(errMsg) }
            throw SyncCoreError.storage(detail: "SQLite exec failed (\(rc)): \(detail)")
        }
    }

    private func configurePragmas() throws {
        try execRaw("PRAGMA busy_timeout = 5000;")
        if path != ":memory:" {
            for attempt in 0..<8 {
                do {
                    try execRaw("PRAGMA journal_mode = WAL;")
                    break
                } catch {
                    if attempt == 7 { throw error }
                    Thread.sleep(forTimeInterval: 0.01 * Double(attempt + 1))
                }
            }
        }
        try execRaw("PRAGMA synchronous = NORMAL;")
        try execRaw("PRAGMA foreign_keys = ON;")
    }

    private func applyMigrations() throws {
        try inTransaction {
            try execRaw(Self.schemaMigrationsTableSQL)
            for migration in Self.migrations {
                let exists: Bool = try queryOne(
                    "SELECT 1 FROM schema_migrations WHERE version = ?",
                    params: [.int(migration.version)]
                ) { _ in true } ?? false
                if !exists {
                    try execRaw(migration.sql)
                    let appliedAt = formatUtcMicros(clock.nowUtcMicros())
                    try execute(
                        "INSERT INTO schema_migrations(version, name, checksum, applied_at) VALUES (?, ?, ?, ?)",
                        params: [
                            .int(migration.version),
                            .text(migration.name),
                            .text(sha256Hex(migration.sql)),
                            .text(appliedAt),
                        ]
                    )
                }
            }
        }
    }

    private func ensureInstanceMeta(devicePrefix: String) throws -> String {
        try inTransaction {
            if let existing: String = try queryOne(
                "SELECT value FROM local_meta WHERE key = 'instance_id'"
            ) { stmt in
                stmt.text(0)
            } {
                return existing
            }
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
            let created = "\(devicePrefix)#\(suffix)"
            try execute(
                "INSERT INTO local_meta(key, value) VALUES ('instance_id', ?)",
                params: [.text(created)]
            )
            try execute(
                "INSERT OR IGNORE INTO local_meta(key, value) VALUES ('current_sync_seq', '0')"
            )
            return created
        }
    }

    public func inRead<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        _ = try requireOpenHandle()

        var startedReadTx = false
        if readDepth == 0 {
            try execRaw("PRAGMA query_only = ON;")
            if txDepth == 0 {
                do {
                    try execRaw("BEGIN DEFERRED;")
                    startedReadTx = true
                } catch {
                    try? execRaw("PRAGMA query_only = OFF;")
                    throw error
                }
            }
        }
        readDepth += 1
        defer {
            readDepth -= 1
            if startedReadTx && !closed {
                try? execRaw("ROLLBACK;")
            }
            if readDepth == 0 && !closed {
                try? execRaw("PRAGMA query_only = OFF;")
            }
        }
        return try body()
    }

    public func inTransaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard readDepth == 0 else {
            throw SyncCoreError.storage(detail: "Cannot start inTransaction() inside inRead()")
        }
        _ = try requireOpenHandle()

        if txDepth > 0 {
            let spName = "sp_\(txDepth)"
            try execRaw("SAVEPOINT \(spName);")
            txDepth += 1
            defer { txDepth -= 1 }
            do {
                let result = try body()
                try execRaw("RELEASE SAVEPOINT \(spName);")
                return result
            } catch {
                try? execRaw("ROLLBACK TO SAVEPOINT \(spName);")
                try? execRaw("RELEASE SAVEPOINT \(spName);")
                throw error
            }
        }

        try execRaw("BEGIN IMMEDIATE;")
        txDepth = 1
        defer { txDepth = 0 }
        do {
            let result = try body()
            try execRaw("COMMIT;")
            return result
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    public func nextSyncSeq() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard txDepth > 0, readDepth == 0 else {
            throw SyncCoreError.storage(detail: "nextSyncSeq() must be called inside inTransaction()")
        }
        let current: Int64 = try queryOne(
            "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
        ) { stmt in
            Int64(stmt.text(0)) ?? 0
        } ?? 0
        let (nextVal, overflow) = current.addingReportingOverflow(1)
        guard !overflow && nextVal >= 1 else {
            throw SyncCoreError.storage(detail: "Local sync_seq overflowed Int64")
        }
        try execute(
            "INSERT OR REPLACE INTO local_meta(key, value) VALUES ('current_sync_seq', ?)",
            params: [.text(String(nextVal))]
        )
        return nextVal
    }

    public func currentSyncSeq() throws -> Int64 {
        try inRead {
            try queryOne("SELECT value FROM local_meta WHERE key = 'current_sync_seq'") { stmt in
                Int64(stmt.text(0)) ?? 0
            } ?? 0
        }
    }

    private func bindParams(_ stmt: OpaquePointer, _ params: [SqliteValue], handle: OpaquePointer) throws {
        for (idx, val) in params.enumerated() {
            let bindIdx = Int32(idx + 1)
            let rc: Int32
            switch val {
            case .null:
                rc = sqlite3_bind_null(stmt, bindIdx)
            case .int(let i):
                rc = sqlite3_bind_int64(stmt, bindIdx, i)
            case .double(let d):
                rc = sqlite3_bind_double(stmt, bindIdx, d)
            case .text(let s):
                let bytes = Array(s.utf8)
                if bytes.isEmpty {
                    rc = sqlite3_bind_text(stmt, bindIdx, "", 0, sqliteTransient)
                } else {
                    rc = bytes.withUnsafeBytes { rawBuf in
                        let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: CChar.self)
                        return sqlite3_bind_text(stmt, bindIdx, ptr, Int32(bytes.count), sqliteTransient)
                    }
                }
            case .blob(let data):
                if data.isEmpty {
                    rc = sqlite3_bind_zeroblob(stmt, bindIdx, 0)
                } else {
                    rc = data.withUnsafeBytes { rawBuf in
                        sqlite3_bind_blob(stmt, bindIdx, rawBuf.baseAddress, Int32(data.count), sqliteTransient)
                    }
                }
            }
            guard rc == SQLITE_OK else {
                throw SyncCoreError.storage(detail: "SQLite bind error (\(rc)): \(lastErrorMessage(handle))")
            }
        }
    }

    public func execute(_ sql: String, params: [SqliteValue] = []) throws {
        lock.lock()
        defer { lock.unlock() }
        let handle = try requireOpenHandle()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw SyncCoreError.storage(detail: "SQLite prepare failed: \(lastErrorMessage(handle))")
        }
        defer { sqlite3_finalize(prepared) }
        try bindParams(prepared, params, handle: handle)
        let stepRc = sqlite3_step(prepared)
        guard stepRc == SQLITE_DONE || stepRc == SQLITE_ROW else {
            throw SyncCoreError.storage(detail: "SQLite step failed (\(stepRc)): \(lastErrorMessage(handle))")
        }
    }

    public func queryAll<T>(_ sql: String, params: [SqliteValue] = [], map: (SqliteStatement) throws -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        let handle = try requireOpenHandle()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw SyncCoreError.storage(detail: "SQLite prepare failed: \(lastErrorMessage(handle))")
        }
        defer { sqlite3_finalize(prepared) }
        try bindParams(prepared, params, handle: handle)
        let wrapper = SqliteStatement(stmt: prepared)
        defer { wrapper.invalidate() }
        var results: [T] = []
        while true {
            let rc = sqlite3_step(prepared)
            if rc == SQLITE_ROW {
                results.append(try map(wrapper))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SyncCoreError.storage(detail: "SQLite query failed (\(rc)): \(lastErrorMessage(handle))")
            }
        }
        return results
    }

    public func queryOne<T>(_ sql: String, params: [SqliteValue] = [], map: (SqliteStatement) throws -> T) throws -> T? {
        let rows = try queryAll(sql, params: params, map: map)
        return rows.first
    }

    /// Open a streaming row-by-row cursor inside an active `inRead()` or `inTransaction()` scope.
    public func openCursor<T>(
        _ sql: String,
        params: [SqliteValue] = [],
        map: @escaping (SqliteStatement) throws -> T
    ) throws -> SqliteQueryCursor<T> {
        lock.lock()
        defer { lock.unlock() }
        guard readDepth > 0 || txDepth > 0 else {
            throw SyncCoreError.storage(detail: "openCursor() must be called inside inRead() or inTransaction()")
        }
        let handle = try requireOpenHandle()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw SyncCoreError.storage(detail: "SQLite prepare failed: \(lastErrorMessage(handle))")
        }
        do {
            try bindParams(prepared, params, handle: handle)
        } catch {
            sqlite3_finalize(prepared)
            throw error
        }
        return SqliteQueryCursor(db: self, stmt: prepared, handle: handle, map: map)
    }

    // MARK: - Embedded Schema Migrations (Aligned 1:1 with Windows backend 0001..0003)

    private struct Migration {
        let version: Int64
        let name: String
        let sql: String
    }

    private static let schemaMigrationsTableSQL = """
    CREATE TABLE IF NOT EXISTS schema_migrations (
        version    INTEGER PRIMARY KEY NOT NULL,
        name       TEXT NOT NULL,
        checksum   TEXT NOT NULL,
        applied_at TEXT NOT NULL
    );
    """

    private static let migrations: [Migration] = [
        Migration(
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
        Migration(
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
        Migration(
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
    ]
}
