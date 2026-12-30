import Foundation
import LifePrismShared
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

    public func columnType(_ col: Int32) -> Int32 {
        sqlite3_column_type(requireActive(), col)
    }

    public func int64(_ col: Int32) -> Int64 {
        sqlite3_column_int64(requireActive(), col)
    }

    public func optionalInt64(_ col: Int32) -> Int64? {
        isNull(col) ? nil : sqlite3_column_int64(requireActive(), col)
    }

    public func double(_ col: Int32) -> Double {
        sqlite3_column_double(requireActive(), col)
    }

    public func optionalDouble(_ col: Int32) -> Double? {
        isNull(col) ? nil : sqlite3_column_double(requireActive(), col)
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
    private let db: SqliteDatabase?
    private var stmt: OpaquePointer?
    private let handle: OpaquePointer?
    private let wrapper: SqliteStatement?
    private let map: ((SqliteStatement) throws -> T)?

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

    private init() {
        self.db = nil
        self.stmt = nil
        self.handle = nil
        self.wrapper = nil
        self.map = nil
    }

    public static func empty() -> SqliteQueryCursor<T> {
        SqliteQueryCursor<T>()
    }

    public func mapValues<U>(_ transform: @escaping (T) throws -> U) -> SqliteQueryCursor<U> {
        guard let db = self.db, let stmt = self.stmt, let handle = self.handle, let innerMap = self.map else {
            return SqliteQueryCursor<U>.empty()
        }
        self.stmt = nil
        return SqliteQueryCursor<U>(db: db, stmt: stmt, handle: handle) { s in
            try transform(try innerMap(s))
        }
    }

    deinit {
        close()
    }

    public func next() throws -> T? {
        guard let db = self.db, let handle = self.handle, let wrapper = self.wrapper, let map = self.map else {
            return nil
        }
        return try db.withLock {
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
        guard let db = self.db else { return }
        db.withLock {
            closeUnlocked()
        }
    }

    private func closeUnlocked() {
        guard let prepared = stmt else { return }
        wrapper?.invalidate()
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
    private let isReadOnlySnapshotHandle: Bool
    private var beforeCommitSyncSeqHooks: [@Sendable (SqliteDatabase, Int64, Int64) throws -> Void] = []
    private var suppressSyncSeqHooksDepth: Int = 0
    private var txSeqStart: Int64? = nil
    private var txSeqEnd: Int64? = nil

    private static let backupSidecars = ["-wal", "-shm", "-journal"]

    private init(readOnlyPath: String, instanceId: String, clock: any SyncClock, detached: Bool = false) throws {
        self.path = readOnlyPath
        self.clock = clock
        self.instanceId = instanceId
        self.isReadOnlySnapshotHandle = true

        var handle: OpaquePointer?
        // immutable ignores the WAL. Only a finalized detached copy may use it.
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | (detached ? SQLITE_OPEN_URI : 0)
        let target: String
        if detached {
            guard !Self.backupSidecars.contains(where: { FileManager.default.fileExists(atPath: readOnlyPath + $0) }) else {
                throw SyncCoreError.storage(detail: "Detached backup has SQLite sidecars")
            }
            target = URL(fileURLWithPath: readOnlyPath).absoluteString + "?mode=ro&immutable=1"
        } else {
            target = readOnlyPath
        }
        let rc = sqlite3_open_v2(target, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2(ro) failed (\(rc))"
            if let handle = handle { sqlite3_close(handle) }
            throw SyncCoreError.storage(detail: msg)
        }
        self.db = opened
        do {
            try execRaw("PRAGMA busy_timeout = 5000;")
            try execRaw("PRAGMA query_only = ON;")
        } catch {
            close()
            throw error
        }
    }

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
        self.isReadOnlySnapshotHandle = false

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

    public static func openReadOnly(
        path: String,
        instanceId: String = "readonly#snapshot",
        clock: any SyncClock = SystemSyncClock()
    ) throws -> SqliteDatabase {
        try SqliteDatabase(readOnlyPath: path, instanceId: instanceId, clock: clock, detached: true)
    }

    public func reopen() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isReadOnlySnapshotHandle else {
            throw SyncCoreError.storage(detail: "Cannot reopen a read-only snapshot handle")
        }
        guard txDepth == 0 && readDepth == 0 else {
            throw SyncCoreError.storage(detail: "Cannot reopen database while transaction or read scope is active")
        }
        guard path != ":memory:" else {
            throw SyncCoreError.storage(detail: "Cannot reopen an in-memory database")
        }
        if !closed, let handle = db {
            sqlite3_close_v2(handle)
        }
        db = nil
        closed = true

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2(reopen) failed (\(rc))"
            if let handle = handle { sqlite3_close(handle) }
            throw SyncCoreError.storage(detail: msg)
        }
        self.db = opened
        self.closed = false
        try configurePragmas()
        if let reloaded: String = try inRead({ try getMeta("instance_id") }) {
            self.instanceId = reloaded
        }
    }

    /// Lock-free SQLite Online Backup copy (using an independent read-only connection on file DBs).
    public func backupToFile(
        destinationURL: URL,
        pagesPerStep: Int32 = 128,
        timeoutSeconds: TimeInterval = 30.0
    ) throws {
        let fm = FileManager.default
        let dstURL = destinationURL.standardizedFileURL
        try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: dstURL.path),
              !Self.backupSidecars.contains(where: { fm.fileExists(atPath: dstURL.path + $0) }) else {
            throw SyncCoreError.storage(detail: "Backup destination must be new")
        }

        var dstHandle: OpaquePointer?
        let openDstRc = sqlite3_open_v2(
            dstURL.path,
            &dstHandle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard openDstRc == SQLITE_OK, let dst = dstHandle else {
            if let dstHandle { sqlite3_close(dstHandle) }
            throw SyncCoreError.storage(detail: "Failed opening backup destination SQLite file")
        }
        defer { if let remaining = dstHandle { sqlite3_close_v2(remaining) } }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        if path == ":memory:" {
            try withLock {
                guard txDepth == 0 else {
                    throw SyncCoreError.conflict(
                        code: "SNAPSHOT_BUSY_ACTIVE_TX",
                        detail: "Cannot run online backup of :memory: DB during active write transaction"
                    )
                }
                let src = try requireOpenHandle()
                try Self.runSqliteBackup(src: src, dst: dst, pagesPerStep: pagesPerStep, deadline: deadline)
            }
        } else {
            var srcHandle: OpaquePointer?
            let openSrcRc = sqlite3_open_v2(path, &srcHandle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
            guard openSrcRc == SQLITE_OK, let src = srcHandle else {
                if let srcHandle { sqlite3_close(srcHandle) }
                throw SyncCoreError.storage(detail: "Failed opening read-only source connection for online backup")
            }
            defer { sqlite3_close_v2(src) }
            sqlite3_busy_timeout(src, 5000)
            try Self.runSqliteBackup(src: src, dst: dst, pagesPerStep: pagesPerStep, deadline: deadline)
        }

        // A persistent-WAL VFS may leave sidecars even after switching to DELETE.
        // Only unlink our new copy's sidecars after a synchronous, successful close.
        guard sqlite3_close(dst) == SQLITE_OK else {
            throw SyncCoreError.storage(detail: "Backup destination is still in use")
        }
        dstHandle = nil
        for suffix in Self.backupSidecars {
            let sidecar = dstURL.path + suffix
            guard fm.fileExists(atPath: sidecar) else { continue }
            let attributes = try fm.attributesOfItem(atPath: sidecar)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw SyncCoreError.storage(detail: "Unexpected backup sidecar type")
            }
            try fm.removeItem(atPath: sidecar)
        }
    }

    private static func runSqliteBackup(
        src: OpaquePointer,
        dst: OpaquePointer,
        pagesPerStep: Int32,
        deadline: Date
    ) throws {
        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            let msg = String(cString: sqlite3_errmsg(dst))
            throw SyncCoreError.storage(detail: "sqlite3_backup_init failed: \(msg)")
        }
        var finished = false
        defer { if !finished { _ = sqlite3_backup_finish(backup) } }
        while true {
            if Date() > deadline {
                throw SyncCoreError.conflict(code: "SNAPSHOT_BACKUP_TIMEOUT", detail: "SQLite online backup timed out")
            }
            let rc = sqlite3_backup_step(backup, pagesPerStep)
            if rc == SQLITE_DONE {
                finished = true
                guard sqlite3_backup_finish(backup) == SQLITE_OK,
                      sqlite3_wal_checkpoint_v2(dst, "main", SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else {
                    throw SyncCoreError.storage(detail: "Failed to finalize SQLite backup")
                }
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(dst, "PRAGMA journal_mode=DELETE", -1, &stmt, nil) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
                      String(cString: value).lowercased() == "delete",
                      sqlite3_step(stmt) == SQLITE_DONE else {
                    throw SyncCoreError.storage(detail: "Backup requires a self-contained database")
                }
                break
            } else if rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            } else {
                let msg = String(cString: sqlite3_errmsg(dst))
                throw SyncCoreError.storage(detail: "sqlite3_backup_step failed (\(rc)): \(msg)")
            }
        }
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
            try execRaw(SqliteMigrations.schemaMigrationsTableSQL)
            for migration in SqliteMigrations.all {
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
            let existing: String? = try queryOne(
                "SELECT value FROM local_meta WHERE key = 'instance_id'"
            ) { stmt in
                stmt.text(0)
            }
            if let existing = existing {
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

    public func getMeta(_ key: String) throws -> String? {
        try queryOne(
            "SELECT value FROM local_meta WHERE key = ?",
            params: [.text(key)]
        ) { $0.text(0) }
    }

    public func setMeta(_ key: String, value: String) throws {
        try execute(
            "INSERT INTO local_meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params: [.text(key), .text(value)]
        )
    }

    public func foreignKeyTargets(table: String) throws -> [String] {
        let checked = try requireIdentifier(table, label: "table")
        guard checked.utf8.allSatisfy({
            ($0 >= 97 && $0 <= 122) || ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 95
        }) else {
            throw SyncCoreError.validation(code: "INVALID_IDENTIFIER", detail: "Unsafe table name '\(table)'")
        }
        return try inRead {
            try queryAll("PRAGMA foreign_key_list(\(checked))") { stmt in
                stmt.text(2)
            }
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

    public func registerBeforeCommitSyncSeqHook(
        _ hook: @escaping @Sendable (SqliteDatabase, Int64, Int64) throws -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        beforeCommitSyncSeqHooks.append(hook)
    }

    public func suppressSyncSeqOutboxHook<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        suppressSyncSeqHooksDepth += 1
        lock.unlock()
        defer {
            lock.lock()
            suppressSyncSeqHooksDepth -= 1
            lock.unlock()
        }
        return try body()
    }

    /// Execute a read-only snapshot on an independent SQLITE_OPEN_READONLY WAL connection so
    /// slow WAL encryption never blocks live writers on `self.lock` (`:memory:` falls back to `inRead`).
    public func withReadOnlySnapshot<T>(_ body: (SqliteDatabase) throws -> T) throws -> T {
        if path == ":memory:" || isReadOnlySnapshotHandle {
            return try inRead {
                try body(self)
            }
        }
        let roDb = try SqliteDatabase(readOnlyPath: path, instanceId: instanceId, clock: clock)
        defer { roDb.close() }
        return try roDb.inRead {
            // Pin WAL MVCC read snapshot immediately via a minimal read.
            _ = try roDb.getMeta("current_sync_seq")
            return try body(roDb)
        }
    }

    public func inTransaction<T>(
        beforeCommit: (() throws -> (() -> Void))? = nil,
        _ body: () throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !isReadOnlySnapshotHandle else {
            throw SyncCoreError.storage(detail: "Cannot start inTransaction() on a read-only snapshot handle")
        }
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
        txSeqStart = nil
        txSeqEnd = nil
        defer {
            txDepth = 0
            txSeqStart = nil
            txSeqEnd = nil
        }
        do {
            let result = try body()
            if !beforeCommitSyncSeqHooks.isEmpty,
               suppressSyncSeqHooksDepth == 0,
               let startSeq = txSeqStart,
               let endSeq = txSeqEnd,
               endSeq >= startSeq
            {
                let prevSeq = startSeq - 1
                let hooks = beforeCommitSyncSeqHooks
                for hook in hooks {
                    try hook(self, prevSeq, endSeq)
                }
            }
            if let permitFactory = beforeCommit {
                let releasePermit = try permitFactory()
                defer { releasePermit() }
                try execRaw("COMMIT;")
            } else {
                try execRaw("COMMIT;")
            }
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
        if suppressSyncSeqHooksDepth == 0 {
            if txSeqStart == nil {
                txSeqStart = nextVal
            }
            txSeqEnd = nextVal
        }
        return nextVal
    }

    public func currentSyncSeq() throws -> Int64 {
        try inRead {
            try queryOne("SELECT value FROM local_meta WHERE key = 'current_sync_seq'") { stmt in
                Int64(stmt.text(0)) ?? 0
            } ?? 0
        }
    }

    public func lastInsertRowId() throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let handle = try requireOpenHandle()
        return sqlite3_last_insert_rowid(handle)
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
}
