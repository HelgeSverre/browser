import DOM
import Foundation
import Platform

/// CSS Typed OM 1 §5. The typed form of a property value.
package enum CSSTypedValue: Sendable, Equatable {
    case keyword(String)
    case number(CSSTypedNumber)
    /// A value with substitutions, or one of a custom property.
    case unparsed([CSSUnparsedSegment])
    case transform([CSSTypedTransform])
    /// An `<image>`, which has no structure for scripts.
    case image(String)
    /// A value that is only available as text.
    case other(String)
}

package enum CSSUnparsedSegment: Sendable, Equatable {
    case text(String)
    case variable(String, fallback: [CSSUnparsedSegment]?)
}

/// One transform function with the arguments that its shorter spellings leave out.
package enum CSSTypedTransform: Sendable, Equatable {
    case translate(CSSTypedNumber, CSSTypedNumber, CSSTypedNumber, is2D: Bool)
    case rotate(CSSTypedNumber, CSSTypedNumber, CSSTypedNumber, angle: CSSTypedNumber, is2D: Bool)
    case scale(CSSTypedNumber, CSSTypedNumber, CSSTypedNumber, is2D: Bool)
    case skew(CSSTypedNumber, CSSTypedNumber)
    case skewX(CSSTypedNumber)
    case skewY(CSSTypedNumber)
    /// Nil for `none`.
    case perspective(CSSTypedNumber?)
    /// Column-major elements, 6 or 16 of them.
    case matrix([Double])
}

/// The numbers that a property accepts as its whole value.
private struct NumericGrammar {
    var bases: Set<CSSNumericType.Base> = []
    var number = false
    var range: ClosedRange<Double> = -.infinity ... .infinity
    var isInteger = false
    /// Whether a single number is one component of a longer value, which has no typed form.
    var isCompound = false

    static let properties: [String: Self] = {
        let length = Self(bases: [.length])
        let lengths = Self(bases: [.length, .percent])
        func positive(_ grammar: Self) -> Self {
            var grammar = grammar
            grammar.range = 0 ... .infinity
            return grammar
        }
        func compound(_ grammar: Self) -> Self {
            var grammar = grammar
            grammar.isCompound = true
            return grammar
        }
        let number = Self(number: true)
        let integer = Self(number: true, isInteger: true)
        let positiveInteger = Self(number: true, range: 1 ... .infinity, isInteger: true)
        let groups: [(String, Self)] = [
            (
                """
                width height min-width min-height max-width max-height inline-size block-size \
                min-inline-size min-block-size max-inline-size max-block-size flex-basis padding-top \
                padding-right padding-bottom padding-left padding-inline-start padding-inline-end \
                padding-block-start padding-block-end scroll-padding-top scroll-padding-right \
                scroll-padding-bottom scroll-padding-left scroll-padding-inline-start \
                scroll-padding-inline-end scroll-padding-block-start scroll-padding-block-end font-size \
                row-gap column-gap grid-row-gap grid-column-gap border-top-left-radius \
                border-top-right-radius border-bottom-right-radius border-bottom-left-radius \
                border-start-start-radius border-start-end-radius border-end-start-radius \
                border-end-end-radius shape-margin r rx ry
                """, positive(lengths)
            ),
            (
                """
                top right bottom left inset-inline-start inset-inline-end inset-block-start inset-block-end \
                margin-top margin-right margin-bottom margin-left margin-inline-start margin-inline-end \
                margin-block-start margin-block-end letter-spacing word-spacing text-indent vertical-align \
                text-underline-offset text-decoration-thickness offset-distance baseline-shift cx cy x y
                """, lengths
            ),
            (
                """
                border-top-width border-right-width border-bottom-width border-left-width \
                border-inline-start-width border-inline-end-width border-block-start-width \
                border-block-end-width outline-width column-width column-rule-width perspective \
                contain-intrinsic-width contain-intrinsic-height contain-intrinsic-inline-size \
                contain-intrinsic-block-size
                """, positive(length)
            ),
            (
                """
                outline-offset scroll-margin-top scroll-margin-right scroll-margin-bottom \
                scroll-margin-left scroll-margin-inline-start scroll-margin-inline-end \
                scroll-margin-block-start scroll-margin-block-end overflow-clip-margin
                """, length
            ),
            (
                "opacity flood-opacity stop-opacity fill-opacity stroke-opacity shape-image-threshold",
                Self(bases: [.percent], number: true)
            ),
            ("line-height stroke-width", positive(Self(bases: [.length, .percent], number: true))),
            ("tab-size", positive(Self(bases: [.length], number: true))),
            ("stroke-dashoffset", Self(bases: [.length, .percent], number: true)),
            ("zoom", positive(Self(bases: [.percent], number: true))),
            ("font-width font-stretch text-size-adjust", positive(Self(bases: [.percent]))),
            ("font-weight", Self(number: true, range: 1...1000)),
            ("stroke-miterlimit", number),
            ("z-index order math-depth", integer),
            (
                """
                orphans widows column-count line-clamp -webkit-line-clamp max-lines
                """, positiveInteger
            ),
            ("flex-grow flex-shrink font-size-adjust animation-iteration-count", positive(number)),
            ("animation-duration transition-duration", positive(Self(bases: [.time]))),
            ("animation-delay transition-delay", Self(bases: [.time])),
            (
                """
                background-position-x background-position-y background-position background-size \
                object-position transform-origin perspective-origin mask-position mask-size \
                -webkit-mask-position-x -webkit-mask-position-y translate
                """, compound(lengths)
            ),
            ("grid-auto-rows grid-auto-columns", compound(Self(bases: [.length, .percent, .flex]))),
            ("grid-template-rows grid-template-columns", compound(Self(bases: [.length, .percent, .flex]))),
            ("grid-row-start grid-row-end grid-column-start grid-column-end", compound(number)),
            ("border-spacing", compound(positive(length))),
            (
                "border-image-outset border-image-width",
                compound(Self(bases: [.length, .percent], number: true))
            ),
            ("border-image-slice scale", compound(Self(bases: [.percent], number: true))),
            ("rotate offset-rotate", compound(Self(bases: [.angle]))),
            ("aspect-ratio", compound(positive(number))),
            ("stroke-dasharray", compound(Self(bases: [.length, .percent], number: true))),
        ]
        var result: [String: Self] = [:]
        for (names, grammar) in groups {
            for name in names.split(whereSeparator: \.isWhitespace) { result[String(name)] = grammar }
        }
        return result
    }()

