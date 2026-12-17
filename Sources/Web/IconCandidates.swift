import CSS
import DOM
import Foundation
import Networking

/// HTML §4.6.8.9. Collect the most suitable icons without starting any requests.
struct IconCandidates: Equatable {
    private static let maximumAttempts = 4
    private let links: [Link]
    private let documentURL: URL
    private let baseURL: URL

    private struct Link: Equatable {
        let href: String?
        let type: String?
        let sizes: String?
        let media: String?

        init?(_ node: Node) {
            guard node.tag == "link", node.namespace == .html, let rel = node["rel"],
                classTokens(rel.asciiLowercased).contains("icon")
            else { return nil }
            href = node["href"]
            type = node["type"]
            sizes = node["sizes"]
            media = node["media"]
        }
    }

    init(in elements: [Node], documentURL: URL, baseURL: URL) {
        self.documentURL = documentURL
        self.baseURL = baseURL
        links = elements.compactMap(Link.init)
    }

    var dependsOnWidth: Bool { links.contains { $0.media != nil } }

    func urls(
        viewportWidth: Double,
        targetPixels: Int,
        policy: ResourceRequestPolicy,
        allowFallback: Bool
    ) -> [URL] {
        var candidates: [(url: URL, rank: Rank)] = []
        for link in links.reversed() {
            guard let href = link.href, href.utf8.contains(where: { $0 > 32 }),
                Self.supports(link.type)
            else { continue }
            if let media = link.media, !media.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !MediaQuery(media).matches(viewportWidth: viewportWidth)
            {
                continue
            }

            // Insert after equally good links, which came later in tree order.
            let rank = Rank(sizes: link.sizes, target: targetPixels)
            let index = candidates.firstIndex { $0.rank > rank } ?? candidates.count
            guard index < Self.maximumAttempts, let url = Self.requestURL(href, relativeTo: baseURL),
                policy.allows(url)
            else { continue }

            if let previous = candidates.firstIndex(where: { $0.url == url }) {
                guard previous >= index else { continue }
                candidates.remove(at: previous)
            }
            candidates.insert((url, rank), at: index)
            if candidates.count > Self.maximumAttempts { candidates.removeLast() }
        }
        if links.isEmpty, allowFallback, let origin = HTTPOrigin(documentURL),
            let fallback = URL(string: origin.serialized + "/favicon.ico"), policy.allows(fallback)
        {
            return [fallback]
        }
        return candidates.map(\.url)
    }

    // A fragment changes neither the fetched bytes nor the static icon decoder's output.
    private static func requestURL(_ href: String, relativeTo base: URL) -> URL? {
        guard let target = URLRecord.resolve(href, relativeTo: base) else { return nil }
        guard target.fragment != nil else { return target }
        return URL(string: String(target.absoluteString.prefix { $0 != "#" }))
    }

    private static func supports(_ type: String?) -> Bool {
        guard let type else { return true }
        let essence = type.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
        switch essence.asciiLowercased {
        case "", "image/png", "image/x-png", "image/apng", "image/x-icon", "image/vnd.microsoft.icon",
            "image/ico", "image/icon", "image/jpeg", "image/jpg", "image/gif", "image/webp", "image/bmp",
            "image/x-ms-bmp", "image/tiff", "image/heic", "image/heif", "image/avif", "image/svg+xml":
            return true
        default:
            return false
        }
    }

    // Prefer a square source, then the smallest size that avoids upscaling.
    enum Rank: Comparable {
        case square(Size)
        case rectangular(Size)
        case unspecified

        enum Size: Comparable {
            case sufficient(Int)
            case undersized(shortfall: Int)
        }

        init(width: Int, height: Int, target: Int) {
            let side = max(width, height)
            let size: Size = side >= target ? .sufficient(side) : .undersized(shortfall: target - side)
            self = width == height ? .square(size) : .rectangular(size)
        }

        init(sizes: String?, target: Int) {
            self = .unspecified
            guard let sizes else { return }
            for token in classTokens(sizes.asciiLowercased) {
                if token == "any" {
                    self = .square(.sufficient(target))
                    return
                }
                let parts = token.split(separator: "x", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, let width = Self.dimension(parts[0]),
                    let height = Self.dimension(parts[1])
                else { continue }
                self = min(self, Self(width: width, height: height, target: target))
            }
        }

        private static func dimension(_ text: Substring) -> Int? {
            guard text.first != "0", text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }
    }
}
