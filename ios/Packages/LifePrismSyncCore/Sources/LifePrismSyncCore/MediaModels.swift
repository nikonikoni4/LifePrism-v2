import Foundation

public enum MediaKind: String, Sendable, Equatable, Codable, CaseIterable {
    case image
    case video
    case audio
    case file
}

public func normalizeMediaExt(_ raw: String) throws -> String {
    var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while cleaned.hasPrefix(".") {
        cleaned.removeFirst()
    }
    let bytes = Array(cleaned.utf8)
    guard !bytes.isEmpty && bytes.count <= 16 else {
        throw SyncCoreError.validation(
            code: "INVALID_MEDIA_EXT",
            detail: "Media extension must be 1..16 ASCII alphanumeric chars, got '\(raw)'"
        )
    }
    for b in bytes {
        let isDigit = b >= 48 && b <= 57
        let isLower = b >= 97 && b <= 122
        if !isDigit && !isLower {
            throw SyncCoreError.validation(
                code: "INVALID_MEDIA_EXT",
                detail: "Media extension must be lowercase ASCII alphanumeric, got '\(raw)'"
            )
        }
    }
    return cleaned
}

private func isValidMimeToken(_ bytes: [UInt8]) -> Bool {
    guard !bytes.isEmpty && bytes.count <= 63 else { return false }
    let first = bytes[0]
    guard (first >= 48 && first <= 57) || (first >= 97 && first <= 122) else { return false }
    for b in bytes {
        let ok = (b >= 48 && b <= 57)
            || (b >= 97 && b <= 122)
            || b == 33 || b == 35 || b == 36 || b == 38 || b == 94 || b == 95 || b == 46 || b == 43 || b == 45
        if !ok { return false }
    }
    return true
}

public func normalizeMimeType(_ raw: String) throws -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let parts = cleaned.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2,
          isValidMimeToken(Array(parts[0].utf8)),
          isValidMimeToken(Array(parts[1].utf8))
    else {
        throw SyncCoreError.validation(
            code: "INVALID_MIME_TYPE",
            detail: "Media mime_type must be RFC 6838 ASCII type/subtype without parameters, got '\(raw)'"
        )
    }
    return cleaned
}

public struct MediaAttachment: Sendable, Equatable, Identifiable {
    public let id: String
    public let ownerType: String
    public let ownerId: String
    public let sha256: String
    public let mediaKind: MediaKind
    public let ext: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let sortOrder: Int64
    public let transcriptText: String?
    public let createdAt: String
    public let updatedAt: String
    public let updatedBy: String
    public let deletedAt: String?
    public let receivedFromPeer: String?
    public let syncSeq: Int64

    public var isDeleted: Bool { deletedAt != nil }

