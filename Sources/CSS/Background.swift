import Foundation
import Platform

let backgroundLonghands = [
    "background-image", "background-position-x", "background-position-y", "background-size",
    "background-repeat", "background-attachment", "background-origin", "background-clip",
    "background-color",
]

func background(_ value: String, make: (String, String) -> Declaration) -> [Declaration] {
    let keyword = value.lowercased()
    if CSSPropertyValue.cssWideKeywords.contains(keyword) {
        return backgroundLonghands.map { make($0, value) }
    }
    let sources = splitTopLevel(value, separator: ",")
    guard !sources.isEmpty, !keyword.hasSuffix(",") else { return [] }
    var layers: [BackgroundLayer] = []
    for (index, source) in sources.enumerated() {
        guard let layer = BackgroundLayer(source, permitsColor: index == sources.count - 1) else { return [] }
        layers.append(layer)
    }
    func values(_ keyPath: KeyPath<BackgroundLayer, String>) -> String {
        layers.map { $0[keyPath: keyPath] }.joined(separator: ", ")
    }
    return [
        make("background-image", values(\.image)),
        make("background-position-x", values(\.positionX)),
        make("background-position-y", values(\.positionY)),
        make("background-size", values(\.size)),
        make("background-repeat", values(\.repeatStyle)),
        make("background-attachment", values(\.attachment)),
        make("background-origin", values(\.origin)),
        make("background-clip", values(\.clip)),
        make("background-color", layers.last?.color ?? "transparent"),
    ]
}

let maskLonghands = [
    "mask-image", "-webkit-mask-position-x", "-webkit-mask-position-y", "mask-size",
    "mask-repeat", "mask-origin", "mask-clip", "mask-composite", "mask-mode",
]

/// The layers of an image mask share background positioning and repeat syntax.
func mask(_ value: String, make: (String, String) -> Declaration) -> [Declaration] {
    if CSSPropertyValue.cssWideKeywords.contains(value.lowercased()) {
        return maskLonghands.map { make($0, value) }
    }
    let sources = splitTopLevel(value, separator: ",")
    let layers = sources.compactMap { BackgroundLayer($0, permitsColor: false, mask: true) }
    guard !layers.isEmpty, layers.count == sources.count, !value.hasSuffix(",") else { return [] }
    func values(_ keyPath: KeyPath<BackgroundLayer, String>) -> String {
        layers.map { $0[keyPath: keyPath] }.joined(separator: ", ")
    }
    return [
        make("mask-image", values(\.image)),
        make("-webkit-mask-position-x", values(\.positionX)),
        make("-webkit-mask-position-y", values(\.positionY)),
        make("mask-size", values(\.size)),
        make("mask-repeat", values(\.repeatStyle)),
        make("mask-origin", values(\.origin)),
        make("mask-clip", values(\.clip)),
        make("mask-composite", values(\.composite)),
        make("mask-mode", values(\.mode)),
    ]
}

private struct BackgroundLayer {
    var image = "none"
    var positionX = "0%"
    var positionY = "0%"
    var size = "auto"
    var repeatStyle = "repeat"
    var attachment = "scroll"
    var origin = "padding-box"
    var clip = "border-box"
    var composite = "add"
    var mode = "match-source"
    var color: String?