    func accepts(_ type: CSSNumericType) -> Bool {
        if number, type.matches(nil) { return true }
        let percentages = bases.contains(.percent)
        return bases.contains { type.matches($0, percentages: percentages && $0 == .length) }
    }
}

extension CSSTypedValue {
    /// The properties whose value is a comma-separated list. Each item has a typed form of its own.
    private static let listProperties: Set<String> = {
        var names: Set = [
            "font-family", "box-shadow", "text-shadow", "will-change", "mask-image", "mask-position",
            "background-position-x", "background-position-y",
            "-webkit-mask-position-x", "-webkit-mask-position-y",
        ]
        names.formUnion([
            "mask-size", "mask-repeat", "mask-origin", "mask-clip", "mask-composite", "mask-mode",
        ])
        for name in [
            "duration", "delay", "iteration-count", "name", "direction", "fill-mode", "play-state",
            "timing-function", "composition", "timeline",
        ] {
            names.insert("animation-" + name)
        }
        for name in ["property", "duration", "delay", "timing-function", "behavior"] {
            names.insert("transition-" + name)
        }
        for name in [
            "image", "position", "position-x", "position-y", "size", "repeat", "origin", "clip",
            "attachment", "blend-mode",
        ] {
            names.insert("background-" + name)
        }
        return names
    }()

    private static let imageProperties: Set<String> = [
        "background-image", "border-image-source", "list-style-image", "mask-image",
    ]

    package static func isList(_ property: String) -> Bool { listProperties.contains(property) }

    /// Whether scripts can name the property.
    package static func isProperty(_ name: String) -> Bool { isSupportedProperty(name) }

    /// The least number that a property accepts. A smaller calculation takes this value.
    static func minimum(for property: String) -> Double {
        NumericGrammar.properties[property]?.range.lowerBound ?? -.infinity
    }

