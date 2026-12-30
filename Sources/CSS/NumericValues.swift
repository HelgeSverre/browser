import DOM
import Foundation

/// CSS Syntax §4.3.12. Consume only the number, leaving any dimension unit intact.
func numberPrefix(_ text: String) -> (value: Double, end: String.Index)? {
    var input = text.unicodeScalars[...]
    func consumeSign() {
        if input.first == "+" || input.first == "-" { input.removeFirst() }
    }
    func consumeDigits() -> Bool {
        let start = input.startIndex
        while let digit = input.first, "0"..."9" ~= digit { input.removeFirst() }
        return input.startIndex != start
    }

    consumeSign()
    let integer = consumeDigits()
    if input.first == "." {
        let point = input
        input.removeFirst()
        if !consumeDigits() { input = point }
    } else if !integer {
        return nil
    }
    if input.first == "e" || input.first == "E" {
        let exponent = input
        input.removeFirst()
        consumeSign()
        if !consumeDigits() { input = exponent }
    }
    guard let value = Double(text[..<input.startIndex]), value.isFinite else { return nil }
    return (value, input.startIndex)
}

package func cssNumber(_ text: String) -> Double? {
    guard let number = numberPrefix(text), number.end == text.endIndex else { return nil }
    return number.value
}

/// CSS Fonts §2.3. Keywords remain specified values until the cascade has
/// substituted variables. Computed widths are always percentages.
package enum CSSFontWidth {
    package static let normal = 100.0
    package static let keywords: [String: Double] = [
        "ultra-condensed": 50, "extra-condensed": 62.5, "condensed": 75, "semi-condensed": 87.5,
        "normal": normal, "semi-expanded": 112.5, "expanded": 125, "extra-expanded": 150,
        "ultra-expanded": 200,
    ]

    static func number(_ input: String) -> Double? {
        if input.utf8.contains(0x28) { return calculation(input).map { max(0, $0) } }
        if let width = keywords[input.asciiLowercased] { return width }
        guard input.utf8.last == 0x25, let width = cssNumber(String(input.dropLast())), width >= 0 else {
            return nil
        }
        return width
    }

    static func specified(_ input: String) -> String? {
        if input.utf8.contains(0x28) {
            return calculation(input).map { "calc(" + CSSPropertyValue.serialize($0) + "%)" }
        }
        let lower = input.asciiLowercased
        if keywords[lower] != nil { return lower }
        return number(input).map { CSSPropertyValue.serialize($0) + "%" }
    }

    private static func calculation(_ input: String) -> Double? {
        guard CSSPropertyValue.mathFunction(input) != nil else { return nil }
        return CSSLength.calculatedPercentage(input)
    }

    /// CSS Fonts §5.2 selects width before style and weight, searching
    /// toward narrower faces first through 100% and wider ones above it.
    package static func match(_ requested: Double, in ranges: [ClosedRange<Double>]) -> Double {
        func rank(_ width: Double) -> (Int, Double) {
            let preferred = requested <= normal ? width <= requested : width >= requested
            return (preferred ? 0 : 1, abs(requested - width))
        }
        return ranges.map { min($0.upperBound, max($0.lowerBound, requested)) }
            .min { rank($0) < rank($1) } ?? requested
    }

    static func computed(_ input: String?, inheriting inherited: String?) -> String {
        guard let input, input.asciiLowercased != "initial" else { return "100%" }
        if input == inherited { return input }
        guard let width = number(input) else { return inherited ?? "100%" }
        return CSSPropertyValue.serialize(width) + "%"
    }
}

package enum CSSFontWeight {
    package static let normal = 400.0
    private static let bold = 700.0

    static func number(_ input: String) -> Double? {
        guard let value = cssNumber(input), (1...1000).contains(value) else { return nil }
        return value
    }

    static func absolute(_ input: String) -> Double? {
        switch input.asciiLowercased {
        case "normal": return normal
        case "bold": return bold
        default: return number(input)
        }
    }

    /// CSS Fonts §2.2.1 uses the parent's computed weight before face selection.
    static func computed(_ input: String?, inheriting inherited: String?) -> String {
        guard let input else { return CSSPropertyValue.serialize(normal) }
        if input == inherited { return input }
        if let weight = absolute(input) { return CSSPropertyValue.serialize(weight) }
        let parent = inherited.flatMap(absolute) ?? normal
        let weight: Double =
            switch (input.asciiLowercased, parent) {
            case ("bolder", ..<350): normal
            case ("bolder", ..<550): bold
            case ("bolder", _): max(900, parent)
            case ("lighter", ..<550): min(100, parent)
            case ("lighter", ..<750): normal
            case ("lighter", _): bold
            case ("initial", _): normal
            // A value invalid after var() substitution inherits like unset.
            default: parent
            }
        return CSSPropertyValue.serialize(weight)
    }
}

/// Parses and serializes primitive specified values before CSSOM exposes them.
///
/// CSS property grammars are intentionally not all centralized here.  The
/// layout parser owns its richer grammars, while this layer covers the scalar
/// values whose grammar CSSOM can validate without depending on layout.
enum CSSPropertyValue {
    /// CSS UI §6.1 and UI 4 cursor keywords.
    private static let cursorKeywords: Set<String> = [
        "auto", "default", "none", "context-menu", "help", "pointer", "progress", "wait", "cell",
        "crosshair", "text", "vertical-text", "alias", "copy", "move", "no-drop", "not-allowed",
        "grab", "grabbing", "e-resize", "n-resize", "ne-resize", "nw-resize", "s-resize",
        "se-resize", "sw-resize", "w-resize", "ew-resize", "ns-resize", "nesw-resize",
        "nwse-resize", "col-resize", "row-resize", "all-scroll", "zoom-in", "zoom-out",
    ]

    /// `[ <image> [ <x> <y> ]? , ]* <keyword>`: image fallbacks precede a mandatory keyword.
    private static func normalizedCursor(_ input: String) -> String? {
        var items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let last = items.popLast(), cursorKeywords.contains(last.asciiLowercased) else { return nil }
        var normalizedImages: [String] = []
        for image in items {
            let lower = image.asciiLowercased
            let prefixLength: Int
            if lower.hasPrefix("url(") {
                prefixLength = 3
            } else if lower.hasPrefix("src(") {
                prefixLength = 3
            } else if lower.hasPrefix("image-set(") {
                prefixLength = 9
            } else if lower.hasPrefix("-webkit-image-set(") {
                prefixLength = 17
            } else {
                return nil
            }
            let open = image.index(image.startIndex, offsetBy: prefixLength)
            guard let close = matchingParen(in: image, from: open) else { return nil }
            let functionSlice = String(image[...close])
            let serializedFunction: String
            if lower.hasPrefix("url(") {
                guard let url = cssSerializedURL(functionSlice) else { return nil }
                serializedFunction = url
            } else {
                serializedFunction = functionSlice
            }
            let trailing = image[image.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                let coords = splitWhitespace(trailing)
                guard coords.count == 2, coords.allSatisfy({ cssNumber($0) != nil }) else { return nil }
                normalizedImages.append(
                    serializedFunction + " "
                        + coords.compactMap { cssNumber($0).map(serialize) }.joined(separator: " ")
                )
            } else {
                normalizedImages.append(serializedFunction)
            }
        }
        return (normalizedImages + [last.asciiLowercased]).joined(separator: ", ")
    }

