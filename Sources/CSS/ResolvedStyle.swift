import Foundation

/// The size, margins and other lengths that layout gave a box, in CSS pixels.
package struct CSSUsedBox {
    /// The size that `width` and `height` describe, which depends on `box-sizing`.
    package var size: CGSize?
    package var borderSize: CGSize = .zero
    package var margin: (top: Double, right: Double, bottom: Double, left: Double) = (0, 0, 0, 0)
    package var padding: (top: Double, right: Double, bottom: Double, left: Double) = (0, 0, 0, 0)
    /// Physical offsets for relative positioning, or distances to the containing block
    /// for absolute positioning.
    package var inset: (top: Double, right: Double, bottom: Double, left: Double)?
    package var gridTemplateColumns: String?
    package var gridTemplateRows: String?

    package init() {}

    /// The properties whose resolved value is the used value of a box.
    package static let properties: Set<String> = [
        "width", "height", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding-top", "padding-right", "padding-bottom", "padding-left",
        "top", "right", "bottom", "left", "transform-origin", "perspective-origin",
        "grid-template-columns", "grid-template-rows",
    ]

    func value(_ property: String) -> Double? {
        switch property {
        case "width": size.map { Double($0.width) }
        case "height": size.map { Double($0.height) }
        case "margin-top": margin.top
        case "margin-right": margin.right
        case "margin-bottom": margin.bottom
        case "margin-left": margin.left
        case "padding-top": padding.top
        case "padding-right": padding.right
        case "padding-bottom": padding.bottom
        case "padding-left": padding.left
        case "top": inset?.top
        case "right": inset?.right
        case "bottom": inset?.bottom
        case "left": inset?.left
        default: nil
        }
    }
}

/// CSSOM §6.7.2 rounds a number to at most six decimals.
package func cssOMNumber(_ number: Double) -> String {
    guard abs(number) < 1e9 else { return CSSPropertyValue.serialize(number) }
    return CSSPropertyValue.serialize((number * 1e6).rounded() / 1e6)
}

