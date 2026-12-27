import DOM
import Foundation

/// SVG 2 §13 and Filter Effects 1 §12. Fill, stroke, paint order, `color-interpolation`,
/// and `color-interpolation-filters` are inherited presentation properties.
let svgPaintProperties: Set<String> = [
    "fill", "fill-opacity", "fill-rule", "stroke", "stroke-opacity", "stroke-width",
    "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray",
    "stroke-dashoffset", "paint-order", "marker-start", "marker-mid", "marker-end",
    "shape-rendering", "color-interpolation", "color-interpolation-filters",
]
private let svgPresentationProperties = svgPaintProperties.union([
    "color", "display", "visibility", "opacity",
    "font-family", "font-size", "font-style", "font-weight", "text-anchor",
    "letter-spacing", "word-spacing", "direction", "text-decoration",
    "dominant-baseline", "alignment-baseline", "baseline-shift",
    "writing-mode", "text-orientation", "glyph-orientation-vertical",
    "stop-color", "stop-opacity", "vector-effect", "image-rendering",
])
/// SVG 2 §8.13. Attributes of the same names on other elements are not presentation attributes.
private let svgGeometryProperties: [String: Set<String>] = [
    "svg": ["x", "y", "width", "height"],
    "use": ["x", "y", "width", "height"],
    "image": ["x", "y", "width", "height"],
    "foreignObject": ["x", "y", "width", "height"],
    "rect": ["x", "y", "width", "height", "rx", "ry"],
    "circle": ["cx", "cy", "r"],
    "ellipse": ["cx", "cy", "rx", "ry"],
]

func svgPresentation(_ node: Node) -> [Declaration] {
    let geometry = svgGeometryProperties[node.tag]
    return node.attributeList.entries.compactMap { attribute in
        let name = attribute.name.localName
        guard attribute.name.namespace == nil,
            svgPresentationProperties.contains(name) || geometry?.contains(name) == true,
            let value = svgPresentationValue(attribute.value, for: name),
            let cascaded = CSSCascadedValue(value, for: name)
        else { return nil }
        var declaration = Declaration(name: name, value: cascaded.text, important: false)
        declaration.needsElement = cascaded.needsElement
        return declaration
    }
}

/// SVG 2 §4. Unitless presentation lengths use user units, equivalent to
/// CSS pixels in the outer viewport. CSS declarations still require units.
package func svgPresentationValue(_ raw: String, for name: String) -> String? {
    let text = CSSComponentScanner.strippingComments(raw[...]).trimmingASCIIWhitespaceSlice()
    guard let value = CSSComponentScanner.declarationValue(text, custom: false), !value.important else {
        return nil
    }
    if ["width", "height", "font-size"].contains(name), let number = cssNumber(value.text) {
        return number >= 0 ? value.text + "px" : nil
    }
    if ["letter-spacing", "word-spacing"].contains(name), cssNumber(value.text) != nil {
        return value.text + "px"
    }
    return CSSPropertyValue.normalized(value.text, for: name)
}

extension CSSPropertyValue {
    private enum SVGGrammar {
        case paint, marker, color, opacity, dashes, paintOrder, nonnegativeNumber, glyphOrientationVertical
        case length(negative: Bool, keywords: Set<String>)
        case keywords(Set<String>)
    }

    private static let svgGrammars: [String: SVGGrammar] = {
        var result: [String: SVGGrammar] = [
            "fill": .paint, "stroke": .paint,
            "marker": .marker, "marker-start": .marker, "marker-mid": .marker, "marker-end": .marker,
            "stop-color": .color,
            "fill-opacity": .opacity, "stroke-opacity": .opacity, "stop-opacity": .opacity,
            "stroke-dasharray": .dashes, "paint-order": .paintOrder,
            "stroke-miterlimit": .nonnegativeNumber,
            "stroke-dashoffset": .length(negative: true, keywords: []),
            "stroke-width": .length(negative: false, keywords: []),
            "r": .length(negative: false, keywords: []),
            "rx": .length(negative: false, keywords: ["auto"]),
            "ry": .length(negative: false, keywords: ["auto"]),
            "baseline-shift": .length(negative: true, keywords: ["baseline", "sub", "super"]),
            "fill-rule": .keywords(["nonzero", "evenodd"]),
            "stroke-linecap": .keywords(["butt", "round", "square"]),
            "stroke-linejoin": .keywords(["miter", "miter-clip", "round", "bevel", "arcs"]),
            "vector-effect": .keywords(["none", "non-scaling-stroke"]),
            "text-anchor": .keywords(["start", "middle", "end"]),
            "writing-mode": .keywords([
                "horizontal-tb", "vertical-rl", "vertical-lr", "sideways-rl", "sideways-lr",
                "lr", "lr-tb", "rl", "rl-tb", "tb", "tb-rl",
            ]),
            "text-orientation": .keywords(["mixed", "upright", "sideways", "sideways-right"]),
            "glyph-orientation-vertical": .glyphOrientationVertical,
            "shape-rendering": .keywords(["auto", "optimizespeed", "crispedges", "geometricprecision"]),
            "color-interpolation": .keywords(["auto", "srgb", "linearrgb"]),
            "color-interpolation-filters": .keywords(["auto", "srgb", "linearrgb"]),
        ]
        for name in ["cx", "cy", "x", "y"] { result[name] = .length(negative: true, keywords: []) }
        let baselines: Set<String> = [
            "auto", "alphabetic", "central", "hanging", "ideographic", "mathematical", "middle",
            "text-after-edge", "text-before-edge",
        ]
        result["dominant-baseline"] = .keywords(baselines)
        result["alignment-baseline"] = .keywords(
            baselines.union(["baseline", "after-edge", "before-edge"])
        )
        return result
    }()

