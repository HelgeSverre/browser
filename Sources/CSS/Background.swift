import Foundation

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
    "mask-repeat", "mask-origin", "mask-clip",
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
    var color: String?

    init?(_ source: String, permitsColor: Bool, mask: Bool = false) {
        if mask { origin = "border-box" }
        let sections = splitTopLevel(source, separator: "/")
        guard !source.isEmpty, !source.hasSuffix("/"), (1...2).contains(sections.count) else { return nil }
        var sawImage = false
        var sawAttachment = false
        var clipsToText = false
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
                    let directional = ["repeat-x", "repeat-y"]
                    guard
                        repeatParts.isEmpty
                            || (repeatParts.count == 1
                                && !directional.contains(lower) && !directional.contains(repeatParts[0]))
                    else { return nil }
                    repeatParts.append(lower)
                case "border-box", "padding-box", "content-box":
                    guard boxes.count < 2 else { return nil }
                    boxes.append(lower)
                case "text":
                    guard !mask, !clipsToText else { return nil }
                    clipsToText = true
                case _ where normalizedBackgroundImage(token) != nil:
                    guard !sawImage else { return nil }
                    image = token
                    sawImage = true
                case _ where isColorToken(lower):
                    guard permitsColor, color == nil else { return nil }
                    color = token
                case _ where section == 0:
                    guard positionParts.count < 4,
                        ["left", "right", "top", "bottom", "center"].contains(lower)
                            || isLengthOrPercentage(lower)
                    else { return nil }
                    positionParts.append(lower)
                default:
                    guard sizeParts.count < 2, isBackgroundSizeToken(lower) else { return nil }
                    sizeParts.append(lower)
                }
            }
        }
        if sections.count == 2 {
            guard !positionParts.isEmpty, !sizeParts.isEmpty,
                sizeParts.count == 1 || !sizeParts.contains(where: { $0 == "cover" || $0 == "contain" })
            else { return nil }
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
        if clipsToText {
            guard boxes.count < 2 else { return nil }
            clip = "text"
        }
    }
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
    case "linear-gradient", "repeating-linear-gradient",
        "radial-gradient", "repeating-radial-gradient":
        guard token.last == ")" else { return nil }
        let body = String(token[token.index(after: start)..<token.index(before: token.endIndex)])
        if let first = splitTopLevel(body, separator: ",").first {
            let words = splitWhitespace(first.lowercased())
            if !ColorMixSpace.extractFromGradientHeader(words).valid { return nil }
        }
        return token
    case "conic-gradient", "repeating-conic-gradient":
        guard token.last == ")" else { return nil }
        let body = String(token[token.index(after: start)..<token.index(before: token.endIndex)])
        return isValidConicGradient(body) ? token : nil
    case "image", "cross-fade", "element", "paint",
        "-webkit-linear-gradient", "-webkit-repeating-linear-gradient",
        "-webkit-radial-gradient", "-webkit-repeating-radial-gradient",
        "-webkit-gradient":
        return token.last == ")" ? token : nil
    default:
        return nil
    }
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

private func isValidConicGradient(_ body: String) -> Bool {
    guard !body.trimmingASCIIWhitespace().hasSuffix(",") else { return false }
    var parts = splitTopLevel(body, separator: ",")
    guard !parts.isEmpty else { return false }
    let parsedHeader = ConicGradientHeader.parse(parts[0])
    guard parsedHeader.valid else { return false }
    if parsedHeader.isHeader {
        parts.removeFirst()
    }
    var stopCount = 0
    var previousWasHint = false
    for part in parts {
        let tokens = splitWhitespace(part)
        guard let first = tokens.first else { return false }
        let lowerFirst = first.lowercased()
        if isColorToken(lowerFirst) {
            guard tokens.count <= 3,
                tokens.dropFirst().allSatisfy({ conicStopOffset($0) != nil })
            else { return false }
            stopCount += 1
            previousWasHint = false
        } else if tokens.count == 1, stopCount > 0, !previousWasHint, conicStopOffset(first) != nil {
            previousWasHint = true
        } else {
            return false
        }
    }
    return stopCount >= 2 && !previousWasHint
}

private func isBackgroundSizeToken(_ token: String) -> Bool {
    ["auto", "cover", "contain"].contains(token) || (!token.hasPrefix("-") && isLengthOrPercentage(token))
}

private func isColorToken(_ token: String) -> Bool {
    if token.hasPrefix("#") {
        return [4, 5, 7, 9].contains(token.count) && token.dropFirst().allSatisfy(\.isHexDigit)
    }
    if let start = token.firstIndex(of: "("), token.last == ")" {
        switch token[..<start] {
        case "rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color", "color-mix",
            "contrast-color", "light-dark":
            return isCSSColor(token)
        default:
            return false
        }
    }
    return token == "transparent" || token == "currentcolor" || CSSNamedColors.rgb[token] != nil
}
