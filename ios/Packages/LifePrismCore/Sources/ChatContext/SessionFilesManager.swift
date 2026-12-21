import Foundation
import LifePrismInfra
import LifePrismShared

/// Manages live mutable JSONL files (`session/chat/`), immutable transfer snapshots (`session/snapshots/`),
/// divergent LWW conflict archives (`session/conflicts/`), and device-local SQLite projection rebuilds.
/// Mirrors Windows `backend/src/lifeprism/contexts/chat/infra/session_files.py`.
public final class SessionFilesManager: SqliteSyncPostHookProtocol, @unchecked Sendable {
    public let db: SqliteDatabase
    public let sessionRootURL: URL
    public let chatDirURL: URL
    public let conflictsDirURL: URL
    public let snapshots: LocalBlobStore
    public let maxBlobBytes: Int64

    private let fm = FileManager.default

    public init(
        db: SqliteDatabase,
        sessionRootURL: URL,
        snapshots: LocalBlobStore,
        maxBlobBytes: Int64 = SyncProtocolConstants.defaultMaxBlobBytes
    ) throws {
        self.db = db
        self.sessionRootURL = sessionRootURL
        self.chatDirURL = sessionRootURL.appendingPathComponent("chat", isDirectory: true)
        self.conflictsDirURL = sessionRootURL.appendingPathComponent("conflicts", isDirectory: true)
        self.snapshots = snapshots
        self.maxBlobBytes = maxBlobBytes
        try fm.createDirectory(at: chatDirURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: conflictsDirURL, withIntermediateDirectories: true)
    }

    public func liveFileURL(traceId: String) throws -> URL {
        let checked = try validateCanonicalLowercaseUUID(traceId)
        return chatDirURL.appendingPathComponent("\(checked).jsonl", isDirectory: false)
    }

    /// Pure read-only ownership query used by `RoutedSyncBlobStore` to dispatch `session/snapshots/` vs `media/`.
    public func owns(_ sha256: String) throws -> Bool {
        let checked = try validateSha256(sha256)
        return try db.inRead {
            try db.queryOne(
                "SELECT 1 FROM chat_session_files WHERE sha256 = ? AND deleted_at IS NULL",
                params: [.text(checked)]
            ) { _ in true } ?? false
        }
    }

