import DOM
import Foundation

package func canonicalCSSProperty(_ property: String) -> String {
    guard !property.hasPrefix("--") else { return property }
    let lower = property.asciiLowercased
    if lower.hasPrefix("-webkit-animation") || lower.hasPrefix("-webkit-transition") {
        return String(lower.dropFirst("-webkit-".count))
    }
    switch lower {
    case "font-stretch": return "font-width"
    case "-webkit-font-feature-settings": return "font-feature-settings"
    case "word-wrap": return "overflow-wrap"
    default: return lower
    }
}

/// An author rule. A declaration run following a child rule is a separate
/// CSSNestedDeclarations object, keeping the original cascade order intact.
package struct CSSRule: Sendable {
    package enum Kind: Sendable {
        case style, `import`, media, container, fontFace, fontFeatureValues, counterStyle, page, margin,
            keyframes,
            keyframe,
            supports, nestedDeclarations, layerBlock, layerStatement, property, scope, namespace,
            startingStyle, positionTry

        /// Modern at-rules and nested declarations have no legacy CSSRule.type.
        package var type: Int {
            switch self {
            case .style: 1
            case .import: 3
            case .media: 4
            case .fontFace: 5
            case .page: 6
            case .keyframes: 7
            case .keyframe: 8
            case .margin: 9
            case .namespace: 10
            case .supports: 12
            case .container, .fontFeatureValues, .counterStyle, .nestedDeclarations, .layerBlock,
                .layerStatement, .property, .scope, .startingStyle, .positionTry:
                0
            }
        }

        /// Whether the rule holds other rules without a selector of its own.
        package var isGroup: Bool {
            switch self {
            case .media, .container, .supports, .layerBlock, .scope, .startingStyle: true
            default: false
            }
        }
    }

    package let kind: Kind
    /// The part of the prelude after the at-keyword, which is the condition of `@supports`, the name
    /// of a layer block and the page selector of `@page`.
    package var selectorText: String
    package var style: CSSStyleDeclaration?
    package var children: [CSSRule] = []
    package var mediaQueries: [String] = []
    package var containerName: String = ""
    package var containerQuery: String = ""
    package var keyframesRule: CSSKeyframesRule? = nil
    /// The names of an `@layer` statement.
    package var layerNames: [String] = []
    package var propertyRule: CSSPropertyRuleValue? = nil
    package var scopeStart: String? = nil
    package var scopeEnd: String? = nil
    package var namespaceRule: CSSNamespaceRuleValue? = nil
    package var fontFeatureValuesRule: CSSFontFeatureValuesRuleValue? = nil
    package var counterStyleRule: CSSCounterStyleRuleValue? = nil
    package private(set) var importRule: StyleSheetImport? = nil

    package var mediaText: String { mediaQueries.joined(separator: ", ") }
    package var conditionText: String {
        kind == .media ? mediaText : selectorText
    }

    /// Invalid alternatives serialize independently. A syntactically valid
    /// but unknown feature keeps its condition, even when it never matches.
    package static func parseMediaQueries(_ input: String) -> [String] {
        let text = CSSComponentScanner.strippingComments(CSSInput.preprocess(input)).trimmingCSSWhitespace()
        guard !text.isEmpty else { return [] }
        return CSSComponentScanner.splitTopLevel(text, separator: ",", keepEmptyLast: true).map { query in
            guard MediaQuery.isValid(query) else { return "not all" }
            var result = ""
            var state = CSSComponentScanner.State()
            var space = false
            var previous: Unicode.Scalar?
            for index in query.indices {
                let literal = state.quote != nil || state.escaped
                let (_, token) = state.consume(query, at: index)
                defer { previous = token }
                let character = query[index]
                if !literal && isCSSWhitespace(character) {
                    space = true
                    continue
                }
                let comparison = token == "<" || token == ">" || token == "="
                let paired = token == "=" && (previous == "<" || previous == ">")
                if (space || comparison) && token != ":" && token != ")" && result.last != "(" && !paired {
                    result.append(" ")
                }
                result += literal || !character.isASCII ? String(character) : character.lowercased()
                space = token == ":" || comparison
            }
            return result.hasPrefix("all and ") ? String(result.dropFirst("all and ".count)) : result
        }
    }

    package var cssText: String {
        if let importRule { return importRule.cssText(media: mediaText) }
        if kind == .keyframes, let keyframesRule { return keyframesRule.cssText }
        if kind == .keyframe {
            let text = style?.cssText ?? ""
            return selectorText + (text.isEmpty ? " { }" : " { " + text + " }")
        }
        if kind == .layerStatement { return "@layer " + layerNames.joined(separator: ", ") + ";" }
        if let propertyRule { return propertyRule.cssText }
        if let namespaceRule { return namespaceRule.cssText }
        if let fontFeatureValuesRule { return fontFeatureValuesRule.cssText }
        if let counterStyleRule { return counterStyleRule.cssText }
        let prelude: String
        switch kind {
        case .media: prelude = "@media " + mediaText
        case .container: prelude = "@container " + selectorText
        case .supports: prelude = "@supports " + selectorText
        case .layerBlock: prelude = selectorText.isEmpty ? "@layer" : "@layer " + selectorText
        case .scope:
            var parts = ["@scope"]
            if let scopeStart { parts.append("(\(scopeStart))") }
            if let scopeEnd { parts.append("to (\(scopeEnd))") }
            prelude = parts.joined(separator: " ")
        case .startingStyle: prelude = "@starting-style"
        case .positionTry: prelude = "@position-try " + selectorText
        case .page: prelude = selectorText.isEmpty ? "@page" : "@page " + selectorText
        case .margin: prelude = "@" + selectorText
        case .fontFace: prelude = "@font-face"
        default: prelude = selectorText
        }
        let text = style?.cssText ?? ""
        if kind == .nestedDeclarations { return text }
        if children.isEmpty {
            if kind.isGroup { return prelude + " {\n}" }
            return prelude + (text.isEmpty ? " { }" : " { " + text + " }")
        }
        var parts = text.isEmpty ? [] : [text]
        parts.append(contentsOf: children.lazy.map(\.cssText).filter { !$0.isEmpty })
        if kind == .page { return prelude + " { " + parts.joined(separator: " ") + " }" }
        let body = parts.joined(separator: "\n").replacingOccurrences(of: "\n", with: "\n  ")
        return prelude + " {\n  " + body + "\n}"
    }

    /// CSS Cascade 5 §2. Only `@layer` statements can precede the imports of a sheet, and nothing
    /// can stand between them.
    package static func canContainImports(_ rules: [CSSRule]) -> Bool {
        guard let first = rules.firstIndex(where: { $0.kind == .import }),
            let last = rules.lastIndex(where: { $0.kind == .import })
        else { return true }
        return rules[..<first].allSatisfy { $0.kind == .layerStatement }
            && rules[first...last].allSatisfy { $0.kind == .import }
    }

    /// CSS Cascade 5 §2 & CSS Namespaces 3 §3: `@layer` statements (optional) -> `@import` ->
    /// `@namespace` -> all other rules. No `@import` or `@namespace` may appear after other rules.
    package static func hasValidRuleOrder(_ rules: [CSSRule]) -> Bool {
        guard canContainImports(rules) else { return false }
        var seenNamespace = false
        var seenBody = false
        for rule in rules {
            switch rule.kind {
            case .layerStatement:
                if seenNamespace { seenBody = true }
            case .import:
                if seenNamespace || seenBody { return false }
            case .namespace:
                if seenBody { return false }
                seenNamespace = true
            default:
                seenBody = true
            }
        }
        return true
    }
}

