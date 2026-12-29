import DOM
import Foundation

extension CSSParser {
    static func expand(
        name: String,
        value: String,
        important: Bool,
        checkUnitless: Bool = true,
        reduceMath: Bool = true
    ) -> [Declaration] {
        var output: [Declaration] = []
        expand(
            name: name,
            value: value,
            important: important,
            checkUnitless: checkUnitless,
            reduceMath: reduceMath,
            into: &output
        )
        return output
    }

    static func expand(
        name: String,
        value: String,
        important: Bool,
        checkUnitless: Bool = true,
        reduceMath: Bool = true,
        into output: inout [Declaration]
    ) {
        if checkUnitless, rejectsNonzeroUnitlessLength(property: name, value: value) { return }
        var value = value
        var needsElement = false
        if reduceMath, value.utf8.contains(UInt8(ascii: "(")) || name == "color",
            !containsSubstitutionFunction(value)
        {
            guard let cascaded = CSSCascadedValue(value, for: name) else { return }
            value = cascaded.text
            needsElement = cascaded.needsElement
        }
        func declaration(_ name: String, _ value: String) -> Declaration {
            var declaration = Declaration(name: name, value: value, important: important)
            declaration.needsElement =
                needsElement
                || (CSSCascadedValue.mayContainSystemColor(name)
                    && CSSSystemColor.containsKeyword(in: value))
            return declaration
        }
        func quad(_ prefix: String, values: [String]) -> [Declaration] {
            guard (1...4).contains(values.count) else { return [] }
            return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
                declaration("\(prefix)-\($0.0)", $0.1)
            }
        }
        func expandPendingOrWide(
            _ shorthand: String = name,
            longhands: [String]
        ) -> Bool {
            if containsSubstitutionFunction(value) {
                for longhand in longhands {
                    output.append(
                        Declaration(
                            name: longhand,
                            value: value,
                            important: important,
                            pendingShorthand: shorthand
                        )
                    )
                }
                return true
            }
            if CSSWideKeyword(value) != nil {
                for longhand in longhands {
                    output.append(declaration(longhand, value))
                }
                return true
            }
            return false
        }