    init?(_ source: String, permitsColor: Bool, mask: Bool = false) {
        if mask { origin = "border-box" }
        let sections = splitTopLevel(source, separator: "/")
        guard !source.isEmpty, !source.hasSuffix("/"), (1...2).contains(sections.count) else { return nil }
        var sawImage = false
        var sawAttachment = false
        var sawComposite = false
        var sawMode = false
        var clipOnly: String?
        var hasNoClip = false
        var repeatParts: [String] = []
        var boxes: [String] = []
        var positionParts: [String] = []
        var sizeParts: [String] = []

        for (section, text) in sections.enumerated() {
            for token in splitWhitespace(text) {
                let lower = token.lowercased()
                switch lower {
                case "scroll", "fixed", "local":
                    guard !mask, !sawAttachment else { return nil }
                    attachment = lower
                    sawAttachment = true
                case "repeat", "no-repeat", "space", "round", "repeat-x", "repeat-y":
                    repeatParts.append(lower)
                    guard isBackgroundRepeat(repeatParts) else { return nil }
                case "border-box", "padding-box", "content-box":
                    guard boxes.count < 2 else { return nil }
                    boxes.append(lower)
                case "fill-box", "stroke-box", "view-box":
                    guard mask, boxes.count < 2 else { return nil }
                    boxes.append(lower)
                case "no-clip":
                    guard mask, !hasNoClip else { return nil }
                    hasNoClip = true
                case "alpha", "luminance", "match-source":
                    guard mask, !sawMode else { return nil }
                    mode = lower
                    sawMode = true
                case "add", "subtract", "intersect", "exclude":
                    guard mask, !sawComposite else { return nil }
                    composite = lower
                    sawComposite = true
                case "text", "border-area":
                    guard !mask, clipOnly == nil else { return nil }
                    clipOnly = lower
                case _ where normalizedBackgroundImage(token) != nil:
                    guard !sawImage else { return nil }
                    image = token
                    sawImage = true
                case _ where isCSSColor(token):
                    guard permitsColor, color == nil else { return nil }
                    color = token
                case _ where section == 0:
                    guard positionParts.count < 4,
                        ["left", "right", "top", "bottom", "center"].contains(lower)
                            || isLengthOrPercentage(lower)
                    else { return nil }
                    positionParts.append(lower)
                default:
                    guard sizeParts.count < 2 else { return nil }
                    sizeParts.append(lower)
                }
            }
        }
        if sections.count == 2 {
            guard !positionParts.isEmpty, isBackgroundSize(sizeParts) else { return nil }
        }
        if !positionParts.isEmpty {
            guard let parsed = CSSPosition(positionParts, background: true) else { return nil }
            (positionX, positionY) = parsed.axisValues
        }
        if !sizeParts.isEmpty { size = sizeParts.joined(separator: " ") }
        if !repeatParts.isEmpty { repeatStyle = repeatParts.joined(separator: " ") }
        if let first = boxes.first {
            origin = first
            clip = boxes.count == 2 ? boxes[1] : first
        }
        if hasNoClip {
            guard boxes.count < 2 else { return nil }
            clip = "no-clip"
        }
        if let clipOnly {
            guard boxes.count < 2 else { return nil }
            clip = clipOnly
        }
    }
}

func normalizedLayerBoxes(_ input: String, for property: String) -> String? {
    let layers = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
    let mask = property.hasPrefix("mask-")
    var values: [String] = []
    for layer in layers {
        guard let keyword = cssUnescapeIdentifier(layer)?.asciiLowercased else { return nil }
        switch keyword {
        case "border-box", "padding-box", "content-box": break
        case "border-area", "text": guard property == "background-clip" else { return nil }
        case "fill-box", "stroke-box", "view-box": guard mask else { return nil }
        case "no-clip": guard property == "mask-clip" else { return nil }
        default: return nil
        }
        values.append(keyword)
    }
    return values.joined(separator: ", ")
}

func normalizedBackgroundImages(_ value: String) -> String? {
    guard !value.hasSuffix(",") else { return nil }
    var images: [String] = []
    for layer in splitTopLevel(value, separator: ",") {
        guard let image = normalizedBackgroundImage(layer) else { return nil }
        images.append(image)
    }
    return images.isEmpty ? nil : images.joined(separator: ", ")
}

func normalizedBackgroundImage(_ token: String) -> String? {
    if token.lowercased() == "none" { return "none" }
    guard let start = token.firstIndex(of: "(") else { return nil }
    switch token[..<start].lowercased() {
    case "url":
        return cssSerializedURL(token)
    case "image-set", "-webkit-image-set":
        return CSSImageSet.parse(token) != nil ? token : nil
    case "linear-gradient", "repeating-linear-gradient", "radial-gradient", "repeating-radial-gradient",
        "-webkit-linear-gradient", "-webkit-repeating-linear-gradient",
        "-webkit-radial-gradient", "-webkit-repeating-radial-gradient":
        guard token.last == ")" else { return nil }
        let name = token[..<start].lowercased()
        let body = String(token[token.index(after: start)..<token.index(before: token.endIndex)])
        return isValidGradient(
            body,
            radial: name.hasSuffix("radial-gradient"),
            legacy: name.hasPrefix("-webkit-")
        ) ? token : nil
    case "conic-gradient", "repeating-conic-gradient":
        guard token.last == ")" else { return nil }
        let body = String(token[token.index(after: start)..<token.index(before: token.endIndex)])
        return isValidConicGradient(body) ? token : nil
    case "image":
        return CSSImageFunction.parse(token) != nil ? token : nil
    case "cross-fade":
        return CSSCrossFade.parse(token) != nil ? token : nil
    case "element", "paint", "-webkit-gradient":
        return token.last == ")" ? token : nil
    default:
        return nil
    }
}