extension CSSRule {
    init(_ rule: StyleSheetImport) {
        self.init(kind: .import, selectorText: "", style: nil)
        mediaQueries = Self.parseMediaQueries(rule.media)
        importRule = rule
    }

    init(_ rule: CSSNamespaceRuleValue) {
        self.init(kind: .namespace, selectorText: "", style: nil)
        namespaceRule = rule
    }
}

/// CSS Namespaces 3 §3 & CSSOM §6.4.8.
package struct CSSNamespaceRuleValue: Sendable, Equatable {
    package let prefix: String
    package let namespaceURI: String

    package init(prefix: String, namespaceURI: String) {
        self.prefix = prefix
        self.namespaceURI = namespaceURI
    }

    var cssText: String {
        let uri = "url(\(serializedCSSString(namespaceURI)))"
        return prefix.isEmpty ? "@namespace \(uri);" : "@namespace \(prefix) \(uri);"
    }

    /// Parses a `@namespace` statement prelude (without trailing `;`).
    static func parse(_ prelude: String) -> CSSNamespaceRuleValue? {
        let trimmed = CSSComponentScanner.strippingComments(prelude).trimmingCSSWhitespace()
        guard trimmed.count > 10, String(trimmed.prefix(10)).asciiLowercased == "@namespace" else {
            return nil
        }
        let afterKeyword = trimmed.index(trimmed.startIndex, offsetBy: 10)
        guard isCSSWhitespace(trimmed[afterKeyword]) else { return nil }
        let rest = String(trimmed[afterKeyword...]).trimmingCSSWhitespace()
        guard !rest.isEmpty else { return nil }

        func parseURI(in source: String, from start: String.Index) -> (value: String, end: String.Index)? {
            guard start < source.endIndex else { return nil }
            if source[start] == "\"" || source[start] == "'" {
                return quotedString(in: source, from: start)
            }
            return parseURLFunction(source, from: start)
        }

        if let uri = parseURI(in: rest, from: rest.startIndex),
            rest[uri.end...].trimmingCSSWhitespace().isEmpty
        {
            return CSSNamespaceRuleValue(prefix: "", namespaceURI: uri.value)
        }

        // Parse an optional case-sensitive CSS identifier prefix followed by whitespace and a URI.
        var cursor = rest.startIndex
        var prefix = ""
        while cursor < rest.endIndex, !isCSSWhitespace(rest[cursor]) {
            let ch = rest[cursor]
            if ch == "\\" {
                guard let escaped = cssEscape(in: rest, at: cursor) else { return nil }
                prefix.append(escaped.character)
                cursor = escaped.end
            } else {
                guard ch != "\"", ch != "'", ch != "(", ch != ")", ch != ";", ch != "{" else { return nil }
                prefix.append(ch)
                cursor = rest.index(after: cursor)
            }
        }
        guard !prefix.isEmpty, cursor < rest.endIndex, isCSSWhitespace(rest[cursor]) else { return nil }
        let first = prefix.first!
        let validStart =
            first == "_" || first.isLetter || !first.isASCII
            || (first == "-"
                && prefix.dropFirst().first.map { $0 == "-" || $0 == "_" || $0.isLetter || !$0.isASCII }
                    == true)
        guard validStart else { return nil }
        let afterPrefix = String(rest[cursor...]).trimmingCSSWhitespace()
        guard let uri = parseURI(in: afterPrefix, from: afterPrefix.startIndex),
            afterPrefix[uri.end...].trimmingCSSWhitespace().isEmpty
        else { return nil }
        return CSSNamespaceRuleValue(prefix: prefix, namespaceURI: uri.value)
    }
}

