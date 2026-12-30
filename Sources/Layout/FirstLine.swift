import CSS
import DOM
import Foundation

/// CSS Pseudo-Elements 4 §2.1: resolved declarations for `::first-line`,
/// filtered to the allowed subset of font, color, background, and inline text properties.
struct FirstLineStyle {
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
        // Text & inline spacing properties
        "letter-spacing", "line-height", "paint-order", "text-decoration-color",
        "text-decoration-line", "text-decoration-skip-ink", "text-decoration-style",
        "text-decoration-thickness", "text-emphasis-color", "text-emphasis-position",
        "text-emphasis-style", "text-shadow", "text-transform", "text-underline-offset",
        "text-underline-position", "vertical-align", "word-spacing",
        "-webkit-text-stroke-color", "-webkit-text-stroke-width",
    ]

    let declarations: [String: String]

    private init(declarations: [String: String]) {
        self.declarations = declarations
    }

    static func resolve(
        for box: Box,
        sheet: StyleSheet,
        inherited: FirstLineStyle?
    ) -> FirstLineStyle? {
        guard inherited != nil || sheet.hasPseudoElementRules("first-line") else { return nil }
        let display = box.displayKind
        guard box.node.isElement, !box.isGenerated,
            !box.isFlex, !box.isGrid, !box.isTable, !box.isReplaced,
            !(display == .inline || display.isInlinePrefixed), !display.isNone, !display.isContents
        else { return nil }

        let rules = sheet.match(box.node, pseudoElement: "first-line")
        var merged = inherited?.declarations ?? [:]
        if !rules.isEmpty {
            let own = sheet.style(
                for: rules,
                inheriting: [:],
                containers: box.childContainers,
                rootFontSize: box.rootFontSize
            )
            own.forEachProperty { property, value in
                if allowedProperties.contains(property) {
                    merged[property] = value
                }
            }
        }
        guard !merged.isEmpty else { return nil }
        return FirstLineStyle(declarations: merged)
    }

    func styledBox(
        for base: Box,
        container: Box,
        inlineAncestors: [Box],
        engine: Engine,
        declaredCache: inout [ObjectIdentifier: Set<String>]
    ) -> Box {
        var merged = base.style
        var changed = false
        for (property, value) in declarations {
            if !inlineAncestors.isEmpty {
                let overriddenByInline = inlineAncestors.contains { ancestor in
                    let id = ObjectIdentifier(ancestor.node)
                    let declared: Set<String>
                    if let cached = declaredCache[id] {
                        declared = cached
                    } else {
                        let rules = engine.sheet.match(ancestor.node)
                        let raw = engine.sheet.style(
                            for: rules,
                            inheriting: [:],
                            containers: ancestor.childContainers,
                            rootFontSize: ancestor.rootFontSize
                        )
                        declared = Set(raw.propertyNames)
                        declaredCache[id] = declared
                    }
                    return declared.contains(property)
                }
                if overriddenByInline { continue }
            }
            merged[property] = value
            changed = true
        }
        guard changed else { return base }
        if declarations["font-size"] != nil {
            merged = engine.resolvedFontSize(in: merged, parent: container)
        }
        return Box(
            node: base.node,
            style: merged,
            parent: inlineAncestors.first ?? container,
            engine: engine
        )
    }
}