    public func publish(sessionId: String, traceId: String) throws {
        let liveURL = try liveFileURL(traceId: traceId)
        let (digest, sizeBytes) = try snapshots.putFile(at: liveURL, maxBytes: maxBlobBytes)
        try db.inTransaction {
            let prev = try ChatSessionSyncAdapter.fetchManifest(db: db, sid: sessionId)
            let installed: String? = (try db.queryOne(
                "SELECT installed_sha FROM chat_sessions WHERE id = ?",
                params: [.text(sessionId)]
            ) { $0.optionalText(0) }).flatMap { $0 }

            if let prev = prev,
               !prev.isDeleted,
               case .string(let prevSha) = prev.payloadValue(for: "sha256"),
               utf8Equal(prevSha, digest)
            {
                try db.execute(
                    "UPDATE chat_sessions SET installed_sha = ? WHERE id = ?",
                    params: [.text(digest), .text(sessionId)]
                )
                return
            }

            let parentUpdatedAt: String?
            if let prev = prev,
               case .string(let prevSha) = prev.payloadValue(for: "sha256"),
               optionalUtf8Equal(prevSha, installed)
            {
                parentUpdatedAt = prev.updatedAt
            } else {
                parentUpdatedAt = nil
            }
            let stamp = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: parentUpdatedAt)
            let seq = try db.nextSyncSeq()
            let local = try SyncRow(
                table: "chat_session_files",
                pk: sessionId,
                payload: [
                    ("format_version", .int(1)),
                    ("sha256", .string(digest)),
                    ("size_bytes", .int(sizeBytes)),
                    ("trace_id", .string(traceId)),
                ],
                createdAt: prev?.createdAt ?? stamp,
                updatedAt: stamp,
                updatedBy: db.instanceId,
                deletedAt: nil,
                receivedFromPeer: nil,
                syncSeq: seq
            )

            if let prev = prev {
                let (_, changed) = try mergeLwwRow(local: prev, remote: local, peerInstanceId: db.instanceId)
                if !changed {
                    try db.execute(
                        "UPDATE chat_sessions SET installed_sha = ? WHERE id = ?",
                        params: [.text(digest), .text(sessionId)]
                    )
                    try installInTransaction(sessionId: sessionId)
                    return
                }
            }

            try ChatSessionSyncAdapter.saveManifest(db: db, row: local)
            try db.execute(
                "UPDATE chat_sessions SET installed_sha = ? WHERE id = ?",
                params: [.text(digest), .text(sessionId)]
            )
            try retireUnreferencedSnapshotInTransaction(sha: installed)
        }
    }

    public func received(sha256: String) throws {
        let checked = try validateSha256(sha256)
        try db.inTransaction {
            let sids: [String] = try db.queryAll(
                "SELECT id FROM chat_session_files WHERE sha256 = ?",
                params: [.text(checked)]
            ) { $0.text(0) }
            for sid in sids {
                try installInTransaction(sessionId: sid)
            }
        }
    }

    /// Discard a newly downloaded snapshot that failed semantic validation unless it is already installed.
    public func discardUninstalledSnapshot(_ sha256: String) {
        guard let checked = try? validateSha256(sha256) else { return }
        let isInstalled: Bool = (try? db.inRead {
            try db.queryOne(
                "SELECT 1 FROM chat_sessions WHERE installed_sha = ?",
                params: [.text(checked)]
            ) { _ in true } ?? false
        }) ?? false
        guard !isInstalled else { return }
        snapshots.deleteBlob(checked)
    }

    public func onSyncApplied(db: SqliteDatabase, changedKeysByTable: [String: Set<String>]) throws -> Bool {
        guard let sids = changedKeysByTable["chat_session_files"], !sids.isEmpty else { return false }
        for sid in sids.sorted(by: utf8LessThan) {
            try db.inTransaction {
                try installInTransaction(sessionId: sid)
            }
        }
        return false
    }

    public func installInTransaction(sessionId: String) throws {
        guard let row = try ChatSessionSyncAdapter.fetchManifest(db: db, sid: sessionId) else {
            return
        }
        let current: (traceId: String?, installedSha: String?)? = try db.queryOne(
            "SELECT trace_id, installed_sha FROM chat_sessions WHERE id = ?",
            params: [.text(sessionId)]
        ) { ($0.optionalText(0), $0.optionalText(1)) }

        let hasRunning: Bool = try db.queryOne(
            """
            SELECT 1 FROM chat_runs r
            JOIN chat_turns t ON t.seq = r.turn_seq
            WHERE t.session_id = ? AND r.state = 'running'
            """,
            params: [.text(sessionId)]
        ) { _ in true } ?? false
        if hasRunning { return }

        let oldURL: URL? = try current?.traceId.map { try liveFileURL(traceId: $0) }
        if row.isDeleted {
            if let oldURL = oldURL, fm.fileExists(atPath: oldURL.path) {
                try archiveLiveFile(oldURL)
                try? fm.removeItem(at: oldURL)
            }
            try db.execute("DELETE FROM chat_sessions WHERE id = ?", params: [.text(sessionId)])
            if let curSha = current?.installedSha {
                try retireUnreferencedSnapshotInTransaction(sha: curSha)
            }
            return
        }

        guard case .string(let sha) = row.payloadValue(for: "sha256"),
              case .int(let expectedSize) = row.payloadValue(for: "size_bytes"),
              case .string(let manifestTraceId) = row.payloadValue(for: "trace_id")
        else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_SNAPSHOT", detail: "Malformed chat manifest")
        }

        if let curSha = current?.installedSha, utf8Equal(curSha, sha) {
            return
        }
        guard try snapshots.hasVerified(sha, expectedSize: expectedSize) else {
            return
        }

        let sourceURL = try snapshots.blobURL(for: sha)
        let sourceData = try Data(contentsOf: sourceURL)
        let projection = try SessionJournal.parseProjection(bytes: sourceData, requireNonEmptyRuns: true)
        guard utf8Equal(projection.sessionId, sessionId),
              utf8Equal(projection.traceId, manifestTraceId)
        else {
            throw SyncCoreError.validation(code: "INVALID_SESSION_SNAPSHOT", detail: "Session identity mismatch between manifest and JSONL")
        }

        let targetURL = try liveFileURL(traceId: projection.traceId)
        if targetURL != oldURL && fm.fileExists(atPath: targetURL.path) {
            let existingData = try Data(contentsOf: targetURL)
            if !utf8Equal(sha256Hex(existingData), sha) {
                throw SyncCoreError.validation(code: "SESSION_FILE_CONFLICT", detail: "Target trace_id file is already owned by another session")
            }
        }

        if let oldURL = oldURL, fm.fileExists(atPath: oldURL.path) {
            let oldData = try Data(contentsOf: oldURL)
            if targetURL != oldURL || !SessionJournal.extends(oldData: oldData, newData: sourceData) {
                try archiveLiveFile(oldURL)
            }
        }

        try rebuildProjectionInTransaction(projection: projection, installedSha: sha)
        try writeAtomically(data: sourceData, to: targetURL)
        if let oldURL = oldURL, oldURL != targetURL {
            try? fm.removeItem(at: oldURL)
        }
        if let curSha = current?.installedSha {
            try retireUnreferencedSnapshotInTransaction(sha: curSha)
        }
    }

    public func rebuildProjectionInTransaction(projection: ChatSessionProjection, installedSha: String) throws {
        try db.execute(
            """
            INSERT INTO chat_sessions(id, name, trace_id, installed_sha, generation)
            VALUES (?, ?, ?, ?, 1)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                trace_id = excluded.trace_id,
                installed_sha = excluded.installed_sha,
                generation = chat_sessions.generation + 1
            """,
            params: [.text(projection.sessionId), .text(projection.name), .text(projection.traceId), .text(installedSha)]
        )

        var oldRuns: [String: Int64] = [:]
        let existingPairs: [(String, Int64)] = try db.queryAll(
            """
            SELECT r.id, r.turn_seq FROM chat_runs r
            JOIN chat_turns t ON t.seq = r.turn_seq
            WHERE t.session_id = ? AND (r.trace_turn IS NOT NULL OR r.archived = 1)
            """,
            params: [.text(projection.sessionId)]
        ) { ($0.text(0), $0.int64(1)) }
        for (rid, tseq) in existingPairs {
            oldRuns[rid] = tseq
        }

        var currentTurnSeq: Int64? = nil
        for (idx, run) in projection.runs.enumerated() {
            let traceTurn = Int64(idx + 1)
            if run.retryOf == nil {
                if let existingSeq = oldRuns[run.runId] {
                    currentTurnSeq = existingSeq
                    try db.execute(
                        "UPDATE chat_turns SET created_at = ?, question = ?, reference = ? WHERE seq = ?",
                        params: [
                            .text(run.createdAt), .text(run.question),
                            run.reference.map { .text($0) } ?? .null,
                            .int(existingSeq),
                        ]
                    )
                } else {
                    try db.execute(
                        """
                        INSERT INTO chat_turns(session_id, created_at, question, reference, current_run)
                        VALUES (?, ?, ?, ?, ?)
                        """,
                        params: [
                            .text(projection.sessionId), .text(run.createdAt),
                            .text(run.question), run.reference.map { .text($0) } ?? .null,
                            .text(run.runId),
                        ]
                    )
                    currentTurnSeq = try db.lastInsertRowId()
                }
            }
            guard let seq = currentTurnSeq else {
                throw SyncCoreError.validation(code: "INVALID_SESSION_SNAPSHOT", detail: "Retry turn missing parent turn")
            }
            try db.execute(
                "UPDATE chat_turns SET current_run = ?, image_ids = ?, image_scope = ? WHERE seq = ?",
                params: [.text(run.runId), .text(run.imageIds.joined(separator: ",")), .text(run.imageScope), .int(seq)]
            )

            if oldRuns.removeValue(forKey: run.runId) == nil {
                let existsElsewhere: Bool = try db.queryOne(
                    "SELECT 1 FROM chat_runs WHERE id = ?",
                    params: [.text(run.runId)]
                ) { _ in true } ?? false
                if existsElsewhere {
                    throw SyncCoreError.validation(code: "INVALID_SESSION_SNAPSHOT", detail: "Cross-session run_id collision '\(run.runId)'")
                }
            }

            try db.execute(
                """
                INSERT INTO chat_runs(
                    id, turn_seq, state, retry_of, answer, error, input_tokens, output_tokens, trace_turn, archived
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT(id) DO UPDATE SET
                    turn_seq = excluded.turn_seq,
                    state = excluded.state,
                    retry_of = excluded.retry_of,
                    answer = excluded.answer,
                    error = excluded.error,
                    input_tokens = excluded.input_tokens,
                    output_tokens = excluded.output_tokens,
                    trace_turn = excluded.trace_turn,
                    archived = 0
                """,
                params: [
                    .text(run.runId), .int(seq), .text(run.state),
                    run.retryOf.map { .text($0) } ?? .null,
                    .text(run.answer), .text(run.error),
                    run.inputTokens.map { .int($0) } ?? .null,
                    run.outputTokens.map { .int($0) } ?? .null,
                    .int(traceTurn),
                ]
            )
        }

        for orphanRunId in oldRuns.keys {
            try db.execute("DELETE FROM chat_runs WHERE id = ? AND archived = 0", params: [.text(orphanRunId)])
        }
        try db.execute(
            """
            DELETE FROM chat_turns
            WHERE session_id = ? AND NOT EXISTS (SELECT 1 FROM chat_runs WHERE turn_seq = chat_turns.seq)
            """,
            params: [.text(projection.sessionId)]
        )
    }

    public func recover() {
        let files = (try? fm.contentsOfDirectory(at: chatDirURL, includingPropertiesForKeys: nil)) ?? []
        for fileURL in files where fileURL.pathExtension == "jsonl" {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            guard (try? validateCanonicalLowercaseUUID(stem)) != nil,
                  let data = try? Data(contentsOf: fileURL),
                  let projection = try? SessionJournal.parseProjection(bytes: data, requireNonEmptyRuns: true),
                  utf8Equal(projection.traceId, stem)
            else { continue }
            let digest = sha256Hex(data)
            try? db.inTransaction {
                let winner = try ChatSessionSyncAdapter.fetchManifest(db: db, sid: projection.sessionId)
                if let w = winner, w.isDeleted {
                    try archiveLiveFile(fileURL)
                    try? fm.removeItem(at: fileURL)
                    return
                }
                let current: (traceId: String?, installedSha: String?)? = try db.queryOne(
                    "SELECT trace_id, installed_sha FROM chat_sessions WHERE id = ?",
                    params: [.text(projection.sessionId)]
                ) { ($0.optionalText(0), $0.optionalText(1)) }
                if let curTrace = current?.traceId, !utf8Equal(curTrace, stem) {
                    if let w = winner, case .string(let wSha) = w.payloadValue(for: "sha256"), utf8Equal(wSha, digest) {
                        // winner matches this file; proceed
                    } else {
                        return
                    }
                }
                try rebuildProjectionInTransaction(projection: projection, installedSha: digest)
                if winner == nil {
                    try publish(sessionId: projection.sessionId, traceId: stem)
                } else if let w = winner,
                          case .string(let wSha) = w.payloadValue(for: "sha256"),
                          utf8Equal(wSha, digest),
                          !(try snapshots.hasVerified(digest, expectedSize: Int64(data.count)))
                {
                    _ = try snapshots.putFile(at: fileURL, maxBytes: maxBlobBytes)
                }
            }
        }

        let pending: [String] = (try? db.inRead {
            try db.queryAll(
                """
                SELECT f.id FROM chat_session_files f
                LEFT JOIN chat_sessions s ON s.id = f.id
                WHERE s.installed_sha IS NULL OR s.installed_sha <> f.sha256 OR f.deleted_at IS NOT NULL
                """
            ) { $0.text(0) }
        }) ?? []
        for sid in pending {
            try? db.inTransaction {
                try installInTransaction(sessionId: sid)
            }
        }
    }

    public func archiveLiveFile(_ fileURL: URL) throws {
        let stem = try validateCanonicalLowercaseUUID(fileURL.deletingPathExtension().lastPathComponent)
        let data = try Data(contentsOf: fileURL)
        let digest = sha256Hex(data)
        let dir = conflictsDirURL.appendingPathComponent(stem, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(digest).jsonl", isDirectory: false)
        if !fm.fileExists(atPath: dest.path) {
            try writeAtomically(data: data, to: dest)
        }
    }

    private func retireUnreferencedSnapshotInTransaction(sha: String?) throws {
        guard let sha = sha, !sha.isEmpty else { return }
        let stillReferenced: Bool = try db.queryOne(
            "SELECT 1 FROM chat_session_files WHERE sha256 = ? AND deleted_at IS NULL",
            params: [.text(sha)]
        ) { _ in true } ?? false
        if !stillReferenced {
            snapshots.deleteBlob(sha)
        }
    }

    public func writeAtomically(data: Data, to targetURL: URL) throws {
        let dir = targetURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try data.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: targetURL)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw SyncCoreError.storage(detail: "Failed to write session file: \(error)")
        }
    }
}
