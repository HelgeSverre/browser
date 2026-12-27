import Foundation

/// The grammars of the properties that decorate and shape lines of text.
extension CSSPropertyValue {
    /// A canonical spelling of a valid value, or nil for an invalid one.
    static func normalizedText(_ input: String, for name: String) -> String? {
        let tokens = splitWhitespace(input).map(\.asciiLowercased)
        switch name {
        case "text-decoration":
            return textDecoration(input) == nil ? nil : input
        case "text-emphasis":
            return textEmphasis(input) == nil ? nil : input
        case "text-emphasis-style":
            if tokens == ["none"] { return "none" }
            if let first = input.first, first == "\"" || first == "'" {
                guard let string = quotedString(in: input, from: input.startIndex),
                    string.end == input.endIndex
                else { return nil }
                return serializedCSSString(string.value)
            }
            var fill: String?
            var shape: String?
            guard (1...2).contains(tokens.count) else { return nil }
            for token in tokens {
                if fill == nil, emphasisFills.contains(token) {
                    fill = token
                } else if shape == nil, emphasisShapes.contains(token) {
                    shape = token
                } else {
                    return nil
                }
            }
            return "\(fill ?? "filled") \(shape ?? "circle")"
        case "text-emphasis-position":
            var vertical: String?
            var horizontal: String?
            guard (1...2).contains(tokens.count) else { return nil }
            for token in tokens {
                if vertical == nil, token == "over" || token == "under" {
                    vertical = token
                } else if horizontal == nil, token == "right" || token == "left" {
                    horizontal = token
                } else {
                    return nil
                }
            }
            guard let vertical else { return nil }
            return "\(vertical) \(horizontal ?? "right")"
        case "text-emphasis-skip":
            if tokens == ["none"] { return "none" }
            guard !tokens.isEmpty, Set(tokens).count == tokens.count,
                tokens.allSatisfy(emphasisSkipValues.contains)
            else { return nil }
            return emphasisSkipValues.filter(tokens.contains).joined(separator: " ")
        case "text-decoration-line":
            if tokens == ["none"] { return "none" }
            guard !tokens.isEmpty, Set(tokens).count == tokens.count,
                tokens.allSatisfy(decorationLines.contains)
            else { return nil }
            return decorationLines.filter(tokens.contains).joined(separator: " ")
        case "text-decoration-style":
            return keyword(input, in: decorationStyles)
        case "text-decoration-thickness":
            return keyword(input, in: ["auto", "from-font"]) ?? (isLengthOrPercentage(input) ? input : nil)
        case "text-decoration-skip-ink":
            return keyword(input, in: ["auto", "none", "all"])
        case "text-align":
            return keyword(input, in: alignments.union(["match-parent"]))
                ?? keyword(input, in: ["-webkit-left", "-webkit-right", "-webkit-center"])
        case "text-align-last":
            return keyword(input, in: alignments.union(["auto"]))
        case "text-justify":
            // CSS Text 3 §6.4: `distribute` is a legacy name for `inter-character`.
            if tokens == ["distribute"] { return "inter-character" }
            return keyword(input, in: ["auto", "none", "inter-word", "inter-character"])
        case "text-transform":
            return normalizedTextTransform(tokens)
        case "text-box":
            return textBox(input) == nil ? nil : input
        case "text-box-trim":
            return keyword(input, in: ["none", "trim-start", "trim-end", "trim-both"])
        case "text-box-edge":
            return textBoxEdge(tokens)
        case "-webkit-line-clamp":
            return tokens == ["none"] ? "none" : positiveInteger(input)
        case "-webkit-box-orient":
            return keyword(input, in: ["horizontal", "vertical", "inline-axis", "block-axis"])
        case "-webkit-box-pack":
            return keyword(input, in: ["start", "center", "end", "justify"])
        case "-webkit-box-align":
            return keyword(input, in: ["stretch", "start", "center", "end", "baseline"])
        case "-webkit-box-flex":
            return normalized(input, for: "flex-grow")
        case "-webkit-box-ordinal-group":
            return positiveInteger(input)
        case "text-indent":
            let keywords = ["hanging", "each-line"].filter(tokens.contains)
            let lengths = splitWhitespace(input).filter { !keywords.contains($0.asciiLowercased) }
            guard lengths.count == 1, tokens.count == keywords.count + 1,
                let length = lengthOrPercentage(lengths[0])
            else { return nil }
            return ([length] + keywords).joined(separator: " ")
        default:
            return input
        }
    }