        switch name {
        case "animation", "transition":
            let shorthand = name == "animation" ? MotionShorthand.animation : .transition
            if expandPendingOrWide(longhands: shorthand.longhands) { return }
            output.append(contentsOf: shorthand.expand(value, make: declaration))
        case "-webkit-appearance":
            output.append(declaration("appearance", value))
        case "-webkit-box-decoration-break":
            // Both names keep their own declaration but set the same computed value.
            guard let value = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration("box-decoration-break", value))
        case "user-select", "-webkit-user-select":
            let keyword = value.asciiLowercased
            guard
                ["auto", "text", "none", "all", "contain"].contains(keyword)
                    || CSSPropertyValue.cssWideKeywords.contains(keyword)
                    || containsSubstitutionFunction(value)
            else { return }
            output.append(declaration("user-select", value))
        case "container":
            if expandPendingOrWide(longhands: ["container-name", "container-type"]) { return }
            guard let parsed = CSSPropertyValue.parseContainerShorthand(value) else { return }
            output.append(declaration("container-name", parsed.name))
            output.append(declaration("container-type", parsed.type))
        case "container-name", "container-type":
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "position-try":
            let longhands = ["position-try-order", "position-try-fallbacks"]
            if expandPendingOrWide(longhands: longhands) { return }
            guard let parsed = CSSPositionTryShorthand.parse(value) else { return }
            output.append(declaration("position-try-order", parsed.order))
            output.append(declaration("position-try-fallbacks", parsed.fallbacks))
        case "position-try-fallbacks", "position-try-order", "position-visibility":
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "overflow":
            if expandPendingOrWide(longhands: ["overflow-x", "overflow-y"]) { return }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            let axes = splitWhitespace(normalized)
            output.append(declaration("overflow-x", axes[0]))
            output.append(declaration("overflow-y", axes[axes.count - 1]))
        case "display", "overflow-x", "overflow-y", "text-overflow", "float", "image-rendering",
            "image-orientation",
            "object-position",
            "object-fit", "box-decoration-break", "-webkit-font-smoothing", "position", "list-style-type",
            "list-style-position",
            "list-style-image", "counter-reset", "counter-increment", "counter-set", "quotes",
            _ where CSSPropertyValue.lineProperties.contains(name):
            guard let value = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, value))
        case "filter", "backdrop-filter", "aspect-ratio":
            let lower = value.asciiLowercased
            guard
                containsSubstitutionFunction(value)
                    || CSSPropertyValue.cssWideKeywords.contains(lower)
                    || (name == "aspect-ratio"
                        ? CSSAspectRatio(value) != nil : CSSColorFilter.parse(value) != nil)
            else { return }
            output.append(declaration(name, value))
        case "list-style":
            if expandPendingOrWide(longhands: listStyleLonghands) { return }
            guard let values = listStyleValues(value) else { return }
            output.append(contentsOf: zip(listStyleLonghands, values).map(declaration))
        case "marker":
            let longhands = ["marker-start", "marker-mid", "marker-end"]
            if expandPendingOrWide(longhands: longhands) { return }
            guard let normalized = CSSPropertyValue.normalizedSVG(value, for: "marker") else { return }
            for longhand in longhands { output.append(declaration(longhand, normalized)) }
        case "outline":
            if expandPendingOrWide(longhands: ["outline-width", "outline-style", "outline-color"]) { return }
            output.append(contentsOf: outline(values: splitWhitespace(value), make: declaration))
        case "columns":
            if expandPendingOrWide(longhands: ["column-width", "column-count"]) { return }
            output.append(contentsOf: columnsShorthand(values: splitWhitespace(value), make: declaration))
        case "column-rule":
            if expandPendingOrWide(
                longhands: ["column-rule-width", "column-rule-style", "column-rule-color"]
            ) {
                return
            }
            output.append(
                contentsOf: lineShorthand(
                    prefix: "column-rule",
                    values: splitWhitespace(value),
                    allowAutoStyle: false,
                    preserveEmpty: false,
                    make: declaration
                )
            )
        case "column-width", "column-count", "column-fill", "column-span",
            "column-rule-width", "column-rule-style", "column-rule-color",
            "break-inside", "break-before", "break-after":
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "text-decoration":
            if expandPendingOrWide(longhands: textDecorationLonghands) { return }
            for (longhand, value) in CSSPropertyValue.textDecoration(value) ?? [] {
                output.append(declaration(longhand, value))
            }
        case "text-emphasis":
            if expandPendingOrWide(longhands: textEmphasisLonghands) { return }
            for (longhand, value) in CSSPropertyValue.textEmphasis(value) ?? [] {
                output.append(declaration(longhand, value))
            }
        case "text-box":
            if expandPendingOrWide(longhands: textBoxLonghands) { return }
            for (longhand, value) in CSSPropertyValue.textBox(value) ?? [] {
                output.append(declaration(longhand, value))
            }
        case "-webkit-text-stroke":
            let longhands = ["-webkit-text-stroke-width", "-webkit-text-stroke-color"]
            if expandPendingOrWide(longhands: longhands) { return }
            let tokens = splitWhitespace(value)
            guard !tokens.isEmpty, tokens.count <= 2 else { return }
            var width: String?
            var color: String?
            for token in tokens {
                let lower = token.asciiLowercased
                if width == nil, lineWidthKeywords.contains(lower) || isLineWidth(token) {
                    width = lower
                } else if color == nil, isCSSColor(token) {
                    color = token
                } else {
                    return
                }
            }
            output.append(declaration("-webkit-text-stroke-width", width ?? "0"))
            output.append(declaration("-webkit-text-stroke-color", color ?? "currentcolor"))
        case "text-wrap", "white-space":
            if expandPendingOrWide(longhands: wrappingLonghands[name, default: []]) { return }
            output.append(contentsOf: wrapping(name, values: splitWhitespace(value), make: declaration))
        case "offset":
            if expandPendingOrWide(longhands: CSSMotionPath.longhands) { return }
            if let expanded = CSSMotionPath.expandShorthand(value, make: declaration) {
                output.append(contentsOf: expanded)
            }
        case "offset-path", "offset-distance", "offset-rotate", "offset-anchor", "offset-position":
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "animation-range":
            if expandPendingOrWide(longhands: ScrollTimeline.animationRangeLonghands) { return }
            guard let expanded = ScrollTimeline.expandAnimationRange(value) else { return }
            output.append(declaration("animation-range-start", expanded.starts))
            output.append(declaration("animation-range-end", expanded.ends))
        case "view-timeline":
            if expandPendingOrWide(longhands: ScrollTimeline.viewTimelineLonghands) { return }
            guard let expanded = ScrollTimeline.expandViewTimeline(value) else { return }
            output.append(declaration("view-timeline-name", expanded.names))
            output.append(declaration("view-timeline-axis", expanded.axes))
            output.append(declaration("view-timeline-inset", expanded.insets))
        case "margin":
            if expandPendingOrWide(longhands: marginLonghands) { return }
            output.append(contentsOf: quad(name, values: splitWhitespace(value)))
        case "padding":
            if expandPendingOrWide(longhands: paddingLonghands) { return }
            output.append(contentsOf: quad(name, values: splitWhitespace(value)))
        case let property where ScrollProperty.applies(to: property):
            guard let longhands = ScrollProperty.longhands[property] else {
                output.append(declaration(name, value))
                return
            }
            if expandPendingOrWide(longhands: longhands) { return }
            guard let values = ScrollProperty.expanded(value, for: property) else { return }
            output.append(contentsOf: zip(longhands, values).map(declaration))
        case "inset":
            if expandPendingOrWide(longhands: insetLonghands) { return }
            let values = splitWhitespace(value)
            guard (1...4).contains(values.count) else { return }
            for (side, val) in zip(insetLonghands, expandedQuad(values)) {
                output.append(declaration(side, val))
            }
        case "inline-size": output.append(declaration("width", value))
        case "block-size": output.append(declaration("height", value))
        case "min-inline-size": output.append(declaration("min-width", value))
        case "max-inline-size": output.append(declaration("max-width", value))
        case "min-block-size": output.append(declaration("min-height", value))
        case "max-block-size": output.append(declaration("max-height", value))
        case "margin-inline-start": output.append(declaration("margin-left", value))
        case "margin-inline-end": output.append(declaration("margin-right", value))
        case "margin-block-start": output.append(declaration("margin-top", value))
        case "margin-block-end": output.append(declaration("margin-bottom", value))
        case "margin-inline":
            if expandPendingOrWide(longhands: ["margin-left", "margin-right"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "margin",
                    values: splitWhitespace(value),
                    inline: true,
                    make: declaration
                )
            )
        case "margin-block":
            if expandPendingOrWide(longhands: ["margin-top", "margin-bottom"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "margin",
                    values: splitWhitespace(value),
                    inline: false,
                    make: declaration
                )
            )
        case "padding-inline":
            if expandPendingOrWide(longhands: ["padding-left", "padding-right"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "padding",
                    values: splitWhitespace(value),
                    inline: true,
                    make: declaration
                )
            )
        case "padding-block":
            if expandPendingOrWide(longhands: ["padding-top", "padding-bottom"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "padding",
                    values: splitWhitespace(value),
                    inline: false,
                    make: declaration
                )
            )
        case "padding-inline-start":
            var start = declaration("padding-left", value)
            start.isInlineStart = true
            output.append(start)
        case "padding-inline-end": output.append(declaration("padding-right", value))
        case "padding-block-start": output.append(declaration("padding-top", value))
        case "padding-block-end": output.append(declaration("padding-bottom", value))
        case "inset-inline":
            if expandPendingOrWide(longhands: ["left", "right"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "",
                    values: splitWhitespace(value),
                    inline: true,
                    make: declaration
                )
            )
        case "inset-block":
            if expandPendingOrWide(longhands: ["top", "bottom"]) { return }
            output.append(
                contentsOf: twoAxis(
                    prefix: "",
                    values: splitWhitespace(value),
                    inline: false,
                    make: declaration
                )
            )
        case "inset-inline-start": output.append(declaration("left", value))
        case "inset-inline-end": output.append(declaration("right", value))
        case "inset-block-start": output.append(declaration("top", value))
        case "inset-block-end": output.append(declaration("bottom", value))
        case "grid-area", "grid-row", "grid-column":
            let longhands = gridPlacementLonghands[name, default: []]
            if expandPendingOrWide(longhands: longhands) { return }
            guard let lines = gridPlacementLines(name, value) else { return }
            for (longhand, line) in zip(longhands, lines) {
                output.append(declaration(longhand, line))
            }
        case "grid", "grid-template":
            let longhands = gridShorthandLonghands[name, default: []]
            if expandPendingOrWide(longhands: longhands) { return }
            guard let values = gridShorthandValues(name, value) else { return }
            output.append(contentsOf: zip(longhands, values).map(declaration))
        case "place-content", "place-items", "place-self":
            let longhands = alignmentLonghands[name, default: []]
            if expandPendingOrWide(longhands: longhands) { return }
            guard let values = alignmentValues(name, value) else { return }
            output.append(declaration(longhands[0], values.align))
            output.append(declaration(longhands[1], values.justify))
        case "gap", "grid-gap":
            if expandPendingOrWide(longhands: ["row-gap", "column-gap"]) { return }
            let values = splitWhitespace(value)
            guard (1...2).contains(values.count) else { return }
            let row = values[0]
            let column = values.count == 2 ? values[1] : row
            output.append(declaration("row-gap", row))
            output.append(declaration("column-gap", column))
        case "grid-row-gap": output.append(declaration("row-gap", value))
        case "grid-column-gap": output.append(declaration("column-gap", value))
        case "border-image":
            if expandPendingOrWide(longhands: borderImageLonghands) { return }
            guard let values = parseBorderImageShorthand(value) else { return }
            output.append(contentsOf: zip(borderImageLonghands, values).map(declaration))
        case "border-image-source", "border-image-slice", "border-image-width",
            "border-image-outset", "border-image-repeat":
            if expandPendingOrWide(longhands: [name]) { return }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "border-radius", "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius",
            "border-start-start-radius", "border-start-end-radius",
            "border-end-start-radius", "border-end-end-radius":
            let target: String
            switch name {
            case "border-start-start-radius": target = "border-top-left-radius"
            case "border-start-end-radius": target = "border-top-right-radius"
            case "border-end-start-radius": target = "border-bottom-left-radius"
            case "border-end-end-radius": target = "border-bottom-right-radius"
            default: target = name
            }
            let shorthand = name == "border-radius"
            let properties = shorthand ? borderRadiusLonghands : [target]
            if expandPendingOrWide(longhands: properties) { return }
            func valid(_ component: String) -> Bool {
                isLengthOrPercentage(component, allowNegative: false)
            }
            if !shorthand {
                let values = splitWhitespace(value)
                guard (1...2).contains(values.count), values.allSatisfy(valid) else { return }
                output.append(declaration(target, value))
                return
            }
            let axes = splitTopLevel(value, separator: "/").map(splitWhitespace)
            guard value.utf8.last != 0x2F, (1...2).contains(axes.count),
                axes.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(valid) })
            else { return }
            let x = expandedQuad(axes[0])
            let y = axes.count == 2 ? expandedQuad(axes[1]) : x
            for index in properties.indices {
                output.append(
                    declaration(
                        properties[index],
                        x[index] == y[index] ? x[index] : x[index] + " " + y[index]
                    )
                )
            }
        case "border":
            if expandPendingOrWide(longhands: borderLonghands) { return }
            let allSides = border(prefix: "border", values: splitWhitespace(value), make: declaration)
            output.append(contentsOf: allSides)
            for item in allSides {
                guard let component = item.name.split(separator: "-", maxSplits: 1).last else { continue }
                for side in ["top", "right", "bottom", "left"] {
                    output.append(declaration("border-\(side)-\(component)", item.value))
                }
            }
        case "border-top", "border-right", "border-bottom", "border-left":
            let longhands = ["width", "style", "color"].map { "\(name)-\($0)" }
            if expandPendingOrWide(longhands: longhands) { return }
            output.append(contentsOf: border(prefix: name, values: splitWhitespace(value), make: declaration))
        case "border-inline", "border-block":
            let sides = name == "border-inline" ? ["left", "right"] : ["top", "bottom"]
            let longhands = sides.flatMap { side in
                ["width", "style", "color"].map { "border-\(side)-\($0)" }
            }
            if expandPendingOrWide(longhands: longhands) { return }
            output.append(
                contentsOf: logicalBorder(
                    sides: sides,
                    values: splitWhitespace(value),
                    make: declaration
                )
            )
        case "border-inline-start", "border-inline-end", "border-block-start", "border-block-end":
            let side =
                switch name {
                case "border-inline-start": "left"
                case "border-inline-end": "right"
                case "border-block-start": "top"
                default: "bottom"
                }
            let prefix = "border-\(side)"
            let longhands = ["width", "style", "color"].map { "\(prefix)-\($0)" }
            if expandPendingOrWide(longhands: longhands) { return }
            output.append(
                contentsOf: lineShorthand(
                    prefix: prefix,
                    values: splitWhitespace(value),
                    allowAutoStyle: false,
                    preserveEmpty: false,
                    make: declaration
                )
            )
        case "border-inline-width", "border-inline-style", "border-inline-color",
            "border-block-width", "border-block-style", "border-block-color":
            let parts = name.split(separator: "-")
            let sides = parts[1] == "inline" ? ["left", "right"] : ["top", "bottom"]
            let component = String(parts[2])
            let longhands = sides.map { "border-\($0)-\(component)" }
            if expandPendingOrWide(longhands: longhands) { return }
            let values = splitWhitespace(value)
            guard (1...2).contains(values.count) else { return }
            let pair = [values[0], values.count == 2 ? values[1] : values[0]]
            var resolved: [Declaration] = []
            for (side, part) in zip(sides, pair) {
                let longhand = "border-\(side)-\(component)"
                guard CSSPropertyValue.normalized(part, for: longhand) != nil else { return }
                resolved.append(declaration(longhand, part))
            }
            output.append(contentsOf: resolved)
        case let property where property.hasPrefix("border-inline-start-"):
            output.append(
                declaration("border-left-\(property.dropFirst("border-inline-start-".count))", value)
            )
        case let property where property.hasPrefix("border-inline-end-"):
            output.append(
                declaration("border-right-\(property.dropFirst("border-inline-end-".count))", value)
            )
        case let property where property.hasPrefix("border-block-start-"):
            output.append(
                declaration("border-top-\(property.dropFirst("border-block-start-".count))", value)
            )
        case let property where property.hasPrefix("border-block-end-"):
            output.append(
                declaration("border-bottom-\(property.dropFirst("border-block-end-".count))", value)
            )
        case "border-width", "border-style", "border-color":
            let component = String(name.dropFirst("border-".count))
            let longhands = ["top", "right", "bottom", "left"].map { "border-\($0)-\(component)" }
            if expandPendingOrWide(longhands: longhands) { return }
            output.append(
                contentsOf: borderQuad(
                    component: component,
                    values: splitWhitespace(value),
                    make: declaration
                )
            )
        case "background-position", "mask-position", "-webkit-mask-position":
            let canonical = name == "background-position" ? "background-position" : "mask-position"
            let longhands =
                name == "background-position"
                ? ["background-position-x", "background-position-y"]
                : ["-webkit-mask-position-x", "-webkit-mask-position-y"]
            if expandPendingOrWide(canonical, longhands: longhands) { return }
            guard let pairs = CSSPosition.expandList(value) else { return }
            output.append(declaration(longhands[0], pairs.x.joined(separator: ", ")))
            output.append(declaration(longhands[1], pairs.y.joined(separator: ", ")))
        case "background-position-x", "background-position-y",
            "-webkit-mask-position-x", "-webkit-mask-position-y":
            if expandPendingOrWide(longhands: [name]) { return }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "background-clip", "background-origin", "mask-origin", "mask-clip",
            "-webkit-mask-origin", "-webkit-mask-clip", "-webkit-background-clip",
            "-webkit-background-origin":
            let canonical = name.hasPrefix("-webkit-") ? String(name.dropFirst("-webkit-".count)) : name
            guard let normalized = CSSPropertyValue.normalized(value, for: canonical) else { return }
            output.append(declaration(canonical, normalized))
        case "-webkit-mask-image", "-webkit-mask-size", "-webkit-mask-repeat", "-webkit-background-size":
            output.append(declaration(String(name.dropFirst("-webkit-".count)), value))
        case "mask", "-webkit-mask":
            if expandPendingOrWide("mask", longhands: maskLonghands) { return }
            output.append(contentsOf: mask(value, make: declaration))
        case "background":
            if expandPendingOrWide(longhands: backgroundLonghands) { return }
            output.append(contentsOf: background(value, make: declaration))
        case "flex-flow", "-webkit-flex-flow":
            if expandPendingOrWide("flex-flow", longhands: flexFlowLonghands) { return }
            output.append(contentsOf: flexFlow(value, make: declaration))
        case "font":
            if expandPendingOrWide(longhands: fontLonghands) { return }
            output.append(contentsOf: font(value, make: declaration))
        case "font-variant", "font-synthesis":
            let isVariant = name == "font-variant"
            let longhands = isVariant ? CSSFontVariant.longhands : CSSFontProperties.synthesis
            if expandPendingOrWide(longhands: longhands) { return }
            let values = isVariant ? CSSFontVariant.expand(value) : CSSFontProperties.expandSynthesis(value)
            for (longhand, value) in values ?? [] {
                let longhand = declaration(longhand, value)
                let isInitial = value == CSSFontProperties.initialValue(of: longhand.name)
                output.append(isInitial ? longhand.resettingToInitial : longhand)
            }
        case "tab-size", "color-scheme":
            if expandPendingOrWide(longhands: [name]) { return }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, normalized))
        case "font-style", "font-kerning", "font-optical-sizing", "font-feature-settings",
            "font-variation-settings", "font-synthesis-weight", "font-synthesis-style",
            "font-synthesis-small-caps", "font-synthesis-position", "font-variant-ligatures",
            "font-variant-caps", "font-variant-alternates", "font-variant-numeric",
            "font-variant-east-asian", "font-variant-position", "font-variant-emoji":
            guard let value = CSSPropertyValue.normalized(value, for: name) else { return }
            output.append(declaration(name, value))
        default:
            output.append(declaration(name, value))
        }
    }
}

