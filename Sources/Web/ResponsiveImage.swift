import CSS
import DOM
import Foundation
import Graphics
import ImageIO
import Layout
import UniformTypeIdentifiers

/// A source set is chosen per element, even when several elements share
/// the same fallback URL. Keep the DOM attributes and decoded image intact.
struct ResponsiveImage: Equatable {
    let fallback: String?
    let srcset: String
    let sizes: String?
    private let sources: [Source]

    private struct Source: Equatable {
        let srcset: String
        let sizes: String?
        let type: String?
        let media: String?
        let width: String?
        let height: String?

        init?(_ node: Node) {
            guard node.tag == "source", node.namespace == .html, let srcset = node["srcset"] else {
                return nil
            }
            self.srcset = srcset
            sizes = node["sizes"]
            type = node["type"]
            media = node["media"]
            width = node["width"]
            height = node["height"]
        }

        private static let decoders = Set(CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])

        func matches(width: Double, preferences: MediaPreferences) -> Bool {
            if let media, !media.asciiWhitespaceCollapsed.isEmpty,
                !MediaQuery(media, preferences: preferences).matches(viewportWidth: width)
            {
                return false
            }
            guard let type else { return true }
            let mime = type.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if mime == "image/svg+xml" { return true }
            guard mime.hasPrefix("image/"), let identifier = UTType(mimeType: mime)?.identifier else {
                return false
            }
            return Self.decoders.contains(identifier)
        }
    }

    init?(_ node: Node) {
        guard node.tag == "img", node.namespace == .html else { return nil }
        if let parent = node.parent, parent.tag == "picture", parent.namespace == .html {
            sources = parent.children.prefix { $0 !== node }.compactMap(Source.init)
        } else {
            sources = []
        }
        guard !sources.isEmpty || node["srcset"] != nil || (node["sizes"] != nil && node["src"] != nil)
        else { return nil }
        fallback = node.imageSource
        srcset = node["srcset"] ?? ""
        sizes = node["sizes"]
    }

    struct Candidate {
        let url: String
        let density: Double
        let imageWidth: Int?
        var dimensions: LayoutEngine.ImageDimensions?

        func adjusted(_ image: DecodedImage) -> DecodedImage {
            guard density != 1 else { return image }
            let size = image.naturalSize
            let natural = CGSize(width: size.width / density, height: size.height / density)
            guard natural.width.isFinite, natural.height.isFinite else { return image }
            var adjusted = image
            adjusted.naturalSize = natural
            return adjusted
        }
    }

    func select(for viewport: LayoutViewport?, preferences: MediaPreferences, autoWidth: Double?)
        -> Candidate?
    {
        let scale = viewport?.scale ?? 1
        let size = viewport?.size ?? .zero
        func choose(_ set: String, sizes: String?, fallback: String?) -> Candidate? {
            let explicit = sourceSize(sizes, in: size, preferences: preferences, autoWidth: autoWidth)
            return candidate(
                in: set,
                fallback: fallback,
                width: explicit ?? size.width,
                scale: scale,
                imageWidth: explicit.flatMap { Int(exactly: ($0 * scale).rounded(.up)) }
            )
        }
        for source in sources where source.matches(width: size.width, preferences: preferences) {
            if var candidate = choose(source.srcset, sizes: source.sizes ?? sizes, fallback: nil) {
                if source.width != nil || source.height != nil {
                    candidate.dimensions = (source.width, source.height)
                }
                return candidate
            }
        }
        return choose(srcset, sizes: sizes, fallback: fallback)
    }

    private func candidate(
        in srcset: String,
        fallback: String?,
        width: Double,
        scale: Double,
        imageWidth: Int?
    ) -> Candidate? {
        var best: Candidate?
        var includeFallback = true
        // Prefer the least dense adequate candidate, otherwise the densest.
        // Equal densities retain their order in the source set.
        func consider(_ url: String, density: Double) {
            if let current = best?.density {
                if current >= scale {
                    guard density >= scale, density < current else { return }
                } else if density <= current {
                    return
                }
            }
            best = Candidate(url: url, density: density, imageWidth: imageWidth)
        }

        // HTML §4.8.4.3.10. Commas can be part of a URL (including data URLs).
        var input = srcset.asciiWhitespaceCollapsed[...]
        while !input.isEmpty {
            input = input.drop { $0 == " " || $0 == "," }
            var url = input.prefix { $0 != " " }
            input = input[url.endIndex...]
            if url.isEmpty { break }
            var descriptors: [Substring] = []
            if url.last == "," {
                while url.last == "," { url.removeLast() }
            } else {
                var inParens = false
                let raw = input.prefix { character in
                    if character == "(" { inParens = true }
                    if character == ")" { inParens = false }
                    return character != "," || inParens
                }
                input = input[raw.endIndex...]
                descriptors = raw.split(separator: " ")
            }
            guard let descriptor = Descriptor(descriptors) else { continue }
            switch descriptor {
            case .width(let pixels):
                includeFallback = false
                consider(String(url), density: width > 0 ? pixels / width : 1)
            case .density(let density):
                if density == 1 { includeFallback = false }
                consider(String(url), density: density)
            }
        }
        if includeFallback, let fallback { consider(fallback, density: 1) }
        return best
    }

    private enum Descriptor {
        case width(Double)
        case density(Double)

        init?(_ tokens: [Substring]) {
            var width: Double?
            var height: Double?
            for token in tokens {
                let raw = token.dropLast()
                guard let number = Double(raw), number.isFinite else { return nil }
                if token.last == "x" {
                    guard tokens.count == 1, number >= 0, raw.first != "+", raw.last != ".",
                        raw.allSatisfy({ "0123456789.eE+-".contains($0) })
                    else { return nil }
                    self = .density(number.magnitude)
                    return
                }
                guard number > 0, raw.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                switch token.last {
                case "w" where width == nil: width = number
                case "h" where height == nil: height = number
                default: return nil
                }
            }
            if let width {
                self = .width(width)
            } else if height != nil {
                return nil
            } else {
                self = .density(1)
            }
        }
    }

    // The default 100vw participates in candidate selection. Only a
    // matching sizes entry can supply a responsive image width hint.
    private func sourceSize(
        _ sizes: String?,
        in viewport: CGSize,
        preferences: MediaPreferences,
        autoWidth: Double?
    ) -> Double? {
        guard let sizes else { return nil }
        let lengths = CSSLength(fontSize: 16, viewport: viewport)
        for entry in splitTopLevel(sizes, separator: ",") {
            var parts = splitWhitespace(entry)
            if parts.count == 1, parts[0].asciiLowercased == "auto", let autoWidth {
                return autoWidth
            }
            guard let length = parts.popLast(), !length.contains("%"),
                let size = lengths.resolve(length, basis: viewport.width), size >= 0
            else { continue }
            if parts.isEmpty
                || MediaQuery(parts.joined(separator: " "), preferences: preferences)
                    .matches(viewportWidth: viewport.width)
            {
                return size
            }
        }
        return nil
    }
}
