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
        case style, `import`, media, container, fontFace, page, keyframes, keyframe, supports,
            nestedDeclarations, layerBlock, layerStatement, property, scope, namespace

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
            case .namespace: 10
            case .supports: 12
            case .container, .nestedDeclarations, .layerBlock, .layerStatement, .property, .scope: 0
            }
        }

        /// Whether the rule holds other rules without a selector of its own.
        package var isGroup: Bool {
            switch self {
            case .media, .container, .supports, .layerBlock, .scope: true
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
        case .page: prelude = selectorText.isEmpty ? "@page" : "@page " + selectorText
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
}

/// Specified declaration values shared by style rules and inline styles.
package struct CSSStyleDeclaration: Sendable, Equatable {
    private let declarations: [CSSSpecifiedDeclaration]
    var specified: [CSSSpecifiedDeclaration] { declarations }
    private let indices: [String: Int]

    init(_ input: [CSSSpecifiedDeclaration]) {
        var declarations: [CSSSpecifiedDeclaration] = []
        var indices: [String: Int] = [:]
        for declaration in input {
            if let index = indices[declaration.name] {
                if !declarations[index].important || declaration.important {
                    declarations[index] = declaration
                }
            } else {
                indices[declaration.name] = declarations.count
                declarations.append(declaration)
            }
        }
        self.declarations = declarations
        self.indices = indices
    }

    package var propertyNames: [String] { declarations.map(\.name) }

    package func value(for property: String) -> String {
        selectedDeclaration(for: property)?.value ?? ""
    }

    package func priority(for property: String) -> String {
        selectedDeclaration(for: property)?.important == true ? "important" : ""
    }

    package var cssText: String {
        declarations.map { declaration in
            declaration.name + ": " + declaration.value + (declaration.important ? " !important" : "") + ";"
        }.joined(separator: " ")
    }

    /// Returns a declaration with the same CSS property replaced. A property
    /// with an empty value is removed by the CSSOM setter before reaching here.
    package func setting(
        property: String,
        value: String,
        important: Bool
    ) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        var updated = declarations
        let declaration = CSSSpecifiedDeclaration(name: name, value: value, important: important)
        if let index = indices[name] {
            updated[index] = declaration
        } else {
            updated.append(declaration)
        }
        return CSSStyleDeclaration(updated)
    }

    package func removing(property: String) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        return CSSStyleDeclaration(declarations.filter { $0.name != name })
    }

    private func selectedDeclaration(for property: String) -> CSSSpecifiedDeclaration? {
        indices[canonicalCSSProperty(property)].map { declarations[$0] }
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

    /// Normalizes a comma-separated keyframe selector (`from` -> `0%`, `to` -> `100%`).
    package static func parseKeyText(_ input: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(input).trimmingASCIIWhitespace()
        guard !trimmed.isEmpty else { return nil }
        let tokens = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        var normalized: [String] = []
        normalized.reserveCapacity(tokens.count)
        for token in tokens {
            guard let offset = KeyframesRule.offset(token) else { return nil }
            normalized.append(CSSPropertyValue.serialize(offset * 100) + "%")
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