let marginLonghands = ["margin-top", "margin-right", "margin-bottom", "margin-left"]
let paddingLonghands = ["padding-top", "padding-right", "padding-bottom", "padding-left"]
let insetLonghands = ["top", "right", "bottom", "left"]
let borderRadiusLonghands = [
    "border-top-left-radius", "border-top-right-radius",
    "border-bottom-right-radius", "border-bottom-left-radius",
]
let borderImageLonghands = [
    "border-image-source", "border-image-slice", "border-image-width",
    "border-image-outset", "border-image-repeat",
]
private let borderImageRepeatKeywords: Set<String> = ["stretch", "repeat", "round", "space"]

/// CSS Backgrounds 3 §6.7:
/// `<'border-image-source'> || <'border-image-slice'> [ / <'border-image-width'> | / <'border-image-width'>? / <'border-image-outset'> ]? || <'border-image-repeat'>`.
/// Returns the 5 longhand values in `borderImageLonghands` order, omitting nothing
/// (omitted longhands reset to their initial values).
func parseBorderImageShorthand(_ raw: String) -> [String]? {
    guard let tokens = borderImageTokens(raw) else { return nil }
    var source: String?
    var slice: String?
    var width: String?
    var outset: String?
    var repeatMode: String?
    var sawSliceGroup = false

    func isBoundary(_ token: String) -> Bool {
        token == "/" || borderImageRepeatKeywords.contains(token.asciiLowercased)
            || normalizedBackgroundImage(token) != nil
    }

    var index = 0
    while index < tokens.count {
        let token = tokens[index]
        if token == "/" { return nil }
        if let image = normalizedBackgroundImage(token) {
            guard source == nil else { return nil }
            source = image
            index += 1
            continue
        }
        if borderImageRepeatKeywords.contains(token.asciiLowercased) {
            guard repeatMode == nil else { return nil }
            var parts = [token.asciiLowercased]
            index += 1
            if index < tokens.count, borderImageRepeatKeywords.contains(tokens[index].asciiLowercased) {
                parts.append(tokens[index].asciiLowercased)
                index += 1
            }
            let joined = parts.joined(separator: " ")
            guard BorderImageRepeat.parse(joined) != nil else { return nil }
            repeatMode = joined
            continue
        }
        guard !sawSliceGroup else { return nil }
        sawSliceGroup = true

        var sliceTokens: [String] = []
        while index < tokens.count, !isBoundary(tokens[index]) {
            sliceTokens.append(tokens[index].asciiLowercased)
            index += 1
        }
        guard !sliceTokens.isEmpty else { return nil }
        let sliceText = sliceTokens.joined(separator: " ")
        guard BorderImageSlice.parse(sliceText) != nil else { return nil }
        slice = sliceText

        if index < tokens.count, tokens[index] == "/" {
            index += 1
            var widthTokens: [String] = []
            while index < tokens.count, !isBoundary(tokens[index]) {
                widthTokens.append(tokens[index].asciiLowercased)
                index += 1
            }
            if !widthTokens.isEmpty {
                let widthText = widthTokens.joined(separator: " ")
                guard BorderImageWidth.parse(widthText) != nil else { return nil }
                width = widthText
            } else {
                // Omitted width is only valid with a second slash (`slice / / outset`).
                guard index < tokens.count, tokens[index] == "/" else { return nil }
            }
            if index < tokens.count, tokens[index] == "/" {
                index += 1
                var outsetTokens: [String] = []
                while index < tokens.count, !isBoundary(tokens[index]) {
                    outsetTokens.append(tokens[index].asciiLowercased)
                    index += 1
                }
                guard !outsetTokens.isEmpty else { return nil }
                if index < tokens.count, tokens[index] == "/" { return nil }
                let outsetText = outsetTokens.joined(separator: " ")
                guard BorderImageOutset.parse(outsetText) != nil else { return nil }
                outset = outsetText
            }
        }
    }

    guard source != nil || sawSliceGroup || repeatMode != nil else { return nil }
    return [
        source ?? "none",
        slice ?? "100%",
        width ?? "1",
        outset ?? "0",
        repeatMode ?? "stretch",
    ]
}

