import CoreGraphics
import Foundation
import ImageIO

/// Decodes slicer-embedded thumbnails without trusting their declared size:
/// a small, highly compressed PNG can declare a 16384×16384 canvas that
/// costs ~1 GiB once decoded at full size.
enum EmbeddedThumbnail {
    /// Real slicer thumbnails are at most a few hundred pixels per side.
    static let maxSourcePixels = 4096 * 4096

    /// Returns `data` decoded to at most `maxPixelSize` on its longer side,
    /// or `nil` when it isn't an image or declares more than `maxSourcePixels`.
    static func decode(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard maxPixelSize > 0,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maxSourcePixels / height
        else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
