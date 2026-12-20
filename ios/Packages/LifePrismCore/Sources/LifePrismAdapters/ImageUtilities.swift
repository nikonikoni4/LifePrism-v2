import Foundation
import LifePrismShared

#if canImport(UIKit)
import ImageIO
import UIKit

public enum ImageCompressor {
    /// Downsample oversized iPhone photos directly via ImageIO without decoding full-resolution bitmaps,
    /// applying EXIF orientation and encoding as JPEG.
    public static func compressToJPEG(
        data: Data,
        maxDimension: CGFloat = 2048,
        quality: CGFloat = 0.82
    ) throws -> Data {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else {
            throw SyncCoreError.validation(
                code: "INVALID_IMAGE",
                detail: "Selected file could not be decoded as an image"
            )
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxDimension)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            throw SyncCoreError.validation(
                code: "INVALID_IMAGE",
                detail: "ImageIO failed to downsample selected image"
            )
        }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: quality) else {
            throw SyncCoreError.storage(detail: "Failed to encode JPEG image data")
        }
        return jpeg
    }
}

public enum ImageThumbnailLoader {
    /// Stream-downsample an image directly from disk URL via ImageIO (never loads full-res pixels into RAM).
    public static func loadThumbnail(at url: URL, maxPixelSize: Int = 800) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
#endif
