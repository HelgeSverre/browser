import Foundation

extension CSSParser {
    static func expand(name: String, value: String, important: Bool) -> [Declaration] {
        guard !rejectsNonzeroUnitlessLength(property: name, value: value) else { return [] }
        func declaration(_ name: String, _ value: String) -> Declaration {
            Declaration(name: name, value: value, important: important)
        }
        let values = splitWhitespace(value)
        func quad(_ prefix: String) -> [Declaration] {
            guard !values.isEmpty else { return [] }
            return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
                declaration("\(prefix)-\($0.0)", $0.1)
            }
        }
        func expandPendingOrWide(
            _ shorthand: String = name,
            longhands: [String]
        ) -> [Declaration]? {
            let lower = value.lowercased()
            if lower.contains("var(") {
                return longhands.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: shorthand)
                }
            }
            if CSSPropertyValue.cssWideKeywords.contains(lower) {
                return longhands.map { declaration($0, value) }
            }
            return nil
        }

        switch name {
        case "animation", "transition":
            let shorthand = name == "animation" ? MotionShorthand.animation : .transition
            if let expanded = expandPendingOrWide(longhands: shorthand.longhands) { return expanded }
            return shorthand.expand(value, make: declaration)
        case "-webkit-appearance":
            return [declaration("appearance", value)]
        case "user-select", "-webkit-user-select":
            let keyword = value.lowercased()
            guard
                ["auto", "text", "none", "all", "contain"].contains(keyword)
                    || CSSPropertyValue.cssWideKeywords.contains(keyword) || keyword.contains("var(")
            else { return [] }
            return [declaration("user-select", value)]
        case "overflow":
            if let expanded = expandPendingOrWide(longhands: ["overflow-x", "overflow-y"]) {
                return expanded
            }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return [] }
            let axes = splitWhitespace(normalized)
            return [declaration("overflow-x", axes[0]), declaration("overflow-y", axes[axes.count - 1])]
        case "overflow-x", "overflow-y", "text-overflow", "float", "image-rendering", "object-position",
            "object-fit":
            guard let value = CSSPropertyValue.normalized(value, for: name) else { return [] }
            return [declaration(name, value)]
        case "filter", "aspect-ratio":
            let lower = value.lowercased()
            guard
                lower.contains("var(")
                    || CSSPropertyValue.cssWideKeywords.contains(lower)
                    || (name == "filter" ? CSSColorFilter.parse(value) != nil : CSSAspectRatio(value) != nil)
            else { return [] }
            return [declaration(name, value)]
        case "outline":
            if let expanded = expandPendingOrWide(
                longhands: ["outline-width", "outline-style", "outline-color"]
            ) {
                return expanded
            }
            return outline(values: values, make: declaration)
        case "text-wrap", "white-space":
            if let expanded = expandPendingOrWide(longhands: wrappingLonghands[name, default: []]) {
                return expanded
            }
            return wrapping(name, values: values, make: declaration)
        case "margin", "padding":
            let longhands = ["top", "right", "bottom", "left"].map { "\(name)-\($0)" }
            if let expanded = expandPendingOrWide(longhands: longhands) { return expanded }
            return quad(name)
        case "scroll-margin", "scroll-padding":
            let longhands = ["top", "right", "bottom", "left"].map { name + "-" + $0 }
            if let expanded = expandPendingOrWide(longhands: longhands) { return expanded }
            guard (1...4).contains(values.count),
                values.allSatisfy({ token in
                    if name == "scroll-padding" {
                        return token.lowercased() == "auto"
                            || isLengthOrPercentage(token, allowNegative: false)
                    }
                    return !token.hasSuffix("%") && isLengthOrPercentage(token)
                })
            else { return [] }
            return quad(name)
        case "scroll-margin-block-start": return [declaration("scroll-margin-top", value)]
        case "scroll-padding-block-start": return [declaration("scroll-padding-top", value)]
        case "inset":
            if let expanded = expandPendingOrWide(longhands: ["top", "right", "bottom", "left"]) {
                return expanded
            }
            return quad(name).map { declaration(String($0.name.dropFirst(6)), $0.value) }
        case "inline-size": return [declaration("width", value)]
        case "block-size": return [declaration("height", value)]
        case "min-inline-size": return [declaration("min-width", value)]
        case "max-inline-size": return [declaration("max-width", value)]
        case "min-block-size": return [declaration("min-height", value)]
        case "max-block-size": return [declaration("max-height", value)]
        case "margin-inline-start": return [declaration("margin-left", value)]
        case "margin-inline-end": return [declaration("margin-right", value)]
        case "margin-block-start": return [declaration("margin-top", value)]
        case "margin-block-end": return [declaration("margin-bottom", value)]
        case "margin-inline":
            if let expanded = expandPendingOrWide(longhands: ["margin-left", "margin-right"]) {
                return expanded
            }
            return twoAxis(prefix: "margin", values: values, inline: true, make: declaration)
        case "margin-block":
            if let expanded = expandPendingOrWide(longhands: ["margin-top", "margin-bottom"]) {
                return expanded
            }
            return twoAxis(prefix: "margin", values: values, inline: false, make: declaration)
        case "padding-inline":
            if let expanded = expandPendingOrWide(longhands: ["padding-left", "padding-right"]) {
                return expanded
            }
            return twoAxis(prefix: "padding", values: values, inline: true, make: declaration)
        case "padding-block":
            if let expanded = expandPendingOrWide(longhands: ["padding-top", "padding-bottom"]) {
                return expanded
            }
            return twoAxis(prefix: "padding", values: values, inline: false, make: declaration)
        case "padding-inline-start": return [declaration("padding-left", value)]
        case "padding-inline-end": return [declaration("padding-right", value)]
        case "padding-block-start": return [declaration("padding-top", value)]
        case "padding-block-end": return [declaration("padding-bottom", value)]
        case "inset-inline":
            if let expanded = expandPendingOrWide(longhands: ["left", "right"]) { return expanded }
            return twoAxis(prefix: "", values: values, inline: true, make: declaration)
        case "inset-block":
            if let expanded = expandPendingOrWide(longhands: ["top", "bottom"]) { return expanded }
            return twoAxis(prefix: "", values: values, inline: false, make: declaration)
        case "inset-inline-start": return [declaration("left", value)]
        case "inset-inline-end": return [declaration("right", value)]
        case "inset-block-start": return [declaration("top", value)]
        case "inset-block-end": return [declaration("bottom", value)]
        case "grid-area", "grid-row", "grid-column":
            let longhands = gridPlacementLonghands[name, default: []]
            if let expanded = expandPendingOrWide(longhands: longhands) { return expanded }
            guard let lines = gridPlacementLines(name, value) else { return [] }
            return zip(longhands, lines).map { declaration($0, $1) }
        case "gap", "grid-gap":
            if let expanded = expandPendingOrWide(longhands: ["row-gap", "column-gap"]) { return expanded }
            let row = values.first ?? value
            let column = values.dropFirst().first ?? row
            return [declaration("row-gap", row), declaration("column-gap", column)]
        case "grid-row-gap": return [declaration("row-gap", value)]
        case "grid-column-gap": return [declaration("column-gap", value)]
        case "border-radius", "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius":
            let shorthand = name == "border-radius"
            let properties =
                shorthand
                ? [
                    "border-top-left-radius", "border-top-right-radius",
                    "border-bottom-right-radius", "border-bottom-left-radius",
                ] : [name]
            if let expanded = expandPendingOrWide(longhands: properties) { return expanded }
            func valid(_ component: String) -> Bool {
                isLengthOrPercentage(component, allowNegative: false)
            }
            if !shorthand {
                guard (1...2).contains(values.count), values.allSatisfy(valid) else { return [] }
                return [declaration(name, value)]
            }
            let axes = splitTopLevel(value, separator: "/").map(splitWhitespace)
            guard !value.hasSuffix("/"), (1...2).contains(axes.count),
                axes.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(valid) })
            else { return [] }
            let x = expandedQuad(axes[0])
            let y = axes.count == 2 ? expandedQuad(axes[1]) : x
            return properties.indices.map { index in
                declaration(properties[index], x[index] == y[index] ? x[index] : x[index] + " " + y[index])
            }
        case "border":
            let borderLonghands = [
                "border-width", "border-style", "border-color",
                "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
                "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
                "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
            ]
            if let expanded = expandPendingOrWide(longhands: borderLonghands) { return expanded }
            let allSides = border(prefix: "border", values: values, make: declaration)
            let sideValues = allSides.flatMap { item -> [Declaration] in
                guard let component = item.name.split(separator: "-", maxSplits: 1).last else { return [] }
                return ["top", "right", "bottom", "left"].map {
                    declaration("border-\($0)-\(component)", item.value)
                }
            }
            return allSides + sideValues
        case "border-top", "border-right", "border-bottom", "border-left":
            let longhands = ["width", "style", "color"].map { "\(name)-\($0)" }
            if let expanded = expandPendingOrWide(longhands: longhands) { return expanded }
            return border(prefix: name, values: values, make: declaration)
        case "border-inline":
            return logicalBorder(sides: ["left", "right"], values: values, make: declaration)
        case "border-block":
            return logicalBorder(sides: ["top", "bottom"], values: values, make: declaration)
        case "border-inline-start":
            return border(prefix: "border-left", values: values, make: declaration)
        case "border-inline-end":
            return border(prefix: "border-right", values: values, make: declaration)
        case "border-block-start":
            return border(prefix: "border-top", values: values, make: declaration)
        case "border-block-end":
            return border(prefix: "border-bottom", values: values, make: declaration)
        case let property where property.hasPrefix("border-inline-start-"):
            return [declaration("border-left-\(property.dropFirst("border-inline-start-".count))", value)]
        case let property where property.hasPrefix("border-inline-end-"):
            return [declaration("border-right-\(property.dropFirst("border-inline-end-".count))", value)]
        case let property where property.hasPrefix("border-block-start-"):
            return [declaration("border-top-\(property.dropFirst("border-block-start-".count))", value)]
        case let property where property.hasPrefix("border-block-end-"):
            return [declaration("border-bottom-\(property.dropFirst("border-block-end-".count))", value)]
        case "border-width", "border-style", "border-color":
            let component = String(name.dropFirst("border-".count))
            let longhands = ["top", "right", "bottom", "left"].map { "border-\($0)-\(component)" }
            if let expanded = expandPendingOrWide(longhands: longhands) { return expanded }
            return borderQuad(
                component: component,
                values: values,
                make: declaration
            )
        case "-webkit-mask-image", "-webkit-mask-position", "-webkit-mask-size", "-webkit-mask-repeat",
            "-webkit-mask-origin", "-webkit-mask-clip":
            return [declaration(String(name.dropFirst("-webkit-".count)), value)]
        case "mask", "-webkit-mask":
            if let expanded = expandPendingOrWide("mask", longhands: maskLonghands) { return expanded }
            return mask(value, make: declaration)
        case "background":
            if let expanded = expandPendingOrWide(longhands: backgroundLonghands) { return expanded }
            return background(value, make: declaration)
        case "font":
            let properties = [
                "font-style", "font-variant", "font-weight", "font-width", "font-size", "line-height",
                "font-family",
            ]
            if let expanded = expandPendingOrWide(longhands: properties) { return expanded }
            return font(value, make: declaration)
        default: return [declaration(name, value)]
        }
    }
}