    /// Checks a value of a property that only SVG content uses. Other properties keep theirs.
    static func normalizedSVG(_ input: String, for name: String) -> String? {
        guard let grammar = svgGrammars[name] else { return input }
        switch grammar {
        case .paint:
            guard let paint = CSSPaintValue(input) else { return nil }
            switch paint {
            case .url(let url, let fallback):
                let serializedURL = "url(\(serializedCSSString(url)))"
                guard let fallback else { return serializedURL }
                guard CSSPaintValue(fallback) != nil else { return nil }
                let serializedFallback = serializedSpecifiedCSSColor(fallback) ?? fallback.asciiLowercased
                return "\(serializedURL) \(serializedFallback)"
            case .color, .dependentColor:
                return serializedSpecifiedCSSColor(input) ?? input
            case .none:
                return "none"
            case .contextFill:
                return "context-fill"
            case .contextStroke:
                return "context-stroke"
            }
        case .marker:
            if input.asciiLowercased == "none" { return "none" }
            guard let first = input.utf8.first, first == 0x75 || first == 0x55,
                let url = parseURLFunction(input, from: input.startIndex),
                url.end == input.endIndex
            else { return nil }
            return "url(\(serializedCSSString(url.value)))"
        case .color:
            return serializedSpecifiedCSSColor(input)
        case .opacity:
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.unit.isEmpty || value.unit == "%" else { return nil }
            return serialize(value.unit == "%" ? value.number / 100 : value.number)
        case .nonnegativeNumber:
            if input.utf8.contains(0x28) { return mathFunction(input) }
            return cssNumber(input).flatMap { $0 >= 0 ? input : nil }
        case .length(let negative, let keywords):
            let keyword = input.asciiLowercased
            if keywords.contains(keyword) { return keyword }
            return isSVGLength(input, negative: negative) ? input : nil
        case .dashes:
            if input.asciiLowercased == "none" { return "none" }
            guard let dashes = svgLengthList(input) else { return nil }
            return dashes.allSatisfy { isSVGLength($0, negative: false) } ? input : nil
        case .paintOrder:
            let order = splitWhitespace(input.asciiLowercased)
            if order == ["normal"] { return "normal" }
            guard !order.isEmpty, Set(order).count == order.count,
                order.allSatisfy(["fill", "stroke", "markers"].contains)
            else { return nil }
            return order.joined(separator: " ")
        case .glyphOrientationVertical:
            let keyword = input.asciiLowercased
            if keyword == "auto" { return "auto" }
            if let angle = cssAngle(keyword, allowingUnitless: true), angle.isFinite {
                return keyword
            }
            return nil
        case .keywords(let keywords):
            let keyword = input.asciiLowercased
            return keywords.contains(keyword) ? keyword : nil
        }
    }

    /// A number in SVG properties is a length in user units.
    private static func isSVGLength(_ input: String, negative: Bool) -> Bool {
        if input.utf8.contains(0x28) { return mathFunction(input) != nil }
        guard let value = primitive(input), negative || value.number >= 0 else { return false }
        return value.unit.isEmpty || value.unit == "%" || lengthUnits.contains(value.unit)
    }
}

/// The entries of a list separated by commas or white space. Nil for a missing entry.
package func svgLengthList(_ text: String) -> [String]? {
    let groups = splitTopLevel(text, separator: ",").map(splitWhitespace)
    return groups.isEmpty || groups.contains(where: \.isEmpty) ? nil : groups.flatMap { $0 }
}

/// SVG 2 §13.1. The value of `fill` or `stroke`.
package enum CSSPaintValue {
    case none
    case contextFill
    case contextStroke
    case color(SIMD4<Float>)
    /// The text of a color that refers to `currentcolor`.
    case dependentColor(String)
    /// A paint server, and the text of what replaces it when the reference is not valid.
    case url(String, fallback: String?)

    package init?(_ text: String) {
        let first = text.utf8.first
        // Only a function name begins like this. It can also be the name of no color.
        if first == 0x75 || first == 0x55, let url = parseURLFunction(text, from: text.startIndex) {
            let rest = text[url.end...].trimmingCharacters(in: .cssWhitespace)
            if rest.isEmpty {
                self = .url(url.value, fallback: nil)
            } else if parseURLFunction(rest, from: rest.startIndex) == nil {
                self = .url(url.value, fallback: rest)
            } else {
                return nil
            }
            return
        }
        if let color = parseColor(text) {
            self = .color(color)
            return
        }
        switch text.asciiLowercased {
        case "none":
            self = .none
        case "context-fill":
            self = .contextFill
        case "context-stroke":
            self = .contextStroke
        default:
            if isCSSColor(text) {
                self = .dependentColor(text)
            } else {
                return nil
            }
        }
    }
}

/// The path data in a `path()` function of the CSS `d` property.
package func cssPathData(_ value: String) -> String? {
    let text = value.trimmingCharacters(in: .cssWhitespace)
    guard text.asciiLowercased.hasPrefix("path("), let open = text.firstIndex(of: "("),
        matchingParen(in: text, from: open) == text.index(before: text.endIndex)
    else { return nil }
    let body = text[text.index(after: open)...].dropLast().trimmingCharacters(in: .cssWhitespace)
    guard body.first == "\"" || body.first == "'", let string = quotedString(in: body, from: body.startIndex),
        string.end == body.endIndex
    else { return nil }
    return string.value
}