    /// Properties whose grammar gives calculations their specified form.
    private static let serializesOwnMath: Set = [
        "font-width", "font-feature-settings", "font-variation-settings", "box-shadow",
    ]

    /// Returns a canonical spelling for a recognized primitive value.
    ///
    /// `nil` means that a property with a known primitive grammar rejected the
    /// value.  Values outside those grammars are preserved for the specialized
    /// parser that owns them.
    static func normalized(_ input: String, for name: String) -> String? {
        let byteCount = input.utf8.count
        guard byteCount > 0 else { return nil }
        if GeneratedContent.AttributeValue.parse(input, for: name) != nil { return input }
        if containsSubstitutionFunction(input), let valid = input.pendingSubstitutionIsValid {
            return valid ? input : nil
        }
        if byteCount >= 5 && byteCount <= 12 {
            let lower = input.asciiLowercased
            if cssWideKeywords.contains(lower) { return lower }
        }
        guard !input.utf8.contains(where: { $0 < 9 || $0 == 11 || (14...31).contains($0) || $0 == 127 })
        else { return nil }
        var input = input
        if input.utf8.contains(0x28), CSSAnchorExpression.containsAnchorReference(input) {
            let allowAnchor = CSSAnchorExpression.allowsAnchor(for: name)
            let allowAnchorSize = CSSAnchorExpression.allowsAnchorSize(for: name)
            guard allowAnchor || allowAnchorSize else { return nil }
            if let anchor = CSSAnchorFunction.normalized(input) {
                return allowAnchor ? anchor : nil
            }
            if let anchorSize = CSSAnchorSizeFunction.normalized(
                input,
                allowNegativeFallback: !CSSAnchorExpression.isSizingProperty(name)
            ) {
                return allowAnchorSize ? anchorSize : nil
            }
            if CSSAnchorExpression.isShorthand(name) {
                guard
                    let prepared = CSSAnchorExpression.prepare(
                        input,
                        allowAnchor: allowAnchor,
                        allowAnchorSize: allowAnchorSize,
                        allowNegativeAnchorSizeFallback: true
                    )
                else { return nil }
                if CSSMathReduction.containsMathFunction(prepared.probe) {
                    guard
                        CSSMathReduction.reduce(
                            prepared.probe,
                            for: name,
                            lengths: CSSMathContext().lengths
                        ) != nil
                    else { return nil }
                }
                return prepared.normalized
            }
            guard !serializesOwnMath.contains(name),
                CSSMathReduction.containsMathFunction(input),
                let prepared = CSSAnchorExpression.prepare(
                    input,
                    allowAnchor: allowAnchor,
                    allowAnchorSize: allowAnchorSize,
                    allowNegativeAnchorSizeFallback: true
                ),
                let mathProbe = mathFunction(prepared.probe),
                CSSMathReduction.reduce(
                    mathProbe,
                    for: name,
                    lengths: CSSMathContext().lengths
                ) != nil
            else { return nil }
            return prepared.normalized
        }
        if !serializesOwnMath.contains(name), CSSMathReduction.containsMathFunction(input) {
            // The plain value has to match the grammar, but script reads the specified calculation.
            let lengths = CSSMathContext().lengths
            guard let plain = CSSMathReduction.reduce(input, for: name, lengths: lengths)?.text else {
                return nil
            }
            let simplified = CSSMathReduction.simplifySpecified(input)
            if plain != input { return normalized(plain, for: name) == nil ? nil : simplified }
            input = simplified
        }

        switch name {
        case "initial-letter":
            // CSS Inline 3 allows the drop/raise keyword on either side of the size.
            var parts = splitWhitespace(input.asciiLowercased)
            if parts == ["normal"] { return "normal" }
            guard (1...2).contains(parts.count) else { return nil }
            if parts.count == 2, parts[0] == "raise" || parts[0] == "drop" { parts.swapAt(0, 1) }
            guard let size = cssNumber(parts[0]), size >= 1 else { return nil }
            let number = serialize(size)
            guard parts.count == 2 else { return number }
            if parts[1] == "raise" || parts[1] == "drop" { return number + " " + parts[1] }
            guard let sink = normalizedPositiveInteger(parts[1]) else { return nil }
            return number + " " + sink
        case "initial-letter-align":
            let parts = splitWhitespace(input.asciiLowercased)
            if parts == ["border-box"] { return "border-box" }
            // Preserve the leading-prefixed baseline forms supported by first-letter layout.
            guard parts.count == 1 || (parts.count == 2 && parts[0] == "leading"),
                let last = parts.last, ["alphabetic", "ideographic", "hanging"].contains(last)
            else { return nil }
            return parts.joined(separator: " ")
        case "color-scheme": return normalizedColorScheme(input)
        case "animation-duration", "animation-delay", "animation-iteration-count", "animation-name",
            "animation-direction", "animation-fill-mode", "animation-play-state", "animation-timing-function",
            "animation-composition",
            "transition-property", "transition-duration", "transition-delay", "transition-timing-function",
            "transition-behavior":
            return MotionShorthand.normalizedList(input, for: name)
        case "animation-timeline", "animation-range-start", "animation-range-end",
            "view-timeline-name", "view-timeline-axis", "view-timeline-inset":
            return ScrollTimeline.normalizedList(input, for: name)
        case "view-timeline":
            return ScrollTimeline.expandViewTimeline(input).map { triple in
                let names = CSSComponentScanner.splitTopLevel(triple.names, separator: ",")
                let axes = CSSComponentScanner.splitTopLevel(triple.axes, separator: ",")
                let insets = CSSComponentScanner.splitTopLevel(triple.insets, separator: ",")
                return zip(zip(names, axes), insets).map { pair, inset in
                    var parts = [pair.0.trimmingCSSWhitespace()]
                    let a = pair.1.trimmingCSSWhitespace()
                    if a != "block" { parts.append(a) }
                    let i = inset.trimmingCSSWhitespace()
                    if i != "auto" { parts.append(i) }
                    return parts.joined(separator: " ")
                }.joined(separator: ", ")
            }
        case "animation-range":
            return ScrollTimeline.expandAnimationRange(input).map { pair in
                let starts = CSSComponentScanner.splitTopLevel(pair.starts, separator: ",")
                let ends = CSSComponentScanner.splitTopLevel(pair.ends, separator: ",")
                return zip(starts, ends).map { start, end in
                    let s = start.trimmingCSSWhitespace()
                    let e = end.trimmingCSSWhitespace()
                    return e == "normal" ? s : "\(s) \(e)"
                }.joined(separator: ", ")
            }
        case "cursor":
            return normalizedCursor(input)
        case "display":
            return normalizedDisplay(input)
        case "align-items", "justify-items":
            return itemAlignment(input, inline: name == "justify-items")
        case "all":
            // Only CSS-wide keywords and pending substitutions (above) are valid.
            return nil
        case "overflow", "overflow-x", "overflow-y":
            let axes = splitWhitespace(input.asciiLowercased)
            guard (1...(name == "overflow" ? 2 : 1)).contains(axes.count),
                axes.allSatisfy({ ["visible", "clip", "hidden", "auto", "scroll", "overlay"].contains($0) })
            else { return nil }
            let values = axes.map { $0 == "overlay" ? "auto" : $0 }
            return values.first == values.last ? values.first : values.joined(separator: " ")
        case "text-overflow":
            let keyword = input.asciiLowercased
            return keyword == "clip" || keyword == "ellipsis" ? keyword : nil
        case "box-decoration-break", "-webkit-box-decoration-break":
            let keyword = input.asciiLowercased
            return keyword == "slice" || keyword == "clone" ? keyword : nil
        case "-webkit-font-smoothing":
            return keyword(input, in: ["auto", "none", "antialiased", "subpixel-antialiased"])
        case "overflow-wrap":
            return keyword(input, in: ["normal", "break-word", "anywhere"])
        case "word-break":
            return keyword(input, in: ["normal", "break-all", "keep-all", "break-word"])
        case "line-break":
            return keyword(input, in: ["auto", "loose", "normal", "strict", "anywhere"])
        case "hyphens":
            return keyword(input, in: ["none", "manual", "auto"])
        case "content":
            return GeneratedContent.normalized(input)
        case "quotes":
            return normalizedQuotes(input)
        case "hyphenate-limit-chars":
            return normalizedHyphenateLimitChars(input)
        case "hyphenate-character":
            if input.asciiLowercased == "auto" { return "auto" }
            guard let quote = input.first, quote == "\"" || quote == "'",
                let string = quotedString(in: input, from: input.startIndex),
                string.end == input.endIndex
            else { return nil }
            return serializedCSSString(string.value)
        case "text-decoration", "text-decoration-line", "text-decoration-style",
            "text-decoration-thickness", "text-decoration-skip-ink",
            "text-emphasis", "text-emphasis-style", "text-emphasis-position", "text-emphasis-skip",
            "text-box", "text-box-trim", "text-box-edge",
            "text-align", "text-align-last",
            "text-justify", "text-indent", "text-transform",
            "-webkit-line-clamp", "-webkit-box-orient", "-webkit-box-pack", "-webkit-box-align",
            "-webkit-box-flex", "-webkit-box-ordinal-group":
            return normalizedText(input, for: name)
        case "float":
            let keyword = input.asciiLowercased
            return ["left", "right", "none", "inline-start", "inline-end"].contains(keyword) ? keyword : nil
        case "anchor-name":
            return CSSAnchorName.normalized(input)
        case "anchor-scope":
            return CSSAnchorScope.normalized(input)
        case "position-anchor":
            return CSSPositionAnchor.normalized(input)
        case "position-area":
            return CSSPositionArea.normalized(input)
        case "position-try-fallbacks":
            return CSSPositionTryFallbacks.normalized(input)
        case "position-try-order":
            return CSSPositionTryOrder.normalized(input)
        case "position-try":
            return CSSPositionTryShorthand.normalized(input)
        case "position-visibility":
            return CSSPositionVisibility.normalized(input)
        case "z-index":
            if input.asciiLowercased == "auto" { return "auto" }
            return normalizedInteger(input)
        case "order":
            return normalizedInteger(input)
        case "column-count":
            if input.asciiLowercased == "auto" { return "auto" }
            return normalizedPositiveInteger(input)
        case "orphans", "widows":
            return normalizedPositiveInteger(input)
        case "column-width":
            if input.asciiLowercased == "auto" { return "auto" }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "column-fill":
            return keyword(input, in: ["auto", "balance", "balance-all"])
        case "column-span":
            return keyword(input, in: ["none", "all"])
        case "field-sizing":
            return keyword(input, in: ["fixed", "content"])
        case "break-inside":
            return keyword(input, in: ["auto", "avoid", "avoid-page", "avoid-column"])
        case "break-before", "break-after":
            return keyword(
                input,
                in: [
                    "auto", "avoid", "always", "all", "avoid-page", "page",
                    "left", "right", "recto", "verso", "avoid-column", "column",
                ]
            )
        case "font-family":
            return CSSFontProperties.normalizedFontFamily(input)
        case "font-size":
            let lower = input.asciiLowercased
            if CSSFontSize.isKeyword(lower) { return lower }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "font-width":
            return CSSFontWidth.specified(input)
        case "font-weight":
            let lower = input.asciiLowercased
            if ["normal", "bold", "bolder", "lighter"].contains(lower) {
                return lower
            }
            return CSSFontWeight.number(input).map(serialize)
        case "opacity":
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.unit.isEmpty || value.unit == "%" else { return nil }
            return serialize(value.unit == "%" ? value.number / 100 : value.number)
        case "flex-grow", "flex-shrink":
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let number = cssNumber(input), number >= 0 else { return nil }
            return serialize(number)
        case "flex-basis":
            let keyword = input.asciiLowercased
            if Self.flexBasisKeywords.contains(keyword) { return keyword }
            if keyword.hasPrefix("fit-content(") { return Self.fitContentValue(input) }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "line-height":
            if input.asciiLowercased == "normal" { return "normal" }
            return normalizedLengthPercentageOrNumber(input)
        case "width", "height", "min-width", "max-width", "min-height", "max-height",
            "top", "right", "bottom", "left", "margin-top", "margin-right", "margin-bottom",
            "margin-left", "padding-top", "padding-right", "padding-bottom", "padding-left",
            "inline-size", "block-size", "min-inline-size", "max-inline-size", "min-block-size",
            "max-block-size":
            let sizing = name.hasSuffix("width") || name.hasSuffix("height") || name.hasSuffix("-size")
            let allowsNegative = !sizing && !name.hasPrefix("padding")
            let keyword = input.asciiLowercased
            if keyword == "auto" && !name.hasPrefix("padding") && !name.hasPrefix("max-") { return keyword }
            if keyword == "none" && name.hasPrefix("max-") { return keyword }
            if sizing, intrinsicSizeKeywords.contains(keyword) {
                return keyword
            }
            if sizing && keyword.hasPrefix("fit-content(") && input.utf8.last == 0x29 {
                let limit = String(keyword.dropFirst(12).dropLast()).trimmingCSSWhitespace()
                return isLengthOrPercentage(limit, allowNegative: false) ? "fit-content(\(limit))" : nil
            }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), allowsNegative || value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "tab-size":
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0, value.number.isFinite else { return nil }
            if value.unit.isEmpty { return serialize(value.number) }
            guard lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "row-gap", "column-gap":
            if input.asciiLowercased == "normal" { return "normal" }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "border-inline-start-width", "border-inline-end-width",
            "border-block-start-width", "border-block-end-width",
            "outline-width", "column-rule-width", "-webkit-text-stroke-width":
            let lower = input.asciiLowercased
            if ["thin", "medium", "thick"].contains(lower) { return lower }
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
            "border-inline-start-style", "border-inline-end-style",
            "border-block-start-style", "border-block-end-style",
            "column-rule-style":
            return keyword(input, in: lineStyles)
        case "outline-style":
            return keyword(input, in: outlineStyles)
        case "overflow-anchor":
            return keyword(input, in: ["auto", "none"])
        case "box-shadow":
            if input.asciiLowercased == "none" { return "none" }
            let layers = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
            guard layers.allSatisfy(validBoxShadow) else { return nil }
            return CSSMathReduction.simplifySpecified(input)
        case "border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius",
            "border-bottom-left-radius",
            "border-start-start-radius", "border-start-end-radius",
            "border-end-start-radius", "border-end-end-radius":
            let parts = splitWhitespace(input)
            guard (1...2).contains(parts.count) else { return nil }
            var normalizedParts: [String] = []
            for part in parts {
                if part.utf8.contains(0x28) {
                    guard let math = mathFunction(part) else { return nil }
                    normalizedParts.append(math)
                } else {
                    guard let value = primitive(part), value.number >= 0 else { return nil }
                    if value.number == 0 && value.unit.isEmpty {
                        normalizedParts.append("0px")
                    } else {
                        guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
                        normalizedParts.append(serialize(value.number) + value.unit)
                    }
                }
            }
            if normalizedParts.count == 2, normalizedParts[0] == normalizedParts[1] {
                return normalizedParts[0]
            }
            return normalizedParts.joined(separator: " ")
        case "color", "background-color", "border-top-color", "border-left-color", "border-right-color",
            "border-bottom-color", "border-inline-start-color", "border-inline-end-color",
            "border-block-start-color", "border-block-end-color",
            "outline-color", "column-rule-color", "caret-color", "accent-color", "text-emphasis-color",
            "-webkit-tap-highlight-color":
            let lower = input.asciiLowercased
            if name == "caret-color" || name == "accent-color", lower == "auto" { return lower }
            return serializedSpecifiedCSSColor(input)
        case "object-view-box":
            if cssUnescapeIdentifier(input)?.asciiLowercased == "none" { return "none" }
            return CSSClipPath.objectViewBox(input)?.specified
        case "clip-path":
            if input.asciiLowercased == "none" { return "none" }
            return CSSClipPath(input)?.text
        case "shape-outside":
            if input.asciiLowercased == "none" { return "none" }
            return CSSShapeOutside(input)?.text
        case "shape-margin":
            if input.utf8.contains(0x28) { return mathFunction(input) }
            guard let value = primitive(input), value.number >= 0 else { return nil }
            if value.number == 0 && value.unit.isEmpty { return "0px" }
            guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
            return serialize(value.number) + value.unit
        case "offset-path", "offset-distance", "offset-rotate", "offset-anchor", "offset-position":
            return CSSMotionPath.normalized(input, for: name)
        case "position":
            let keyword = input.asciiLowercased
            return ["static", "relative", "absolute", "fixed", "sticky"].contains(keyword) ? keyword : nil
        case "filter", "backdrop-filter":
            if input.asciiLowercased == "none" { return "none" }
            return CSSColorFilter.parse(input) == nil ? nil : input
        case "background-position-x", "background-position-y",
            "-webkit-mask-position-x", "-webkit-mask-position-y":
            let axis: CSSPositionAxis.Axis = name.hasSuffix("-x") ? .horizontal : .vertical
            return CSSPositionAxis.normalizedList(input, axis: axis)
        case "object-position":
            return CSSPosition(splitWhitespace(input))?.text
        case "mix-blend-mode":
            let keyword = input.asciiLowercased
            return mixBlendModes.contains(keyword) ? keyword : nil
        case "background-blend-mode":
            let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
            guard !items.isEmpty else { return nil }
            var normalized: [String] = []
            normalized.reserveCapacity(items.count)
            for item in items {
                let keyword = item.asciiLowercased
                guard blendModes.contains(keyword) else { return nil }
                normalized.append(keyword)
            }
            return normalized.joined(separator: ", ")
        case "overlay":
            guard let keyword = cssUnescapeIdentifier(input)?.asciiLowercased else { return nil }
            return keyword == "auto" || keyword == "none" ? keyword : nil
        case "isolation":
            let keyword = input.asciiLowercased
            return ["auto", "isolate"].contains(keyword) ? keyword : nil
        case "object-fit":
            let keyword = input.asciiLowercased
            return ["fill", "contain", "cover", "none", "scale-down"].contains(keyword) ? keyword : nil
        case "image-rendering":
            let keyword = cssUnescapeIdentifier(input)?.asciiLowercased
            let supported = [
                "auto", "smooth", "high-quality", "pixelated", "crisp-edges", "optimizespeed",
                "optimizequality",
            ]
            return keyword.flatMap { supported.contains($0) ? $0 : nil }
        case "image-orientation":
            let keyword = cssUnescapeIdentifier(input)?.asciiLowercased
            return keyword == "from-image" || keyword == "none" ? keyword : nil
        case "container-type":
            let keyword = input.asciiLowercased
            return ["normal", "size", "inline-size"].contains(keyword) ? keyword : nil
        case "container-name":
            return normalizedContainerName(input)
        case "container":
            return normalizedContainerShorthand(input)
        case "background-clip", "background-origin", "mask-origin", "mask-clip":
            return normalizedLayerBoxes(input, for: name)
        case "mask-size", "mask-repeat", "mask-composite", "mask-mode", "-webkit-mask-size",
            "-webkit-mask-repeat":
            return normalizedMaskLayers(input, for: name)
        case "background-image", "mask-image", "-webkit-mask-image":
            return normalizedBackgroundImages(input)
        case "border-image":
            guard let values = parseBorderImageShorthand(input) else { return nil }
            return serializeBorderImage(
                source: values[0],
                slice: values[1],
                width: values[2],
                outset: values[3],
                repeatMode: values[4]
            )
        case "border-image-source":
            return normalizedBackgroundImage(input)
        case "border-image-slice":
            guard BorderImageSlice.parse(input) != nil else { return nil }
            return splitWhitespace(input).map(\.asciiLowercased).joined(separator: " ")
        case "border-image-width":
            guard BorderImageWidth.parse(input) != nil else { return nil }
            return splitWhitespace(input).map(\.asciiLowercased).joined(separator: " ")
        case "border-image-outset":
            guard BorderImageOutset.parse(input) != nil else { return nil }
            return splitWhitespace(input).map(\.asciiLowercased).joined(separator: " ")
        case "border-image-repeat":
            guard BorderImageRepeat.parse(input) != nil else { return nil }
            return splitWhitespace(input).map(\.asciiLowercased).joined(separator: " ")
        case "transform":
            return normalizedTransform(input)
        case "transform-box":
            return keyword(input, in: ["content-box", "border-box", "fill-box", "stroke-box", "view-box"])
        case "resize":
            return keyword(input, in: ["none", "both", "horizontal", "vertical", "block", "inline"])
        case "table-layout":
            return keyword(input, in: ["auto", "fixed"])
        case "empty-cells":
            return keyword(input, in: ["show", "hide"])
        case "caption-side":
            return keyword(input, in: ["top", "bottom"])
        case "ruby-align":
            return keyword(input, in: ["start", "center", "space-between", "space-around"])
        case "ruby-position":
            return keyword(input, in: ["over", "under"])
        case "visibility":
            return keyword(input, in: ["visible", "hidden", "collapse"])
        case "clear":
            return keyword(input, in: ["none", "left", "right", "both", "inline-start", "inline-end"])
        case "direction":
            return keyword(input, in: ["ltr", "rtl"])
        case "unicode-bidi":
            return keyword(
                input,
                in: ["normal", "embed", "isolate", "bidi-override", "isolate-override", "plaintext"]
            )
        case "white-space-collapse":
            return keyword(
                input,
                in: ["collapse", "discard", "preserve", "preserve-breaks", "preserve-spaces", "break-spaces"]
            )
        case "text-wrap-mode":
            return keyword(input, in: ["wrap", "nowrap"])
        case "text-wrap-style":
            return keyword(input, in: ["auto", "balance", "stable", "pretty", "avoid-short-last-line"])
        case "text-rendering":
            return CSSFontProperties.normalized(input, for: name)
        case "pointer-events":
            return keyword(
                input,
                in: [
                    "auto", "none", "visiblepainted", "visiblefill", "visiblestroke", "visible",
                    "painted", "fill", "stroke", "all", "bounding-box",
                ]
            )
        case "touch-action":
            return normalizedTouchAction(input)
        case "box-sizing":
            return keyword(input, in: ["content-box", "border-box"])
        case "appearance":
            return keyword(
                input,
                in: [
                    "none", "auto", "base", "base-select", "textfield", "menulist-button", "button",
                    "checkbox", "listbox", "menulist", "meter", "progress-bar", "push-button", "radio",
                    "searchfield", "slider-horizontal", "square-button", "textarea",
                ]
            )
        case "border-collapse":
            return keyword(input, in: ["collapse", "separate"])
        case "clip-rule":
            return keyword(input, in: ["nonzero", "evenodd"])
        case "scroll-behavior":
            return keyword(input, in: ["auto", "smooth"])
        case "scrollbar-width":
            return keyword(input, in: ["auto", "thin", "none"])
        case "scrollbar-color":
            return normalizedScrollbarColor(input)
        case "scrollbar-gutter":
            return normalizedScrollbarGutter(input)
        case "margin-trim":
            return CSSMarginTrim.normalized(input)
        case let property where ScrollProperty.applies(to: property):
            return ScrollProperty.normalized(input, for: property)
        case "list-style-type", "list-style-position", "list-style-image":
            return normalizedListStyle(input, for: name)
        case "counter-reset", "counter-increment", "counter-set":
            return CounterChange.normalized(input, for: name)
        case "grid-template-columns", "grid-template-rows":
            return normalizedGridTemplateTracks(input)
        default:
            if name.hasPrefix("font-"), CSSFontProperties.validates(name) {
                return CSSFontProperties.normalized(input, for: name)
            }
            return containsInvalidColor(input) ? nil : normalizedSVG(input, for: name)
        }
    }

    private static let blendModes: Set<String> = [
        "normal", "multiply", "screen", "overlay", "darken", "lighten", "color-dodge", "color-burn",
        "hard-light", "soft-light", "difference", "exclusion", "hue", "saturation", "color", "luminosity",
    ]
    private static let mixBlendModes: Set<String> = blendModes.union(["plus-lighter"])

    /// The properties that break, align or decorate lines, whose readers expect the canonical spelling.
    static let lineProperties: Set<String> = [
        "overflow-wrap", "word-break", "line-break", "hyphens", "hyphenate-character",
        "hyphenate-limit-chars", "initial-letter", "initial-letter-align",
        "text-decoration-line", "text-decoration-style", "text-decoration-thickness",
        "text-emphasis-style", "text-emphasis-position", "text-emphasis-skip",
        "text-align",
        "text-align-last", "text-justify", "text-indent", "text-transform",
        "-webkit-line-clamp", "-webkit-box-orient", "-webkit-box-pack", "-webkit-box-align",
        "-webkit-box-flex", "-webkit-box-ordinal-group",
    ]

    /// CSS Backgrounds 3 §6.1. Color and inset can surround a single run of lengths.
    private static func validBoxShadow(_ layer: String) -> Bool {
        var hasColor = false
        var hasInset = false
        var lengths = 0
        var ended = false
        for token in splitWhitespace(layer) {
            if token.asciiLowercased == "inset" {
                guard !hasInset else { return false }
                hasInset = true
            } else if let parsed = lengthComponent(token) {
                guard !ended, parsed.unit != "%", lengths != 2 || parsed.number >= 0 else { return false }
                lengths += 1
                continue
            } else if mathFunction(token) != nil {
                // Calculated blur radii are clamped at computed-value time.
                guard !ended, CSSMathContext().evaluate(token)?.value(as: .length) != nil else {
                    return false
                }
                lengths += 1
                continue
            } else {
                guard !hasColor, isCSSColor(token) else { return false }
                hasColor = true
            }
            ended = lengths > 0
        }
        return (2...4).contains(lengths)
    }

    static func keyword(_ input: String, in values: Set<String>) -> String? {
        let keyword = input.asciiLowercased
        return values.contains(keyword) ? keyword : nil
    }

    static let cssWideKeywords: Set<String> = [
        "inherit", "initial", "unset", "revert", "revert-layer", "revert-rule",
    ]
    private static let intrinsicSizeKeywords: Set<String> = [
        "min-content", "max-content", "fit-content", "stretch",
        "-webkit-fill-available", "-webkit-fit-content", "-webkit-min-content", "-webkit-max-content",
        "-moz-fit-content", "-moz-available", "-moz-min-content", "-moz-max-content",
    ]

    static let lengthUnits: Set<String> = [
        "cap", "ch", "cm", "cqb", "cqh", "cqi", "cqmax", "cqmin", "cqw", "dvb", "dvh", "dvi",
        "dvmax", "dvmin", "dvw", "em", "ex", "ic", "in", "lh", "lvb", "lvh", "lvi", "lvmax",
        "lvmin", "lvw", "mm", "pc", "pt", "px", "q",
        "rcap", "rch", "rem", "rex", "ric", "rlh", "svb", "svh", "svi", "svmax", "svmin", "svw",
        "vb", "vh", "vi", "vmax", "vmin", "vw",
    ]

    static func isASCIIInteger(_ input: String) -> Bool {
        let bytes = input.utf8
        var i = bytes.startIndex
        let end = bytes.endIndex
        guard i < end else { return false }
        if bytes[i] == 0x2B || bytes[i] == 0x2D {
            bytes.formIndex(after: &i)
            guard i < end else { return false }
        }
        while i < end {
            guard (0x30...0x39).contains(bytes[i]) else { return false }
            bytes.formIndex(after: &i)
        }
        return true
    }

    private static func normalizedInteger(_ input: String) -> String? {
        guard isASCIIInteger(input), let number = cssNumber(input) else { return nil }
        return serialize(number)
    }

    private static func normalizedPositiveInteger(_ input: String) -> String? {
        guard let value = normalizedInteger(input), value != "0", !value.hasPrefix("-") else {
            return nil
        }
        return value
    }

    private static func normalizedTouchAction(_ input: String) -> String? {
        let tokens = splitWhitespace(input.asciiLowercased)
        guard !tokens.isEmpty else { return nil }
        if tokens.count == 1, ["auto", "none", "manipulation"].contains(tokens[0]) {
            return tokens[0]
        }
        var hasHorizontal = false
        var hasVertical = false
        var hasPinchZoom = false
        for token in tokens {
            switch token {
            case "pan-x", "pan-left", "pan-right":
                guard !hasHorizontal else { return nil }
                hasHorizontal = true
            case "pan-y", "pan-up", "pan-down":
                guard !hasVertical else { return nil }
                hasVertical = true
            case "pinch-zoom":
                guard !hasPinchZoom else { return nil }
                hasPinchZoom = true
            default:
                return nil
            }
        }
        return tokens.joined(separator: " ")
    }

    private static func normalizedScrollbarColor(_ input: String) -> String? {
        let tokens = CSSComponentScanner.splitTopLevelWhitespace(input)
        if tokens.count == 1, tokens[0].asciiLowercased == "auto" {
            return "auto"
        }
        guard tokens.count == 2,
            let thumb = serializedSpecifiedCSSColor(tokens[0]),
            let track = serializedSpecifiedCSSColor(tokens[1])
        else { return nil }
        return "\(thumb) \(track)"
    }

    private static func normalizedScrollbarGutter(_ input: String) -> String? {
        switch splitWhitespace(input.asciiLowercased) {
        case ["auto"]:
            return "auto"
        case ["stable"]:
            return "stable"
        case ["stable", "both-edges"], ["both-edges", "stable"]:
            return "stable both-edges"
        default:
            return nil
        }
    }

    static let flexBasisKeywords: Set<String> = [
        "auto", "content", "min-content", "max-content", "fit-content",
    ]

    /// Validates and normalizes `fit-content(<length-percentage [0,∞]>)`.
    static func fitContentValue(_ input: String) -> String? {
        guard let open = input.utf8.firstIndex(of: 0x28), input.utf8.last == 0x29,
            String(input[..<open]).asciiLowercased == "fit-content",
            matchingParen(in: input, from: open) == input.utf8.index(before: input.endIndex)
        else { return nil }
        let inner = String(input[input.index(after: open)..<input.index(before: input.endIndex)])
            .trimmingASCIIWhitespace()
        if inner.utf8.contains(0x28) {
            return mathFunction(inner).map { "fit-content(\($0))" }
        }
        guard let value = primitive(inner), value.number >= 0 else { return nil }
        if value.number == 0 && value.unit.isEmpty { return "fit-content(0px)" }
        guard value.unit == "%" || lengthUnits.contains(value.unit) else { return nil }
        return "fit-content(\(serialize(value.number) + value.unit))"
    }

    private static func normalizedQuotes(_ input: String) -> String? {
        let lower = input.asciiLowercased
        if lower == "auto" || lower == "none" { return lower }
        var strings: [String] = []
        var index = input.startIndex
        while index < input.endIndex {
            while index < input.endIndex, isCSSWhitespace(input[index]) {
                index = input.index(after: index)
            }
            guard index < input.endIndex else { break }
            let quote = input[index]
            guard quote == "\"" || quote == "'",
                let parsed = quotedString(in: input, from: index)
            else { return nil }
            strings.append(parsed.value)
            index = parsed.end
        }
        guard !strings.isEmpty, strings.count.isMultiple(of: 2) else { return nil }
        return strings.map(serializedCSSString).joined(separator: " ")
    }

    /// CSS Text 4 §5.3: `auto | [ auto | <integer [1,∞]> ]{1,3}`.
    private static func normalizedHyphenateLimitChars(_ input: String) -> String? {
        let tokens = splitWhitespace(input)
        guard !tokens.isEmpty, tokens.count <= 3 else { return nil }
        var normalized: [String] = []
        normalized.reserveCapacity(tokens.count)
        for token in tokens {
            if token.asciiLowercased == "auto" {
                normalized.append("auto")
            } else if isASCIIInteger(token), let value = cssNumber(token), value >= 1 {
                normalized.append(serialize(value))
            } else {
                return nil
            }
        }
        if normalized.count == 3, normalized[2] == normalized[1] {
            normalized.removeLast()
        }
        if normalized.count == 2, normalized[1] == "auto" {
            normalized.removeLast()
        }
        return normalized.joined(separator: " ")
    }

    private static let mathFunctionNames = CSSMathReduction.mathFunctions.union(["env"])

    static func mathFunction(_ input: String) -> String? {
        guard let open = input.utf8.firstIndex(of: 0x28), input.utf8.last == 0x29,
            mathFunctionNames.contains(String(input[..<open]).asciiLowercased),
            matchingParen(in: input, from: open) == input.utf8.index(before: input.endIndex),
            !containsMalformedDecimal(input)
        else { return nil }
        return input
    }

    private static func normalizedLengthPercentageOrNumber(_ input: String) -> String? {
        if input.utf8.contains(0x28) { return mathFunction(input) }
        guard let value = primitive(input), value.number >= 0 else { return nil }
        if value.unit.isEmpty || value.unit == "%" || lengthUnits.contains(value.unit) {
            return serialize(value.number) + value.unit
        }
        return nil
    }

    private static func normalizedTransform(_ input: String) -> String? {
        if input.asciiLowercased == "none" { return "none" }
        return visitTransforms(input) { _, _ in true } ? input : nil
    }

    static func visitTransforms(_ input: String, _ visit: (String, String) -> Bool) -> Bool {
        var index = input.startIndex
        var found = false
        while index < input.endIndex {
            while index < input.endIndex, isCSSWhitespace(input[index]) {
                index = input.index(after: index)
            }
            let nameStart = index
            while index < input.endIndex,
                input[index].isLetter || input[index].isNumber || input[index] == "-"
            {
                index = input.index(after: index)
            }
            guard index > nameStart, index < input.endIndex, input[index] == "(" else { return false }
            let name = String(input[nameStart..<index]).asciiLowercased
            guard transformFunctions.contains(name),
                let end = matchingParen(in: input, from: index)
            else { return false }
            let body = String(input[input.index(after: index)..<end])
            guard !body.isEmpty, !containsMalformedDecimal(body), visit(name, body) else { return false }
            index = input.index(after: end)
            found = true
        }
        return found
    }

    private static let transformFunctions: Set<String> = [
        "matrix", "matrix3d", "perspective", "rotate", "rotate3d", "rotatex", "rotatey", "rotatez", "scale",
        "scale3d", "scalex", "scaley", "scalez", "skew", "skewx", "skewy", "translate", "translate3d",
        "translatex", "translatey", "translatez",
    ]

    private static func containsMalformedDecimal(_ input: String) -> Bool {
        let bytes = input.utf8
        let start = bytes.startIndex
        let end = bytes.endIndex
        var i = start
        while i < end {
            if bytes[i] == 0x2E, i > start {
                let prev = bytes[bytes.index(before: i)]
                if (0x30...0x39).contains(prev) {
                    let next = bytes.index(after: i)
                    if next == end || !(0x30...0x39).contains(bytes[next]) {
                        return true
                    }
                }
            }
            bytes.formIndex(after: &i)
        }
        return false
    }

    static func primitive(_ input: String) -> (number: Double, unit: String)? {
        guard let number = numberPrefix(input) else { return nil }
        if number.end == input.endIndex { return (number.value, "") }
        return (number.value, String(input[number.end...]).asciiLowercased)
    }

    private static let serializationLocale = Locale(identifier: "en_US_POSIX")

    static func serialize(_ number: Double) -> String {
        let cleaned = number == 0 ? 0 : number
        if let integer = Int(exactly: cleaned) { return String(integer) }
        // Swift produces the shortest round-trippable decimal without invoking
        // Foundation's locale formatter. It agrees with %.15g for ordinary
        // fixed-point decimals with at most 15 significant digits. Keep the
        // formatter for scientific notation and every value near its boundary.
        let shortest = String(cleaned)
        if shortestFixedDecimalMatchesFormatter(shortest) { return shortest }
        return String(format: "%.15g", locale: serializationLocale, cleaned)
    }

    private static func shortestFixedDecimalMatchesFormatter(_ text: String) -> Bool {
        let bytes = text.utf8
        var digitsBeforeDecimal = 0
        var digitPosition = 0
        var firstSignificant: Int?
        var significantDigits = 0
        var afterDecimal = false
        for byte in bytes {
            switch byte {
            case 0x2D:  // -
                guard digitPosition == 0, !afterDecimal else { return false }
            case 0x2E:  // .
                guard !afterDecimal else { return false }
                afterDecimal = true
            case 0x30...0x39:
                if !afterDecimal { digitsBeforeDecimal += 1 }
                if byte != 0x30, firstSignificant == nil { firstSignificant = digitPosition }
                if firstSignificant != nil { significantDigits += 1 }
                digitPosition += 1
            default:
                // Preserve %.15g's exponent spelling and non-finite output.
                return false
            }
        }
        guard let firstSignificant, significantDigits <= 15 else { return false }
        let exponent = digitsBeforeDecimal - firstSignificant - 1
        // C's %g selects fixed notation for this inclusive/exclusive range.
        return (-4..<15).contains(exponent)
    }

    static func normalizedContainerName(_ input: String) -> String? {
        let tokens = splitWhitespace(input)
        guard !tokens.isEmpty else { return nil }
        if tokens.count == 1, tokens[0].asciiLowercased == "none" { return "none" }
        var names: [String] = []
        for token in tokens {
            guard let ident = cssIdentifier(token) else { return nil }
            let lower = ident.asciiLowercased
            guard lower != "none", lower != "and", lower != "not", lower != "or",
                !cssWideKeywords.contains(lower)
            else { return nil }
            names.append(ident)
        }
        return names.joined(separator: " ")
    }

    static func normalizedContainerShorthand(_ input: String) -> String? {
        guard let (name, type) = parseContainerShorthand(input) else { return nil }
        return type == "normal" ? name : "\(name) / \(type)"
    }

    static func parseContainerShorthand(_ input: String) -> (name: String, type: String)? {
        let sections = splitTopLevel(input, separator: "/")
        guard !input.trimmingASCIIWhitespaceSlice().hasSuffix("/"), (1...2).contains(sections.count) else {
            return nil
        }
        guard let name = normalizedContainerName(sections[0]) else { return nil }
        if sections.count == 1 { return (name, "normal") }
        let type = sections[1].trimmingASCIIWhitespace().asciiLowercased
        guard ["normal", "size", "inline-size"].contains(type) else { return nil }
        return (name, type)
    }
}

