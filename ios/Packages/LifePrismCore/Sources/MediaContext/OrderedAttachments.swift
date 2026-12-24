import Foundation
import LifePrismShared

public enum AttachmentEdit: Sendable, Equatable {
    case keep(String)
    case add(URL, MediaKind, String, String)
}

public extension MediaService {
    /// A draft describes the complete, ordered list for a single owner. Never
    /// delete an attachment that arrived after the editor took its snapshot.
    func replaceAttachments(ownerType: String, ownerId: String, original: [MediaAttachment],
                            edits: [AttachmentEdit]) throws {
        try db.inTransaction {
            let current = try repo.listActive(ownerType: ownerType, ownerId: ownerId)
            guard current == original else {
                throw SyncCoreError.validation(code: "MEDIA_CHANGED", detail: "附件已在其他设备上更新，请重新打开记录。")
            }
            if current.map({ AttachmentEdit.keep($0.id) }) == edits { return }
            var remaining = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
            for (index, edit) in edits.enumerated() {
                let order = Int64(index)
                let item: MediaAttachment
                switch edit {
                case .keep(let id):
                    guard let old = remaining.removeValue(forKey: id) else {
                        throw SyncCoreError.validation(code: "INVALID_MEDIA", detail: "附件与当前记录不匹配。")
                    }
                    if old.sortOrder == order { continue }
                    item = try MediaAttachment(
                        id: old.id, ownerType: ownerType, ownerId: ownerId, sha256: old.sha256,
                        mediaKind: old.mediaKind, ext: old.ext, mimeType: old.mimeType, sizeBytes: old.sizeBytes,
                        sortOrder: order, transcriptText: old.transcriptText, createdAt: old.createdAt,
                        updatedAt: hlcNext(nowUs: db.clock.nowUtcMicros(), prev: old.updatedAt),
                        updatedBy: instanceId, deletedAt: nil, receivedFromPeer: nil, syncSeq: old.syncSeq
                    )
                case .add(let url, let kind, let ext, let mime):
                    let blob = try blobs.putFile(at: url, maxBytes: SyncProtocolConstants.defaultMaxBlobBytes)
                    item = try MediaAttachment.create(
                        ownerType: ownerType, ownerId: ownerId, sha256: blob.sha256, mediaKind: kind,
                        ext: ext, mimeType: mime, sizeBytes: blob.sizeBytes, nowUs: db.clock.nowUtcMicros(),
                        actor: instanceId, sortOrder: order
                    )
                }
                try repo.upsert(item.with(syncSeq: db.nextSyncSeq()))
            }
            for id in remaining.keys { _ = try deleteMedia(id: id) }
        }
    }
}