    public init(
        id: String,
        ownerType: String,
        ownerId: String,
        sha256: String,
        mediaKind: MediaKind,
        ext: String,
        mimeType: String,
        sizeBytes: Int64,
        sortOrder: Int64,
        transcriptText: String?,
        createdAt: String,
        updatedAt: String,
        updatedBy: String,
        deletedAt: String? = nil,
        receivedFromPeer: String? = nil,
        syncSeq: Int64 = 0
    ) throws {
        self.id = try requireIdentifier(id, label: "MediaAttachment id")
        self.ownerType = try requireIdentifier(ownerType, label: "MediaAttachment owner_type")
        self.ownerId = try requireIdentifier(ownerId, label: "MediaAttachment owner_id")
        self.sha256 = try validateSha256(sha256)
        self.mediaKind = mediaKind
        let normalizedExt = try normalizeMediaExt(ext)
        guard utf8Equal(ext, normalizedExt) else {
            throw SyncCoreError.validation(code: "INVALID_MEDIA_EXT", detail: "ext must be normalized lowercase")
        }
        self.ext = normalizedExt
        let normalizedMime = try normalizeMimeType(mimeType)
        guard utf8Equal(mimeType, normalizedMime) else {
            throw SyncCoreError.validation(code: "INVALID_MIME_TYPE", detail: "mime_type must be normalized ASCII")
        }
        self.mimeType = normalizedMime
        guard sizeBytes >= 0, sortOrder >= 0, syncSeq >= 0 else {
            throw SyncCoreError.validation(
                code: "INVALID_MEDIA_ATTACHMENT",
                detail: "size_bytes, sort_order, and sync_seq must be >= 0"
            )
        }
        self.sizeBytes = sizeBytes
        self.sortOrder = sortOrder
        if let transcript = transcriptText {
            guard !transcript.utf8.contains(13) else {
                throw SyncCoreError.validation(
                    code: "INVALID_MEDIA_ATTACHMENT",
                    detail: "transcript_text must use canonical LF line endings"
                )
            }
        }
        self.transcriptText = transcriptText
        _ = try parseUtcMicros(createdAt)
        _ = try parseUtcMicros(updatedAt)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = try requireIdentifier(updatedBy, label: "MediaAttachment updated_by")
        if let deletedAt = deletedAt { _ = try parseUtcMicros(deletedAt) }
        self.deletedAt = deletedAt
        if let receivedFromPeer = receivedFromPeer {
            _ = try requireIdentifier(receivedFromPeer, label: "MediaAttachment received_from_peer")
        }
        self.receivedFromPeer = receivedFromPeer
        self.syncSeq = syncSeq
    }

    public static func create(
        ownerType: String,
        ownerId: String,
        sha256: String,
        mediaKind: MediaKind,
        ext: String,
        mimeType: String,
        sizeBytes: Int64,
        nowUs: Int64,
        actor: String,
        sortOrder: Int64 = 0,
        transcriptText: String? = nil,
        attachmentId: String? = nil
    ) throws -> MediaAttachment {
        let id = try attachmentId.map { try requireIdentifier($0, label: "attachment_id") } ?? UUIDv7Generator.shared.next()
        let ts = try hlcNext(nowUs: nowUs, prev: nil)
        return try MediaAttachment(
            id: id,
            ownerType: try requireIdentifier(ownerType.trimmingCharacters(in: .whitespacesAndNewlines), label: "owner_type"),
            ownerId: try requireIdentifier(ownerId.trimmingCharacters(in: .whitespacesAndNewlines), label: "owner_id"),
            sha256: try validateSha256(sha256),
            mediaKind: mediaKind,
            ext: try normalizeMediaExt(ext),
            mimeType: try normalizeMimeType(mimeType),
            sizeBytes: sizeBytes,
            sortOrder: sortOrder,
            transcriptText: transcriptText.map { normalizeLF($0) },
            createdAt: ts,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: nil,
            receivedFromPeer: nil,
            syncSeq: 0
        )
    }

    public func softDeleted(nowUs: Int64, actor: String) throws -> MediaAttachment {
        if isDeleted { return self }
        let ts = try hlcNext(nowUs: nowUs, prev: updatedAt)
        return try MediaAttachment(
            id: id,
            ownerType: ownerType,
            ownerId: ownerId,
            sha256: sha256,
            mediaKind: mediaKind,
            ext: ext,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            sortOrder: sortOrder,
            transcriptText: transcriptText,
            createdAt: createdAt,
            updatedAt: ts,
            updatedBy: actor,
            deletedAt: ts,
            receivedFromPeer: nil,
            syncSeq: syncSeq
        )
    }