extension CSSLength {
    /// Translations compose by addition. Only consume the list when every
    /// other operation is an identity, so an unsupported transform stays whole.
    package func translation(for transform: String, size: CGSize) -> CGPoint? {
        var offset = CGPoint.zero
        let supported = CSSPropertyValue.visitTransforms(transform) { name, body in
            let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
            guard let first = args.first else { return false }
            switch (name, args.count) {
            case ("translatex", 1), ("translate", 1):
                guard let x = resolve(first, basis: size.width) else { return false }
                offset.x += x
            case ("translatey", 1):
                guard let y = resolve(first, basis: size.height) else { return false }
                offset.y += y
            case ("translate", 2), ("translate3d", 3):
                guard let x = resolve(first, basis: size.width),
                    let y = resolve(args[1], basis: size.height),
                    args.count == 2 || zeroDepth(args[2])
                else { return false }
                offset.x += x
                offset.y += y
            case ("translatez", 1):
                return zeroDepth(first)
            case ("rotate", 1), ("rotatex", 1), ("rotatey", 1), ("rotatez", 1),
                ("skewx", 1), ("skewy", 1), ("skew", 1...2):
                return args.allSatisfy { cssAngle($0) == 0 }
            case ("scale", 1...2), ("scale3d", 3), ("scalex", 1), ("scaley", 1), ("scalez", 1):
                return args.allSatisfy {
                    $0.hasSuffix("%") ? cssNumber(String($0.dropLast())) == 100 : cssNumber($0) == 1
                }
            default: return false
            }
            return offset.x.isFinite && offset.y.isFinite
        }
        return supported ? offset : nil
    }