/// CSS Images 4 §2.3 `image( <image-tags>? [ <image-src>? , ]* [ <image-src> | <color> ] )`.
package struct CSSImageFunction: Equatable {
    package enum Source: Equatable {
        case url(String)
        case color(String)
    }

    package let sources: [Source]

    package static func parse(_ token: String) -> CSSImageFunction? {
        guard let body = extractFunctionBody(token, name: "image") else { return nil }
        var trimmed = body.trimmingASCIIWhitespace()
        guard !trimmed.isEmpty, !trimmed.hasSuffix(",") else { return nil }

        // Optional leading directionality tag (`ltr` or `rtl`).
        let firstTokens = splitTopLevelWhitespace(trimmed)
        if let first = firstTokens.first?.asciiLowercased, first == "ltr" || first == "rtl" {
            guard firstTokens.count >= 2 else { return nil }
            let afterTag = trimmed.dropFirst(firstTokens[0].count)
            trimmed = afterTag.trimmingASCIIWhitespace()
        }

        let parts = splitTopLevel(trimmed, separator: ",")
        guard !parts.isEmpty else { return nil }
        var sources: [Source] = []
        sources.reserveCapacity(parts.count)
        for (index, rawPart) in parts.enumerated() {
            let part = rawPart.trimmingASCIIWhitespace()
            guard !part.isEmpty else { return nil }
            let isLast = index == parts.count - 1
            if part.asciiLowercased.hasPrefix("url(") {
                guard let serialized = cssSerializedURL(part),
                    let parsed = parseURLFunction(serialized, from: serialized.startIndex)
                else { return nil }
                sources.append(.url(parsed.value))
            } else if part.first == "\"" || part.first == "'" {
                guard let parsed = quotedString(in: part, from: part.startIndex),
                    parsed.end == part.endIndex
                else { return nil }
                sources.append(.url(parsed.value))
            } else if isLast, parseColor(part, currentColor: SIMD4<Float>(0, 0, 0, 1)) != nil {
                sources.append(.color(part))
            } else {
                return nil
            }
        }
        return sources.isEmpty ? nil : CSSImageFunction(sources: sources)
    }
}

