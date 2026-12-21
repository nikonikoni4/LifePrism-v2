import ChatContext
import Foundation
import LifePrismShared
import MediaContext

struct ChatImageStorage: ChatImageStore {
    let media: MediaService

    func save(_ data: Data, session: String, index: Int) throws -> String {
        try media.attachBytes(ownerType: "chat", ownerId: session, data: data,
                              mediaKind: .image, ext: "jpg", mimeType: "image/jpeg", sortOrder: Int64(index)).id
    }

    func load(_ id: String, session: String) throws -> Data? {
        guard let item = try media.getAttachment(id: id),
              item.ownerType == "chat", item.ownerId == session,
              item.mediaKind == .image, item.mimeType == "image/jpeg",
              item.sizeBytes <= Int64(ChatImages.byteLimit),
              try media.blobs.statSize(item.sha256) == item.sizeBytes,
              let data = try media.blobs.readBytes(item.sha256), sha256Hex(data) == item.sha256 else { return nil }
        return data
    }

    func removeAll(session: String) throws {
        try media.softDeleteAllForOwner(ownerType: "chat", ownerId: session)
    }
}
