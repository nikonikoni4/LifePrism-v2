import Foundation

public struct BatchApplyResult: Sendable, Equatable {
    public let mutated: Int
    public let generatedLocalMerges: Int
    public let localSyncSeq: Int64
}

/// Explicit-SQL local store for iOS diary, conflict copies, media attachments, and sync cursors.
public final class SqliteSyncStore: @unchecked Sendable {
    public let db: SqliteDatabase
    public let blobs: LocalBlobStore
    public let registeredTables: [String] = ["diary", "diary_conflict_copies", "media_attachments"]

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, blobs: LocalBlobStore) {
        self.db = db
        self.blobs = blobs
    }

    // MARK: - Local Diary & Media CRUD

    @discardableResult
    public func saveDiary(
        date: String,
        contentMd: String,
        expectedSyncSeq: Int64? = nil
    ) throws -> DiaryEntry {
        try db.inTransaction {
            let existing = try fetchDiary(date: date)
            if let expectedSyncSeq = expectedSyncSeq {
                let actualSeq: Int64 = existing?.syncSeq ?? 0
                guard actualSeq == expectedSyncSeq else {
                    throw SyncCoreError.conflict(
                        code: "DIARY_STALE_BASE",
                        detail: "Diary '\(date)' changed externally (expected sync_seq \(expectedSyncSeq), actual \(actualSeq))"
                    )
                }
            }
            let normalized = normalizeDiaryContent(contentMd)
            // Match Windows idempotent save: identical active content produces no phantom VV/dot/sync_seq bump.
            if let existing = existing, !existing.isDeleted, utf8Equal(existing.contentMd, normalized) {
                return existing
            }
            let nowUs = db.clock.nowUtcMicros()
            let updated: DiaryEntry
            if let existing = existing {
                updated = try existing.edited(contentMd: normalized, nowUs: nowUs, actor: instanceId)
            } else {
                updated = try DiaryEntry.create(
                    diaryDate: date,
                    contentMd: normalized,
                    nowUs: nowUs,
                    actor: instanceId
                )
            }
            let seq = try db.nextSyncSeq()
            let saved = try updated.with(syncSeq: seq)
            try upsertDiary(saved)
            return saved
        }
    }

    public func getDiary(date: String) throws -> DiaryEntry? {
        try db.inRead {
            guard let entry = try fetchDiary(date: date), !entry.isDeleted else { return nil }
            return entry
        }
    }

    public func listActiveDiaries() throws -> [DiaryEntry] {
        try db.inRead {
            try db.queryAll(
                """
                SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                       created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                FROM diary
                WHERE deleted_at IS NULL
                ORDER BY date DESC
                """
            ) { try Self.mapDiaryRow($0) }
        }
    }

    @discardableResult
    public func deleteDiary(date: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try fetchDiary(date: date), !existing.isDeleted else {
                return false
            }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            try upsertDiary(try deleted.with(syncSeq: seq))
            return true
        }
    }

    public func listConflicts(diaryDate: String? = nil, includeResolved: Bool = false) throws -> [DiaryConflictCopy] {
        try db.inRead {
            var sql = """
            SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                   resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary_conflict_copies
            WHERE deleted_at IS NULL
            """
            var params: [SqliteValue] = []
            if let diaryDate = diaryDate {
                sql += " AND diary_date = ?"
                params.append(.text(try validateLocalDate(diaryDate)))
            }
            if !includeResolved {
                sql += " AND resolved_at IS NULL"
            }
            sql += " ORDER BY diary_date DESC, source_updated_at DESC"
            return try db.queryAll(sql, params: params) { try Self.mapConflictRow($0) }
        }
    }

    @discardableResult
    public func resolveConflict(id: String) throws -> DiaryConflictCopy {
        try db.inTransaction {
            guard let existing = try fetchConflict(id: id) else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Conflict copy not found: \(id)")
            }
            if existing.isResolved { return existing }
            let resolved = try existing.resolved(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            let saved = try resolved.with(syncSeq: seq)
            try upsertConflict(saved)
            return saved
        }
    }

    @discardableResult
    public func attachMediaBytes(
        ownerType: String,
        ownerId: String,
        data: Data,
        mediaKind: MediaKind,
        ext: String,
        mimeType: String,
        sortOrder: Int64 = 0,
        transcriptText: String? = nil
    ) throws -> MediaAttachment {
        let (sha, sizeBytes) = try blobs.putBytes(data)
        return try db.inTransaction {
            let item = try MediaAttachment.create(
                ownerType: ownerType,
                ownerId: ownerId,
                sha256: sha,
                mediaKind: mediaKind,
                ext: ext,
                mimeType: mimeType,
                sizeBytes: sizeBytes,
                nowUs: db.clock.nowUtcMicros(),
                actor: instanceId,
                sortOrder: sortOrder,
                transcriptText: transcriptText
            )
            let seq = try db.nextSyncSeq()
            let saved = try item.with(syncSeq: seq)
            try upsertMedia(saved)
            return saved
        }
    }

    public func listActiveMedia(ownerType: String, ownerId: String) throws -> [MediaAttachment] {
        try db.inRead {
            try db.queryAll(
                """
                SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                       sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                       received_from_peer, sync_seq
                FROM media_attachments
                WHERE deleted_at IS NULL AND owner_type = ? AND owner_id = ?
                ORDER BY sort_order ASC, created_at ASC
                """,
                params: [.text(ownerType), .text(ownerId)]
            ) { try Self.mapMediaRow($0) }
        }
    }

    @discardableResult
    public func deleteMedia(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try fetchMedia(id: id), !existing.isDeleted else {
                return false
            }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            try upsertMedia(try deleted.with(syncSeq: seq))
            return true
        }
    }

    // MARK: - Sync Store Primitives

    public func currentSyncSeq() throws -> Int64 {
        try db.currentSyncSeq()
    }

    public func getCursor(peerInstanceId: String) throws -> SyncCursor {
        let checkedPeer = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        return try db.inRead {
            try db.queryOne(
                "SELECT peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at FROM sync_peer_cursors WHERE peer_instance_id = ?",
                params: [.text(checkedPeer)]
            ) { stmt in
                SyncCursor(
                    peerInstanceId: stmt.text(0),
                    lastPulledSeq: stmt.int64(1),
                    lastPushedSeq: stmt.int64(2),
                    lastSyncedAt: stmt.optionalText(3)
                )
            } ?? SyncCursor(peerInstanceId: checkedPeer)
        }
    }

    public func advancePushedSeq(peerInstanceId: String, seq: Int64) throws {
        let checkedPeer = try requireIdentifier(peerInstanceId, label: "peer_instance_id")
        guard seq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "seq must be >= 0")
        }
        try db.inTransaction {
            let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
            try db.execute(
                """
                INSERT INTO sync_peer_cursors(peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at)
                VALUES (?, 0, ?, ?)
                ON CONFLICT(peer_instance_id) DO UPDATE SET
                    last_pushed_seq = MAX(last_pushed_seq, excluded.last_pushed_seq),
                    last_synced_at = excluded.last_synced_at
                """,
                params: [.text(checkedPeer), .int(seq), .text(nowTs)]
            )
        }
    }

    public func getChangesSince(
        sinceSeq: Int64,
        targetPeerId: String,
        maxBytes: Int? = nil
    ) throws -> SyncChangesBatch {
        guard sinceSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "since_seq must be >= 0")
        }
        if let maxBytes = maxBytes {
            guard maxBytes > 0 else {
                throw SyncCoreError.validation(code: "INVALID_BATCH_LIMIT", detail: "maxBytes must be > 0")
            }
        }
        let peerStr = try requireIdentifier(targetPeerId, label: "target_peer_id")
        return try db.inRead {
            let maxSeq = try db.currentSyncSeq()
            let diaries: [SyncRow] = try db.queryAll(
                """
                SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                       created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                FROM diary
                WHERE sync_seq > ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .text(peerStr)]
            ) { try Self.mapDiaryRow($0).toSyncRow() }

            let conflicts: [SyncRow] = try db.queryAll(
                """
                SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                       resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                FROM diary_conflict_copies
                WHERE sync_seq > ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .text(peerStr)]
            ) { try Self.mapConflictRow($0).toSyncRow() }

            let media: [SyncRow] = try db.queryAll(
                """
                SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                       sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                       received_from_peer, sync_seq
                FROM media_attachments
                WHERE sync_seq > ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .text(peerStr)]
            ) { try Self.mapMediaRow($0).toSyncRow() }

            guard let maxBytes = maxBytes else {
                return try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: maxSeq,
                    tables: [
                        "diary": diaries,
                        "diary_conflict_copies": conflicts,
                        "media_attachments": media,
                    ]
                )
            }

            // Window rows strictly in global sync_seq order so partial push batches never skip a seq.
            var combined: [SyncRow] = []
            combined.reserveCapacity(diaries.count + conflicts.count + media.count)
            combined.append(contentsOf: diaries)
            combined.append(contentsOf: conflicts)
            combined.append(contentsOf: media)
            combined.sort { $0.syncSeq < $1.syncSeq }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let hardRowLimit = SyncProtocolConstants.maxChangesPayloadBytes - 4096
            var budgetUsed = 256
            var selDiaries: [SyncRow] = []
            var selConflicts: [SyncRow] = []
            var selMedia: [SyncRow] = []
            var truncated = false
            var lastIncludedSeq = sinceSeq

            for row in combined {
                let encodedRowBytes = try encoder.encode(SyncRowWire(from: row)).count + 2
                if encodedRowBytes > hardRowLimit {
                    throw SyncCoreError.validation(
                        code: "PAYLOAD_TOO_LARGE",
                        detail: "Single sync row (\(row.table), \(row.pk)) exceeds host 16 MiB changes ceiling (\(encodedRowBytes) bytes)"
                    )
                }
                let hasAnySelected = !selDiaries.isEmpty || !selConflicts.isEmpty || !selMedia.isEmpty
                if hasAnySelected && (budgetUsed + encodedRowBytes > maxBytes) {
                    truncated = true
                    break
                }
                switch row.table {
                case "diary": selDiaries.append(row)
                case "diary_conflict_copies": selConflicts.append(row)
                case "media_attachments": selMedia.append(row)
                default: break
                }
                budgetUsed += encodedRowBytes
                lastIncludedSeq = row.syncSeq
            }

            let effectiveMaxSeq = truncated ? lastIncludedSeq : maxSeq
            return try SyncChangesBatch(
                fromInstanceId: instanceId,
                maxSeq: effectiveMaxSeq,
                tables: [
                    "diary": selDiaries,
                    "diary_conflict_copies": selConflicts,
                    "media_attachments": selMedia,
                ]
            )
        }
    }

    public func applyBatch(_ batch: SyncChangesBatch, advancePullCursor: Bool) throws -> BatchApplyResult {
        // Validate unknown tables fail-closed before opening transaction.
        let allowed = Set(registeredTables)
        for tbl in batch.tables.keys where !allowed.contains(tbl) {
            throw SyncCoreError.validation(
                code: "UNKNOWN_SYNC_TABLE",
                detail: "Batch contains unregistered table '\(tbl)'"
            )
        }

        return try db.inTransaction {
            var mutated = 0
            var generatedLocalMerges = 0

            // Apply strictly in order: diary (10) -> diary_conflict_copies (20) -> media_attachments (50).
            if let diaryRows = batch.tables["diary"] {
                for row in diaryRows {
                    let remote = try DiaryEntry.fromSyncRow(row)
                    let local = try fetchDiary(date: remote.date)
                    let outcome = try mergeDiary(
                        local: local,
                        remote: remote,
                        peerInstanceId: batch.fromInstanceId
                    )
                    if outcome.changed {
                        let seq = try db.nextSyncSeq()
                        try upsertDiary(try outcome.row.with(syncSeq: seq))
                        mutated += 1
                        if outcome.row.receivedFromPeer == nil {
                            generatedLocalMerges += 1
                        }
                    }
                    if let conflict = outcome.conflictCopy {
                        let exists: Bool = try db.queryOne(
                            "SELECT 1 FROM diary_conflict_copies WHERE id = ?",
                            params: [.text(conflict.id)]
                        ) { _ in true } ?? false
                        if !exists {
                            let cseq = try db.nextSyncSeq()
                            try upsertConflict(try conflict.with(receivedFromPeer: .some(nil), syncSeq: cseq))
                            mutated += 1
                            generatedLocalMerges += 1
                        }
                    }
                }
            }

            if let conflictRows = batch.tables["diary_conflict_copies"] {
                for row in conflictRows {
                    let remoteEntity = try DiaryConflictCopy.fromSyncRow(row)
                    let remoteRow = try remoteEntity.toSyncRow()
                    let localRow = try fetchConflict(id: remoteEntity.id).map { try $0.toSyncRow() }
                    let (mergedRow, changed) = try mergeLwwRow(
                        local: localRow,
                        remote: remoteRow,
                        peerInstanceId: batch.fromInstanceId,
                        extraRank: diaryConflictExtraRank
                    )
                    if changed {
                        let seq = try db.nextSyncSeq()
                        let mergedEntity = try DiaryConflictCopy.fromSyncRow(mergedRow).with(syncSeq: seq)
                        try upsertConflict(mergedEntity)
                        mutated += 1
                        if mergedEntity.receivedFromPeer == nil {
                            generatedLocalMerges += 1
                        }
                    }
                }
            }

            if let mediaRows = batch.tables["media_attachments"] {
                for row in mediaRows {
                    let remoteEntity = try MediaAttachment.fromSyncRow(row)
                    let remoteRow = try remoteEntity.toSyncRow()
                    let localRow = try fetchMedia(id: remoteEntity.id).map { try $0.toSyncRow() }
                    let (mergedRow, changed) = try mergeLwwRow(
                        local: localRow,
                        remote: remoteRow,
                        peerInstanceId: batch.fromInstanceId
                    )
                    if changed {
                        let seq = try db.nextSyncSeq()
                        let mergedEntity = try MediaAttachment.fromSyncRow(mergedRow).with(syncSeq: seq)
                        try upsertMedia(mergedEntity)
                        mutated += 1
                        if mergedEntity.receivedFromPeer == nil {
                            generatedLocalMerges += 1
                        }
                    }
                }
            }

            if advancePullCursor {
                let nowTs = formatUtcMicros(db.clock.nowUtcMicros())
                try db.execute(
                    """
                    INSERT INTO sync_peer_cursors(peer_instance_id, last_pulled_seq, last_pushed_seq, last_synced_at)
                    VALUES (?, ?, 0, ?)
                    ON CONFLICT(peer_instance_id) DO UPDATE SET
                        last_pulled_seq = MAX(last_pulled_seq, excluded.last_pulled_seq),
                        last_synced_at = excluded.last_synced_at
                    """,
                    params: [.text(batch.fromInstanceId), .int(batch.maxSeq), .text(nowTs)]
                )
            }

            let postSeq = try db.currentSyncSeq()
            return BatchApplyResult(
                mutated: mutated,
                generatedLocalMerges: generatedLocalMerges,
                localSyncSeq: postSeq
            )
        }
    }

    public func activeBlobSizes() throws -> [String: Set<Int64>] {
        try db.inRead {
            let pairs: [(String, Int64)] = try db.queryAll(
                """
                SELECT DISTINCT sha256, size_bytes
                FROM media_attachments
                WHERE deleted_at IS NULL
                ORDER BY sha256 ASC, size_bytes ASC
                """
            ) { stmt in
                (try validateSha256(stmt.text(0)), stmt.int64(1))
            }
            var grouped: [String: Set<Int64>] = [:]
            for (sha, size) in pairs {
                grouped[sha, default: []].insert(size)
            }
            return grouped
        }
    }

    // MARK: - Private Explicit-SQL Helpers

    private func fetchDiary(date: String) throws -> DiaryEntry? {
        try db.queryOne(
            """
            SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                   created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary WHERE date = ?
            """,
            params: [.text(try validateLocalDate(date))]
        ) { try Self.mapDiaryRow($0) }
    }

    private func fetchConflict(id: String) throws -> DiaryConflictCopy? {
        try db.queryOne(
            """
            SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                   resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            FROM diary_conflict_copies WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapConflictRow($0) }
    }

    private func fetchMedia(id: String) throws -> MediaAttachment? {
        try db.queryOne(
            """
            SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                   sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                   received_from_peer, sync_seq
            FROM media_attachments WHERE id = ?
            """,
            params: [.text(id)]
        ) { try Self.mapMediaRow($0) }
    }

    private func upsertDiary(_ row: DiaryEntry) throws {
        try db.execute(
            """
            INSERT INTO diary(
                date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(date) DO UPDATE SET
                content_md = excluded.content_md,
                content_hash = excluded.content_hash,
                word_count = excluded.word_count,
                dot_actor = excluded.dot_actor,
                dot_seq = excluded.dot_seq,
                version_json = excluded.version_json,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(row.date),
                .text(row.contentMd),
                .text(row.contentHash),
                .int(row.wordCount),
                .text(row.dotActor),
                .int(row.dotSeq),
                .text(row.vv.toJSONString()),
                .text(row.createdAt),
                .text(row.updatedAt),
                .text(row.updatedBy),
                row.deletedAt.map { .text($0) } ?? .null,
                row.receivedFromPeer.map { .text($0) } ?? .null,
                .int(row.syncSeq),
            ]
        )
    }

    private func upsertConflict(_ row: DiaryConflictCopy) throws {
        try db.execute(
            """
            INSERT INTO diary_conflict_copies(
                id, diary_date, content_md, content_hash, source_device, source_updated_at,
                resolved_at, created_at, updated_at, updated_by, deleted_at,
                received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                diary_date = excluded.diary_date,
                content_md = excluded.content_md,
                content_hash = excluded.content_hash,
                source_device = excluded.source_device,
                source_updated_at = excluded.source_updated_at,
                resolved_at = excluded.resolved_at,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(row.id),
                .text(row.diaryDate),
                .text(row.contentMd),
                .text(row.contentHash),
                .text(row.sourceDevice),
                .text(row.sourceUpdatedAt),
                row.resolvedAt.map { .text($0) } ?? .null,
                .text(row.createdAt),
                .text(row.updatedAt),
                .text(row.updatedBy),
                row.deletedAt.map { .text($0) } ?? .null,
                row.receivedFromPeer.map { .text($0) } ?? .null,
                .int(row.syncSeq),
            ]
        )
    }

    private func upsertMedia(_ item: MediaAttachment) throws {
        try db.execute(
            """
            INSERT INTO media_attachments(
                id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                received_from_peer, sync_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                owner_type = excluded.owner_type,
                owner_id = excluded.owner_id,
                sha256 = excluded.sha256,
                media_kind = excluded.media_kind,
                ext = excluded.ext,
                mime_type = excluded.mime_type,
                size_bytes = excluded.size_bytes,
                sort_order = excluded.sort_order,
                transcript_text = excluded.transcript_text,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                updated_by = excluded.updated_by,
                deleted_at = excluded.deleted_at,
                received_from_peer = excluded.received_from_peer,
                sync_seq = excluded.sync_seq
            """,
            params: [
                .text(item.id),
                .text(item.ownerType),
                .text(item.ownerId),
                .text(item.sha256),
                .text(item.mediaKind.rawValue),
                .text(item.ext),
                .text(item.mimeType),
                .int(item.sizeBytes),
                .int(item.sortOrder),
                item.transcriptText.map { .text($0) } ?? .null,
                .text(item.createdAt),
                .text(item.updatedAt),
                .text(item.updatedBy),
                item.deletedAt.map { .text($0) } ?? .null,
                item.receivedFromPeer.map { .text($0) } ?? .null,
                .int(item.syncSeq),
            ]
        )
    }

    private static func mapDiaryRow(_ s: SqliteStatement) throws -> DiaryEntry {
        try DiaryEntry(
            date: s.text(0),
            contentMd: s.text(1),
            contentHash: s.text(2),
            wordCount: s.int64(3),
            dotActor: s.text(4),
            dotSeq: s.int64(5),
            vv: try VersionVector.fromJSONString(s.text(6)),
            createdAt: s.text(7),
            updatedAt: s.text(8),
            updatedBy: s.text(9),
            deletedAt: s.optionalText(10),
            receivedFromPeer: s.optionalText(11),
            syncSeq: s.int64(12)
        )
    }

    private static func mapConflictRow(_ s: SqliteStatement) throws -> DiaryConflictCopy {
        try DiaryConflictCopy(
            id: s.text(0),
            diaryDate: s.text(1),
            contentMd: s.text(2),
            contentHash: s.text(3),
            sourceDevice: s.text(4),
            sourceUpdatedAt: s.text(5),
            resolvedAt: s.optionalText(6),
            createdAt: s.text(7),
            updatedAt: s.text(8),
            updatedBy: s.text(9),
            deletedAt: s.optionalText(10),
            receivedFromPeer: s.optionalText(11),
            syncSeq: s.int64(12)
        )
    }

    private static func mapMediaRow(_ s: SqliteStatement) throws -> MediaAttachment {
        let rawKind = s.text(4)
        guard let kind = MediaKind(rawValue: rawKind) else {
            throw SyncCoreError.dataIntegrity(
                code: "INVALID_MEDIA_KIND",
                detail: "Corrupt media_kind '\(rawKind)' in SQLite"
            )
        }
        return try MediaAttachment(
            id: s.text(0),
            ownerType: s.text(1),
            ownerId: s.text(2),
            sha256: s.text(3),
            mediaKind: kind,
            ext: s.text(5),
            mimeType: s.text(6),
            sizeBytes: s.int64(7),
            sortOrder: s.int64(8),
            transcriptText: s.optionalText(9),
            createdAt: s.text(10),
            updatedAt: s.text(11),
            updatedBy: s.text(12),
            deletedAt: s.optionalText(13),
            receivedFromPeer: s.optionalText(14),
            syncSeq: s.int64(15)
        )
    }
}