    private static func positiveInteger(_ input: String) -> String? {
        guard let value = normalized(input, for: "order"), value != "0", !value.hasPrefix("-") else {
            return nil
        }
        return value
    }

    /// CSS Text 3 §2.1: `none | [capitalize | uppercase | lowercase] || full-width || full-size-kana`.
    private static func normalizedTextTransform(_ tokens: [String]) -> String? {
        guard !tokens.isEmpty else { return nil }
        if tokens == ["none"] { return "none" }
        var caseTransform: String?
        var hasFullWidth = false
        var hasFullSizeKana = false
        for token in tokens {
            switch token {
            case "capitalize", "uppercase", "lowercase":
                guard caseTransform == nil else { return nil }
                caseTransform = token
            case "full-width":
                guard !hasFullWidth else { return nil }
                hasFullWidth = true
            case "full-size-kana":
                guard !hasFullSizeKana else { return nil }
                hasFullSizeKana = true
            default:
                return nil
            }
        }
        var result: [String] = []
        if let caseTransform { result.append(caseTransform) }
        if hasFullWidth { result.append("full-width") }
        if hasFullSizeKana { result.append("full-size-kana") }
        return result.isEmpty ? nil : result.joined(separator: " ")
    }

    private static func lengthOrPercentage(_ input: String) -> String? {
        guard isLengthOrPercentage(input) else { return nil }
        guard let value = primitive(input) else { return input }
        return serialize(value.number) + (value.number == 0 && value.unit.isEmpty ? "px" : value.unit)
    }

    private static let textBoxTrimKeywords: Set<String> = ["none", "trim-start", "trim-end", "trim-both"]
    private static let textBoxOverEdges: Set<String> = [
        "text", "cap", "ex", "ideographic", "ideographic-ink",
    ]
    private static let textBoxUnderEdges: Set<String> = [
        "text", "alphabetic", "ideographic", "ideographic-ink",
    ]

    /// CSS Inline 3 §3.2. Normalizes `auto` or `[over] [under]?`.
    private static func textBoxEdge(_ tokens: [String]) -> String? {
        if tokens == ["auto"] { return "auto" }
        guard (1...2).contains(tokens.count), textBoxOverEdges.contains(tokens[0]) else { return nil }
        let over = tokens[0]
        if tokens.count == 1 {
            return (over == "cap" || over == "ex") ? "\(over) alphabetic" : over
        }
        let under = tokens[1]
        guard textBoxUnderEdges.contains(under) else { return nil }
        return over == under ? over : "\(over) \(under)"
    }