/// CSS Properties and Values 1 §6.1. The descriptors of a valid `@property` rule.
package struct CSSPropertyRuleValue: Sendable, Equatable {
    package let name: String
    /// The syntax string without its quotes.
    package let syntax: String
    package let inherits: Bool
    package let initialValue: String?

    var cssText: String {
        var text = "@property \(name) { syntax: \(serializedCSSString(syntax)); inherits: \(inherits); "
        if let initialValue { text += "initial-value: \(initialValue); " }
        return text + "}"
    }
}

extension CSSRule {
    /// CSS Anchor Positioning 1 §5.4: properties accepted in `@position-try` / `CSSPositionTryDescriptors`.
    /// Extends `PositionTryRule.allowedProperties` with its shorthands and logical equivalents.
    package static let positionTryDescriptorNames: [String] = [
        "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "margin-block", "margin-block-start", "margin-block-end",
        "margin-inline", "margin-inline-start", "margin-inline-end",
        "inset", "inset-block", "inset-block-start", "inset-block-end",
        "inset-inline", "inset-inline-start", "inset-inline-end",
        "top", "left", "right", "bottom",
        "width", "min-width", "max-width",
        "height", "min-height", "max-height",
        "block-size", "min-block-size", "max-block-size",
        "inline-size", "min-inline-size", "max-inline-size",
        "place-self", "align-self", "justify-self",
        "position-anchor", "position-area",
    ]

    private static let positionTryAllowedNames: Set<String> =
        PositionTryRule.allowedProperties.union(positionTryDescriptorNames)

    package static func isPositionTryDescriptor(_ property: String) -> Bool {
        positionTryAllowedNames.contains(canonicalCSSProperty(property))
    }

    /// CSS Paged Media 3 §4.2. Returns the serialized page selector list, or nil if it is invalid.
    package static func parsePageSelectors(_ input: String) -> String? {
        let text = CSSComponentScanner.strippingComments(CSSInput.preprocess(input)).trimmingCSSWhitespace()
        guard !text.isEmpty else { return "" }
        var selectors: [String] = []
        for part in CSSComponentScanner.splitTopLevel(text, separator: ",", keepEmptyLast: true) {
            var parts = part.trimmingCSSWhitespace().split(separator: ":", omittingEmptySubsequences: false)
            guard let name = parts.first, !(name.isEmpty && parts.count == 1),
                name.isEmpty
                    || PropertySyntax.isCustomIdent(String(name)) && String(name).asciiLowercased != "auto"
            else { return nil }
            parts.removeFirst()
            let pseudos = parts.map { String($0).asciiLowercased }
            guard pseudos.allSatisfy(["left", "right", "first", "blank"].contains) else { return nil }
            selectors.append(pseudos.reduce(String(name)) { $0 + ":" + $1 })
        }
        return selectors.joined(separator: ", ")
    }
}

/// A declaration as it appeared in a style rule, before cascade resolution.
package struct CSSSpecifiedDeclaration: Sendable, Equatable {
    package let name: String
    package let value: String
    package let important: Bool
    /// Non-nil when this longhand was populated by a shorthand containing `var()`/`env()`.
    let pendingShorthand: String?

    init(name: String, value: String, important: Bool, pendingShorthand: String? = nil) {
        self.name = name
        self.value = value
        self.important = important
        self.pendingShorthand = pendingShorthand
    }
}

