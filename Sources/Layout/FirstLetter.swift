import CSS
import DOM
import Foundation

/// CSS Pseudo-Elements 4 §2.2: resolved declarations for `::first-letter`,
/// filtered to the allowed subset of font, color, background, border, margin,
/// padding, box-shadow, float, and inline text properties.
struct FirstLetterStyle {
    static let allowedProperties: Set<String> = [
        // Font properties
        "font-family", "font-size", "font-size-adjust", "font-stretch", "font-style",
        "font-variant", "font-variant-alternates", "font-variant-caps",
        "font-variant-east-asian", "font-variant-ligatures", "font-variant-numeric",
        "font-variant-position", "font-variation-settings", "font-feature-settings",
        "font-kerning", "font-optical-sizing", "font-weight",
        // Color & opacity
        "color", "opacity",
        // Background properties
        "background-attachment", "background-clip", "background-color", "background-image",
        "background-origin", "background-position", "background-position-x",
        "background-position-y", "background-repeat", "background-size",
        // Border properties
        "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
        "border-top-left-radius", "border-top-right-radius",
        "border-bottom-right-radius", "border-bottom-left-radius",
        "border-start-start-radius", "border-start-end-radius",
        "border-end-start-radius", "border-end-end-radius",
        // Box spacing & decoration
        "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding-top", "padding-right", "padding-bottom", "padding-left",
        "box-decoration-break", "box-shadow",
        // Float & clear (CSS Pseudo-Elements 4 §2.2: `float` turns ::first-letter into a drop cap)
        "float", "clear",
        // Initial letter (CSS Inline 3 §3)
        "initial-letter", "initial-letter-align",
        // Text & inline spacing properties
        "letter-spacing", "line-height", "paint-order", "text-decoration-color",
        "text-decoration-line", "text-decoration-skip-ink", "text-decoration-style",
        "text-decoration-thickness", "text-emphasis-color", "text-emphasis-position",
        "text-emphasis-style", "text-shadow", "text-transform", "text-underline-offset",
        "text-underline-position", "vertical-align", "word-spacing",
        "-webkit-text-fill-color", "-webkit-text-stroke-color", "-webkit-text-stroke-width",
    ]

    enum SliceResult: Equatable {
        /// The text node contained only collapsible whitespace; continue scanning.
        case skip
        /// Preserved whitespace or ineligible content preceded any letter; stop scanning.
        case stop
        /// The typographic first-letter unit and the remainder of the text node.
        case split(prefix: String, remainder: String)
    }

    /// CSS Inline 3 §3.1: `normal | <number [1,∞]> [<integer [1,∞]> | drop | raise]?`.
    struct InitialLetter: Equatable, Sendable {
        enum Align: String, Equatable, Sendable {
            case borderBox = "border-box"
            case alphabetic
            case ideographic
            case hanging
        }

        let size: Double
        let sink: Int

        static func parse(_ raw: String?) -> InitialLetter? {
            guard let raw else { return nil }
            let tokens = splitWhitespace(raw.lowercased())
            guard !tokens.isEmpty, tokens != ["normal"], tokens.count <= 2 else { return nil }
            guard let size = cssNumber(tokens[0]), size.isFinite, size >= 1 else { return nil }
            let sink: Int
            if tokens.count == 2 {
                switch tokens[1] {
                case "drop":
                    guard let floored = Int(exactly: floor(size)), floored >= 1 else { return nil }
                    sink = floored
                case "raise":
                    sink = 1
                default:
                    var bytes = tokens[1].utf8[...]
                    if bytes.first == 0x2B { bytes = bytes.dropFirst() }
                    guard !bytes.isEmpty, bytes.allSatisfy({ (0x30...0x39).contains($0) }),
                        let parsed = Int(String(decoding: bytes, as: UTF8.self)), parsed >= 1
                    else { return nil }
                    sink = parsed
                }
            } else {
                guard let floored = Int(exactly: floor(size)), floored >= 1 else { return nil }
                sink = floored
            }
            return InitialLetter(size: size, sink: sink)
        }

        static func parseAlign(_ raw: String?) -> Align {
            guard let raw else { return .alphabetic }
            var tokens = splitWhitespace(raw.lowercased())
            guard !tokens.isEmpty else { return .alphabetic }
            if tokens.count == 1, tokens[0] == "border-box" { return .borderBox }
            if tokens.count == 2, tokens[0] == "leading" { tokens.removeFirst() }
            guard tokens.count == 1, let align = Align(rawValue: tokens[0]), align != .borderBox else {
                return .alphabetic
            }
            return align
        }
    }

    let declarations: [String: String]