private let gridPlacementLonghands = [
    "grid-area": ["grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end"],
    "grid-row": ["grid-row-start", "grid-row-end"],
    "grid-column": ["grid-column-start", "grid-column-end"],
]

/// CSS Grid 2 §8.4. Splits `grid-area`, `grid-row` or `grid-column` into its
/// grid lines, in the order of the longhands above. An omitted line copies the
/// line it pairs with when that line is a custom identifier, so `grid-area: a`
/// names the area on all four sides; otherwise it is `auto`.
package func gridPlacementLines(_ shorthand: String, _ value: String) -> [String]? {
    guard let count = gridPlacementLonghands[shorthand]?.count else { return nil }
    let given = splitTopLevel(value, separator: "/").map { $0.trimmingCharacters(in: .cssWhitespace) }
    guard (1...count).contains(given.count), !given.contains(where: \.isEmpty) else { return nil }
    func isIdentifier(_ line: String) -> Bool {
        let tokens = splitWhitespace(line.lowercased())
        return tokens.count == 1 && tokens[0] != "auto" && tokens[0] != "span"
            && Int(tokens[0]) == nil && !CSSPropertyValue.cssWideKeywords.contains(tokens[0])
    }
    var lines = given
    while lines.count < count {
        // Each omitted line pairs with the line two places earlier in a four-line
        // area and with the start line in a two-line axis.
        let partner = lines[lines.count - (count == 4 && lines.count >= 2 ? 2 : 1)]
        lines.append(isIdentifier(partner) ? partner : "auto")
    }
    return lines
}

