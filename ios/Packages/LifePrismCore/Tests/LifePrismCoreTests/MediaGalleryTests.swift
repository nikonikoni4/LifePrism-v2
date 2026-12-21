import MediaContext
import XCTest

final class MediaGalleryTests: XCTestCase {
    private func photo(_ name: String, _ key: String, order: Int64 = 0) throws -> MediaAttachment {
        try MediaAttachment.create(
            ownerType: "diary", ownerId: "2026-12-21",
            sha256: String(repeating: key, count: 64), mediaKind: .image, ext: "jpg",
            mimeType: "image/jpeg", sizeBytes: 10, nowUs: 1_780_000_000_000_000,
            actor: "ios-test", sortOrder: order, attachmentId: name
        )
    }

    func testDeleteKeepsSharedThumbnailUntilLastReference() throws {
        let a = try photo("first", "a")
        let b = try photo("second", "a")
        let c = try photo("third", "c", order: 3)
        var gallery = MediaGallery<Int>()
        gallery.insert(c, preview: 3)
        gallery.insert(a, preview: 1)
        gallery.insert(b, preview: 1)
        gallery.insert(b, preview: 1)
        XCTAssertEqual(gallery.items.map(\.id), [a.id, b.id, c.id])
        gallery.remove(a)
        XCTAssertEqual(gallery.previews[a.sha256], 1)
        XCTAssertTrue(gallery.present.contains(a.sha256))
        gallery.remove(b)
        XCTAssertEqual(gallery.previews, [c.sha256: 3])
        XCTAssertEqual(gallery.present, [c.sha256])
    }

    func testRefreshReusesPreviewsAndRechecksLocalAvailability() throws {
        let a = try photo("first", "a")
        let b = try photo("second", "b")
        let copy = try photo("copy", "b")
        var gallery = MediaGallery<Int>()
        gallery.insert(a, preview: 1)
        var decoded: [String] = []
        func decode(_ key: String) -> Int? { decoded.append(key); return 2 }
        gallery = MediaGallery(items: [a, b, copy], cached: gallery.previews,
                               isLocal: { $0 == a.sha256 }, decode: decode)
        XCTAssertTrue(decoded.isEmpty)
        XCTAssertEqual(gallery.present, [a.sha256])
        gallery = MediaGallery(items: [a, b, copy], cached: gallery.previews,
                               isLocal: { _ in true }, decode: decode)
        XCTAssertEqual(decoded, [b.sha256])
        gallery = MediaGallery(items: [a, copy], cached: gallery.previews,
                               isLocal: { $0 == b.sha256 }, decode: decode)
        XCTAssertEqual(decoded, [b.sha256])
        XCTAssertEqual(gallery.previews, [b.sha256: 2])
        XCTAssertEqual(gallery.present, [b.sha256])
    }

    func testNineImportsAndOneRemovalNeedNoReDecodeOnRefresh() throws {
        var gallery = MediaGallery<Int>()
        for i in 0..<9 {
            gallery.insert(try photo("image-\(i)", String(i)), preview: i)
        }
        let removed = gallery.items[4]
        gallery.remove(removed)
        let refreshed = MediaGallery(items: gallery.items, cached: gallery.previews, isLocal: { _ in true }) { _ in
            XCTFail("Re-decoded a retained image")
            return nil
        }
        XCTAssertEqual(refreshed.items.count, 8)
        XCTAssertNil(refreshed.previews[removed.sha256])
        XCTAssertEqual(refreshed.previews, gallery.previews)
    }
}