/// CSS Images 4 §2.4 `cross-fade( [ <percentage [0,100]>? && [ <image> | <color> ] ]# )`.
package struct CSSCrossFade: Equatable {
    package struct Item: Equatable {
        package let weight: Double?
        package let value: String
        package let isColor: Bool
    }

    package let items: [Item]

    package static func parse(_ token: String, depth: Int = 0) -> CSSCrossFade? {
        guard depth < 16, let body = extractFunctionBody(token, name: "cross-fade") else { return nil }
        let trimmed = body.trimmingASCIIWhitespace()
        guard !trimmed.isEmpty, !trimmed.hasSuffix(",") else { return nil }
        let parts = splitTopLevel(trimmed, separator: ",")
        guard !parts.isEmpty else { return nil }

        var items: [Item] = []
        items.reserveCapacity(parts.count)
        for rawPart in parts {
            let part = rawPart.trimmingASCIIWhitespace()
            guard !part.isEmpty else { return nil }
            let tokens = splitTopLevelWhitespace(part)
            guard !tokens.isEmpty, tokens.count <= 2 else { return nil }

            var weight: Double?
            var valueToken: String?
            if tokens.count == 2 {
                if let firstWeight = parseCrossFadePercentage(tokens[0]) {
                    weight = firstWeight
                    valueToken = tokens[1]
                } else if let secondWeight = parseCrossFadePercentage(tokens[1]) {
                    weight = secondWeight
                    valueToken = tokens[0]
                } else {
                    return nil
                }
            } else {
                valueToken = tokens[0]
            }
            guard let candidate = valueToken, !candidate.isEmpty, candidate.asciiLowercased != "none" else {
                return nil
            }
            if candidate.asciiLowercased.hasPrefix("cross-fade(") {
                guard parse(candidate, depth: depth + 1) != nil else { return nil }
                items.append(Item(weight: weight, value: candidate, isColor: false))
            } else if candidate.contains("("),
                !candidate.asciiLowercased.hasPrefix("rgb("),
                !candidate.asciiLowercased.hasPrefix("rgba("),
                !candidate.asciiLowercased.hasPrefix("hsl("),
                !candidate.asciiLowercased.hasPrefix("hsla("),
                !candidate.asciiLowercased.hasPrefix("hwb("),
                !candidate.asciiLowercased.hasPrefix("lab("),
                !candidate.asciiLowercased.hasPrefix("lch("),
                !candidate.asciiLowercased.hasPrefix("oklab("),
                !candidate.asciiLowercased.hasPrefix("oklch("),
                !candidate.asciiLowercased.hasPrefix("color("),
                !candidate.asciiLowercased.hasPrefix("color-mix("),
                !candidate.asciiLowercased.hasPrefix("light-dark(")
            {
                guard normalizedBackgroundImage(candidate) != nil else { return nil }
                items.append(Item(weight: weight, value: candidate, isColor: false))
            } else if parseColor(candidate, currentColor: SIMD4<Float>(0, 0, 0, 1)) != nil {
                items.append(Item(weight: weight, value: candidate, isColor: true))
            } else {
                return nil
            }
        }
        return items.isEmpty ? nil : CSSCrossFade(items: items)
    }

    /// Normalizes explicit and omitted percentage weights per CSS Images 4 §2.4.
    package func normalizedWeights() -> [Double] {
        var explicitSum = 0.0
        var missingCount = 0
        for item in items {
            if let weight = item.weight {
                explicitSum += weight
            } else {
                missingCount += 1
            }
        }
        if explicitSum > 1.0 {
            return items.map { ($0.weight ?? 0) / explicitSum }
        }
        let remainder = missingCount > 0 ? max(0, 1.0 - explicitSum) / Double(missingCount) : 0
        return items.map { $0.weight ?? remainder }
    }
}

private func parseCrossFadePercentage(_ token: String) -> Double? {
    guard token.hasSuffix("%"), let value = cssNumber(String(token.dropLast())),
        value.isFinite, value >= 0, value <= 100
    else { return nil }
    return value / 100.0
}

private func extractFunctionBody(_ token: String, name: String) -> String? {
    let trimmed = String(token.trimmingASCIIWhitespace())
    guard let open = trimmed.firstIndex(of: "("),
        String(trimmed[..<open]).asciiLowercased == name,
        let close = matchingParen(in: trimmed, from: open),
        trimmed.index(after: close) == trimmed.endIndex
    else { return nil }
    return String(trimmed[trimmed.index(after: open)..<close])
}

private func splitTopLevelWhitespace(_ text: String) -> [String] {
    var result: [String] = []
    var start: String.Index?
    var depth = 0
    var quote: Character?
    var index = text.startIndex
    while index < text.endIndex {
        let ch = text[index]
        if let q = quote {
            if ch == "\\" {
                index = text.index(after: index)
                if index < text.endIndex { index = text.index(after: index) }
                continue
            }
            if ch == q { quote = nil }
        } else if ch == "\"" || ch == "'" {
            if start == nil { start = index }
            quote = ch
        } else if ch == "(" {
            if start == nil { start = index }
            depth += 1
        } else if ch == ")" {
            if depth > 0 { depth -= 1 }
        } else if depth == 0 && (ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}") {
            if let s = start {
                result.append(String(text[s..<index]))
                start = nil
            }
        } else if start == nil {
            start = index
        }
        index = text.index(after: index)
    }
    if let s = start { result.append(String(text[s...])) }
    return result
}