private let wrappingLonghands = [
    "white-space": ["white-space-collapse", "text-wrap-mode", "white-space-trim"],
    "text-wrap": ["text-wrap-style", "text-wrap-mode"],
]

private let legacyWhiteSpace: [String: (collapse: String, wrap: String)] = [
    "normal": ("collapse", "wrap"),
    "pre": ("preserve", "nowrap"),
    "pre-wrap": ("preserve", "wrap"),
    "pre-line": ("preserve-breaks", "wrap"),
]

/// Serialize the white-space shorthand from its resolved longhands.
package func serializedCSSWhiteSpace(collapse: String, wrap: String, trim: String) -> String {
    if trim == "none", let legacy = legacyWhiteSpace.first(where: { $0.value == (collapse, wrap) }) {
        return legacy.key
    }
    var values: [String] = []
    if collapse != "collapse" { values.append(collapse) }
    if wrap != "wrap" { values.append(wrap) }
    if trim != "none" { values.append(trim) }
    return values.joined(separator: " ")
}

/// CSS Text 4. Both shorthands set the wrapping mode. Only text-wrap sets the style.
private func wrapping(
    _ name: String,
    values: [String],
    make: (String, String) -> Declaration
) -> [Declaration] {
    let whitespace = name == "white-space"
    let tokens = values.map { $0.lowercased() }
    if tokens.count == 1, let value = tokens.first {
        if CSSPropertyValue.cssWideKeywords.contains(value) {
            return wrappingLonghands[name, default: []].map { make($0, value) }
        }
        if whitespace, let legacy = legacyWhiteSpace[value] {
            return [
                make("white-space-collapse", legacy.collapse), make("text-wrap-mode", legacy.wrap),
                make("white-space-trim", "none"),
            ]
        }
    }
    var mode: String?
    var style: String?
    var collapse: String?
    var trim: [String] = []
    for token in tokens {
        switch token {
        case "nowrap", "wrap":
            guard mode == nil else { return [] }
            mode = token
        case "auto", "balance", "pretty", "stable", "avoid-short-last-line":
            guard !whitespace, style == nil else { return [] }
            style = token
        case "preserve", "collapse", "preserve-spaces", "preserve-breaks", "break-spaces", "discard":
            guard whitespace, collapse == nil else { return [] }
            collapse = token
        case "none", "discard-before", "discard-after", "discard-inner":
            guard whitespace, !trim.contains(token), !trim.contains("none"), token != "none" || trim.isEmpty
            else { return [] }
            trim.append(token)
        default: return []
        }
    }
    let wrap = make("text-wrap-mode", mode ?? "wrap")
    if !whitespace { return [wrap, make("text-wrap-style", style ?? "auto")] }
    return [
        wrap, make("white-space-collapse", collapse ?? "collapse"),
        make("white-space-trim", trim.isEmpty ? "none" : trim.joined(separator: " ")),
    ]
}