    var floatSide: String? {
        guard let value = declarations["float"]?.lowercased() else { return nil }
        switch value {
        case "left", "right", "inline-start", "inline-end":
            return value
        default:
            return nil
        }
    }

    var isFloat: Bool { floatSide != nil }

    var initialLetter: InitialLetter? {
        InitialLetter.parse(declarations["initial-letter"])
    }

    var initialLetterAlign: InitialLetter.Align {
        InitialLetter.parseAlign(declarations["initial-letter-align"])
    }

    var isDropCap: Bool { isFloat || initialLetter != nil }

    private init(declarations: [String: String]) {
        self.declarations = declarations
    }

    static func resolve(for container: Box, sheet: StyleSheet) -> FirstLetterStyle? {
        guard isEligibleContainer(container) else { return nil }

        // Fast path: check this container and its first-in-flow block ancestors.
        // Outer block ::first-letter rules apply first; inner rules override them.
        // CSS Pseudo-Elements 4 §2.2: ancestor ::first-letter only propagates into
        // the first in-flow block-level child of each block container ancestor; a
        // floated, out-of-flow, inline-block, or table-* child stops propagation
        // (while still allowing its own ::first-letter rule).
        var layers: [StyleSheet.MatchedRules] = []
        var ancestorCandidates: [(Node, StyleSheet.MatchedRules)] = []
        var current = container.node
        let canPropagateFromContainer =
            !container.outOfFlow
            && isPropagatableFloat(container["float"])
            && isPropagatableBlockDisplay(container.display)
        if canPropagateFromContainer {
            while let parent = current.parent, parent.isElement {
                guard
                    isBlockContainerForPropagation(
                        parent,
                        sheet: sheet,
                        rootFontSize: container.rootFontSize,
                        containers: container.ancestorContainers
                    )
                else { break }
                guard
                    !hasPrecedingInFlowSibling(
                        current,
                        in: parent,
                        sheet: sheet,
                        rootFontSize: container.rootFontSize,
                        containers: container.ancestorContainers
                    )
                else { break }
                let parentRules = sheet.match(parent, pseudoElement: "first-letter")
                if !parentRules.isEmpty {
                    ancestorCandidates.append((parent, parentRules))
                }
                guard
                    isInFlowBlockForPropagation(
                        parent,
                        sheet: sheet,
                        rootFontSize: container.rootFontSize,
                        containers: container.ancestorContainers
                    )
                else { break }
                current = parent
            }
        }
        for (_, rules) in ancestorCandidates.reversed() {
            layers.append(rules)
        }
        let ownRules = sheet.match(container.node, pseudoElement: "first-letter")
        if !ownRules.isEmpty {
            layers.append(ownRules)
        }
        guard !layers.isEmpty else { return nil }

        var merged: [String: String] = [:]
        for rules in layers {
            let style = sheet.style(
                for: rules,
                inheriting: [:],
                containers: container.childContainers,
                rootFontSize: container.rootFontSize
            )
            for (property, value) in style.properties where allowedProperties.contains(property) {
                merged[property] = value
            }
        }
        guard !merged.isEmpty else { return nil }
        return FirstLetterStyle(declarations: merged)
    }

    private static func isEligibleContainer(_ box: Box) -> Bool {
        box.node.isElement && !box.isGenerated
            && !box.isFlex && !box.isGrid && !box.isTable && !box.isReplaced
            && box.display != "inline" && box.display != "none" && box.display != "contents"
    }

    private static func isPropagatableFloat(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.isEmpty || lower == "none"
    }

    private static func isPropagatableBlockDisplay(_ display: String) -> Bool {
        switch display.lowercased() {
        case "", "block", "flow-root", "list-item":
            return true
        default:
            return false
        }
    }

    private static func isBlockContainerForPropagation(
        _ node: Node,
        sheet: StyleSheet,
        rootFontSize: Double,
        containers: [ContainerSnapshot]
    ) -> Bool {
        let style = sheet.style(
            for: sheet.match(node),
            inheriting: [:],
            containers: containers,
            rootFontSize: rootFontSize
        )
        let display = style["display"]?.lowercased() ?? "block"
        return isPropagatableBlockDisplay(display)
    }

    private static func isInFlowBlockForPropagation(
        _ node: Node,
        sheet: StyleSheet,
        rootFontSize: Double,
        containers: [ContainerSnapshot]
    ) -> Bool {
        let style = sheet.style(
            for: sheet.match(node),
            inheriting: [:],
            containers: containers,
            rootFontSize: rootFontSize
        )
        let display = style["display"]?.lowercased() ?? "block"
        let position = style["position"]?.lowercased() ?? ""
        let float = style["float"]?.lowercased() ?? ""
        return isPropagatableBlockDisplay(display)
            && position != "absolute" && position != "fixed"
            && isPropagatableFloat(float)
    }