/// CSSOM §9. The resolved values of one element or pseudo-element.
package struct CSSResolvedStyle {
    /// The cascaded values. A property without a declaration is absent.
    let style: ComputedStyle
    let viewport: CGSize
    let fontSize: Double
    let containerWidth: Double?
    let containerHeight: Double?
    /// Reads the root element's style, so only relative lengths ask for it.
    let rootFontSize: () -> Double
    /// Reads layout, so only the properties in `CSSUsedBox.properties` ask for it. Without it the
    /// values are the computed ones, which CSS Typed OM exposes.
    let box: (() -> CSSUsedBox?)?

    private var lengths: CSSLength {
        CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize(),
            containerWidth: containerWidth,
            containerHeight: containerHeight
        )
    }

    package init(
        style: ComputedStyle,
        viewport: CGSize,
        rootFontSize: @escaping () -> Double,
        box: (() -> CSSUsedBox?)?,
        containerWidth: Double? = nil,
        containerHeight: Double? = nil
    ) {
        self.style = style
        self.viewport = viewport
        self.rootFontSize = rootFontSize
        fontSize =
            style.fontSizeDimension?.pixelValue
            ?? style["font-size"].flatMap(CSSPropertyValue.primitive).map(\.number)
            ?? 16
        self.box = box
        self.containerWidth = containerWidth
        self.containerHeight = containerHeight
    }

    /// Every longhand that a computed style lists, in the order of their names.
    package static let longhands = initialValues.keys.sorted()

    package func value(for name: String) -> String {
        if name.hasPrefix("--") { return style[name] ?? "" }
        let property = Self.aliases[name] ?? canonicalCSSProperty(name)
        if let initial = Self.initialValues[property] { return longhand(property, initial: initial) }
        if let shorthand = shorthand(property) { return shorthand }
        return style[property] ?? ""
    }

    // MARK: - Longhands

    /// The horizontal, left-to-right equivalents that the cascade stores.
    private static let aliases: [String: String] = {
        var result = [
            "inline-size": "width", "block-size": "height",
            "min-inline-size": "min-width", "max-inline-size": "max-width",
            "min-block-size": "min-height", "max-block-size": "max-height",
            "overflow-inline": "overflow-x", "overflow-block": "overflow-y",
            "overscroll-behavior-inline": "overscroll-behavior-x",
            "overscroll-behavior-block": "overscroll-behavior-y",
            "grid-row-gap": "row-gap", "grid-column-gap": "column-gap", "grid-gap": "gap",
            "-webkit-appearance": "appearance",
            "-webkit-user-select": "user-select", "-webkit-box-decoration-break": "box-decoration-break",
        ]
        for (logical, side) in [
            ("inline-start", "left"), ("inline-end", "right"), ("block-start", "top"),
            ("block-end", "bottom"),
        ] {
            result["inset-\(logical)"] = side
            for prefix in ["margin", "padding", "scroll-margin", "scroll-padding", "border"] {
                result["\(prefix)-\(logical)"] = "\(prefix)-\(side)"
            }
            for part in ["width", "style", "color"] {
                result["border-\(logical)-\(part)"] = "border-\(side)-\(part)"
            }
        }
        result["border-start-start-radius"] = "border-top-left-radius"
        result["border-start-end-radius"] = "border-top-right-radius"
        result["border-end-start-radius"] = "border-bottom-left-radius"
        result["border-end-end-radius"] = "border-bottom-right-radius"
        let prefixed = [
            "align-content", "align-items", "align-self", "backface-visibility", "background-clip",
            "background-origin", "background-size", "box-shadow", "box-sizing", "filter", "flex",
            "flex-basis", "flex-direction", "flex-flow", "flex-grow", "flex-shrink", "flex-wrap",
            "justify-content", "mask", "mask-image", "mask-position", "mask-size", "mask-repeat",
            "mask-origin", "mask-clip", "order", "perspective", "perspective-origin", "transform",
            "transform-origin", "transform-style", "border-radius", "border-top-left-radius",
            "border-top-right-radius", "border-bottom-left-radius", "border-bottom-right-radius",
        ]
        for name in prefixed { result["-webkit-" + name] = name }
        return result
    }()

    private func longhand(_ property: String, initial: String) -> String {
        if CSSUsedBox.properties.contains(property), let used = usedValue(property) { return used }
        let value = style[property] ?? component(of: property) ?? initial
        if property == "color" || property.hasSuffix("color") || property == "fill" || property == "stroke" {
            return color(value, for: property)
        }
        switch property {
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "column-rule-width":
            // CSS Backgrounds 3 §4.3 / CSS Multicol 1 §4.1: a side without a style has no width.
            let line = longhand(property.replacing("-width", with: "-style"), initial: "none").asciiLowercased
            return line == "none" || line == "hidden" ? "0px" : lineWidth(value)
        case "outline-width", "-webkit-text-stroke-width": return lineWidth(value)
        case "stroke-width", "stroke-dashoffset", "cx", "cy", "r", "rx", "ry", "x", "y", "baseline-shift":
            return userUnits(value)
        case "stroke-dasharray":
            guard value != "none", let dashes = svgLengthList(value) else { return value }
            return dashes.map(userUnits).joined(separator: ", ")
        case "line-height" where box != nil:
            // CSS 2 §10.8.1: the used value of a number or percentage depends on the font size.
            if let number = CSSPropertyValue.primitive(value) {
                if number.unit.isEmpty { return Self.pixels(number.number * fontSize) }
                if number.unit == "%" { return Self.pixels(number.number / 100 * fontSize) }
            } else if case .number(let number)? = CSSLength.absoluteValue(value) {
                return Self.pixels(number * fontSize)
            }
        case "font-family":
            return Self.families(value)
        case "content", "quotes", "grid-template-areas", "animation-name", "transition-property",
            "will-change", "container-name":
            return value
        case "box-shadow", "text-shadow": return shadows(value, box: property == "box-shadow")
        case "filter", "backdrop-filter": return filters(value)
        case "background-position-x", "background-position-y",
            "-webkit-mask-position-x", "-webkit-mask-position-y":
            let axis: CSSPositionAxis.Axis = property.hasSuffix("-x") ? .horizontal : .vertical
            return splitTopLevel(value, separator: ",").map { positionAxis($0, axis: axis) }.joined(
                separator: ", "
            )
        case "object-position":
            return splitTopLevel(value, separator: ",").map(position).joined(separator: ", ")
        case "transform-origin", "perspective-origin": return position(value)
        case "transform": return transform(value)
        case "clip-path":
            let context = CSSInterpolationContext(
                fontSize: fontSize,
                rootFontSize: rootFontSize(),
                viewport: viewport
            )
            return CSSClipPath(value)?.computed(context) ?? value
        case "shape-outside":
            let context = CSSInterpolationContext(
                fontSize: fontSize,
                rootFontSize: rootFontSize(),
                viewport: viewport
            )
            return CSSShapeOutside(value)?.computed(context) ?? value
        case "font-weight":
            return value == "normal" ? "400" : value == "bold" ? "700" : value
        case "font-style", "font-feature-settings", "font-variation-settings":
            return CSSFontProperties.computed(value, for: property)
        default: break
        }
        return absolute(
            value,
            zero: Self.acceptsLength(initial, property),
            minimum: CSSTypedValue.minimum(for: property)
        )
    }

    private func usedValue(_ property: String) -> String? {
        guard let box else { return nil }
        if property.hasPrefix("margin") || property.hasPrefix("padding") {
            // Layout does not change an absolute length.
            guard let value = style[property], CSSLength.absoluteValue(value) == nil else { return nil }
        }
        guard let used = box() else { return nil }
        // A fragmented inline can supply relative insets without a single box
        // for resolving its other lengths.
        if used.size == nil {
            switch property {
            case "top", "right", "bottom", "left": break
            default: return nil
            }
        }
        if property == "grid-template-columns" { return used.gridTemplateColumns }
        if property == "grid-template-rows" { return used.gridTemplateRows }
        if property == "transform-origin" || property == "perspective-origin" {
            let size = used.borderSize
            var parts = splitWhitespace(position(style[property] ?? "50% 50%"))
            for (index, basis) in [size.width, size.height].enumerated() where index < parts.count {
                guard let length = lengths.resolve(parts[index], basis: basis) else { return nil }
                parts[index] = Self.pixels(length)
            }
            if parts.count == 3, parts[2] == "0px" { parts.removeLast() }
            return parts.joined(separator: " ")
        }
        return used.value(property).map(Self.pixels)
    }

    private func color(_ value: String, for property: String) -> String {
        let keyword = value.asciiLowercased
        let usesInk = keyword == "currentcolor" || (property == "caret-color" && keyword == "auto")
        if usesInk, property != "color" { return color(style["color"] ?? "black", for: "color") }
        if property == "fill" || property == "stroke",
            case .url(let url, let fallback)? = CSSPaintValue(value)
        {
            let server = "url(\(serializedCSSString(url)))"
            return fallback.map { "\(server) \(color($0, for: property))" } ?? server
        }
        return computedCSSColor(value, elementColor: style["color"]) ?? value
    }

    /// SVG 2 §8.9. A number in an SVG property is a length in user units.
    private func userUnits(_ value: String) -> String {
        cssNumber(value).map(Self.pixels) ?? absolute(value, zero: true)
    }

    private func lineWidth(_ value: String) -> String {
        switch value.asciiLowercased {
        case "thin": "1px"
        case "medium": "3px"
        case "thick": "5px"
        default: absolute(value, zero: true, minimum: 0)
        }
    }

    private func positionAxis(_ value: String, axis: CSSPositionAxis.Axis) -> String {
        guard let parsed = CSSPositionAxis(value, axis: axis) else { return absolute(value, zero: true) }
        let distance = parsed.offset.map { absolute($0, zero: true) }
        switch parsed.edge {
        case "center": return "50%"
        case "right", "bottom": return distance.map { "calc(100% - \($0))" } ?? "100%"
        default: return distance ?? "0%"
        }
    }

    /// Two or three coordinates, with keywords as percentages.
    private func position(_ value: String) -> String {
        var parts = splitWhitespace(value.asciiLowercased)
        guard (1...3).contains(parts.count) else { return absolute(value, zero: true) }
        if parts.count == 1 { parts.append("center") }
        let vertical = ["top", "bottom"]
        let horizontal = ["left", "right"]
        if vertical.contains(parts[0]) || horizontal.contains(parts[1]) { parts.swapAt(0, 1) }
        return parts.map { part in
            switch part {
            case "left", "top": "0%"
            case "center": "50%"
            case "right", "bottom": "100%"
            default: absolute(part, zero: true)
            }
        }.joined(separator: " ")
    }

    private func shadows(_ value: String, box: Bool) -> String {
        if value.asciiLowercased == "none" { return "none" }
        return splitTopLevel(value, separator: ",").map { layer in
            var ink = "currentcolor"
            var sizes: [String] = []
            var inset = false
            for token in splitWhitespace(layer) {
                if token.asciiLowercased == "inset" {
                    inset = true
                } else if isLengthOrPercentage(token) {
                    // The third length is the radius of the blur.
                    sizes.append(absolute(token, zero: true, minimum: sizes.count == 2 ? 0 : -.infinity))
                } else {
                    ink = token
                }
            }
            while sizes.count < (box ? 4 : 3) { sizes.append("0px") }
            return ([color(ink, for: "")] + sizes + (inset ? ["inset"] : [])).joined(separator: " ")
        }.joined(separator: ", ")
    }

    /// Filter Effects 1 §7. Amounts are numbers, and the color of a shadow comes first.
    private func filters(_ value: String) -> String {
        guard let functions = CSSColorFilter.parse(value), !functions.isEmpty else { return value }
        return functions.map { function in
            switch function {
            case .brightness(let amount): amountFunction("brightness", amount)
            case .contrast(let amount): amountFunction("contrast", amount)
            case .grayscale(let amount): amountFunction("grayscale", amount)
            case .invert(let amount): amountFunction("invert", amount)
            case .opacity(let amount): amountFunction("opacity", amount)
            case .saturate(let amount): amountFunction("saturate", amount)
            case .sepia(let amount): amountFunction("sepia", amount)
            case .hueRotate(let angle): "hue-rotate(\(cssOMNumber(angle))deg)"
            case .blur(let radius): "blur(\(absolute(radius, zero: true)))"
            case .dropShadow(let x, let y, let blur, let ink):
                "drop-shadow("
                    + ([color(ink ?? "currentcolor", for: "")]
                    + [x, y, blur ?? "0px"].map { absolute($0, zero: true) }).joined(separator: " ")
                    + ")"
            case .url(let reference):
                "url(\(serializedCSSString(reference)))"
            }
        }.joined(separator: " ")
    }

    private func amountFunction(_ name: String, _ amount: Float) -> String {
        "\(name)(\(cssOMNumber(Double("\(amount)") ?? Double(amount))))"
    }

    /// Replaces the lengths and percentages of the translations.
    private func transform(_ value: String) -> String {
        guard value.asciiLowercased.contains("translate") else { return value }
        return splitWhitespace(value).map { function in
            guard function.asciiLowercased.hasPrefix("translate"), function.last == ")",
                let open = function.firstIndex(of: "(")
            else { return function }
            let name = String(function[..<open])
            let arguments = splitTopLevel(
                String(function[function.index(after: open)...].dropLast()),
                separator: ","
            )
            let usesHeight = name.asciiLowercased == "translatey"
            let size = arguments.contains { $0.contains("%") } ? box?()?.borderSize : .zero
            guard let size else { return function }
            let pixels = arguments.enumerated().map { index, argument in
                let basis = index == 1 || usesHeight ? size.height : size.width
                return lengths.resolve(argument.trimmingASCIIWhitespace(), basis: basis)
                    .map(Self.pixels) ?? argument
            }
            return name + "(" + pixels.joined(separator: ", ") + ")"
        }.joined(separator: " ")
    }

    /// Makes the lengths of a value absolute and gives URLs their quoted form.
    private func absolute(_ value: String, zero: Bool, minimum: Double = -.infinity) -> String {
        let layers = splitTopLevel(value, separator: ",")
        guard layers.count == 1 else {
            return layers.map { absolute($0, zero: zero, minimum: minimum) }.joined(separator: ", ")
        }
        return splitWhitespace(value).map { token in
            if token.first == "\"" || token.first == "'" { return token }
            if let number = CSSPropertyValue.primitive(token) {
                if number.unit.isEmpty { return zero && number.number == 0 ? "0px" : token }
                guard CSSPropertyValue.lengthUnits.contains(number.unit) else { return token }
            } else if token.contains("(") {
                if let url = cssSerializedURL(token) { return url }
                guard CSSPropertyValue.mathFunction(token) != nil, !token.contains("%") else { return token }
            } else {
                return token
            }
            // The size of a container is known only to layout.
            guard containerWidth != nil || containerHeight != nil || !isContainerRelative(token),
                let length = lengths.resolve(token, basis: 0)
            else {
                return token
            }
            return Self.pixels(max(minimum, length))
        }.joined(separator: " ")
    }

    private static func pixels(_ length: Double) -> String { cssOMNumber(length) + "px" }

    private static func families(_ value: String) -> String {
        splitTopLevel(value, separator: ",").map { family in
            let text = family.trimmingASCIIWhitespace()
            guard text.first == "\"" || text.first == "'" else {
                return splitWhitespace(text).joined(separator: " ")
            }
            return quotedString(in: text, from: text.startIndex).map { serializedCSSString($0.value) } ?? text
        }.joined(separator: ", ")
    }

    private static func acceptsLength(_ initial: String, _ property: String) -> Bool {
        initial.hasSuffix("px") || lengthProperties.contains(property)
    }

    private static let lengthProperties: Set<String> = [
        "width", "height", "min-width", "min-height", "max-width", "max-height", "top", "right", "bottom",
        "left", "flex-basis", "row-gap", "column-gap", "column-width", "letter-spacing", "word-spacing",
        "background-size", "mask-size", "text-underline-offset", "text-decoration-thickness", "translate",
        "perspective", "vertical-align", "cx", "cy", "r", "rx", "ry", "x", "y",
    ]

    /// The part of a shorthand that the cascade keeps whole.
    private func component(of property: String) -> String? {
        switch property {
        case "flex-grow", "flex-shrink", "flex-basis":
            return declared("flex").flatMap { value in
                CSSParser.flexLonghands(value).first { $0.name == property }?.value
            }
        case "column-width", "column-count":
            guard let value = declared("columns") else { return nil }
            let count = splitWhitespace(value).first { Int($0) != nil }
            let width = splitWhitespace(value).first { Int($0) == nil && $0.asciiLowercased != "auto" }
            return property == "column-count" ? count : width
        case "column-rule-width", "column-rule-style", "column-rule-color",
            "-webkit-text-stroke-width", "-webkit-text-stroke-color":
            let shorthand = property.hasPrefix("column") ? "column-rule" : "-webkit-text-stroke"
            guard let value = declared(shorthand) else { return nil }
            for token in splitWhitespace(value) {
                let lower = token.asciiLowercased
                let part =
                    Self.lineStyles.contains(lower)
                    ? "style"
                    : ["thin", "medium", "thick"].contains(lower) || isLengthOrPercentage(token)
                        ? "width" : "color"
                if property.hasSuffix(part) { return token }
            }
            return nil
        default: return nil
        }
    }

    private func declared(_ shorthand: String) -> String? {
        style[shorthand].flatMap { $0.isEmpty ? nil : $0 }
    }

    private static let lineStyles: Set<String> = [
        "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset",
    ]

    // MARK: - Shorthands

    private static let sides = ["top", "right", "bottom", "left"]

    /// CSSOM §6.7.2 omits the parts that a shorthand sets to their initial value anyway.
    private func shorthand(_ name: String) -> String? {
        func values(_ names: [String]) -> [String] { names.map(value) }
        func list(_ names: [String], defaults: [String], empty: String) -> String {
            let parts = zip(values(names), defaults).filter { $0 != $1 }.map(\.0)
            return parts.isEmpty ? empty : parts.joined(separator: " ")
        }
        func pair(_ first: String, _ second: String) -> String {
            let (a, b) = (value(for: first), value(for: second))
            return a == b ? a : a + " " + b
        }
        func line(_ prefix: String) -> String {
            let parts = values(["\(prefix)-width", "\(prefix)-style", "\(prefix)-color"])
            return parts.filter { $0 != "none" }.joined(separator: " ")
        }
        switch name {
        case "margin", "padding", "scroll-margin", "scroll-padding":
            return Self.quad(values(Self.sides.map { "\(name)-\($0)" }))
        case "inset": return Self.quad(values(Self.sides))
        case "border-width", "border-style", "border-color":
            let part = name.dropFirst("border-".count)
            return Self.quad(values(Self.sides.map { "border-\($0)-\(part)" }))
        case "border-radius":
            let corners = ["top-left", "top-right", "bottom-right", "bottom-left"]
            let radii = values(corners.map { "border-\($0)-radius" }).map(splitWhitespace)
            let x = Self.quad(radii.map { $0.first ?? "0px" })
            let y = Self.quad(radii.map { $0.last ?? "0px" })
            return x == y ? x : x + " / " + y
        case "border":
            let lines = Self.sides.map { line("border-" + $0) }
            return lines.allSatisfy { $0 == lines[0] } ? lines[0] : ""
        case "border-top", "border-right", "border-bottom", "border-left", "column-rule":
            return line(name)
        case "outline":
            // CSS UI 4 §3.1 puts the color first.
            return values(["outline-color", "outline-style", "outline-width"])
                .filter { $0 != "none" }.joined(separator: " ")
        case "border-inline", "border-block":
            let ends = name == "border-inline" ? ["left", "right"] : ["top", "bottom"]
            let lines = ends.map { line("border-" + $0) }
            return lines[0] == lines[1] ? lines[0] : ""
        case "border-inline-width", "border-inline-style", "border-inline-color",
            "border-block-width", "border-block-style", "border-block-color":
            let part = name.split(separator: "-")[2]
            let ends = name.hasPrefix("border-inline") ? ("left", "right") : ("top", "bottom")
            return pair("border-\(ends.0)-\(part)", "border-\(ends.1)-\(part)")
        case "margin-inline", "padding-inline", "scroll-margin-inline", "scroll-padding-inline":
            let prefix = name.dropLast("-inline".count)
            return pair("\(prefix)-left", "\(prefix)-right")
        case "margin-block", "padding-block", "scroll-margin-block", "scroll-padding-block":
            let prefix = name.dropLast("-block".count)
            return pair("\(prefix)-top", "\(prefix)-bottom")
        case "inset-inline": return pair("left", "right")
        case "inset-block": return pair("top", "bottom")
        case "gap": return pair("row-gap", "column-gap")
        case "overflow": return pair("overflow-x", "overflow-y")
        case "overscroll-behavior": return pair("overscroll-behavior-x", "overscroll-behavior-y")
        case "place-content": return pair("align-content", "justify-content")
        case "place-items": return pair("align-items", "justify-items")
        case "place-self": return pair("align-self", "justify-self")
        case "flex": return values(["flex-grow", "flex-shrink", "flex-basis"]).joined(separator: " ")
        case "flex-flow":
            return list(["flex-direction", "flex-wrap"], defaults: ["row", "nowrap"], empty: "row")
        case "white-space":
            return serializedCSSWhiteSpace(
                collapse: value(for: "white-space-collapse"),
                wrap: value(for: "text-wrap-mode"),
                trim: value(for: "white-space-trim")
            )
        case "text-wrap":
            return list(["text-wrap-mode", "text-wrap-style"], defaults: ["wrap", "auto"], empty: "wrap")
        case "text-box":
            let trim = value(for: "text-box-trim")
            let edge = value(for: "text-box-edge")
            if trim == "none" && edge == "auto" { return "normal" }
            if edge == "auto" { return trim }
            if trim == "trim-both" { return edge }
            return "\(trim) \(edge)"
        case "list-style":
            return list(
                ["list-style-position", "list-style-image", "list-style-type"],
                defaults: ["outside", "none", "disc"],
                empty: "disc"
            )
        case "text-decoration":
            return list(
                ["line", "thickness", "style", "color"].map { "text-decoration-" + $0 },
                defaults: ["none", "auto", "solid", value(for: "color")],
                empty: "none"
            )
        case "-webkit-text-stroke":
            return values(["-webkit-text-stroke-width", "-webkit-text-stroke-color"]).joined(separator: " ")
        case "offset":
            let path = value(for: "offset-path")
            let distance = value(for: "offset-distance")
            let rotate = value(for: "offset-rotate")
            let anchor = value(for: "offset-anchor")
            let position = value(for: "offset-position")
            var parts: [String] = []
            if position != "normal" || path == "none" { parts.append(position) }
            if path != "none" {
                parts.append(path)
                if distance != "0px" { parts.append(distance) }
                if rotate != "auto" { parts.append(rotate) }
            }
            if anchor != "auto" { parts.append("/ \(anchor)") }
            return parts.joined(separator: " ")
        case "columns":
            return list(["column-width", "column-count"], defaults: ["auto", "auto"], empty: "auto")
        case "container":
            let type = value(for: "container-type")
            return value(for: "container-name") + (type == "normal" ? "" : " / " + type)
        case "font-variant": return CSSFontVariant.shorthand(value(for:))
        case "font-synthesis": return CSSFontProperties.synthesisShorthand(value(for:))
        case "font":
            // The shorthand resets these properties, and can only express small capitals.
            let reset = (CSSFontVariant.longhands + CSSFontProperties.resetByFont).filter {
                value(for: $0) != CSSFontProperties.initialValue(of: $0)
            }
            guard reset.isEmpty || reset == ["font-variant-caps"] && value(for: reset[0]) == "small-caps"
            else { return "" }
            var parts = [("style", "normal"), ("variant", "normal"), ("weight", "400"), ("width", "100%")]
                .map { (value(for: "font-" + $0.0), $0.1) }.filter { $0.0 != $0.1 }.map(\.0)
            // The shorthand accepts only keywords for the width.
            if let width = parts.last, width.hasSuffix("%") {
                guard let keyword = CSSFontWidth.keywords.first(where: { Self.percentage($0.value) == width })
                else { return "" }
                parts[parts.count - 1] = keyword.key
            }
            let height = value(for: "line-height")
            parts.append(value(for: "font-size") + (height == "normal" ? "" : " / " + height))
            return (parts + [value(for: "font-family")]).joined(separator: " ")
        case "grid-area", "grid-row", "grid-column":
            return gridLines(name)
        case "grid", "grid-template":
            return serializedGridShorthand(name, values(gridShorthandLonghands[name, default: []]))
        case "background-position", "mask-position":
            let xName = name == "background-position" ? "background-position-x" : "-webkit-mask-position-x"
            let yName = name == "background-position" ? "background-position-y" : "-webkit-mask-position-y"
            return CSSPositionAxis.combine(x: value(for: xName), y: value(for: yName))
        case "background", "mask": return layered(name)
        case "animation":
            return motion(
                [
                    ("animation-duration", "0s"), ("animation-timing-function", "ease"),
                    ("animation-delay", "0s"), ("animation-iteration-count", "1"),
                    ("animation-direction", "normal"), ("animation-fill-mode", "none"),
                    ("animation-play-state", "running"), ("animation-name", "none"),
                ],
                count: "animation-name",
                empty: "none"
            )
        case "transition":
            return motion(
                [
                    ("transition-property", "all"), ("transition-duration", "0s"),
                    ("transition-timing-function", "ease"), ("transition-delay", "0s"),
                    ("transition-behavior", "normal"),
                ],
                count: "transition-property",
                empty: "all"
            )
        default: return nil
        }
    }

    private static func percentage(_ value: Double) -> String { CSSPropertyValue.serialize(value) + "%" }

    /// Drops the sides that repeat the opposite one.
    private static func quad(_ sides: [String]) -> String {
        var parts = sides
        if parts[3] == parts[1] {
            parts.removeLast()
            if parts[2] == parts[0] {
                parts.removeLast()
                if parts[1] == parts[0] { parts.removeLast() }
            }
        }
        return parts.joined(separator: " ")
    }

    /// Drops the trailing lines that the shorthand would derive from the others.
    private func gridLines(_ name: String) -> String {
        let axes = ["row", "column"]
        let longhands =
            name == "grid-area"
            ? ["start", "end"].flatMap { edge in axes.map { "grid-\($0)-\(edge)" } }
            : ["\(name)-start", "\(name)-end"]
        let lines = longhands.map(value)
        for count in 1..<lines.count {
            let text = lines.prefix(count).joined(separator: " / ")
            if gridPlacementLines(name, text) == lines { return text }
        }
        return lines.joined(separator: " / ")
    }

    private func motion(_ parts: [(property: String, initial: String)], count: String, empty: String)
        -> String
    {
        let lists = parts.map { splitTopLevel(value(for: $0.property), separator: ",") }
        let layers = splitTopLevel(value(for: count), separator: ",").count
        return (0..<layers).map { layer in
            var values = zip(parts, lists).map { part, list in
                list.isEmpty ? part.initial : list[layer % list.count]
            }
            // The first time is the duration, so a delay needs one before it.
            let duration = parts.firstIndex { $0.property.hasSuffix("-duration") }!
            let delay = parts.firstIndex { $0.property.hasSuffix("-delay") }!
            let keepsDuration = values[delay] != parts[delay].initial
            for index in values.indices where values[index] == parts[index].initial {
                if index != duration || !keepsDuration { values[index] = "" }
            }
            let text = values.filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? empty : text
        }.joined(separator: ", ")
    }

    private func layered(_ name: String) -> String {
        func list(_ part: String) -> [String] {
            splitTopLevel(value(for: "\(name)-\(part)"), separator: ",")
        }
        let images = list("image")
        let positionX = splitTopLevel(
            value(for: name == "background" ? "background-position-x" : "-webkit-mask-position-x"),
            separator: ","
        )
        let positionY = splitTopLevel(
            value(for: name == "background" ? "background-position-y" : "-webkit-mask-position-y"),
            separator: ","
        )
        let size = list("size")
        let tiling = list("repeat")
        let origin = list("origin")
        let clip = list("clip")
        let attachment = name == "background" ? list("attachment") : ["scroll"]
        func item(_ list: [String], _ index: Int, _ initial: String) -> String {
            list.isEmpty ? initial : list[index % list.count]
        }
        let base = name == "background" ? "padding-box" : "border-box"
        return images.indices.map { index in
            var parts: [String] = []
            if images[index] != "none" { parts.append(images[index]) }
            let place = item(positionX, index, "0%") + " " + item(positionY, index, "0%")
            let extent = item(size, index, "auto")
            if extent != "auto" {
                parts.append(place + " / " + extent)
            } else if place != "0% 0%" {
                parts.append(place)
            }
            let tile = item(tiling, index, "repeat")
            if tile != "repeat" { parts.append(tile) }
            let scroll = item(attachment, index, "scroll")
            if scroll != "scroll" { parts.append(scroll) }
            let boxes = (item(origin, index, base), item(clip, index, "border-box"))
            if boxes.0 != base || boxes.1 != "border-box" {
                parts.append(boxes.0 == boxes.1 ? boxes.0 : boxes.0 + " " + boxes.1)
            }
            if name == "background", index == images.count - 1 {
                let ink = value(for: "background-color")
                if ink != "rgba(0, 0, 0, 0)" { parts.append(ink) }
            }
            return parts.isEmpty ? "none" : parts.joined(separator: " ")
        }.joined(separator: ", ")
    }
}

