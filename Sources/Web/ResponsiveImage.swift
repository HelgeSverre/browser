import CSS
import DOM
import Foundation
import Graphics
import Layout

/// A source set is chosen per element, even when several elements share
/// the same fallback URL. Keep the DOM attributes and decoded image intact.
struct ResponsiveImage: Hashable {
    let fallback: String?
    let srcset: String
    let sizes: String?
    let nodeWidth: String?

    init?(_ node: Node) {
        guard node.tag == "img", node.namespace == .html, let sources = node["srcset"] else { return nil }
        fallback = node.imageSource
        srcset = sources
        sizes = node["sizes"]
        nodeWidth = node["width"]
    }

    struct Candidate {
        let url: String
        let density: Double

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

    func select(
        for viewport: LayoutViewport?,
        style: [String: String] = [:]
    ) -> Candidate? {
        let scale = viewport?.scale ?? 1
        let width = sourceSize(in: viewport?.size ?? .zero, style: style)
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
            best = Candidate(url: url, density: density)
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

    private func sourceSize(in viewport: CGSize, style: [String: String]) -> Double {
        let lengths = CSSLength(fontSize: 16, viewport: viewport)

        func edge(_ prefix: String) -> Double {
            var resolved = ["left", "right"].compactMap { side -> Double? in
                let specific =
                    prefix == "border"
                    ? style["\(prefix)-\(side)-width"]
                    : style["\(prefix)-\(side)"]
                guard let value = specific ?? (prefix == "border" ? style["border-width"] : nil)
                else { return nil }
                return lengths.resolve(value, basis: viewport.width)
            }
            if resolved.isEmpty, let shorthand = style[prefix],
                let value = lengths.resolve(shorthand, basis: viewport.width)
            {
                resolved = [value, value]
            }
            return resolved.reduce(0, +)
        }

        let padding = edge("padding")
        let border = edge("border")
        let extra = padding + border
        let borderBox = style["box-sizing"] == "border-box"

        for entry in splitTopLevel(sizes ?? "", separator: ",") {
            var parts = splitWhitespace(entry)
            guard let length = parts.popLast(), !length.contains("%"),
                let size = lengths.resolve(length, basis: viewport.width), size >= 0
            else { continue }
            if parts.isEmpty
                || MediaQuery(parts.joined(separator: " ")).matches(viewportWidth: viewport.width)
            {
                return size
            }
        }

        if let width = style["width"],
            width != "auto",
            let resolved = lengths.resolve(width, basis: viewport.width),
            resolved.isFinite
        {
            return max(0, borderBox ? resolved - extra : resolved)
        }
        if let hint = nodeWidth, let resolved = Double(hint), resolved.isFinite, resolved >= 0 {
            return max(0, resolved - extra)
        }

        return viewport.width
    }
}
