import CoreGraphics
import DOM
import Foundation
import HTML
import ImageIO
import Layout
import UniformTypeIdentifiers

enum IconDecoder {
    static let maximumBytes = 2 * 1024 * 1024
    private static let maximumFrames = 64
    private static let rasterTypes: Set<String> =
        Set([UTType.png, .ico, .jpeg, .gif, .webP, .bmp, .tiff, .heic, .heif].map(\.identifier))
        .union(["public.avif"])

    static func decode(_ data: Data, mediaType: String?, targetPixels: Int) -> CGImage? {
        guard !data.isEmpty, data.count <= maximumBytes, targetPixels > 0 else { return nil }
        let target = min(128, targetPixels)
        let type = mediaType?.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased()
        if type == "image/svg+xml" { return vector(data, target: target) }

        // Reject overlong directories before ImageIO has to enumerate them.
        if data.starts(with: [0, 0, 1, 0]) {
            guard data.count >= 6 else { return nil }
            let frames = Int(data[data.startIndex + 4]) | Int(data[data.startIndex + 5]) << 8
            guard (1...maximumFrames).contains(frames), data.count >= 6 + 16 * frames else { return nil }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source) as String?, rasterTypes.contains(identifier)
        else { return vector(data, target: target) }
        guard CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let count = identifier == UTType.ico.identifier ? CGImageSourceGetCount(source) : 1
        guard (1...maximumFrames).contains(count) else { return nil }

        // ImageIO can reorder ICO frames. Rank the actual images, ignoring
        // unreadable entries and keeping smaller fallbacks at their native size.
        let frames = (0..<count).compactMap { index -> Frame? in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int,
                (1...4096).contains(width), (1...4096).contains(height),
                width * height <= 4 * 1024 * 1024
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
        guard data.count <= 256 * 1024, let svg = standaloneSVG(data, nodeLimit: 1024) else { return nil }
        return SVGImage.rasterizeStandalone(svg, size: CGSize(width: target, height: target))
    }
}

/// Decode only an inert SVG root. Icons and document images share the same
/// parser and never run scripts or resolve subresources in the image.
func standaloneSVG(_ data: Data, nodeLimit: Int = .max) -> Node? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    var source = text.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace })
    while source.hasPrefix("<?xml") || source.hasPrefix("<!--") {
        let terminator = source.hasPrefix("<!--") ? "-->" : "?>"
        guard let end = source.range(of: terminator) else { return nil }
        source = source[end.upperBound...].drop(while: \.isWhitespace)
    }

    // HTML recovery can synthesize a document around fragments or leave
    // elements open at EOF. Only accept one complete, standalone SVG root.
    let markup = source.trimmingCharacters(in: .whitespacesAndNewlines)
    var remaining = nodeLimit
    guard markup.hasPrefix("<svg"), markup.hasSuffix("</svg>"),
        let fragment = HTMLParser.parseInert(
            markup,
            fragmentContext: Node(tag: "div"),
            remainingNodes: &remaining
        ),
        fragment.children.count == 1, let svg = fragment.children.first, svg.tag == "svg",
        svg.namespace == .svg
    else { return nil }
    if let namespace = svg.attribute(qualified: "xmlns"), namespace.value != NodeNamespace.svg.uri {
        return nil
    }
    return svg
}
