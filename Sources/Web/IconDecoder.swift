import CoreGraphics
import Foundation
import ImageIO
import Layout
import UniformTypeIdentifiers

enum IconDecoder {
    private static let rasterTypes: Set<String> =
        Set([UTType.png, .ico, .jpeg, .gif, .webP, .bmp, .tiff, .heic, .heif].map(\.identifier))
        .union(["public.avif"])

    static func decode(_ data: Data, mediaType: String?, targetPixels target: Int) -> CGImage? {
        guard !data.isEmpty, target > 0 else { return nil }
        let type = mediaType?.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased()
        if type == "image/svg+xml" { return vector(data, target: target) }

        // Each ICO directory entry needs sixteen bytes after the six-byte header.
        if data.starts(with: [0, 0, 1, 0]) {
            guard data.count >= 6 else { return nil }
            let frames = Int(data[data.startIndex + 4]) | Int(data[data.startIndex + 5]) << 8
            guard frames > 0, data.count >= 6 + 16 * frames else { return nil }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source) as String?, rasterTypes.contains(identifier)
        else { return vector(data, target: target) }
        guard CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let count = identifier == UTType.ico.identifier ? CGImageSourceGetCount(source) : 1
        guard count > 0 else { return nil }

        // ImageIO can reorder ICO frames. Rank the actual images, ignoring
        // unreadable entries and keeping smaller fallbacks at their native size.
        let frames = (0..<count).compactMap { index -> Frame? in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int,
                width > 0, height > 0
            else { return nil }
            return Frame(index: index, width: width, height: height)
        }
        for frame in frames.sorted(by: { $0.rank(target) < $1.rank(target) }) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: min(target, frame.side),
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, frame.index, options as CFDictionary),
                CGImageSourceGetStatusAtIndex(source, frame.index) == .statusComplete,
                max(image.width, image.height) <= target
            {
                return image
            }
        }
        return nil
    }

    private struct Frame {
        let index: Int
        let width: Int
        let height: Int

        var side: Int { max(width, height) }

        func rank(_ target: Int) -> IconCandidates.Rank {
            IconCandidates.Rank(width: width, height: height, target: target)
        }
    }

    private static func vector(_ data: Data, target: Int) -> CGImage? {
        guard let svg = SVGImage.parse(data) else { return nil }
        return SVGImage.rasterizeStandalone(svg, size: CGSize(width: target, height: target))
    }
}