/// Serializes the 5 `border-image` longhands in CSS Backgrounds 3 §6.7 order,
/// omitting trailing/default values when possible.
func serializeBorderImage(
    source: String,
    slice: String,
    width: String,
    outset: String,
    repeatMode: String
) -> String {
    var parts: [String] = []
    if source != "none" { parts.append(source) }
    if outset != "0" {
        if width != "1" {
            parts.append("\(slice) / \(width) / \(outset)")
        } else {
            parts.append("\(slice) / / \(outset)")
        }
    } else if width != "1" {
        parts.append("\(slice) / \(width)")
    } else if slice != "100%" {
        parts.append(slice)
    }
    if repeatMode != "stretch" { parts.append(repeatMode) }
    return parts.isEmpty ? "none" : parts.joined(separator: " ")
}

private func borderImageTokens(_ raw: String) -> [String]? {
    var tokens: [String] = []
    var current = ""
    var depth = 0
    var quote: Character?
    var escaped = false
    for ch in raw {
        if escaped {
            current.append(ch)
            escaped = false
            continue
        }
        if ch == "\\" {
            current.append(ch)
            escaped = true
            continue
        }
        if let q = quote {
            current.append(ch)
            if ch == q { quote = nil }
            continue
        }
        if ch == "\"" || ch == "'" {
            current.append(ch)
            quote = ch
            continue
        }
        if ch == "(" {
            depth += 1
            current.append(ch)
            continue
        }
        if ch == ")" {
            guard depth > 0 else { return nil }
            depth -= 1
            current.append(ch)
            continue
        }
        if depth == 0 && ch == "/" {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
            tokens.append("/")
            continue
        }
        if depth == 0 && isCSSWhitespace(ch) {
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
            continue
        }
        current.append(ch)
    }
    guard quote == nil, depth == 0 else { return nil }
    if !current.isEmpty { tokens.append(current) }
    return tokens.isEmpty ? nil : tokens
}
private let borderLonghands = [
    "border-width", "border-style", "border-color",
    "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
    "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
]
let flexFlowLonghands = ["flex-direction", "flex-wrap"]
let fontLonghands =
    ["font-style", "font-weight", "font-width", "font-size", "line-height", "font-family"]
    + CSSFontVariant.longhands + CSSFontProperties.resetByFont