/// Specified declaration values shared by style rules and inline styles.
package struct CSSStyleDeclaration: Sendable, Equatable {
    private let declarations: [CSSSpecifiedDeclaration]
    var specified: [CSSSpecifiedDeclaration] { declarations }
    private let indices: [String: Int]

    init(_ input: [CSSSpecifiedDeclaration]) {
        var declarations: [CSSSpecifiedDeclaration] = []
        var indices: [String: Int] = [:]
        for item in input {
            let expanded = Self.expandIfShorthand(item)
            for declaration in expanded {
                if let index = indices[declaration.name] {
                    if !declarations[index].important || declaration.important {
                        declarations[index] = declaration
                    }
                } else {
                    indices[declaration.name] = declarations.count
                    declarations.append(declaration)
                }
            }
        }
        self.declarations = declarations
        self.indices = indices
    }

    private init(normalized declarations: [CSSSpecifiedDeclaration]) {
        var indices: [String: Int] = [:]
        indices.reserveCapacity(declarations.count)
        for (index, declaration) in declarations.enumerated() {
            indices[declaration.name] = index
        }
        self.declarations = declarations
        self.indices = indices
    }

    package var propertyNames: [String] { declarations.map(\.name) }

    package func value(for property: String) -> String {
        let name = canonicalCSSProperty(property)
        if let declaration = indices[name].map({ declarations[$0] }) {
            return declaration.pendingShorthand == nil ? declaration.value : ""
        }
        if Self.isExpandedShorthand(name) {
            return serializeShorthand(name)?.value ?? ""
        }
        return ""
    }

    package func priority(for property: String) -> String {
        let name = canonicalCSSProperty(property)
        if let declaration = indices[name].map({ declarations[$0] }) {
            return declaration.important ? "important" : ""
        }
        if let longhands = Self.shorthandLonghands(for: name) {
            var allImportant = !longhands.isEmpty
            for longhand in longhands {
                guard let index = indices[longhand], declarations[index].important else {
                    allImportant = false
                    break
                }
            }
            return allImportant ? "important" : ""
        }
        return ""
    }

    package var cssText: String {
        var emitted = Set<String>()
        var parts: [String] = []
        parts.reserveCapacity(declarations.count)
        for declaration in declarations {
            if emitted.contains(declaration.name) { continue }
            if let shorthand = declaration.pendingShorthand {
                if let result = serializeShorthand(shorthand),
                    let longhands = Self.shorthandLonghands(for: shorthand),
                    longhands.allSatisfy({ !emitted.contains($0) })
                {
                    emitted.formUnion(longhands)
                    parts.append(
                        shorthand + ": " + result.value + (result.important ? " !important" : "") + ";"
                    )
                }
                continue
            }
            var serializedAsShorthand = false
            for shorthand in Self.candidateShorthands(for: declaration.name) {
                guard let longhands = Self.shorthandLonghands(for: shorthand),
                    longhands.allSatisfy({ !emitted.contains($0) }),
                    let result = serializeShorthand(shorthand), !result.value.isEmpty
                else { continue }
                emitted.formUnion(longhands)
                parts.append(
                    shorthand + ": " + result.value + (result.important ? " !important" : "") + ";"
                )
                serializedAsShorthand = true
                break
            }
            if !serializedAsShorthand {
                emitted.insert(declaration.name)
                parts.append(
                    declaration.name + ": " + declaration.value
                        + (declaration.important ? " !important" : "") + ";"
                )
            }
        }
        return parts.joined(separator: " ")
    }

    /// Returns a declaration with the same CSS property replaced. A property
    /// with an empty value is removed by the CSSOM setter before reaching here.
    package func setting(
        property: String,
        value: String,
        important: Bool
    ) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        let incoming = Self.expandIfShorthand(
            CSSSpecifiedDeclaration(name: name, value: value, important: important)
        )
        var updated = declarations
        var map = indices
        for declaration in incoming {
            if let index = map[declaration.name] {
                updated[index] = declaration
            } else {
                map[declaration.name] = updated.count
                updated.append(declaration)
            }
        }
        return CSSStyleDeclaration(normalized: updated)
    }

    package func removing(property: String) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        if let longhands = Self.shorthandLonghands(for: name) {
            let removed = Set(longhands)
            return CSSStyleDeclaration(normalized: declarations.filter { !removed.contains($0.name) })
        }
        return CSSStyleDeclaration(normalized: declarations.filter { $0.name != name })
    }

    // MARK: - CSSOM §6.6 / §6.7.2 Shorthand Expansion & Serialization

    private static let sides = ["top", "right", "bottom", "left"]

    private static let borderLeafLonghands: [String] = sides.flatMap { side in
        ["border-\(side)-width", "border-\(side)-style", "border-\(side)-color"]
    }

    private static let shorthandTable: [String: [String]] = {
        var table: [String: [String]] = [
            "margin": marginLonghands,
            "padding": paddingLonghands,
            "inset": insetLonghands,
            "scroll-margin": ScrollProperty.longhands["scroll-margin"]!,
            "scroll-padding": ScrollProperty.longhands["scroll-padding"]!,
            "border-width": sides.map { "border-\($0)-width" },
            "border-style": sides.map { "border-\($0)-style" },
            "border-color": sides.map { "border-\($0)-color" },
            "border-radius": borderRadiusLonghands,
            "border-image": borderImageLonghands,
            "border": borderLeafLonghands,
            "border-top": ["border-top-width", "border-top-style", "border-top-color"],
            "border-right": ["border-right-width", "border-right-style", "border-right-color"],
            "border-bottom": ["border-bottom-width", "border-bottom-style", "border-bottom-color"],
            "border-left": ["border-left-width", "border-left-style", "border-left-color"],
            "border-inline": [
                "border-left-width", "border-left-style", "border-left-color",
                "border-right-width", "border-right-style", "border-right-color",
            ],
            "border-block": [
                "border-top-width", "border-top-style", "border-top-color",
                "border-bottom-width", "border-bottom-style", "border-bottom-color",
            ],
            "border-inline-start": ["border-left-width", "border-left-style", "border-left-color"],
            "border-inline-end": ["border-right-width", "border-right-style", "border-right-color"],
            "border-block-start": ["border-top-width", "border-top-style", "border-top-color"],
            "border-block-end": ["border-bottom-width", "border-bottom-style", "border-bottom-color"],
            "border-inline-width": ["border-left-width", "border-right-width"],
            "border-inline-style": ["border-left-style", "border-right-style"],
            "border-inline-color": ["border-left-color", "border-right-color"],
            "border-block-width": ["border-top-width", "border-bottom-width"],
            "border-block-style": ["border-top-style", "border-bottom-style"],
            "border-block-color": ["border-top-color", "border-bottom-color"],
            "outline": ["outline-width", "outline-style", "outline-color"],
            "columns": ["column-width", "column-count"],
            "column-rule": ["column-rule-width", "column-rule-style", "column-rule-color"],
            "overflow": ["overflow-x", "overflow-y"],
            "overscroll-behavior": ["overscroll-behavior-x", "overscroll-behavior-y"],
            "gap": ["row-gap", "column-gap"],
            "grid-gap": ["row-gap", "column-gap"],
            "place-content": ["align-content", "justify-content"],
            "place-items": ["align-items", "justify-items"],
            "place-self": ["align-self", "justify-self"],
            "flex-flow": flexFlowLonghands,
            "-webkit-flex-flow": flexFlowLonghands,
            "list-style": listStyleLonghands,
            "text-decoration": [
                "text-decoration-line", "text-decoration-thickness",
                "text-decoration-style", "text-decoration-color",
            ],
            "white-space": wrappingLonghands["white-space"]!,
            "text-wrap": wrappingLonghands["text-wrap"]!,
            "container": ["container-name", "container-type"],
            "font-variant": CSSFontVariant.longhands,
            "font-synthesis": CSSFontProperties.synthesis,
            "font": fontLonghands,
            "transition": MotionShorthand.transition.longhands,
            "animation": MotionShorthand.animation.longhands,
            "background": backgroundLonghands,
            "background-position": ["background-position-x", "background-position-y"],
            "mask": maskLonghands,
            "-webkit-mask": maskLonghands,
            "mask-position": ["-webkit-mask-position-x", "-webkit-mask-position-y"],
            "-webkit-mask-position": ["-webkit-mask-position-x", "-webkit-mask-position-y"],
            "grid-area": gridPlacementLonghands["grid-area"]!,
            "grid-row": gridPlacementLonghands["grid-row"]!,
            "grid-column": gridPlacementLonghands["grid-column"]!,
            "grid": gridShorthandLonghands["grid"]!,
            "grid-template": gridShorthandLonghands["grid-template"]!,
        ]
        return table
    }()

    /// Preferred shorthand order for `cssText` recombination (broadest to narrowest).
    private static let shorthandCandidatesByLonghand: [String: [String]] = {
        let orderedShorthands = [
            "margin", "padding", "inset", "scroll-margin", "scroll-padding",
            "border", "border-top", "border-right", "border-bottom", "border-left",
            "border-width", "border-style", "border-color", "border-radius", "border-image",
            "outline", "columns", "column-rule", "overflow", "overscroll-behavior", "gap",
            "place-content", "place-items", "place-self", "flex-flow",
            "list-style", "text-decoration", "white-space", "text-wrap", "container",
            "font", "font-variant", "font-synthesis",
            "transition", "animation", "background", "background-position", "mask", "mask-position",
            "grid-area", "grid-row", "grid-column", "grid", "grid-template",
        ]
        var result: [String: [String]] = [:]
        for shorthand in orderedShorthands {
            for longhand in shorthandTable[shorthand, default: []] {
                result[longhand, default: []].append(shorthand)
            }
        }
        return result
    }()

    static func isExpandedShorthand(_ name: String) -> Bool {
        shorthandTable[name] != nil
    }

    static func shorthandLonghands(for name: String) -> [String]? {
        shorthandTable[name]
    }

    private static func candidateShorthands(for longhand: String) -> [String] {
        shorthandCandidatesByLonghand[longhand] ?? []
    }

    private static func expandIfShorthand(_ declaration: CSSSpecifiedDeclaration) -> [CSSSpecifiedDeclaration]
    {
        guard isExpandedShorthand(declaration.name) else { return [declaration] }
        return expandShorthand(
            name: declaration.name,
            value: declaration.value,
            important: declaration.important
        ) ?? [declaration]
    }

    static func expandShorthand(
        name: String,
        value: String,
        important: Bool
    ) -> [CSSSpecifiedDeclaration]? {
        guard let expected = shorthandLonghands(for: name) else { return nil }
        if containsSubstitutionFunction(value) {
            let canonicalShorthand: String
            switch name {
            case "grid-gap": canonicalShorthand = "gap"
            case "-webkit-flex-flow": canonicalShorthand = "flex-flow"
            case "-webkit-mask": canonicalShorthand = "mask"
            case "-webkit-mask-position": canonicalShorthand = "mask-position"
            default: canonicalShorthand = name
            }
            return expected.map {
                CSSSpecifiedDeclaration(
                    name: $0,
                    value: value,
                    important: important,
                    pendingShorthand: canonicalShorthand
                )
            }
        }
        let lower = value.asciiLowercased
        if CSSPropertyValue.cssWideKeywords.contains(lower) {
            return expected.map {
                CSSSpecifiedDeclaration(name: $0, value: lower, important: important)
            }
        }
        let raw = CSSParser.expand(name: name, value: value, important: important, reduceMath: false)
        var byName: [String: String] = [:]
        byName.reserveCapacity(expected.count)
        let expectedSet = Set(expected)
        for item in raw where expectedSet.contains(item.name) {
            guard let normalized = CSSPropertyValue.normalized(item.value, for: item.name) else {
                return nil
            }
            byName[item.name] = normalized
        }
        guard byName.count == expected.count else { return nil }
        return expected.map {
            CSSSpecifiedDeclaration(name: $0, value: byName[$0]!, important: important)
        }
    }

    private func serializeShorthand(_ shorthand: String) -> (value: String, important: Bool)? {
        guard let longhands = Self.shorthandLonghands(for: shorthand), !longhands.isEmpty else {
            return nil
        }
        var found: [CSSSpecifiedDeclaration] = []
        found.reserveCapacity(longhands.count)
        for longhand in longhands {
            guard let index = indices[longhand] else { return nil }
            found.append(declarations[index])
        }
        let important = found[0].important
        guard found.allSatisfy({ $0.important == important }) else { return nil }

        // Pending-substitution shorthand: all longhands must carry the same shorthand and value.
        if let pending = found[0].pendingShorthand {
            let canonical: String
            switch shorthand {
            case "grid-gap": canonical = "gap"
            case "-webkit-flex-flow": canonical = "flex-flow"
            case "-webkit-mask": canonical = "mask"
            case "-webkit-mask-position": canonical = "mask-position"
            default: canonical = shorthand
            }
            guard pending == canonical,
                found.allSatisfy({ $0.pendingShorthand == pending && $0.value == found[0].value })
            else { return nil }
            return (found[0].value, important)
        }
        guard found.allSatisfy({ $0.pendingShorthand == nil }) else { return nil }

        // CSS-wide keyword: all longhands must match the same CSS-wide keyword.
        if CSSPropertyValue.cssWideKeywords.contains(found[0].value) {
            guard found.allSatisfy({ $0.value == found[0].value }) else { return nil }
            return (found[0].value, important)
        }
        guard found.allSatisfy({ !CSSPropertyValue.cssWideKeywords.contains($0.value) }) else {
            return nil
        }

        let byName = Dictionary(uniqueKeysWithValues: found.map { ($0.name, $0.value) })
        let serialized = Self.combineShorthand(shorthand) { byName[$0] ?? "" }
        guard !serialized.isEmpty else { return nil }
        return (serialized, important)
    }

    private static func combineShorthand(_ name: String, value: (String) -> String) -> String {
        func values(_ names: [String]) -> [String] { names.map(value) }
        func quad(_ parts: [String]) -> String {
            var sides = parts
            if sides[3] == sides[1] {
                sides.removeLast()
                if sides[2] == sides[0] {
                    sides.removeLast()
                    if sides[1] == sides[0] { sides.removeLast() }
                }
            }
            return sides.joined(separator: " ")
        }
        func pair(_ first: String, _ second: String) -> String {
            let a = value(first)
            let b = value(second)
            return a == b ? a : a + " " + b
        }
        func omitInitial(_ names: [String], defaults: [String], empty: String) -> String {
            let parts = zip(values(names), defaults).filter { $0 != $1 }.map(\.0)
            return parts.isEmpty ? empty : parts.joined(separator: " ")
        }
        func borderLine(_ prefix: String) -> String {
            omitInitial(
                ["\(prefix)-width", "\(prefix)-style", "\(prefix)-color"],
                defaults: ["medium", "none", "currentcolor"],
                empty: "none"
            )
        }

        switch name {
        case "margin", "padding", "scroll-margin", "scroll-padding":
            return quad(values(sides.map { "\(name)-\($0)" }))
        case "inset":
            return quad(values(sides))
        case "border-width", "border-style", "border-color":
            let part = name.dropFirst("border-".count)
            return quad(values(sides.map { "border-\($0)-\(part)" }))
        case "border-radius":
            let radii = values(borderRadiusLonghands).map(splitWhitespace)
            let x = quad(radii.map { $0.first ?? "0px" })
            let y = quad(radii.map { $0.last ?? "0px" })
            return x == y ? x : x + " / " + y
        case "border-image":
            return serializeBorderImage(
                source: value("border-image-source"),
                slice: value("border-image-slice"),
                width: value("border-image-width"),
                outset: value("border-image-outset"),
                repeatMode: value("border-image-repeat")
            )
        case "border":
            let lines = sides.map { borderLine("border-" + $0) }
            return lines.allSatisfy { $0 == lines[0] } ? lines[0] : ""
        case "border-top", "border-right", "border-bottom", "border-left":
            return borderLine(name)
        case "border-inline", "border-block":
            let ends = name == "border-inline" ? ["left", "right"] : ["top", "bottom"]
            let lines = ends.map { borderLine("border-" + $0) }
            return lines[0] == lines[1] ? lines[0] : ""
        case "border-inline-start": return borderLine("border-left")
        case "border-inline-end": return borderLine("border-right")
        case "border-block-start": return borderLine("border-top")
        case "border-block-end": return borderLine("border-bottom")
        case "border-inline-width", "border-inline-style", "border-inline-color":
            let part = name.split(separator: "-")[2]
            return pair("border-left-\(part)", "border-right-\(part)")
        case "border-block-width", "border-block-style", "border-block-color":
            let part = name.split(separator: "-")[2]
            return pair("border-top-\(part)", "border-bottom-\(part)")
        case "outline":
            return omitInitial(
                ["outline-color", "outline-style", "outline-width"],
                defaults: ["currentcolor", "none", "medium"],
                empty: "none"
            )
        case "columns":
            return omitInitial(
                ["column-width", "column-count"],
                defaults: ["auto", "auto"],
                empty: "auto"
            )
        case "column-rule":
            return borderLine("column-rule")
        case "overflow":
            return pair("overflow-x", "overflow-y")
        case "overscroll-behavior":
            return pair("overscroll-behavior-x", "overscroll-behavior-y")
        case "gap", "grid-gap":
            return pair("row-gap", "column-gap")
        case "place-content":
            return pair("align-content", "justify-content")
        case "place-items":
            return pair("align-items", "justify-items")
        case "place-self":
            return pair("align-self", "justify-self")
        case "flex-flow", "-webkit-flex-flow":
            return omitInitial(flexFlowLonghands, defaults: ["row", "nowrap"], empty: "row")
        case "list-style":
            return omitInitial(
                listStyleLonghands,
                defaults: ["outside", "none", "disc"],
                empty: "disc"
            )
        case "text-decoration":
            return omitInitial(
                [
                    "text-decoration-line", "text-decoration-thickness",
                    "text-decoration-style", "text-decoration-color",
                ],
                defaults: ["none", "auto", "solid", "currentcolor"],
                empty: "none"
            )
        case "white-space":
            return serializedCSSWhiteSpace(
                collapse: value("white-space-collapse"),
                wrap: value("text-wrap-mode"),
                trim: value("white-space-trim")
            )
        case "text-wrap":
            return omitInitial(
                ["text-wrap-mode", "text-wrap-style"],
                defaults: ["wrap", "auto"],
                empty: "wrap"
            )
        case "container":
            let type = value("container-type")
            return value("container-name") + (type == "normal" ? "" : " / " + type)
        case "font-variant":
            return CSSFontVariant.shorthand(value)
        case "font-synthesis":
            return CSSFontProperties.synthesisShorthand(value)
        case "font":
            let reset = (CSSFontVariant.longhands + CSSFontProperties.resetByFont).filter {
                value($0) != CSSFontProperties.initialValue(of: $0)
            }
            guard reset.isEmpty || (reset == ["font-variant-caps"] && value(reset[0]) == "small-caps") else {
                return ""
            }
            var parts: [String] = []
            let style = value("font-style")
            if style != "normal" { parts.append(style) }
            let caps = value("font-variant-caps")
            if caps == "small-caps" { parts.append(caps) }
            let weight = value("font-weight")
            if weight != "normal" { parts.append(weight) }
            let width = value("font-width")
            if width != "normal" {
                if CSSFontWidth.keywords[width] != nil {
                    parts.append(width)
                } else if width.hasSuffix("%"),
                    let keyword = CSSFontWidth.keywords.first(where: {
                        CSSPropertyValue.serialize($0.value) + "%" == width
                    })
                {
                    if keyword.key != "normal" { parts.append(keyword.key) }
                } else {
                    return ""
                }
            }
            let size = value("font-size")
            let lineHeight = value("line-height")
            parts.append(lineHeight == "normal" ? size : "\(size) / \(lineHeight)")
            parts.append(value("font-family"))
            return parts.joined(separator: " ")
        case "transition", "animation":
            return MotionShorthand.serialize(shorthand: name, value: value)
        case "background-position", "mask-position", "-webkit-mask-position":
            let longhands = shorthandTable[name, default: []]
            guard longhands.count == 2 else { return "" }
            return CSSPositionAxis.combine(x: value(longhands[0]), y: value(longhands[1]))
        case "background", "mask", "-webkit-mask":
            let prefix = name == "background" ? "background" : "mask"
            return serializeLayered(prefix, value: value)
        case "grid-area", "grid-row", "grid-column":
            let longhands = gridPlacementLonghands[name, default: []]
            let lines = longhands.map(value)
            for count in 1..<lines.count {
                let text = lines.prefix(count).joined(separator: " / ")
                if gridPlacementLines(name, text) == lines { return text }
            }
            return lines.joined(separator: " / ")
        case "grid", "grid-template":
            return serializedGridShorthand(name, values(gridShorthandLonghands[name, default: []]))
        default:
            return ""
        }
    }

    private static func serializeLayered(_ name: String, value: (String) -> String) -> String {
        func list(_ part: String) -> [String] {
            CSSComponentScanner.splitTopLevel(value("\(name)-\(part)"), separator: ",", keepEmptyLast: true)
                .map { $0.trimmingCSSWhitespace() }
        }
        let images = list("image")
        let positionX = CSSComponentScanner.splitTopLevel(
            value(name == "background" ? "background-position-x" : "-webkit-mask-position-x"),
            separator: ",",
            keepEmptyLast: true
        ).map { $0.trimmingCSSWhitespace() }
        let positionY = CSSComponentScanner.splitTopLevel(
            value(name == "background" ? "background-position-y" : "-webkit-mask-position-y"),
            separator: ",",
            keepEmptyLast: true
        ).map { $0.trimmingCSSWhitespace() }
        let sizes = list("size")
        let repeats = list("repeat")
        let origins = list("origin")
        let clips = list("clip")
        let attachments =
            name == "background" ? list("attachment") : Array(repeating: "scroll", count: images.count)
        let count = images.count
        guard count > 0,
            positionX.count == count, positionY.count == count, sizes.count == count, repeats.count == count,
            origins.count == count, clips.count == count, attachments.count == count
        else { return "" }
        let baseOrigin = name == "background" ? "padding-box" : "border-box"
        return (0..<count).map { index in
            var parts: [String] = []
            if images[index] != "none" { parts.append(images[index]) }
            let position = CSSPositionAxis.combine(x: positionX[index], y: positionY[index])
            let size = sizes[index]
            if size != "auto" {
                parts.append(position + " / " + size)
            } else if position != "0% 0%" {
                parts.append(position)
            }
            if repeats[index] != "repeat" { parts.append(repeats[index]) }
            if name == "background", attachments[index] != "scroll" { parts.append(attachments[index]) }
            let origin = origins[index]
            let clip = clips[index]
            if origin != baseOrigin || clip != "border-box" {
                parts.append(origin == clip ? origin : origin + " " + clip)
            }
            if name == "background", index == count - 1 {
                let color = value("background-color")
                if color != "transparent" { parts.append(color) }
            }
            return parts.isEmpty ? "none" : parts.joined(separator: " ")
        }.joined(separator: ", ")
    }
}

