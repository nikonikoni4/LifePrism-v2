import Foundation
import LifePrismInfra
import LifePrismShared

public final class MediaService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let blobs: LocalBlobStore
    public let repo: SqliteMediaRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, blobs: LocalBlobStore, repo: SqliteMediaRepository? = nil) {
        self.db = db
        self.blobs = blobs
        self.repo = repo ?? SqliteMediaRepository(db: db)
    }

    @discardableResult
    public func attachBytes(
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
            try repo.upsert(saved)
            return saved
        }
    }

    public func getAttachment(id: String) throws -> MediaAttachment? {
        try db.inRead {
            guard let item = try repo.fetch(id: id), !item.isDeleted else { return nil }
            return item
        }
    }

    public func listActiveMedia(ownerType: String, ownerId: String) throws -> [MediaAttachment] {
        try db.inRead {
            try repo.listActive(ownerType: ownerType, ownerId: ownerId)
        }
    }

    @discardableResult
    public func deleteMedia(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetch(id: id), !existing.isDeleted else {
                return false
            }
            let deleted = try existing.softDeleted(nowUs: db.clock.nowUtcMicros(), actor: instanceId)
            let seq = try db.nextSyncSeq()
            try repo.upsert(try deleted.with(syncSeq: seq))
            return true
        }
    }

    @discardableResult
    public func softDeleteAllForOwner(ownerType: String, ownerId: String) throws -> Int {
        try db.inTransaction {
            let items = try repo.listActive(ownerType: ownerType, ownerId: ownerId)
            var count = 0
            let nowUs = db.clock.nowUtcMicros()
            for item in items {
                let deleted = try item.softDeleted(nowUs: nowUs, actor: instanceId)
                let seq = try db.nextSyncSeq()
                try repo.upsert(try deleted.with(syncSeq: seq))
                count += 1
            }
            return count
        }
    }
}