private func twoAxis(
    prefix: String,
    values: [String],
    inline: Bool,
    make: (String, String) -> Declaration
) -> [Declaration] {
    let first = values.first ?? "0"
    let second = values.dropFirst().first ?? first
    let before = prefix.isEmpty ? "" : "\(prefix)-"
    return inline
        ? [make("\(before)left", first), make("\(before)right", second)]
        : [make("\(before)top", first), make("\(before)bottom", second)]
}

private let lineStyles: Set<String> = [
    "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset",
]
private let lineWidthKeywords: Set<String> = ["thin", "medium", "thick"]

private func lineShorthand(
    prefix: String,
    values: [String],
    allowAutoStyle: Bool,
    preserveEmpty: Bool,
    make: (String, String) -> Declaration
) -> [Declaration] {
    var output: [Declaration] = []
    var hasWidth = false
    var hasStyle = false
    var hasColor = false
    for value in values {
        let lower = value.lowercased()
        if lineStyles.contains(lower) || (allowAutoStyle && lower == "auto") {
            output.append(make("\(prefix)-style", value))
            hasStyle = true
        } else if lineWidthKeywords.contains(lower)
            || lengthComponent(value).map({ $0.number >= 0 && $0.unit != "%" }) == true
        {
            output.append(make("\(prefix)-width", value))
            hasWidth = true
        } else {
            output.append(make("\(prefix)-color", value))
            hasColor = true
        }
    }
    guard !output.isEmpty else {
        return preserveEmpty ? [make(prefix, values.joined(separator: " "))] : []
    }
    if !hasWidth { output.append(make("\(prefix)-width", "medium")) }
    if !hasStyle { output.append(make("\(prefix)-style", "none")) }
    if !hasColor { output.append(make("\(prefix)-color", "currentcolor")) }
    return output
}