/// CSS Animations 1 §5.1 CSSKeyframeRule representation.
package struct CSSKeyframeRule: Sendable, Equatable {
    package var keyText: String
    package var style: CSSStyleDeclaration

    package init(keyText: String, style: CSSStyleDeclaration) {
        self.keyText = keyText
        self.style = style
    }

    package init?(parsing text: String) {
        let source = CSSComponentScanner.strippingComments(CSSInput.preprocess(text))
            .trimmingASCIIWhitespace()
        guard let open = CSSComponentScanner.ruleBoundary(in: source, from: source.startIndex),
            source[open] == "{",
            let close = matchingBrace(in: source, from: open),
            source[source.index(after: close)...].trimmingASCIIWhitespaceSlice().isEmpty
        else { return nil }
        let prelude = String(source[..<open])
        guard let normalizedKeyText = Self.parseKeyText(prelude) else { return nil }
        let body = String(source[source.index(after: open)..<close])
        let declarations = CSSParser.specifiedDeclarations(body).filter { !$0.important }
        self.keyText = normalizedKeyText
        self.style = CSSStyleDeclaration(declarations)
    }

    package var cssText: String {
        let body = style.cssText
        return keyText + (body.isEmpty ? " { }" : " { " + body + " }")
    }

    /// Normalizes a comma-separated keyframe selector (`from` -> `0%`, `to` -> `100%`,
    /// `<timeline-range-name> <percentage>` -> canonical lowercase `<name> <n>%`).
    package static func parseKeyText(_ input: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(input).trimmingASCIIWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let tokens = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        var normalized: [String] = []
        normalized.reserveCapacity(tokens.count)
        for token in tokens {
            guard let key = KeyframesRule.selectorKey(token) else { return nil }
            let percentage = CSSPropertyValue.serialize(key.offset * 100) + "%"
            if let rangeName = key.rangeName {
                normalized.append("\(rangeName.rawValue) \(percentage)")
            } else {
                normalized.append(percentage)
            }
        }
        return normalized.isEmpty ? nil : normalized.joined(separator: ", ")
    }
}

