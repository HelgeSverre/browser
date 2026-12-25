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
            return keyword(input, in: ["none", "capitalize", "uppercase", "lowercase"])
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

    private static func lengthOrPercentage(_ input: String) -> String? {
        guard isLengthOrPercentage(input) else { return nil }
        guard let value = primitive(input) else { return input }
        return serialize(value.number) + (value.number == 0 && value.unit.isEmpty ? "px" : value.unit)
    }

    private static let alignments: Set<String> = ["start", "end", "left", "right", "center", "justify"]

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