let gridPlacementLonghands = [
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
    let given = splitTopLevel(value, separator: "/").map { $0.trimmingASCIIWhitespace() }
    guard (1...count).contains(given.count), !given.contains(where: \.isEmpty) else { return nil }
    func isIdentifier(_ line: String) -> Bool {
        let tokens = splitWhitespace(line.asciiLowercased)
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

let wrappingLonghands = [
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
    let tokens = values.map(\.asciiLowercased)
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
        let lower = value.asciiLowercased
        if lineStyles.contains(lower) || (allowAutoStyle && lower == "auto") {
            guard !hasStyle else { return [] }
            output.append(make("\(prefix)-style", value))
            hasStyle = true
        } else if lineWidthKeywords.contains(lower) || isLineWidth(value) {
            guard !hasWidth else { return [] }
            output.append(make("\(prefix)-width", value))
            hasWidth = true
        } else if isCSSColor(value) {
            guard !hasColor else { return [] }
            output.append(make("\(prefix)-color", value))
            hasColor = true
        } else {
            return []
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

private func isLineWidth(_ value: String) -> Bool {
    if let length = lengthComponent(value) { return length.number >= 0 && length.unit != "%" }
    return value.utf8.last == UInt8(ascii: ")") && CSSLength.acceptsCalculation(value)
}

private func border(prefix: String, values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    lineShorthand(prefix: prefix, values: values, allowAutoStyle: false, preserveEmpty: true, make: make)
}

private func outline(values: [String], make: (String, String) -> Declaration) -> [Declaration] {
    lineShorthand(prefix: "outline", values: values, allowAutoStyle: true, preserveEmpty: false, make: make)
}

/// CSS Multicol 1 §3.3: `columns` accepts `<column-width>`, `<column-count>`, or both.
private func columnsShorthand(values: [String], make: (String, String) -> Declaration) -> [Declaration] {
    guard (1...2).contains(values.count) else { return [] }
    var width: String?
    var count: String?
    var autos = 0
    for token in values {
        let lower = token.asciiLowercased
        if lower == "auto" {
            autos += 1
        } else if count == nil, CSSPropertyValue.isASCIIInteger(token),
            let parsed = CSSPropertyValue.normalized(token, for: "column-count"), parsed != "auto"
        {
            count = parsed
        } else if width == nil,
            let parsed = CSSPropertyValue.normalized(token, for: "column-width"), parsed != "auto"
        {
            width = parsed
        } else {
            return []
        }
    }
    let slots = (width == nil ? 1 : 0) + (count == nil ? 1 : 0)
    guard autos <= slots else { return [] }
    return [
        make("column-width", width ?? "auto"),
        make("column-count", count ?? "auto"),
    ]
}

private func logicalBorder(sides: [String], values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    sides.flatMap {
        lineShorthand(
            prefix: "border-\($0)",
            values: values,
            allowAutoStyle: false,
            preserveEmpty: false,
            make: make
        )
    }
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
    guard (1...4).contains(values.count) else { return [] }
    return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
        make("border-\($0.0)-\(component)", $0.1)
    }
}

/// CSS Flexbox 1 §5.3. Grammar: `<'flex-direction'> || <'flex-wrap'>`.
private func flexFlow(_ value: String, make: (String, String) -> Declaration) -> [Declaration] {
    let tokens = splitWhitespace(value)
    guard (1...2).contains(tokens.count) else { return [] }
    var direction: String?
    var wrap: String?
    for token in tokens {
        let lower = token.asciiLowercased
        switch lower {
        case "row", "row-reverse", "column", "column-reverse":
            guard direction == nil else { return [] }
            direction = lower
        case "nowrap", "wrap", "wrap-reverse":
            guard wrap == nil else { return [] }
            wrap = lower
        default:
            return []
        }
    }
    return [
        make("flex-direction", direction ?? "row"),
        make("flex-wrap", wrap ?? "nowrap"),
    ]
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
        if style.asciiLowercased == "oblique", values[index - 1].asciiLowercased == "oblique",
            let slanted = CSSFontStyle.normalized("oblique " + token)
        {
            style = slanted
            continue
        }
        switch token.asciiLowercased {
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
                make("font-style", style.asciiLowercased), make("font-weight", weight),
                make("font-width", stretch), make("font-size", token), make("line-height", lineHeight),
                make("font-family", family.joined(separator: " ")),
            ]
                + (CSSFontVariant.longhands + CSSFontProperties.resetByFont).map { name in
                    guard name == "font-variant-caps", variant != "normal" else {
                        return make(name, CSSFontProperties.initialValue(of: name)).resettingToInitial
                    }
                    return make(name, variant.asciiLowercased)
                }
        }
    }
    return []
}

/// A resolved CSS `font` shorthand for callers that need the same parsing and
/// font-selection inputs as layout without constructing a style tree.
package struct CSSFontShorthand {
    package let family: String
    package let size: Double
    package let weight: Double
    package let width: Double
    package let style: CSSFontStyle
    /// A value of `font-variant-caps`.
    package let caps: String

    package static func parse(
        _ source: String,
        inheritedSize: Double,
        rootFontSize: Double = 16,
        viewport: CGSize = .zero,
        inheritedWeight: Double = CSSFontWeight.normal
    ) -> CSSFontShorthand? {
        let declarations = CSSParser.expand(name: "font", value: source, important: false)
        let properties = Dictionary(uniqueKeysWithValues: declarations.map { ($0.name, $0.value) })
        guard
            let family = properties["font-family"],
            !cssFontFamilies(family).isEmpty,
            let sizeValue = properties["font-size"],
            let weightValue = properties["font-weight"],
            let widthValue = properties["font-width"],
            let style = properties["font-style"].flatMap(CSSFontStyle.init)
        else { return nil }

        let lengths = CSSLength(
            fontSize: inheritedSize,
            viewport: viewport,
            rootFontSize: rootFontSize
        )
        let length = CSSFontSize.length(sizeValue, family: family)
        guard let size = lengths.resolve(length, basis: inheritedSize), size.isFinite, size >= 0 else {
            return nil
        }
        let computedWeight = CSSFontWeight.computed(
            weightValue,
            inheriting: CSSPropertyValue.serialize(inheritedWeight)
        )
        guard let weight = Double(computedWeight), let width = CSSFontWidth.number(widthValue) else {
            return nil
        }
        return CSSFontShorthand(
            family: family,
            size: size,
            weight: weight,
            width: width,
            style: style,
            caps: properties["font-variant-caps"] ?? "normal"
        )
    }
}

package func splitTopLevel(_ text: String, separator: Character) -> [String] {
    CSSComponentScanner.splitTopLevel(text, separator: separator)
}
package func splitWhitespace(_ value: String) -> [String] {
    CSSComponentScanner.splitWhitespace(value)
}