    private func zeroDepth(_ value: String) -> Bool {
        !value.contains("%") && resolve(value, basis: 0) == 0
    }
}

/// Return unnormalized degrees, preserving multi-turn rotations (e.g. `360deg`, `720deg`, `-90deg`).
package func cssRawAngle(_ text: String, allowingUnitless: Bool = false) -> Double? {
    let lower = text.trimmingASCIIWhitespace().asciiLowercased
    let multipliers: [(String, Double)] = [("deg", 1), ("grad", 0.9), ("turn", 360), ("rad", 180 / .pi)]
    let degrees: Double
    if let (unit, multiplier) = multipliers.first(where: { lower.hasSuffix($0.0) }) {
        guard let value = cssNumber(String(lower.dropLast(unit.count))) else { return nil }
        degrees = value * multiplier
    } else {
        guard let value = cssNumber(lower), allowingUnitless || value == 0 else { return nil }
        degrees = value
    }
    return degrees.isFinite ? degrees : nil
}

/// Return normalized degrees. Hue values also accept unitless numbers.
package func cssAngle(_ text: String, allowingUnitless: Bool = false) -> Double? {
    guard let degrees = cssRawAngle(text, allowingUnitless: allowingUnitless) else { return nil }
    let result = degrees.truncatingRemainder(dividingBy: 360)
    return result < 0 ? result + 360 : result
}