    private static func hasPrecedingInFlowSibling(
        _ child: Node,
        in parent: Node,
        sheet: StyleSheet,
        rootFontSize: Double,
        containers: [ContainerSnapshot]
    ) -> Bool {
        for sibling in parent.children {
            if sibling === child { return false }
            if sibling.tag == "#comment" { continue }
            if sibling.tag == "#text" {
                if !sibling.data.utf8.allSatisfy(isCollapsibleASCIIWhitespace) {
                    return true
                }
                continue
            }
            guard sibling.isElement else { continue }
            let style = sheet.style(
                for: sheet.match(sibling),
                inheriting: [:],
                containers: containers,
                rootFontSize: rootFontSize
            )
            let display = style["display"]?.lowercased() ?? ""
            let position = style["position"]?.lowercased() ?? ""
            let float = style["float"]?.lowercased() ?? ""
            if display == "none" || position == "absolute" || position == "fixed"
                || (float != "" && float != "none")
            {
                continue
            }
            return true
        }
        return false
    }

    /// Slices the CSS Pseudo-Elements 4 §2.2 typographic first-letter unit from `text`.
    /// Includes any preceding punctuation (`Ps`, `Pe`, `Pi`, `Pf`, `Po`), the first
    /// letter/number extended grapheme cluster, and any immediately following punctuation.
    static func slice(_ text: String, collapsesWhitespace: Bool) -> SliceResult {
        guard !text.isEmpty else { return .skip }
        var index = text.startIndex
        while index < text.endIndex, isASCIIWhitespace(text[index]) {
            if !collapsesWhitespace { return .stop }
            index = text.index(after: index)
        }
        guard index < text.endIndex else { return .skip }

        let start = index
        // Leading punctuation (e.g. opening quotes, parentheses, brackets).
        while index < text.endIndex, isFirstLetterPunctuation(text[index]) {
            index = text.index(after: index)
        }
        // Require a typographic letter or number unit (extended grapheme cluster).
        guard index < text.endIndex, isLetterOrNumber(text[index]) else {
            return .stop
        }
        index = text.index(after: index)
        // Immediately following closing/other punctuation.
        while index < text.endIndex, isFirstLetterPunctuation(text[index]) {
            index = text.index(after: index)
        }
        return .split(
            prefix: String(text[start..<index]),
            remainder: String(text[index...])
        )
    }

    /// Builds a styled `Box` for the `::first-letter` pseudo-element, applying any
    /// active `::first-line` declarations underneath so `::first-letter` wins on conflicts.
    func styledBox(
        for textBox: Box,
        parent: Box,
        container: Box,
        firstLine: FirstLineStyle?,
        engine: Engine
    ) -> Box {
        var merged = textBox.style
        if let firstLine {
            for (property, value) in firstLine.declarations where declarations[property] == nil {
                merged[property] = value
            }
        }
        for (property, value) in declarations {
            // CSS Pseudo-Elements 4 §2.2: vertical-align only applies when float is none.
            if property == "vertical-align", isDropCap { continue }
            merged[property] = value
        }
        if isDropCap {
            merged["display"] = "block"
        } else {
            merged["display"] = "inline"
        }
        if declarations["font-size"] != nil || firstLine?.declarations["font-size"] != nil {
            merged = engine.resolvedFontSize(in: merged, parent: parent)
        }
        let base = Box(
            node: textBox.node,
            style: merged,
            parent: parent,
            engine: engine
        )
        if let spec = initialLetter {
            let baseSize = base.fontSize > 0 ? base.fontSize : container.fontSize
            let baseCap = base.capHeight
            let capRatio = baseCap > 0 ? (baseCap / baseSize) : 0.72
            let containerCap = container.capHeight > 0 ? container.capHeight : container.fontSize * 0.72
            let targetCap = (spec.size - 1) * container.lineHeight + containerCap
            let scaledSize = targetCap / capRatio
            guard scaledSize.isFinite, scaledSize > 0 else { return base }
            merged["font-size"] = "\(scaledSize)px"
            return Box(
                node: textBox.node,
                style: merged,
                parent: parent,
                engine: engine
            )
        }
        return base
    }

    private static func isCollapsibleASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 12
    }

    private static func isASCIIWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n"
            || character == "\r" || character == "\u{000C}"
    }

    private static func isFirstLetterPunctuation(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .openPunctuation, .closePunctuation,
            .initialPunctuation, .finalPunctuation,
            .otherPunctuation:
            return true
        default:
            return false
        }
    }

    private static func isLetterOrNumber(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                .modifierLetter, .otherLetter,
                .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                continue
            }
        }
        return false
    }
}