/// Parsed prelude of a CSS `conic-gradient()` or `repeating-conic-gradient()`.
/// Grammar: `[ [ [ from <angle> ]? [ at <position> ]? ] || <color-interpolation-method> ]?`
package struct ConicGradientHeader {
    /// Start angle in turns (`0` = north / 12 o'clock, increasing clockwise).
    package let startAngle: Double
    package let position: CSSPosition?
    package let colorSpace: ColorMixSpace?

    /// Parses a comma-delimited gradient prelude if it starts with `from`, `at`, or `in`.
    /// Returns `.some(header)` for a valid header, `.none` when the text is a color stop
    /// (does not start with a prelude keyword), or throws nothing via the tuple flag.
    package static func parse(_ prelude: String) -> (
        header: ConicGradientHeader?, isHeader: Bool, valid: Bool
    ) {
        let words = splitWhitespace(prelude.lowercased())
        guard let first = words.first else { return (nil, false, false) }
        let hasPreludeKeyword = first == "from" || first == "at" || first == "in"
        let hasIn = words.contains("in")
        guard hasPreludeKeyword || hasIn else { return (nil, false, true) }

        // Per CSS Images 4 §3.3.1, `in <color-interpolation-method>` cannot split `from` and `at`.
        if let inIndex = words.firstIndex(of: "in"),
            let fromIndex = words.firstIndex(of: "from"),
            let atIndex = words.firstIndex(of: "at"),
            fromIndex < inIndex && inIndex < atIndex
        {
            return (nil, true, false)
        }

        let extracted = ColorMixSpace.extractFromGradientHeader(words)
        guard extracted.valid else { return (nil, true, false) }

        var startAngle = 0.0
        var position: CSSPosition?
        var rest = extracted.remaining[...]
        if rest.first == "from" {
            rest.removeFirst()
            guard let angleToken = rest.popFirst(),
                let degrees = cssRawAngle(angleToken)
            else { return (nil, true, false) }
            startAngle = degrees / 360.0
        }
        if rest.first == "at" {
            rest.removeFirst()
            guard !rest.isEmpty, let parsed = CSSPosition(Array(rest), background: true) else {
                return (nil, true, false)
            }
            position = parsed
            rest.removeAll()
        }
        guard rest.isEmpty else { return (nil, true, false) }
        return (
            ConicGradientHeader(startAngle: startAngle, position: position, colorSpace: extracted.space),
            true,
            true
        )
    }
}

/// Parses an `<angle-percentage>` stop offset for conic gradients into turns (`100%` = `360deg` = `1`).
package func conicStopOffset(_ token: String) -> Double? {
    let lower = token.trimmingASCIIWhitespace().asciiLowercased
    if lower.hasSuffix("%") {
        guard let value = cssNumber(String(lower.dropLast())) else { return nil }
        let turns = value / 100.0
        return turns.isFinite ? turns : nil
    }
    guard let degrees = cssRawAngle(lower) else { return nil }
    let turns = degrees / 360.0
    return turns.isFinite ? turns : nil
}

private func isValidGradient(_ body: String, radial: Bool, legacy: Bool) -> Bool {
    var parts = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)[...]
    guard let first = parts.first, !first.isEmpty else { return false }
    let words = splitWhitespace(first.asciiLowercased)
    if legacy && radial {
        // Prefixed radial syntax separates the center and the size with a comma.
        if CSSPosition(words, background: true) != nil { parts.removeFirst() }
        if let size = parts.first, isRadialGradientHeader(splitWhitespace(size.asciiLowercased), legacy: true)
        {
            parts.removeFirst()
        }
    } else {
        let header = ColorMixSpace.extractFromGradientHeader(words)
        guard header.valid else { return false }
        let rest = header.remaining
        if let start = rest.first {
            if radial {
                if isRadialGradientHeader(rest, legacy: false) { parts.removeFirst() }
            } else if rest.count == 1 && cssAngle(start) != nil {
                parts.removeFirst()
            } else if legacy || start == "to" {
                let sides = rest.dropFirst(legacy ? 0 : 1)
                let x = sides.filter { $0 == "left" || $0 == "right" }.count
                let y = sides.filter { $0 == "top" || $0 == "bottom" }.count
                if !sides.isEmpty, x <= 1, y <= 1, x + y == sides.count { parts.removeFirst() }
            }
        } else if header.space != nil {
            parts.removeFirst()
        }
    }
    return validGradientStops(parts, minimum: 1) { isLengthOrPercentage($0) }
}