private func border(prefix: String, values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    lineShorthand(prefix: prefix, values: values, allowAutoStyle: false, preserveEmpty: true, make: make)
}

private func outline(values: [String], make: (String, String) -> Declaration) -> [Declaration] {
    lineShorthand(prefix: "outline", values: values, allowAutoStyle: true, preserveEmpty: false, make: make)
}

private func logicalBorder(sides: [String], values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    sides.flatMap { border(prefix: "border-\($0)", values: values, make: make) }
}

/// Validate a plain length or percentage before the cascade. Resolution of
/// relative units and math expressions requires a layout context.
func lengthComponent(_ token: String) -> (number: Double, unit: String)? {
    guard let parsed = CSSPropertyValue.primitive(token), parsed.number.isFinite,
        parsed.unit.isEmpty
            ? parsed.number == 0
            : (parsed.unit == "%" || CSSPropertyValue.lengthUnits.contains(parsed.unit))
    else { return nil }
    return parsed
}

func isLengthOrPercentage(_ token: String, allowNegative: Bool = true) -> Bool {
    if let length = lengthComponent(token) { return allowNegative || length.number >= 0 }
    return CSSLength.acceptsCalculation(token)
}

/// Clockwise from the top edge for sides or the top-left for corners.
func expandedQuad(_ values: [String]) -> [String] {
    let first = values[0]
    let second = values.count > 1 ? values[1] : first
    return [first, second, values.count > 2 ? values[2] : first, values.count > 3 ? values[3] : second]
}

private func borderQuad(component: String, values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    guard !values.isEmpty else { return [] }
    return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
        make("border-\($0.0)-\(component)", $0.1)
    }
}

private func font(_ value: String, make: (String, String) -> Declaration) -> [Declaration] {
    let sections = splitTopLevel(value, separator: "/")
    guard let first = sections.first, sections.count <= 2 else { return [] }
    let values = splitWhitespace(first)
    var style = "normal"
    var weight = "normal"
    var variant = "normal"
    var stretch = "normal"
    for (index, token) in values.enumerated() {
        switch token.lowercased() {
        case "normal": continue
        case "italic", "oblique": style = token
        case "small-caps": variant = token
        case "bold", "bolder", "lighter": weight = token
        case let keyword where CSSFontWidth.keywords[keyword] != nil:
            stretch = token
        default:
            if CSSFontWeight.number(token) != nil {
                weight = token
                continue
            }
            var lineHeight = "normal"
            var family = values[(index + 1)...]
            if sections.count == 2 {
                let tail = splitWhitespace(sections[1])
                guard index == values.count - 1, let height = tail.first else { return [] }
                lineHeight = height
                family = tail.dropFirst()
            }
            guard !family.isEmpty else { return [] }
            return [
                make("font-style", style), make("font-variant", variant), make("font-weight", weight),
                make("font-width", stretch), make("font-size", token), make("line-height", lineHeight),
                make("font-family", family.joined(separator: " ")),
            ]
        }
    }
    return []
}

package func splitTopLevel(_ text: String, separator: Character) -> [String] {
    CSSComponentScanner.splitTopLevel(text, separator: separator)
}
package func splitWhitespace(_ value: String) -> [String] {
    CSSComponentScanner.splitWhitespace(value)
}