    /// A number as the value of a property. A number outside the range of the property becomes a
    /// calculation, which is clamped when it is used. Nil if the type does not fit.
    package static func adapted(_ value: CSSTypedNumber, to property: String) -> CSSTypedNumber? {
        if property.hasPrefix("--") || CSSShorthands.names.contains(property) { return value }
        guard let grammar = NumericGrammar.properties[property], let type = value.type, grammar.accepts(type)
        else { return nil }
        if case .unit(let number, _) = value.root,
            !grammar.range.contains(number) || (grammar.isInteger && number != number.rounded())
        {
            return .math(.sum, [value])
        }
        return value
    }

    /// CSS Typed OM 1 §5. The typed form of each item of a valid property value.
    package static func reify(_ value: String, for property: String) -> [CSSTypedValue] {
        if property.hasPrefix("--") || containsSubstitutionFunction(value) {
            return [.unparsed(CSSUnparsedSegment.parse(value))]
        }
        guard isList(property) else { return [item(value, for: property)] }
        return CSSComponentScanner.splitTopLevel(value, separator: ",").map {
            item($0.trimmingCSSWhitespace(), for: property)
        }
    }

    private static func item(_ value: String, for property: String) -> CSSTypedValue {
        if CSSPropertyValue.cssWideKeywords.contains(value.asciiLowercased) {
            return .keyword(value.asciiLowercased)
        }
        if CSSShorthands.names.contains(property) || property == "font-family" { return .other(value) }
        if PropertySyntax.isCustomIdent(value) || value.asciiLowercased == "default" {
            guard property.hasSuffix("color") else { return .keyword(value) }
            let keyword = value.asciiLowercased
            // A named color is a color, but these are keywords of the property.
            return ["currentcolor", "auto"].contains(keyword) ? .keyword(keyword) : .other(value)
        }
        if let grammar = NumericGrammar.properties[property], !grammar.isCompound,
            let number = CSSTypedNumber(parsing: value)
        {
            if number == .number(0), !grammar.number, grammar.bases.contains(.length) {
                return .number(.unit(0, "px"))
            }
            if let type = number.type, grammar.accepts(type) { return .number(number) }
        }
        if property == "transform", let list = CSSTypedTransform.parse(value) { return .transform(list) }
        if imageProperties.contains(property), value.utf8.last == 0x29 { return .image(value) }
        return .other(value)
    }

    /// The item as a computed value of `property`. Numbers have the canonical unit and are in range.
    /// `pixels` gives the size of a length in a relative unit.
    package func computed(
        for property: String,
        pixels: (Double, String) -> Double?
    ) -> CSSTypedValue {
        switch self {
        case .number(let number):
            let value = number.computed(pixels)
            guard case .unit(let amount, let unit) = value.root,
                let range = NumericGrammar.properties[property]?.range
            else { return .number(value) }
            return .number(.unit(min(max(amount, range.lowerBound), range.upperBound), unit))
        case .transform(let list): return .transform(list.map { $0.mapping { $0.computed(pixels) } })
        default: return self
        }
    }
}

extension CSSUnparsedSegment {
    /// CSS Typed OM 1 §5.2. Splits a value at its `var()` functions and keeps all other text.
    package static func parse(_ source: String) -> [Self] {
        var result: [Self] = []
        var rest = source[...]
        while let (start, end) = nextVariable(in: rest, of: source) {
            let text = source[rest.startIndex..<start]
            let open = source.index(start, offsetBy: 3)
            let body = String(source[source.index(after: open)..<end])
            rest = source[source.index(after: end)...]
            guard let variable = variable(body) else {
                result.append(.text(String(source[text.startIndex...end])))
                continue
            }
            if !text.isEmpty { result.append(.text(String(text))) }
            result.append(variable)
        }
        if !rest.isEmpty { result.append(.text(String(rest))) }
        return result
    }

    private static func variable(_ body: String) -> Self? {
        let comma = body.firstIndex(of: ",")
        let name = CSSComponentScanner.strippingComments(String(body[..<(comma ?? body.endIndex)]))
            .trimmingCSSWhitespace()
        guard name.hasPrefix("--") else { return nil }
        let fallback = comma.map { String(body[body.index(after: $0)...]) }
        // Without room for the nested variables, the text of the fallback stays in one piece.
        return .variable(
            name,
            fallback: fallback.map { NativeStackLimit().hasSpace ? parse($0) : [.text($0)] }
        )
    }