extension CSSPropertyValue {
    private static let singleDisplayKeywords: Set<String> = [
        "none", "contents", "ruby", "ruby-text",
        "inline-block", "inline-table", "inline-flex", "inline-grid",
        "-webkit-box", "-webkit-inline-box",
        "table-row-group", "table-header-group", "table-footer-group",
        "table-row", "table-column-group", "table-column", "table-cell", "table-caption",
    ]

    /// CSS Display 3 §2: validates and canonicalizes single- and multi-keyword `display` values.
    private static func normalizedDisplay(_ input: String) -> String? {
        let tokens = splitWhitespace(input.asciiLowercased)
        guard (1...3).contains(tokens.count) else { return nil }
        if tokens.count == 1 {
            let token = tokens[0]
            if singleDisplayKeywords.contains(token) { return token }
            switch token {
            case "block", "inline", "flow-root", "table", "flex", "grid", "list-item": return token
            case "flow": return "block"
            default: return nil
            }
        }
        var outside: String?
        var inside: String?
        var isListItem = false
        for token in tokens {
            switch token {
            case "block", "inline":
                guard outside == nil else { return nil }
                outside = token
            case "flow", "flow-root", "table", "flex", "grid", "ruby":
                guard inside == nil else { return nil }
                inside = token
            case "list-item":
                guard !isListItem else { return nil }
                isListItem = true
            default:
                return nil
            }
        }
        if isListItem {
            if let inside, inside != "flow", inside != "flow-root" { return nil }
            switch (outside == "inline", inside == "flow-root") {
            case (false, false): return "list-item"
            case (true, false): return "inline list-item"
            case (false, true): return "flow-root list-item"
            case (true, true): return "inline flow-root list-item"
            }
        }
        guard let outside, let inside else { return nil }
        switch (outside, inside) {
        case ("block", "flow"): return "block"
        case ("inline", "flow"): return "inline"
        case ("block", "flow-root"): return "flow-root"
        case ("inline", "flow-root"): return "inline-block"
        case ("block", "flex"): return "flex"
        case ("inline", "flex"): return "inline-flex"
        case ("block", "grid"): return "grid"
        case ("inline", "grid"): return "inline-grid"
        case ("block", "table"): return "table"
        case ("inline", "table"): return "inline-table"
        case ("inline", "ruby"): return "ruby"
        case ("block", "ruby"): return "block ruby"
        default: return nil
        }
    }
}

