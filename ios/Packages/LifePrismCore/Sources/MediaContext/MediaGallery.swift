import LifePrismShared

/// A visible set of attachments. Rows are identified by id, immutable previews by blob hash.
public struct MediaGallery<Preview: Sendable>: Sendable {
    public private(set) var items: [MediaAttachment] = []
    public private(set) var previews: [String: Preview] = [:]
    public private(set) var present: Set<String> = []

    public init() {}

    /// Reconcile a storage snapshot, including blobs that arrived or disappeared during sync.
    public init(
        items: [MediaAttachment], cached: [String: Preview],
        isLocal: (String) -> Bool, decode: (String) -> Preview?
    ) {
        self.items = items
        self.present = Set(items.map(\.sha256)).filter(isLocal)
        for key in Set(items.lazy.filter { $0.mediaKind == .image }.map(\.sha256)) where present.contains(key) {
            previews[key] = cached[key] ?? decode(key)
        }
    }

    public mutating func insert(_ item: MediaAttachment, preview: Preview) {
        if !items.contains(where: { $0.id == item.id }) {
            // Match MediaRepository.listActive when synced items have a nonzero sort order.
            let index = items.firstIndex {
                $0.sortOrder > item.sortOrder ||
                ($0.sortOrder == item.sortOrder && utf8LessThan(item.createdAt, $0.createdAt))
            } ?? items.endIndex
            items.insert(item, at: index)
        }
        present.insert(item.sha256)
        previews[item.sha256] = preview
    }

    public mutating func remove(_ item: MediaAttachment) {
        items.removeAll { $0.id == item.id }
        guard !items.contains(where: { $0.sha256 == item.sha256 }) else { return }
        previews.removeValue(forKey: item.sha256)
        present.remove(item.sha256)
    }
}