/// CSS Animations 1 §5.2 CSSKeyframesRule representation.
package struct CSSKeyframesRule: Sendable, Equatable {
    package var name: String
    package var cssRules: [CSSKeyframeRule]

    package init(name: String, cssRules: [CSSKeyframeRule] = []) {
        self.name = name
        self.cssRules = cssRules
    }

    package init(name: String, body: String) {
        self.name = name
        var rules: [CSSKeyframeRule] = []
        for case .rule(let selector, let ruleBody) in CSSComponentScanner.styleBlock(body) {
            guard let keyText = CSSKeyframeRule.parseKeyText(selector) else { continue }
            let declarations = CSSParser.specifiedDeclarations(String(ruleBody)).filter { !$0.important }
            rules.append(CSSKeyframeRule(keyText: keyText, style: CSSStyleDeclaration(declarations)))
        }
        self.cssRules = rules
    }

    private var serializedName: String {
        if !name.isEmpty,
            name.first != "\"",
            name.first != "'",
            !name.contains("\\"),
            keyframesName(name) == name
        {
            return name
        }
        return serializedCSSString(name)
    }

    package var cssText: String {
        if cssRules.isEmpty {
            return "@keyframes \(serializedName) { }"
        }
        let body = cssRules.map(\.cssText).joined(separator: "\n  ")
        return "@keyframes \(serializedName) {\n  \(body)\n}"
    }

    package mutating func appendRule(_ text: String) {
        guard let rule = CSSKeyframeRule(parsing: text) else { return }
        cssRules.append(rule)
    }

    /// Removes the last keyframe rule matching the normalized selector (CSS Animations 1 §5.2).
    package mutating func deleteRule(_ select: String) {
        guard let normalized = CSSKeyframeRule.parseKeyText(select),
            let index = cssRules.lastIndex(where: { $0.keyText == normalized })
        else { return }
        cssRules.remove(at: index)
    }

    /// Returns the last keyframe rule matching the normalized selector (CSS Animations 1 §5.2).
    package func findRule(_ select: String) -> CSSKeyframeRule? {
        guard let normalized = CSSKeyframeRule.parseKeyText(select) else { return nil }
        return cssRules.last(where: { $0.keyText == normalized })
    }
}