/// CSS Sizing 4 §4.1. A degenerate fraction is valid, but behaves like auto.
package enum CSSAspectRatio {
    case auto(fallback: Double? = nil)
    case ratio(Double)

    package var value: Double? {
        switch self {
        case .auto(let ratio): ratio
        case .ratio(let ratio): ratio
        }
    }

    package init?(_ text: String) {
        var tokens = text.split(whereSeparator: \.isWhitespace)[...]
        let leadingAuto = tokens.first.map { String($0).asciiLowercased == "auto" } ?? false
        let automatic = leadingAuto || (tokens.last.map { String($0).asciiLowercased == "auto" } ?? false)
        if automatic {
            if leadingAuto { tokens.removeFirst() } else { tokens.removeLast() }
            if tokens.isEmpty {
                self = .auto()
                return
            }
        }
        guard !tokens.isEmpty else { return nil }
        let parts = tokens.joined(separator: " ").split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard let width = cssNumber(parts[0].trimmingASCIIWhitespace()), width >= 0,
            let height = parts.count == 2 ? cssNumber(parts[1].trimmingASCIIWhitespace()) : 1,
            height >= 0
        else { return nil }
        let ratio = width / height
        if !ratio.isFinite || ratio <= 0 {
            self = .auto()
        } else {
            self = automatic ? .auto(fallback: ratio) : .ratio(ratio)
        }
    }
}