    public func with(syncSeq: Int64) throws -> MediaAttachment {
        try MediaAttachment(
            id: id,
            ownerType: ownerType,
            ownerId: ownerId,
            sha256: sha256,
            mediaKind: mediaKind,
            ext: ext,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            sortOrder: sortOrder,
            transcriptText: transcriptText,
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    public func toSyncRow() throws -> SyncRow {
        try SyncRow(
            table: "media_attachments",
            pk: id,
            payload: [
                ("ext", .string(ext)),
                ("media_kind", .string(mediaKind.rawValue)),
                ("mime_type", .string(mimeType)),
                ("owner_id", .string(ownerId)),
                ("owner_type", .string(ownerType)),
                ("sha256", .string(sha256)),
                ("size_bytes", .int(sizeBytes)),
                ("sort_order", .int(sortOrder)),
                ("transcript_text", transcriptText.map { .string($0) } ?? .null),
            ],
            createdAt: createdAt,
            updatedAt: updatedAt,
            updatedBy: updatedBy,
            deletedAt: deletedAt,
            receivedFromPeer: receivedFromPeer,
            syncSeq: syncSeq
        )
    }

    private static let expectedPayloadKeys: Set<String> = [
        "owner_type", "owner_id", "sha256", "media_kind", "ext",
        "mime_type", "size_bytes", "sort_order", "transcript_text",
    ]

    public static func fromSyncRow(_ row: SyncRow) throws -> MediaAttachment {
        guard utf8Equal(row.table, "media_attachments") else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Expected 'media_attachments', got '\(row.table)'"
            )
        }
        guard row.payloadKeySet == expectedPayloadKeys else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Media SyncRow payload keys mismatch"
            )
        }
        guard case .string(let ownerType) = row.payloadValue(for: "owner_type"),
              case .string(let ownerId) = row.payloadValue(for: "owner_id"),
              case .string(let sha256) = row.payloadValue(for: "sha256"),
              case .string(let rawKind) = row.payloadValue(for: "media_kind"),
              case .string(let ext) = row.payloadValue(for: "ext"),
              case .string(let mimeType) = row.payloadValue(for: "mime_type"),
              case .int(let sizeBytes) = row.payloadValue(for: "size_bytes"),
              case .int(let sortOrder) = row.payloadValue(for: "sort_order"),
              let kind = MediaKind(rawValue: rawKind)
        else {
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "Invalid scalar types in media_attachments SyncRow"
            )
        }
        let transcript: String?
        switch row.payloadValue(for: "transcript_text") {
        case .null: transcript = nil
        case .string(let s): transcript = s
        default:
            throw SyncCoreError.validation(
                code: "INVALID_SYNC_ROW",
                detail: "media_attachments.transcript_text must be string or null"
            )
        }
        return try MediaAttachment(
            id: row.pk,
            ownerType: ownerType,
            ownerId: ownerId,
            sha256: sha256,
            mediaKind: kind,
            ext: ext,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            sortOrder: sortOrder,
            transcriptText: transcript,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            updatedBy: row.updatedBy,
            deletedAt: row.deletedAt,
            receivedFromPeer: row.receivedFromPeer,
            syncSeq: row.syncSeq
        )
    }

    public static func == (lhs: MediaAttachment, rhs: MediaAttachment) -> Bool {
        func optEqual(_ a: String?, _ b: String?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case (let x?, let y?): return utf8Equal(x, y)
            default: return false
            }
        }
        return utf8Equal(lhs.id, rhs.id)
            && utf8Equal(lhs.ownerType, rhs.ownerType)
            && utf8Equal(lhs.ownerId, rhs.ownerId)
            && utf8Equal(lhs.sha256, rhs.sha256)
            && lhs.mediaKind == rhs.mediaKind
            && utf8Equal(lhs.ext, rhs.ext)
            && utf8Equal(lhs.mimeType, rhs.mimeType)
            && lhs.sizeBytes == rhs.sizeBytes
            && lhs.sortOrder == rhs.sortOrder
            && optEqual(lhs.transcriptText, rhs.transcriptText)
            && utf8Equal(lhs.createdAt, rhs.createdAt)
            && utf8Equal(lhs.updatedAt, rhs.updatedAt)
            && utf8Equal(lhs.updatedBy, rhs.updatedBy)
            && optEqual(lhs.deletedAt, rhs.deletedAt)
            && optEqual(lhs.receivedFromPeer, rhs.receivedFromPeer)
            && lhs.syncSeq == rhs.syncSeq
    }
}
