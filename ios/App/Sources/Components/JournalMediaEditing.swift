import LifePrismAdapters
import LifePrismInfra
import LifePrismShared
import MediaContext
import PhotosUI
import SwiftUI

enum JournalPhotoSource: Sendable {
    case library(PhotosPickerItem)
    case camera(UIImage)

    /// Called off the main actor, once per selection, never keeping a batch of original photos.
    func prepare(maxPixelSize: Int) async throws -> (Data, UIImage) {
        let jpeg: Data
        switch self {
        case .library(let item):
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw SyncCoreError.storage(detail: "无法读取所选照片")
            }
            jpeg = try autoreleasepool { try ImageCompressor.compressToJPEG(data: data) }
        case .camera(let image):
            jpeg = try autoreleasepool {
                let pixels = max(image.size.width, image.size.height) * image.scale
                let scale = min(1, 2048 / max(1, pixels)) * image.scale
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: size))
                }
                guard let bytes = resized.jpegData(compressionQuality: 0.82) else {
                    throw SyncCoreError.storage(detail: "无法编码拍摄的照片")
                }
                return bytes
            }
        }
        let limit = CGFloat(maxPixelSize)
        guard let image = UIImage(data: jpeg),
              let thumbnail = image.preparingThumbnail(of: CGSize(width: limit, height: limit)) ?? image.preparingForDisplay()
        else { throw SyncCoreError.storage(detail: "无法生成照片预览") }
        return (jpeg, thumbnail)
    }
}

enum JournalMediaChange {
    case added(MediaAttachment, UIImage)
    case removed(MediaAttachment)

    var item: MediaAttachment {
        switch self {
        case .added(let item, _), .removed(let item): return item
        }
    }

    func apply(to gallery: inout MediaGallery<UIImage>) {
        switch self {
        case .added(let item, let preview): gallery.insert(item, preview: preview)
        case .removed(let item): gallery.remove(item)
        }
    }
}

/// A sync snapshot can finish after a local edit. Replay only changes made while
/// reading it, so unrelated files received from the other device still appear.
final class JournalMediaRefresh {
    var changes: [JournalMediaChange] = []

    func merging(_ snapshot: MediaGallery<UIImage>) -> MediaGallery<UIImage> {
        var result = snapshot
        for change in changes { change.apply(to: &result) }
        return result
    }
}

extension MediaGallery where Preview == UIImage {
    static func load(
        items: [MediaAttachment], blobs: LocalBlobStore, cached: [String: UIImage], size: Int
    ) async -> MediaGallery<UIImage> {
        await Task.detached(priority: .userInitiated) {
            MediaGallery(items: items, cached: cached, isLocal: { (try? blobs.has($0)) == true }) { key in
                guard let url = try? blobs.blobURL(for: key) else { return nil }
                return autoreleasepool { ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: size) }
            }
        }.value
    }

    var lightboxItems: [PhotoLightboxItem] {
        items.compactMap { item in
            guard item.mediaKind == .image, let image = previews[item.sha256] else { return nil }
            return PhotoLightboxItem(id: item.id, image: image)
        }
    }

    func lightboxIndex(_ index: Int) -> Int? {
        let images = items.filter { $0.mediaKind == .image }
        guard images.indices.contains(index) else { return nil }
        return lightboxItems.firstIndex { $0.id == images[index].id }
    }
}

@MainActor
enum JournalMediaEditor {
    static func add(
        _ sources: [JournalPhotoSource], ownerType: String, ownerId: String,
        size: Int, store: AppStore
    ) async -> String? {
        var failures = 0
        for source in sources {
            do {
                let (jpeg, preview) = try await Task.detached(priority: .userInitiated) {
                    try await source.prepare(maxPixelSize: size)
                }.value
                let item = try await store.runOnStorage { c in
                    try c.media.attachBytes(
                        ownerType: ownerType, ownerId: ownerId, data: jpeg,
                        mediaKind: .image, ext: "jpg", mimeType: "image/jpeg"
                    )
                }
                store.publishMediaChange(.added(item, preview), syncSeq: item.syncSeq)
            } catch {
                failures += 1
                store.logs.append("Photo import failed: \(error.localizedDescription)")
            }
        }
        return failures == 0 ? nil : "\(failures) 张照片未能添加，请重新选择。"
    }

    static func remove(_ item: MediaAttachment, store: AppStore) async throws {
        let seq = try await store.runOnStorage { c in
            _ = try c.media.deleteMedia(id: item.id)
            return try c.syncStore.currentSyncSeq()
        }
        store.publishMediaChange(.removed(item), syncSeq: seq)
    }
}
