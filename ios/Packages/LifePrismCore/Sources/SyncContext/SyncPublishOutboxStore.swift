import Foundation
import LifePrismInfra
import LifePrismShared

/// Versioned per-destination publish outbox (cleared strictly by `sync_seq <= confirmedSeq`).
/// Mirrors Python `SyncPublishOutboxStore` 1:1.
public final class SyncPublishOutboxStore: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func recordPendingInTx(
        destinationKey: String,
        tableName: String,
        pk: String,
        syncSeq: Int64,
        priority: SyncOutboxPriority,
        createdAt: String? = nil
    ) throws {
        let dest = try requireIdentifier(destinationKey, label: "destination_key")
        let tbl = try requireIdentifier(tableName, label: "table_name")
        let key = try requireIdentifier(pk, label: "pk")
        guard syncSeq >= 1 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "Outbox sync_seq must be >= 1")
        }
        let now = createdAt ?? formatUtcMicros(db.clock.nowUtcMicros())
        try db.execute(
            """
            INSERT OR REPLACE INTO sync_publish_outbox
            (destination_key, table_name, pk, sync_seq, priority, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            params: [
                .text(dest),
                .text(tbl),
                .text(key),
                .int(syncSeq),
                .text(priority.rawValue),
                .text(now),
            ]
        )
    }

    public func recordPending(
        destinationKey: String,
        tableName: String,
        pk: String,
        syncSeq: Int64,
        priority: SyncOutboxPriority
    ) throws {
        try db.inTransaction {
            try recordPendingInTx(
                destinationKey: destinationKey,
                tableName: tableName,
                pk: pk,
                syncSeq: syncSeq,
                priority: priority
            )
        }
    }

    /// Deletes ONLY entries with `sync_seq <= maxSeq` inside an active transaction.
    @discardableResult
    public func confirmThroughSeqInTx(destinationKey: String, maxSeq: Int64) throws -> Int {
        let dest = try requireIdentifier(destinationKey, label: "destination_key")
        guard maxSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "maxSeq must be >= 0")
        }
        let count: Int64 = try db.queryOne(
            "SELECT COUNT(*) FROM sync_publish_outbox WHERE destination_key = ? AND sync_seq <= ?",
            params: [.text(dest), .int(maxSeq)]
        ) { $0.int64(0) } ?? 0
        try db.execute(
            "DELETE FROM sync_publish_outbox WHERE destination_key = ? AND sync_seq <= ?",
            params: [.text(dest), .int(maxSeq)]
        )
        return Int(count)
    }

    /// Deletes ONLY entries with `sync_seq <= maxSeq`, preserving concurrent newer writes.
    @discardableResult
    public func confirmThroughSeq(destinationKey: String, maxSeq: Int64) throws -> Int {
        try db.inTransaction {
            try confirmThroughSeqInTx(destinationKey: destinationKey, maxSeq: maxSeq)
        }
    }

    @discardableResult
    public func rescanDestinationInTx(
        destinationKey: String,
        sinceSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole,
        adapters: [any SqliteSyncTableAdapterProtocol],
        priority: SyncOutboxPriority? = nil
    ) throws -> Int {
        let dest = try requireIdentifier(destinationKey, label: "destination_key")
        guard sinceSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "sinceSeq must be >= 0")
        }
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        let upperSeq: Int64 = try db.queryOne(
            "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
        ) { Int64($0.text(0)) ?? 0 } ?? 0
        guard sinceSeq < upperSeq else { return 0 }
        var inserted = 0
        for adapter in adapters {
            let cursor = try adapter.openPublishCursor(
                db: db,
                sinceSeq: sinceSeq,
                upperSeq: upperSeq,
                targetPeerId: targetPeerId,
                publishRole: publishRole
            )
            defer { cursor.close() }
            while let item = try cursor.next() {
                guard item.row.syncSeq >= 1 else { continue }
                try recordPendingInTx(
                    destinationKey: dest,
                    tableName: item.row.table,
                    pk: item.row.pk,
                    syncSeq: item.row.syncSeq,
                    priority: priority ?? adapter.outboxPriority,
                    createdAt: now
                )
                inserted += 1
            }
        }
        return inserted
    }

    public func listPending(destinationKey: String) throws -> [SyncPublishOutboxItem] {
        let dest = try requireIdentifier(destinationKey, label: "destination_key")
        return try db.inRead {
            try db.queryAll(
                """
                SELECT destination_key, table_name, pk, sync_seq, priority, created_at
                FROM sync_publish_outbox
                WHERE destination_key = ?
                ORDER BY sync_seq ASC, table_name ASC, pk ASC
                """,
                params: [.text(dest)]
            ) { stmt in
                SyncPublishOutboxItem(
                    destinationKey: stmt.text(0),
                    tableName: stmt.text(1),
                    pk: stmt.text(2),
                    syncSeq: stmt.int64(3),
                    priority: SyncOutboxPriority(rawValue: stmt.text(4)) ?? .interactive,
                    createdAt: stmt.text(5)
                )
            }
        }
    }

    @discardableResult
    public func rescanDestination(
        destinationKey: String,
        sinceSeq: Int64,
        targetPeerId: String,
        publishRole: SyncRole,
        adapters: [any SqliteSyncTableAdapterProtocol],
        priority: SyncOutboxPriority = .interactive
    ) throws -> Int {
        let dest = try requireIdentifier(destinationKey, label: "destination_key")
        guard sinceSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "sinceSeq must be >= 0")
        }
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        return try db.inTransaction {
            let upperSeq: Int64 = try db.queryOne(
                "SELECT value FROM local_meta WHERE key = 'current_sync_seq'"
            ) { Int64($0.text(0)) ?? 0 } ?? 0
            guard sinceSeq < upperSeq else { return 0 }
            var inserted = 0
            for adapter in adapters {
                let cursor = try adapter.openPublishCursor(
                    db: db,
                    sinceSeq: sinceSeq,
                    upperSeq: upperSeq,
                    targetPeerId: targetPeerId,
                    publishRole: publishRole
                )
                defer { cursor.close() }
                while let item = try cursor.next() {
                    guard item.row.syncSeq >= 1 else { continue }
                    try recordPendingInTx(
                        destinationKey: dest,
                        tableName: item.row.table,
                        pk: item.row.pk,
                        syncSeq: item.row.syncSeq,
                        priority: priority,
                        createdAt: now
                    )
                    inserted += 1
                }
            }
            return inserted
        }
    }
}