private func isRadialGradientHeader(_ words: [String], legacy: Bool) -> Bool {
    guard !words.isEmpty else { return false }
    var sizes = words[...]
    if !legacy, let at = words.firstIndex(of: "at") {
        guard at + 1 < words.count, CSSPosition(Array(words[(at + 1)...]), background: true) != nil
        else { return false }
        sizes = words[..<at]
    }
    let shape = sizes.first { $0 == "circle" || $0 == "ellipse" }
    var dimensions = Array(sizes)
    if let shape, let index = dimensions.firstIndex(of: shape) { dimensions.remove(at: index) }
    if dimensions.isEmpty { return true }
    if dimensions.count == 1 {
        let size = dimensions[0]
        if ["closest-side", "farthest-side", "closest-corner", "farthest-corner"].contains(size) {
            return true
        }
        if legacy && (size == "contain" || size == "cover") { return true }
        return shape != "ellipse" && !size.hasSuffix("%") && isLengthOrPercentage(size, allowNegative: false)
    }
    return dimensions.count == 2 && shape != "circle"
        && dimensions.allSatisfy { isLengthOrPercentage($0, allowNegative: false) }
}

private func isValidConicGradient(_ body: String) -> Bool {
    guard !body.trimmingASCIIWhitespace().hasSuffix(",") else { return false }
    var parts = splitTopLevel(body, separator: ",")
    guard !parts.isEmpty else { return false }
    let parsedHeader = ConicGradientHeader.parse(parts[0])
    guard parsedHeader.valid else { return false }
    if parsedHeader.isHeader {
        parts.removeFirst()
    }
    return validGradientStops(parts[...], minimum: 2) { conicStopOffset($0) != nil }
}

private func validGradientStops(_ parts: ArraySlice<String>, minimum: Int, isOffset: (String) -> Bool) -> Bool
{
    var stopCount = 0
    var previousWasHint = false
    for part in parts {
        let tokens = splitWhitespace(part)
        guard let first = tokens.first else { return false }
        if isCSSColor(first) {
            guard tokens.count <= 3,
                tokens.dropFirst().allSatisfy(isOffset)
            else { return false }
            stopCount += 1
            previousWasHint = false
        } else if tokens.count == 1, stopCount > 0, !previousWasHint, isOffset(first) {
            previousWasHint = true
        } else {
            return false
        }
    }
    return stopCount >= minimum && !previousWasHint
}

func normalizedMaskLayers(_ input: String, for property: String) -> String? {
    let layers = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
    var values: [String] = []
    for layer in layers {
        let words = splitWhitespace(layer.asciiLowercased)
        guard let first = words.first else { return nil }
        switch property {
        case "mask-composite":
            guard words.count == 1, ["add", "subtract", "intersect", "exclude"].contains(first) else {
                return nil
            }
        case "mask-mode":
            guard words.count == 1, ["alpha", "luminance", "match-source"].contains(first) else { return nil }
        case "mask-repeat", "-webkit-mask-repeat":
            guard isBackgroundRepeat(words) else { return nil }
        case "mask-size", "-webkit-mask-size":
            guard isBackgroundSize(words) else { return nil }
        default: return nil
        }
        values.append(words.joined(separator: " "))
    }
    return values.joined(separator: ", ")
}

private func isBackgroundRepeat(_ words: [String]) -> Bool {
    if words.count == 1 && (words[0] == "repeat-x" || words[0] == "repeat-y") { return true }
    return (1...2).contains(words.count)
        && words.allSatisfy { ["repeat", "no-repeat", "space", "round"].contains($0) }
}

private func isBackgroundSize(_ words: [String]) -> Bool {
    if words.count == 1 && (words[0] == "contain" || words[0] == "cover") { return true }
    return (1...2).contains(words.count)
        && words.allSatisfy { $0 == "auto" || isLengthOrPercentage($0, allowNegative: false) }
}
