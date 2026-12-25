import Foundation

/// The grammars of the properties that decorate and shape lines of text.
extension CSSPropertyValue {
    /// A canonical spelling of a valid value, or nil for an invalid one.
    static func normalizedText(_ input: String, for name: String) -> String? {
        let tokens = splitWhitespace(input).map(\.asciiLowercased)
        switch name {
        case "text-decoration":
            return textDecoration(input) == nil ? nil : input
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
        default:
            return input
        }
    }

    private static let decorationLines = ["underline", "overline", "line-through", "blink"]
    private static let decorationStyles: Set<String> = ["solid", "double", "dotted", "dashed", "wavy"]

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