    /// CSS Inline 3 §3.1. Expands `normal | <'text-box-trim'> || <'text-box-edge'>`.
    static func textBox(_ input: String) -> [(name: String, value: String)]? {
        let tokens = splitWhitespace(input).map(\.asciiLowercased)
        guard !tokens.isEmpty else { return nil }
        if tokens == ["normal"] {
            return [("text-box-trim", "none"), ("text-box-edge", "auto")]
        }
        var trim: String?
        var edge: String?
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if textBoxTrimKeywords.contains(token) {
                guard trim == nil else { return nil }
                trim = token
                index += 1
            } else {
                guard edge == nil else { return nil }
                if index + 1 < tokens.count, !textBoxTrimKeywords.contains(tokens[index + 1]) {
                    guard let normalized = textBoxEdge([token, tokens[index + 1]]) else { return nil }
                    edge = normalized
                    index += 2
                } else {
                    guard let normalized = textBoxEdge([token]) else { return nil }
                    edge = normalized
                    index += 1
                }
            }
        }
        let resolvedTrim = trim ?? "trim-both"
        let resolvedEdge = edge ?? "auto"
        return [("text-box-trim", resolvedTrim), ("text-box-edge", resolvedEdge)]
    }

    private static let alignments: Set<String> = ["start", "end", "left", "right", "center", "justify"]

    private static let decorationLines = ["underline", "overline", "line-through", "blink"]
    private static let decorationStyles: Set<String> = ["solid", "double", "dotted", "dashed", "wavy"]
    private static let emphasisFills: Set<String> = ["filled", "open"]
    private static let emphasisShapes: Set<String> = ["dot", "circle", "double-circle", "triangle", "sesame"]

    /// CSS Text Decoration 4 §3.3. Resets `text-emphasis-style` and `text-emphasis-color`,
    /// leaving `text-emphasis-position` untouched.
    static func textEmphasis(_ input: String) -> [(name: String, value: String)]? {
        guard let tokens = emphasisTokens(in: input), !tokens.isEmpty else { return nil }
        var styleTokens: [String] = []
        var hasStringOrNone = false
        var color: String?
        for token in tokens {
            let lower = token.asciiLowercased
            if lower == "none" {
                guard styleTokens.isEmpty, !hasStringOrNone else { return nil }
                styleTokens.append(lower)
                hasStringOrNone = true
            } else if let first = token.first, first == "\"" || first == "'" {
                guard styleTokens.isEmpty, !hasStringOrNone,
                    normalizedText(token, for: "text-emphasis-style") != nil
                else { return nil }
                styleTokens.append(token)
                hasStringOrNone = true
            } else if emphasisFills.contains(lower) || emphasisShapes.contains(lower) {
                guard !hasStringOrNone else { return nil }
                styleTokens.append(token)
            } else if color == nil, normalized(token, for: "color") != nil {
                color = token
            } else {
                return nil
            }
        }
        var style: String?
        if !styleTokens.isEmpty {
            guard
                let normalized = normalizedText(
                    styleTokens.joined(separator: " "),
                    for: "text-emphasis-style"
                )
            else { return nil }
            style = normalized
        }
        return zip(textEmphasisLonghands, [style, color]).map { ($0, $1 ?? "initial") }
    }

    private static func emphasisTokens(in input: String) -> [String]? {
        var tokens: [String] = []
        var index = input.startIndex
        while index < input.endIndex {
            while index < input.endIndex, isCSSWhitespace(input[index]) {
                index = input.index(after: index)
            }
            guard index < input.endIndex else { break }
            let start = index
            let ch = input[index]
            if ch == "\"" || ch == "'" {
                guard let string = quotedString(in: input, from: index) else { return nil }
                tokens.append(String(input[start..<string.end]))
                index = string.end
            } else {
                var depth = 0
                while index < input.endIndex {
                    let current = input[index]
                    if current == "(" {
                        depth += 1
                    } else if current == ")" {
                        guard depth > 0 else { return nil }
                        depth -= 1
                    } else if depth == 0, isCSSWhitespace(current) {
                        break
                    }
                    index = input.index(after: index)
                }
                guard depth == 0 else { return nil }
                tokens.append(String(input[start..<index]))
            }
        }
        return tokens
    }

    /// CSS Text Decoration 4 §2.6. An omitted component resets to its initial value.
    static func textDecoration(_ input: String) -> [(name: String, value: String)]? {
        var lines: [String] = []
        var style: String?
        var color: String?
        var thickness: String?
        let tokens = splitWhitespace(input)
        for token in tokens {
            let keyword = token.asciiLowercased
            if keyword == "none" || decorationLines.contains(keyword) {
                lines.append(keyword)
            } else if style == nil, decorationStyles.contains(keyword) {
                style = keyword
            } else if thickness == nil, let value = normalizedText(token, for: "text-decoration-thickness") {
                thickness = value
            } else if color == nil, normalized(token, for: "color") != nil {
                color = token
            } else {
                return nil
            }
        }
        guard !tokens.isEmpty else { return nil }
        var line = "none"
        if !lines.isEmpty {
            guard let value = normalizedText(lines.joined(separator: " "), for: "text-decoration-line") else {
                return nil
            }
            line = value
        }
        return zip(textDecorationLonghands, [line, style, color, thickness]).map { ($0, $1 ?? "initial") }
    }
}

let textDecorationLonghands = [
    "text-decoration-line", "text-decoration-style", "text-decoration-color", "text-decoration-thickness",
]

let textEmphasisLonghands = ["text-emphasis-style", "text-emphasis-color"]

private let emphasisSkipValues = ["spaces", "punctuation", "symbols", "narrow"]

let textBoxLonghands = ["text-box-trim", "text-box-edge"]

extension ComputedStyle {
    /// The style of an anonymous box, which has only inherited values.
    package var inherited: ComputedStyle {
        var style = ComputedStyle(
            properties: properties.filter { inheritedProperties.contains($0.key) },
            customProperties: customProperties
        )
        style.fontSizeBasis = fontSizeBasis
        return style
    }
}