    /// The next `var(` outside strings and comments, with its closing parenthesis.
    private static func nextVariable(in rest: Substring, of source: String) -> (String.Index, String.Index)? {
        var state = CSSComponentScanner.State()
        for index in rest.indices {
            let literal = state.quote != nil || state.escaped
            _ = state.consume(source, at: index)
            guard !literal, state.commentEnd == nil,
                String(source[index...].prefix(4)).asciiLowercased == "var("
            else { continue }
            if index > source.startIndex {
                let previous = source[source.index(before: index)]
                if previous.isLetter || previous.isNumber || previous == "-" || previous == "_" { continue }
            }
            let open = source.index(index, offsetBy: 3)
            guard let close = matchingParen(in: source, from: open) else { return nil }
            return (index, close)
        }
        return nil
    }
}

extension CSSTypedTransform {
    func mapping(_ body: (CSSTypedNumber) -> CSSTypedNumber) -> Self {
        switch self {
        case .translate(let x, let y, let z, let is2D): .translate(body(x), body(y), body(z), is2D: is2D)
        case .rotate(let x, let y, let z, let angle, let is2D):
            .rotate(body(x), body(y), body(z), angle: body(angle), is2D: is2D)
        case .scale(let x, let y, let z, let is2D): .scale(body(x), body(y), body(z), is2D: is2D)
        case .skew(let x, let y): .skew(body(x), body(y))
        case .skewX(let x): .skewX(body(x))
        case .skewY(let y): .skewY(body(y))
        case .perspective(let length): .perspective(length.map(body))
        case .matrix: self
        }
    }

    /// CSS Typed OM 1 §5.5. Nil if an argument has no typed form.
    static func parse(_ source: String) -> [Self]? {
        var result: [Self] = []
        let valid = CSSPropertyValue.visitTransforms(source) { name, body in
            let texts = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
            guard let item = function(name, texts.map { $0.trimmingCSSWhitespace() }) else { return false }
            result.append(item)
            return true
        }
        return valid ? result : nil
    }

    private static func function(_ name: String, _ texts: [String]) -> Self? {
        if name == "perspective" {
            guard texts.count == 1 else { return nil }
            if texts[0].asciiLowercased == "none" { return .perspective(nil) }
            return number(texts[0], .length).map { .perspective($0) }
        }
        func numbers(_ kinds: Kind...) -> [CSSTypedNumber]? {
            guard kinds.count == texts.count else { return nil }
            let values = zip(texts, kinds).compactMap { number($0, $1) }
            return values.count == texts.count ? values : nil
        }
        let zero = CSSTypedNumber.unit(0, "px")
        let one = CSSTypedNumber.number(1)
        let none = CSSTypedNumber.number(0)
        switch name {
        case "translate":
            if texts.count == 1 {
                return numbers(.lengthPercentage).map { .translate($0[0], zero, zero, is2D: true) }
            }
            return numbers(.lengthPercentage, .lengthPercentage).map {
                .translate($0[0], $0[1], zero, is2D: true)
            }
        case "translatex": return numbers(.lengthPercentage).map { .translate($0[0], zero, zero, is2D: true) }
        case "translatey": return numbers(.lengthPercentage).map { .translate(zero, $0[0], zero, is2D: true) }
        case "translatez": return numbers(.length).map { .translate(zero, zero, $0[0], is2D: false) }
        case "translate3d":
            return numbers(.lengthPercentage, .lengthPercentage, .length).map {
                .translate($0[0], $0[1], $0[2], is2D: false)
            }
        case "scale":
            if texts.count == 1 { return numbers(.number).map { .scale($0[0], $0[0], one, is2D: true) } }
            return numbers(.number, .number).map { .scale($0[0], $0[1], one, is2D: true) }
        case "scalex": return numbers(.number).map { .scale($0[0], one, one, is2D: true) }
        case "scaley": return numbers(.number).map { .scale(one, $0[0], one, is2D: true) }
        case "scalez": return numbers(.number).map { .scale(one, one, $0[0], is2D: false) }
        case "scale3d":
            return numbers(.number, .number, .number).map { .scale($0[0], $0[1], $0[2], is2D: false) }
        case "rotate": return numbers(.angle).map { .rotate(none, none, one, angle: $0[0], is2D: true) }
        case "rotatex": return numbers(.angle).map { .rotate(one, none, none, angle: $0[0], is2D: false) }
        case "rotatey": return numbers(.angle).map { .rotate(none, one, none, angle: $0[0], is2D: false) }
        case "rotatez": return numbers(.angle).map { .rotate(none, none, one, angle: $0[0], is2D: false) }
        case "rotate3d":
            return numbers(.number, .number, .number, .angle).map {
                .rotate($0[0], $0[1], $0[2], angle: $0[3], is2D: false)
            }
        case "skew":
            if texts.count == 1 { return numbers(.angle).map { .skew($0[0], .unit(0, "deg")) } }
            return numbers(.angle, .angle).map { .skew($0[0], $0[1]) }
        case "skewx": return numbers(.angle).map { .skewX($0[0]) }
        case "skewy": return numbers(.angle).map { .skewY($0[0]) }
        case "matrix", "matrix3d":
            let elements = texts.compactMap {
                CSSTypedNumber(parsing: $0)?.converted(to: "number", checkpoint: {})
            }
            guard elements.count == texts.count, elements.count == (name == "matrix" ? 6 : 16) else {
                return nil
            }
            return .matrix(elements)
        default: return nil
        }
    }

