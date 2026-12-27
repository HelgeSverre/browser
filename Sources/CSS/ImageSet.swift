import Foundation

/// A single candidate option inside CSS `image-set()` / `-webkit-image-set()` (CSS Images 4 §2.2).
package struct CSSImageSetCandidate: Equatable, Sendable {
    package enum Source: Equatable, Sendable {
        case url(String)
        case gradient(String)
    }

    package let source: Source
    /// Resolution in `dppx` (equivalent to `x`). Defaults to `1.0` when omitted.
    package let resolution: Double
    /// Lowercased MIME type from `type("...")`, if provided.
    package let mimeType: String?

    package var isSupportedType: Bool {
        guard let mimeType else { return true }
        return CSSImageSet.supportedMIMETypes.contains(mimeType)
    }
}

/// Parser and candidate selector for CSS Images 4 `image-set()` / `-webkit-image-set()`.
package enum CSSImageSet {
    static let supportedMIMETypes: Set<String> = [
        "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml",
        "image/avif", "image/bmp", "image/x-icon", "image/vnd.microsoft.icon",
        "image/tiff", "image/heic", "image/heif",
    ]

    private static let gradientFunctions: Set<String> = [
        "linear-gradient", "radial-gradient", "conic-gradient",
        "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient",
        "-webkit-linear-gradient", "-webkit-repeating-linear-gradient",
        "-webkit-radial-gradient", "-webkit-repeating-radial-gradient",
        "-webkit-gradient",
    ]

    package static func isImageSetFunction(_ source: String) -> Bool {
        let trimmed = source.trimmingCharacters(in: .cssWhitespace)
        guard let open = trimmed.firstIndex(of: "("),
            trimmed.last == ")",
            matchingParen(in: trimmed, from: open) == trimmed.index(before: trimmed.endIndex)
        else { return false }
        let name = String(trimmed[..<open]).asciiLowercased
        return name == "image-set" || name == "-webkit-image-set"
    }

    package static func parse(_ source: String) -> [CSSImageSetCandidate]? {
        let trimmed = source.trimmingCharacters(in: .cssWhitespace)
        guard isImageSetFunction(trimmed),
            let open = trimmed.firstIndex(of: "(")
        else { return nil }
        let body = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        let parts = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
        guard !parts.isEmpty else { return nil }
        var candidates: [CSSImageSetCandidate] = []
        candidates.reserveCapacity(parts.count)
        for part in parts {
            guard let candidate = parseCandidate(part) else { return nil }
            candidates.append(candidate)
        }
        return candidates
    }

    /// Selects the best supported candidate for the given device scale factor (`dppx`).
    /// Picks the smallest candidate with `resolution >= scale`, or the highest available otherwise.
    package static func select(
        from candidates: [CSSImageSetCandidate],
        scale: Double
    ) -> CSSImageSetCandidate? {
        let supported = candidates.filter(\.isSupportedType)
        guard !supported.isEmpty else { return nil }
        let target = max(0.001, scale)
        var bestAbove: CSSImageSetCandidate?
        var highest: CSSImageSetCandidate = supported[0]
        for candidate in supported {
            if candidate.resolution >= target {
                if bestAbove == nil || candidate.resolution < bestAbove!.resolution {
                    bestAbove = candidate
                }
            }
            if candidate.resolution > highest.resolution {
                highest = candidate
            }
        }
        return bestAbove ?? highest
    }

    private static func parseCandidate(_ raw: String) -> CSSImageSetCandidate? {
        let tokens = CSSComponentScanner.splitWhitespace(raw)
        guard let first = tokens.first else { return nil }
        guard let source = parseCandidateSource(first) else { return nil }

        var resolution: Double?
        var mimeType: String?
        for token in tokens.dropFirst() {
            if let type = parseTypeFunction(token) {
                guard mimeType == nil else { return nil }
                mimeType = type
            } else if let dppx = parseResolution(token) {
                guard resolution == nil else { return nil }
                resolution = dppx
            } else {
                return nil
            }
        }
        return CSSImageSetCandidate(source: source, resolution: resolution ?? 1.0, mimeType: mimeType)
    }

    private static func parseCandidateSource(_ token: String) -> CSSImageSetCandidate.Source? {
        if token.first == "\"" || token.first == "'" {
            guard let string = quotedString(in: token, from: token.startIndex),
                string.end == token.endIndex
            else { return nil }
            return .url(string.value)
        }
        if let url = parseURLFunction(token, from: token.startIndex), url.end == token.endIndex {
            return .url(url.value)
        }
        guard let open = token.firstIndex(of: "("),
            token.last == ")",
            matchingParen(in: token, from: open) == token.index(before: token.endIndex)
        else { return nil }
        let name = String(token[..<open]).asciiLowercased
        guard gradientFunctions.contains(name) else { return nil }
        return .gradient(token)
    }

    private static func parseTypeFunction(_ token: String) -> String? {
        let lower = token.asciiLowercased
        guard lower.hasPrefix("type("),
            token.last == ")",
            let open = token.firstIndex(of: "("),
            matchingParen(in: token, from: open) == token.index(before: token.endIndex)
        else { return nil }
        let inner = String(token[token.index(after: open)..<token.index(before: token.endIndex)])
            .trimmingCharacters(in: .cssWhitespace)
        guard inner.first == "\"" || inner.first == "'",
            let string = quotedString(in: inner, from: inner.startIndex),
            string.end == inner.endIndex,
            !string.value.isEmpty
        else { return nil }
        return string.value.asciiLowercased
    }

    private static func parseResolution(_ token: String) -> Double? {
        let lower = token.asciiLowercased
        let factor: Double
        let numberPart: Substring
        if lower.hasSuffix("dppx") {
            factor = 1
            numberPart = lower.dropLast(4)
        } else if lower.hasSuffix("dpcm") {
            factor = 2.54 / 96.0
            numberPart = lower.dropLast(4)
        } else if lower.hasSuffix("dpi") {
            factor = 1.0 / 96.0
            numberPart = lower.dropLast(3)
        } else if lower.hasSuffix("x") {
            factor = 1
            numberPart = lower.dropLast(1)
        } else {
            return nil
        }
        guard let value = cssNumber(String(numberPart)), value.isFinite, value > 0 else { return nil }
        return value * factor
    }
}