extension CSSResolvedStyle {
    /// The initial value from each property's definition. The pinned Webref snapshot has only the syntax.
    fileprivate static let initialValues: [String: String] = {
        var result: [String: String] = [:]
        func add(_ initial: String, _ names: String) {
            for name in names.split(whereSeparator: \.isWhitespace) { result[String(name)] = initial }
        }
        add(
            "auto",
            """
            accent-color align-self aspect-ratio bottom break-after break-before break-inside caret-color
            clip column-count column-width cursor flex-basis grid-auto-columns grid-auto-rows
            grid-column-end grid-column-start grid-row-end grid-row-start height image-rendering
            isolation justify-self left mask-size min-height min-width overflow-anchor
            overscroll-behavior-x overscroll-behavior-y page pointer-events position-anchor
            quotes right rx ry scroll-behavior scrollbar-color scrollbar-gutter scrollbar-width
            scroll-padding-bottom scroll-padding-left scroll-padding-right scroll-padding-top
            table-layout text-decoration-skip-ink text-decoration-thickness text-rendering
            text-underline-offset text-underline-position text-wrap-style top touch-action user-select
            width will-change z-index background-size font-kerning font-optical-sizing
            hyphenate-character hyphenate-limit-chars -webkit-font-smoothing
            """
        )
        add(
            "none",
            """
            animation-name anchor-name anchor-scope appearance backdrop-filter background-image border-bottom-style
            border-image-source border-left-style border-right-style border-top-style box-shadow clear
            clip-path column-rule-style column-span contain container-name counter-increment
            counter-reset counter-set d filter float font-size-adjust grid-template-areas
            grid-template-columns grid-template-rows list-style-image margin-trim mask-image max-height max-width
            outline-style overlay perspective position-area resize rotate scale scroll-snap-align scroll-snap-type
            shape-outside stroke
            stroke-dasharray text-combine-upright text-decoration-line text-emphasis-style text-shadow
            text-transform transform translate white-space-trim
            """
        )
        add(
            "normal",
            """
            align-content align-items animation-direction background-blend-mode column-gap content
            font-feature-settings font-style font-variation-settings font-variant-alternates
            font-variant-caps font-variant-east-asian font-variant-emoji font-variant-ligatures
            font-variant-numeric font-variant-position
            justify-content letter-spacing line-height mix-blend-mode overflow-wrap row-gap
            scroll-snap-stop transition-behavior unicode-bidi word-break color-scheme container-type
            """
        )
        add(
            "0px",
            """
            border-bottom-left-radius border-bottom-right-radius border-spacing border-top-left-radius
            border-top-right-radius cx cy margin-bottom margin-left margin-right margin-top
            outline-offset padding-bottom padding-left padding-right padding-top r
            scroll-margin-bottom scroll-margin-left scroll-margin-right scroll-margin-top
            shape-margin stroke-dashoffset text-indent word-spacing x y -webkit-text-stroke-width
            """
        )
        add(
            "medium",
            """
            border-bottom-width border-left-width border-right-width border-top-width column-rule-width
            outline-width
            """
        )
        add(
            "currentcolor",
            """
            border-bottom-color border-left-color border-right-color border-top-color column-rule-color
            outline-color text-decoration-color text-emphasis-color -webkit-text-fill-color
            -webkit-text-stroke-color
            """
        )
        add("visible", "backface-visibility content-visibility overflow-x overflow-y visibility")
        add("black", "color fill flood-color stop-color")
        add("transparent", "background-color")
        add("0s", "animation-delay animation-duration transition-delay transition-duration")
        add("ease", "animation-timing-function transition-timing-function")
        add("1", "animation-iteration-count fill-opacity flex-shrink flood-opacity opacity stop-opacity")
        add("1", "stroke-opacity")
        add("0", "flex-grow order")
        add("2", "orphans widows")
        add("start", "text-align text-anchor")
        add(
            "0%",
            "background-position-x background-position-y -webkit-mask-position-x -webkit-mask-position-y"
        )
        add("0% 0%", "object-position")
        add("50% 50%", "object-position perspective-origin transform-origin")
        add("repeat", "background-repeat mask-repeat")
        add("border-box", "background-clip mask-clip mask-origin")
        add("separate", "border-collapse")
        add("nonzero", "clip-rule fill-rule")
        add("row", "flex-direction grid-auto-flow")
        for (name, initial) in [
            ("animation-composition", "replace"), ("animation-fill-mode", "none"),
            ("animation-play-state", "running"), ("animation-range-end", "normal"),
            ("animation-range-start", "normal"), ("animation-timeline", "auto"),
            ("timeline-scope", "none"),
            ("scroll-timeline-axis", "block"), ("scroll-timeline-name", "none"),
            ("view-timeline-axis", "block"), ("view-timeline-inset", "auto"), ("view-timeline-name", "none"),
            ("background-attachment", "scroll"), ("background-origin", "padding-box"),
            ("box-decoration-break", "slice"), ("box-sizing", "content-box"), ("caption-side", "top"),
            ("color-interpolation", "srgb"), ("color-interpolation-filters", "linearrgb"),
            ("column-fill", "balance"), ("direction", "ltr"),
            ("display", "inline"), ("dominant-baseline", "auto"), ("empty-cells", "show"),
            ("flex-wrap", "nowrap"), ("field-sizing", "fixed"), ("font-family", "serif"),
            ("font-size", "16px"),
            ("font-synthesis-position", "auto"), ("font-synthesis-small-caps", "auto"),
            ("font-synthesis-style", "auto"), ("font-synthesis-weight", "auto"), ("font-weight", "400"),
            ("font-width", "100%"), ("line-break", "auto"), ("hyphens", "manual"),
            ("justify-items", "legacy"), ("image-orientation", "from-image"),
            ("list-style-position", "outside"), ("list-style-type", "disc"),
            ("mask-composite", "add"), ("mask-mode", "match-source"), ("mask-type", "luminance"),
            ("object-fit", "fill"), ("offset-anchor", "auto"), ("offset-distance", "0px"),
            ("offset-path", "none"), ("offset-position", "normal"), ("offset-rotate", "auto"),
            ("paint-order", "normal"), ("position", "static"),
            ("quotes", "auto"),
            ("stroke-linecap", "butt"),
            ("stroke-linejoin", "miter"), ("stroke-miterlimit", "4"), ("stroke-width", "1px"),
            ("tab-size", "8"), ("text-align-last", "auto"), ("text-box-edge", "auto"),
            ("text-box-trim", "none"), ("text-decoration-skip-ink", "auto"),
            ("text-decoration-style", "solid"), ("text-emphasis-position", "over right"),
            ("-webkit-line-clamp", "none"), ("-webkit-box-orient", "horizontal"),
            ("-webkit-box-pack", "start"), ("-webkit-box-align", "stretch"), ("-webkit-box-flex", "0"),
            ("-webkit-box-ordinal-group", "1"), ("-webkit-tap-highlight-color", "rgba(0, 0, 0, 0.18)"),
            ("text-justify", "auto"), ("text-orientation", "mixed"),
            ("text-overflow", "clip"),
            ("text-wrap-mode", "wrap"), ("transform-box", "view-box"), ("transform-style", "flat"),
            ("transition-property", "all"), ("vertical-align", "baseline"), ("vector-effect", "none"),
            ("white-space-collapse", "collapse"), ("writing-mode", "horizontal-tb"), ("zoom", "1"),
        ] {
            result[name] = initial
        }
        return result
    }()
}