    private enum Kind { case length, lengthPercentage, number, angle }

    private static func number(_ text: String, _ kind: Kind) -> CSSTypedNumber? {
        guard let value = CSSTypedNumber(parsing: text), let type = value.type else { return nil }
        let zero = value == .number(0)
        switch kind {
        case .number: return type.matches(nil) ? value : nil
        case .angle: return zero ? .unit(0, "deg") : type.matches(.angle) ? value : nil
        case .length, .lengthPercentage:
            if zero { return .unit(0, "px") }
            return type.matches(.length, percentages: kind == .lengthPercentage) ? value : nil
        }
    }
}

/// Properties that only stand for others.
enum CSSShorthands {
    static let names: Set<String> = [
        "all", "animation", "background", "border", "border-block", "border-block-color", "border-block-end",
        "border-block-start", "border-block-style", "border-block-width", "border-bottom", "border-color",
        "border-image", "border-inline", "border-inline-color", "border-inline-end", "border-inline-start",
        "border-inline-style", "border-inline-width", "border-left", "border-radius", "border-right",
        "border-style", "border-top", "border-width", "column-rule", "columns", "contain-intrinsic-size",
        "container", "flex", "flex-flow", "font", "font-synthesis", "font-variant", "gap", "grid",
        "grid-area",
        "grid-column", "grid-gap",
        "grid-row", "grid-template", "inset", "inset-block", "inset-inline", "list-style", "margin",
        "margin-block", "margin-inline", "marker", "mask", "mask-border", "offset", "outline", "overflow",
        "overscroll-behavior", "padding", "padding-block", "padding-inline", "place-content", "place-items",
        "place-self", "scroll-margin", "scroll-margin-block", "scroll-margin-inline", "scroll-padding",
        "scroll-padding-block", "scroll-padding-inline", "text-decoration", "text-emphasis", "text-wrap",
        "transition", "white-space", "-webkit-mask", "-webkit-flex-flow", "-webkit-text-stroke",
    ]
}

extension CSSStyleDeclaration {
    /// The declarations with each shorthand replaced by the properties it sets. A shorthand that has no
    /// expansion stays as it is.
    package var longhands: CSSStyleDeclaration {
        guard propertyNames.contains(where: CSSShorthands.names.contains) else { return self }
        return CSSStyleDeclaration(
            specified.flatMap { declaration -> [CSSSpecifiedDeclaration] in
                guard CSSShorthands.names.contains(declaration.name) else { return [declaration] }
                let expanded = CSSParser.expand(
                    name: declaration.name,
                    value: declaration.value,
                    important: declaration.important
                ).filter { !CSSShorthands.names.contains($0.name) }
                // The longhands of a shorthand with variables have no values of their own.
                guard !expanded.isEmpty, expanded.allSatisfy({ $0.pendingShorthand == nil }) else {
                    return [declaration]
                }
                return expanded.map {
                    CSSSpecifiedDeclaration(name: $0.name, value: $0.value, important: $0.important)
                }
            }
        )
    }
}

extension StyleSheet {
    package static func isShorthand(_ property: String) -> Bool { CSSShorthands.names.contains(property) }
}
