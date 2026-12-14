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
    public private(set) var lastPageRowsFetchedFromDB: Int = 0

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, blobs: LocalBlobStore) {
        self.db = db
        self.blobs = blobs
    }

    // MARK: - Local Diary & Media CRUD

    private func makeDiarySnapshot(date: String, existing: DiaryEntry?) throws -> DiaryVersionSnapshot {
        guard let existing = existing else {
            return try DiaryVersionSnapshot(
                resourceType: "diary",
                resourceId: date,
                instanceId: instanceId,
                state: .absent,
                syncSeq: 0,
                deletedAt: nil,
                latest: nil
            )
        }
        if existing.isDeleted {
            return try DiaryVersionSnapshot(
                resourceType: "diary",
                resourceId: date,
                instanceId: instanceId,
                state: .deleted,
                syncSeq: existing.syncSeq,
                deletedAt: existing.deletedAt,
                latest: nil
            )
        }
        return try DiaryVersionSnapshot(
            resourceType: "diary",
            resourceId: date,
            instanceId: instanceId,
            state: .active,
            syncSeq: existing.syncSeq,
            deletedAt: nil,
            latest: existing
        )
    }

    public func getDiarySnapshot(date: String) throws -> DiaryVersionSnapshot {
        let checkedDate = try validateLocalDate(date)
        return try db.inRead {
            let existing = try fetchDiary(date: checkedDate)
            return try makeDiarySnapshot(date: checkedDate, existing: existing)
        }
    }

    @discardableResult
    public func saveDiary(
        date: String,
        contentMd: String,
        expected: ExpectedVersion
    ) throws -> DiaryEntry {
        let checkedDate = try validateLocalDate(date)
        return try db.inTransaction {
            let existing = try fetchDiary(date: checkedDate)
            let actual = try makeDiarySnapshot(date: checkedDate, existing: existing)
            // ADR A (2A): Verify instance_id first, then (state, sync_seq) BEFORE any content/idempotency check.
            try verifyExpectedDiaryVersion(expected: expected, actual: actual)

            let normalized = normalizeDiaryContent(contentMd)
            // Idempotent no-op ONLY after baseline matches: zero VV/dot/sync_seq bump.
            if let existing = existing, !existing.isDeleted, utf8Equal(existing.contentMd, normalized) {
                return existing
            }
            let nowUs = db.clock.nowUtcMicros()
            let updated: DiaryEntry
            if let existing = existing {
                updated = try existing.edited(contentMd: normalized, nowUs: nowUs, actor: instanceId)
            } else {
                updated = try DiaryEntry.create(
                    diaryDate: checkedDate,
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
    public func deleteDiary(date: String, expected: ExpectedVersion) throws -> DiaryDeleteResult {
        let checkedDate = try validateLocalDate(date)
        return try db.inTransaction {
            let existing = try fetchDiary(date: checkedDate)
            let actual = try makeDiarySnapshot(date: checkedDate, existing: existing)
            // ADR A: Always enforce OCC on delete; matched absent/deleted is zero-side-effect idempotent.
            try verifyExpectedDiaryVersion(expected: expected, actual: actual)

            guard let existing = existing, !existing.isDeleted else {
                return DiaryDeleteResult(
                    deleted: false,
                    instanceId: instanceId,
                    resourceState: actual.state,
                    syncSeq: actual.syncSeq,
                    deletedAt: actual.deletedAt
                )
            }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            let saved = try deleted.with(syncSeq: seq)
            try upsertDiary(saved)
            return DiaryDeleteResult(
                deleted: true,
                instanceId: instanceId,
                resourceState: .deleted,
                syncSeq: seq,
                deletedAt: saved.deletedAt
            )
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

    public func getChangesPage(
        sinceSeq: Int64,
        targetPeerId: String,
        upperSeq: Int64? = nil,
        maxBytes: Int = SyncProtocolConstants.defaultChangesPageBytes,
        hardLimitBytes: Int = SyncProtocolConstants.maxChangesPayloadBytes,
        forPush: Bool = false
    ) throws -> SyncChangesPage {
        guard sinceSeq >= 0 else {
            throw SyncCoreError.validation(code: "INVALID_SYNC_SEQ", detail: "since_seq must be >= 0")
        }
        if let reqUpper = upperSeq {
            guard reqUpper >= 0 else {
                throw SyncCoreError.validation(code: "INVALID_SYNC_PAGE", detail: "upper_seq must be >= 0")
            }
        }
        guard maxBytes > 0 else {
            throw SyncCoreError.validation(code: "INVALID_PAGE_LIMIT", detail: "maxBytes must be > 0")
        }
        guard hardLimitBytes > 0 else {
            throw SyncCoreError.validation(code: "INVALID_PAGE_LIMIT", detail: "hardLimitBytes must be > 0")
        }
        let peerStr = try requireIdentifier(targetPeerId, label: "target_peer_id")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        return try db.inRead {
            let currentSeq = try db.currentSyncSeq()
            let effectiveUpper: Int64
            if let reqUpper = upperSeq {
                guard reqUpper <= currentSeq else {
                    throw SyncCoreError.conflict(
                        code: "PEER_SEQ_REGRESSED",
                        detail: "Requested upper_seq (\(reqUpper)) exceeds local current_seq (\(currentSeq))"
                    )
                }
                guard reqUpper >= sinceSeq else {
                    throw SyncCoreError.validation(
                        code: "INVALID_SYNC_PAGE",
                        detail: "Requested upper_seq (\(reqUpper)) < since_seq (\(sinceSeq))"
                    )
                }
                effectiveUpper = reqUpper
            } else {
                effectiveUpper = currentSeq
            }

            if sinceSeq >= effectiveUpper {
                self.lastPageRowsFetchedFromDB = 0
                let emptyBatch = try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: effectiveUpper,
                    tables: [:]
                )
                let emptyPage = try SyncChangesPage(
                    batch: emptyBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: false
                )
                if forPush {
                    let emptyWire = try encoder.encode(SyncChangesBatchWire(from: emptyBatch, hasMore: false))
                    let billedBatch = try SyncChangesBatch(
                        fromInstanceId: instanceId,
                        maxSeq: effectiveUpper,
                        tables: [:],
                        encodedWireData: emptyWire
                    )
                    return try SyncChangesPage(
                        batch: billedBatch,
                        upperSeq: effectiveUpper,
                        currentSeq: currentSeq,
                        hasMore: false,
                        encodedWireData: emptyWire
                    )
                }
                let emptyWire = try encoder.encode(SyncChangesPageWire(from: emptyPage))
                return try SyncChangesPage(
                    batch: emptyBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: false,
                    encodedWireData: emptyWire
                )
            }

            let probeBatch = try SyncChangesBatch(
                fromInstanceId: instanceId,
                maxSeq: effectiveUpper,
                tables: [:]
            )
            let probePage = try SyncChangesPage(
                batch: probeBatch,
                upperSeq: effectiveUpper,
                currentSeq: currentSeq,
                hasMore: false
            )
            let envelopeOverhead: Int
            if forPush {
                envelopeOverhead = try encoder.encode(SyncChangesBatchWire(from: probeBatch, hasMore: false)).count
            } else {
                envelopeOverhead = try encoder.encode(SyncChangesPageWire(from: probePage)).count
            }
            let softBudget = min(maxBytes, hardLimitBytes)

            let diaryCursor = try db.openCursor(
                """
                SELECT date, content_md, content_hash, word_count, dot_actor, dot_seq, version_json,
                       created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                FROM diary
                WHERE sync_seq > ? AND sync_seq <= ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .int(effectiveUpper), .text(peerStr)]
            ) { try Self.mapDiaryRow($0).toSyncRow() }

            let conflictCursor = try db.openCursor(
                """
                SELECT id, diary_date, content_md, content_hash, source_device, source_updated_at,
                       resolved_at, created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq
                FROM diary_conflict_copies
                WHERE sync_seq > ? AND sync_seq <= ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .int(effectiveUpper), .text(peerStr)]
            ) { try Self.mapConflictRow($0).toSyncRow() }

            let mediaCursor = try db.openCursor(
                """
                SELECT id, owner_type, owner_id, sha256, media_kind, ext, mime_type, size_bytes,
                       sort_order, transcript_text, created_at, updated_at, updated_by, deleted_at,
                       received_from_peer, sync_seq
                FROM media_attachments
                WHERE sync_seq > ? AND sync_seq <= ?
                  AND (received_from_peer IS NULL OR received_from_peer != ?)
                ORDER BY sync_seq ASC
                """,
                params: [.int(sinceSeq), .int(effectiveUpper), .text(peerStr)]
            ) { try Self.mapMediaRow($0).toSyncRow() }

            let cursors = [diaryCursor, conflictCursor, mediaCursor]
            defer {
                for cursor in cursors {
                    cursor.close()
                }
            }

            var rowsFetched = 0
            var heads: [SyncRow?] = [nil, nil, nil]
            for idx in 0..<cursors.count {
                if let first = try cursors[idx].next() {
                    rowsFetched += 1
                    heads[idx] = first
                }
            }

            var selectedRows: [SyncRow] = []
            var tablesSeen = Set<String>()
            var estimatedBytes = envelopeOverhead
            var hasMore = false
            var prevSeq: Int64? = nil

            while true {
                var bestIdx: Int? = nil
                var bestSeq: Int64 = Int64.max
                for idx in 0..<heads.count {
                    if let candidate = heads[idx] {
                        if bestIdx == nil || candidate.syncSeq < bestSeq {
                            bestIdx = idx
                            bestSeq = candidate.syncSeq
                        }
                    }
                }
                guard let chosenIdx = bestIdx, let row = heads[chosenIdx] else {
                    break
                }
                let seq = row.syncSeq

                if let prev = prevSeq {
                    if seq == prev {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) detected while paginating changes"
                        )
                    }
                    if seq < prev {
                        throw SyncCoreError.dataIntegrity(
                            code: "INVALID_SYNC_SEQ",
                            detail: "Non-monotonic sync_seq=\(seq) < \(prev) in table '\(row.table)'"
                        )
                    }
                }
                for otherIdx in 0..<heads.count where otherIdx != chosenIdx {
                    if let other = heads[otherIdx], other.syncSeq == seq {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) across tables '\(row.table)' and '\(other.table)'"
                        )
                    }
                }

                let rowBytes = try encoder.encode(SyncRowWire(from: row)).count
                let tableOverhead = tablesSeen.contains(row.table) ? 1 : (row.table.utf8.count + 6)
                let projectedRowTotal = rowBytes + tableOverhead

                // Estimation only decides multi-row page cuts; single-row hard-ceiling
                // adjudication happens strictly against exact final encoded wire bytes in Layer 2.
                if !selectedRows.isEmpty && (
                    estimatedBytes + projectedRowTotal > softBudget
                    || envelopeOverhead + projectedRowTotal > hardLimitBytes
                ) {
                    hasMore = true
                    break
                }

                selectedRows.append(row)
                tablesSeen.insert(row.table)
                estimatedBytes += projectedRowTotal
                prevSeq = seq

                if let nextRow = try cursors[chosenIdx].next() {
                    rowsFetched += 1
                    heads[chosenIdx] = nextRow
                    if nextRow.syncSeq == seq {
                        throw SyncCoreError.dataIntegrity(
                            code: "DUPLICATE_SYNC_SEQ",
                            detail: "Duplicate global sync_seq=\(seq) within table '\(row.table)'"
                        )
                    }
                } else {
                    heads[chosenIdx] = nil
                }
            }

            self.lastPageRowsFetchedFromDB = rowsFetched

            // Layer 2: exact final wire encoding (Page Wire for pull, Batch Wire for push)
            // + hard ceiling & multi-row soft budget verification.
            var pageHasMore = hasMore
            while true {
                let pageMaxSeq: Int64 = pageHasMore ? selectedRows[selectedRows.count - 1].syncSeq : effectiveUpper
                let grouped = Self.groupRowsByTable(selectedRows)
                let candidateBatch = try SyncChangesBatch(
                    fromInstanceId: instanceId,
                    maxSeq: pageMaxSeq,
                    tables: grouped
                )
                let candidatePage = try SyncChangesPage(
                    batch: candidateBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: pageHasMore
                )
                let wireData: Data
                if forPush {
                    wireData = try encoder.encode(SyncChangesBatchWire(from: candidateBatch, hasMore: false))
                } else {
                    wireData = try encoder.encode(SyncChangesPageWire(from: candidatePage))
                }
                if wireData.count > hardLimitBytes {
                    if selectedRows.count > 1 {
                        selectedRows.removeLast()
                        pageHasMore = true
                        continue
                    }
                    guard let offender = selectedRows.first else {
                        throw SyncCoreError.payloadTooLarge(
                            code: "PAYLOAD_TOO_LARGE",
                            detail: "Sync page envelope (\(wireData.count) bytes) exceeds \(hardLimitBytes)-byte ceiling",
                            limitBytes: hardLimitBytes
                        )
                    }
                    throw SyncCoreError.payloadTooLarge(
                        code: "PAYLOAD_TOO_LARGE",
                        detail: "Single sync row (\(offender.table), \(offender.pk)) encoded wire (\(wireData.count) bytes) exceeds \(hardLimitBytes)-byte ceiling",
                        table: offender.table,
                        pk: offender.pk,
                        syncSeq: offender.syncSeq,
                        limitBytes: hardLimitBytes
                    )
                }
                if selectedRows.count > 1 && wireData.count > maxBytes {
                    selectedRows.removeLast()
                    pageHasMore = true
                    continue
                }
                let finalBatch: SyncChangesBatch
                if forPush {
                    finalBatch = try SyncChangesBatch(
                        fromInstanceId: instanceId,
                        maxSeq: pageMaxSeq,
                        tables: grouped,
                        encodedWireData: wireData
                    )
                } else {
                    finalBatch = candidateBatch
                }
                return try SyncChangesPage(
                    batch: finalBatch,
                    upperSeq: effectiveUpper,
                    currentSeq: currentSeq,
                    hasMore: pageHasMore,
                    encodedWireData: wireData
                )
            }
        }
    }

    public func getChangesSince(
        sinceSeq: Int64,
        targetPeerId: String,
        maxBytes: Int? = nil
    ) throws -> SyncChangesBatch {
        let effectiveMax = maxBytes ?? SyncProtocolConstants.defaultChangesPageBytes
        return try getChangesPage(
            sinceSeq: sinceSeq,
            targetPeerId: targetPeerId,
            upperSeq: nil,
            maxBytes: effectiveMax
        ).batch
    }

    private static func groupRowsByTable(_ rows: [SyncRow]) -> [String: [SyncRow]] {
        var grouped: [String: [SyncRow]] = [:]
        for row in rows {
            grouped[row.table, default: []].append(row)
        }
        return grouped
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
