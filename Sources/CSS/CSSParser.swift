import DOM
import Foundation
import Platform

struct CSSParser {
    enum Purpose { case cascade, cssOM }
    var unsupported: ((String, Int) -> Void)?
    let purpose: Purpose
    let input: String
    let viewportWidth: Double
    var preferences = MediaPreferences()
    private let stack = NativeStackLimit()

    init(_ input: String, viewportWidth: Double, purpose: Purpose = .cascade) {
        self.purpose = purpose
        self.input = CSSInput.preprocess(input)
        self.viewportWidth = viewportWidth
    }

    func parse(origin: Origin = .author) -> ParsedStyleSheet {
        var layers = LayerRegistry()
        return parse(origin: origin, layers: &layers)
    }

    func parse(origin: Origin = .author, layers: inout LayerRegistry) -> ParsedStyleSheet {
        return parseRules(input, layer: .unlayered, media: nil, layers: &layers, origin: origin, depth: 0)
    }

    private func parseRules(
        _ source: String,
        offset: Int = 0,
        layer: Layer,
        media: MediaQuery?,
        layers: inout LayerRegistry,
        origin: Origin,
        depth: Int
    ) -> ParsedStyleSheet {
        guard stack.hasSpace else { return ParsedStyleSheet() }
        var parsed = ParsedStyleSheet()
        var index = source.startIndex
        while let boundary = CSSComponentScanner.ruleBoundary(in: source, from: index) {
            var prelude = CSSComponentScanner.strippingComments(String(source[index..<boundary]))
                .trimmingCSSWhitespace()
            if depth == 0 {
                while prelude.hasPrefix("<!--") || prelude.hasPrefix("-->") {
                    prelude = prelude.dropFirst(prelude.hasPrefix("<!--") ? 4 : 3)
                        .trimmingCSSWhitespace()
                }
            }
            index = source.index(after: boundary)
            let keyword = prelude.prefix(6).lowercased()
            let suffix = prelude.dropFirst(6)
            let isLayer = keyword == "@layer" && (suffix.isEmpty || suffix.first?.isWhitespace == true)
            if source[boundary] == ";" {
                // Statements and blocks establish order at their first appearance.
                if isLayer {
                    let names = splitTopLevel(String(suffix), separator: ",")
                    guard !names.isEmpty, !suffix.hasSuffix(","),
                        names.allSatisfy({
                            !$0.isEmpty && LayerRegistry.validName($0)
                        })
                    else { continue }
                    if purpose == .cssOM {
                        let statement = "@layer " + names.joined(separator: ", ") + ";"
                        parsed.styleRules.append(CSSRule(kind: .other, selectorText: statement, style: nil))
                    } else {
                        for name in names { _ = layers.resolve(name, in: layer) }
                    }
                } else if !prelude.hasPrefix("@") {
                    guard let open = nextBlockBoundary(in: source, from: index),
                        let close = matchingBrace(in: source, from: open)
                    else { break }
                    index = source.index(after: close)
                }
                continue
            }
            let close = matchingBrace(in: source, from: boundary) ?? source.endIndex
            let bodyOffset = offset + source[..<index].utf8.count
            let body = String(source[index..<close])
            index = close == source.endIndex ? close : source.index(after: close)
            // The qualified-rule algorithm discards a dashed identifier
            // followed by a colon to avoid interpreting a custom property as a rule.
            if Selector.startsWithCustomProperty(prelude) { continue }
            if purpose == .cssOM {
                if var rule = Self.declarationRule(prelude: prelude, body: body) {
                    if rule.kind == .media {
                        rule.children =
                            parseRules(
                                body,
                                layer: layer,
                                media: nil,
                                layers: &layers,
                                origin: origin,
                                depth: depth + 1
                            ).styleRules
                    }
                    parsed.styleRules.append(rule)
                }
                continue
            }
            if keyword == "@media" {
                let query = MediaQuery(String(suffix), preferences: preferences)
                let combined = media.map { $0.combined(with: query) } ?? query
                parsed += parseRules(
                    body,
                    offset: bodyOffset,
                    layer: layer,
                    media: combined,
                    layers: &layers,
                    origin: origin,
                    depth: depth + 1
                )
            } else if isLayer {
                let name = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let child = layers.resolve(name, in: layer) else { continue }
                parsed += parseRules(
                    body,
                    offset: bodyOffset,
                    layer: child,
                    media: media,
                    layers: &layers,
                    origin: origin,
                    depth: depth + 1
                )
            } else if let holds = Self.supportsPrelude(prelude) {
                // The condition does not depend on the document, so a false
                // block never enters the cascade.
                guard holds else { continue }
                parsed += parseRules(
                    body,
                    offset: bodyOffset,
                    layer: layer,
                    media: media,
                    layers: &layers,
                    origin: origin,
                    depth: depth + 1
                )
            } else if keyword == "@font-", prelude.lowercased() == "@font-face" {
                if let face = FontFaceRule(body: body, media: media) { parsed.fontFaces.append(face) }
            } else if prelude.hasPrefix("@"),
                let rule = KeyframesRule(prelude, body: body, layer: layer, media: media, origin: origin)
            {
                parsed.keyframes.append(rule)
            } else if let propertyName = Self.registeredPropertyName(in: prelude) {
                if let registration = Self.propertyRegistration(in: body) {
                    parsed.registrations.append(
                        RegisteredPropertyRule(name: propertyName, registration: registration, media: media)
                    )
                }
            } else if !prelude.hasPrefix("@") {
                let selectors = Selector.list(prelude)
                guard !selectors.isEmpty else { continue }
                appendStyleRules(
                    in: body,
                    offset: bodyOffset,
                    selectors: selectors,
                    to: &parsed.rules,
                    layer: layer,
                    media: media,
                    origin: origin,
                    depth: depth
                )
            }
        }
        return parsed
    }

    private func appendStyleRules(
        in body: String,
        offset: Int,
        selectors: [Selector],
        to rules: inout [Rule],
        layer: Layer,
        media: MediaQuery?,
        origin: Origin,
        depth: Int
    ) {
        guard stack.hasSpace else { return }
        for item in CSSComponentScanner.styleBlock(body) {
            switch item {
            case .declarations(let text):
                let declarations = Self.declarations(
                    String(text),
                    offset: offset + body[..<text.startIndex].utf8.count,
                    unsupported: unsupported
                )
                if !declarations.isEmpty {
                    rules.append(
                        Rule(
                            selectors: selectors,
                            declarations: declarations,
                            layer: layer,
                            media: media,
                            origin: origin
                        )
                    )
                }
            case .rule(let prelude, let content):
                if prelude.prefix(6).lowercased() == "@media" {
                    let query = MediaQuery(String(prelude.dropFirst(6)), preferences: preferences)
                    let combined = media.map { $0.combined(with: query) } ?? query
                    appendStyleRules(
                        in: String(content),
                        offset: offset + body[..<content.startIndex].utf8.count,
                        selectors: selectors,
                        to: &rules,
                        layer: layer,
                        media: combined,
                        origin: origin,
                        depth: depth + 1
                    )
                } else if let holds = Self.supportsPrelude(prelude) {
                    guard holds else { continue }
                    appendStyleRules(
                        in: String(content),
                        offset: offset + body[..<content.startIndex].utf8.count,
                        selectors: selectors,
                        to: &rules,
                        layer: layer,
                        media: media,
                        origin: origin,
                        depth: depth + 1
                    )
                } else if !prelude.hasPrefix("@") {
                    let children = Selector.nestedList(prelude, parents: selectors)
                    guard !children.isEmpty else { continue }
                    appendStyleRules(
                        in: String(content),
                        offset: offset + body[..<content.startIndex].utf8.count,
                        selectors: children,
                        to: &rules,
                        layer: layer,
                        media: media,
                        origin: origin,
                        depth: depth + 1
                    )
                }
            }
        }
    }

    /// Evaluates an `@supports` prelude, or returns nil for any other at-rule.
    /// An invalid condition is false, which ignores the rule.
    private static func supportsPrelude(_ prelude: String) -> Bool? {
        let name = "@supports"
        guard prelude.prefix(name.count).lowercased() == name else { return nil }
        let condition = prelude.dropFirst(name.count)
        guard let first = condition.first, isCSSWhitespace(first) || first == "(" else { return nil }
        return StyleSheet.supportsCondition(String(condition)) ?? false
    }

    private static func registeredPropertyName(in prelude: String) -> String? {
        let text = prelude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            text.count > 9,
            text.prefix(9).lowercased() == "@property",
            text[text.index(text.startIndex, offsetBy: 9)].isWhitespace
        else { return nil }
        let name = text.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSupportedProperty(name), name.hasPrefix("--") else { return nil }
        return name
    }

    private static func propertyRegistration(in body: String) -> PropertyRegistration? {
        var syntax: String?
        var inherits: Bool?
        var initialValue: String?
        for (name, value) in cssDescriptors(in: body) {
            switch name {
            case "syntax":
                syntax = String(value)
            case "inherits":
                switch value.lowercased() {
                case "true": inherits = true
                case "false": inherits = false
                default: return nil
                }
            case "initial-value":
                initialValue = String(value)
            default:
                continue
            }
        }
        guard let syntax, let inherits else { return nil }
        return PropertyRegistration(syntax: syntax, inherits: inherits, initialValue: initialValue)
    }

    static func declarations(_ text: String) -> [Declaration] {
        declarations(text, offset: 0, unsupported: nil)
    }

    private static func declarations(_ text: String, offset: Int, unsupported: ((String, Int) -> Void)?)
        -> [Declaration]
    {
        var output: [Declaration] = []
        forEachDeclaration(in: text, offset: offset, unsupported: unsupported) { declaration in
            output += expand(
                name: declaration.name,
                value: declaration.value,
                important: declaration.important
            )
        }
        return output
    }

    static func declarationRule(prelude: String, body: String, depth: Int = 0) -> CSSRule? {
        guard NativeStackLimit().hasSpace else { return nil }
        let kind: CSSRule.Kind
        let selector: String
        if prelude.hasPrefix("@") {
            let name = prelude.prefix { $0.isLetter || $0 == "-" || $0 == "@" }.lowercased()
            if depth > 0 && !["@media", "@supports", "@layer"].contains(name) { return nil }
            switch name {
            case "@font-face" where name == prelude.lowercased(): kind = .fontFace
            case "@page": kind = .page
            case "@media":
                var rule = CSSRule(kind: .media, selectorText: "", style: nil)
                rule.mediaQueries = CSSRule.parseMediaQueries(String(prelude.dropFirst(name.count)))
                // A group inside a style rule may also contain bare declarations.
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth) }
                return rule
            case "@supports": kind = .supports
            case "@layer": kind = .other
            case "@property"
            where registeredPropertyName(in: prelude) != nil && propertyRegistration(in: body) != nil:
                kind = .other
            case "@keyframes", "@-webkit-keyframes":
                guard let kfName = KeyframesRule.name(in: prelude) else { return nil }
                let kfRule = CSSKeyframesRule(name: kfName, body: body)
                var rule = CSSRule(
                    kind: .keyframes,
                    selectorText: kfName,
                    style: nil,
                    children: kfRule.cssRules.map {
                        CSSRule(kind: .keyframe, selectorText: $0.keyText, style: $0.style)
                    }
                )
                rule.keyframesRule = kfRule
                return rule
            default: return nil
            }
            if kind != .fontFace && kind != .page {
                return CSSRule(kind: kind, selectorText: prelude + " {" + body + "}", style: nil)
            }
            selector = prelude
        } else {
            let serialized =
                depth == 0 ? ElementSelector.serialized(prelude) : ElementSelector.serializedNested(prelude)
            guard let serialized else { return nil }
            var rule = CSSRule(kind: .style, selectorText: serialized, style: nil)
            parseStyleBlock(body, into: &rule, depth: depth + 1)
            return rule
        }
        return CSSRule(
            kind: kind,
            selectorText: selector,
            style: StyleSheet.inlineStyle(body, in: kind)
        )
    }

    private static func parseStyleBlock(_ body: String, into rule: inout CSSRule, depth: Int) {
        var leading: [CSSSpecifiedDeclaration] = []
        for item in CSSComponentScanner.styleBlock(body) {
            switch item {
            case .declarations(let text):
                let declarations = specifiedDeclarations(String(text))
                if rule.kind == .style && rule.children.isEmpty {
                    leading.append(contentsOf: declarations)
                } else if !declarations.isEmpty {
                    rule.children.append(
                        CSSRule(
                            kind: .nestedDeclarations,
                            selectorText: "",
                            style: CSSStyleDeclaration(declarations)
                        )
                    )
                }
            case .rule(let child, let content):
                if let nested = declarationRule(prelude: child, body: String(content), depth: depth) {
                    rule.children.append(nested)
                }
            }
        }
        if rule.kind == .style { rule.style = CSSStyleDeclaration(leading) }
    }

    static func specifiedDeclarations(_ text: String) -> [CSSSpecifiedDeclaration] {
        var output: [CSSSpecifiedDeclaration] = []
        forEachDeclaration(in: text, serialize: true) { output.append($0) }
        return output
    }

    /// Both CSSOM and the cascade consume the same declarations. Only the
    /// cascade expands shorthand values into the properties used for layout.
    private static func forEachDeclaration(
        in text: String,
        serialize: Bool = false,
        offset: Int = 0,
        unsupported: ((String, Int) -> Void)? = nil,
        _ visit: (CSSSpecifiedDeclaration) -> Void
    ) {
        for slice in CSSComponentScanner.declarationItems(in: text) {
            let item = String(slice)
            guard let colon = firstTopLevelColon(item) else { continue }
            let rawName = CSSComponentScanner.strippingComments(String(item[..<colon]))
                .trimmingCharacters(in: .cssWhitespace)
            guard let unescaped = cssUnescapeIdentifier(rawName) else { continue }
            let custom = unescaped.hasPrefix("--")
            let name = canonicalCSSProperty(unescaped)
            guard isSupportedProperty(name) else {
                unsupported?(name, offset + text[..<slice.startIndex].utf8.count)
                continue
            }
            let raw = String(item[item.index(after: colon)...])
            let rawValue = (custom ? raw : CSSComponentScanner.strippingComments(raw))
                .trimmingCharacters(in: .cssWhitespace)
            guard let value = CSSComponentScanner.declarationValue(rawValue, custom: custom),
                !rejectsNonzeroUnitlessLength(property: name, value: value.text)
            else { continue }
            // The cascade expands shorthands in the visitor. Only specified
            // values need a separate validation pass here.
            guard
                let normalized = custom
                    ? value.text
                    : normalizedValue(
                        value.text,
                        for: name,
                        validateShorthand: serialize
                    )
            else { continue }
            visit(
                CSSSpecifiedDeclaration(
                    name: name,
                    value: serialize ? normalized : value.text,
                    important: value.important
                )
            )
        }
    }

    static func normalizedValue(_ value: String, for name: String, validateShorthand: Bool = true) -> String?
    {
        guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return nil }
        guard validateShorthand, name == "white-space" || name == "animation" || name == "transition",
            !CSSPropertyValue.cssWideKeywords.contains(normalized)
        else {
            return normalized
        }
        guard !expand(name: name, value: normalized, important: false).isEmpty else { return nil }
        return normalized
    }

}

private let supportedPropertyNames = Set(CSSProperty.allCases.map(\.rawValue))

func isSupportedProperty(_ name: String) -> Bool {
    if name.hasPrefix("--") {
        return name.count > 2
            && name.unicodeScalars.allSatisfy {
                !Character(String($0)).isWhitespace && $0.value >= 0x20
                    && ![0x22, 0x27, 0x28, 0x29, 0x3B, 0x5B, 0x5D, 0x7B, 0x7D]
                        .contains($0.value)
            }
    }
    return supportedPropertyNames.contains(name)
}

private let widthLikeProperties: Set<String> = [
    "width", "height", "min-width", "max-width", "min-height", "max-height",
    "top", "right", "bottom", "left", "inline-size", "block-size",
    "min-inline-size", "max-inline-size", "min-block-size", "max-block-size",
]

func rejectsNonzeroUnitlessLength(property: String, value: String) -> Bool {
    guard widthLikeProperties.contains(property) else { return false }
    guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return number != 0
}

func cssDescriptors(in body: String) -> [(name: String, value: String)] {
    CSSComponentScanner.declarationItems(in: body).compactMap { slice in
        let item = String(slice)
        guard let colon = firstTopLevelColon(item) else { return nil }
        let name = canonicalCSSProperty(
            CSSComponentScanner.strippingComments(String(item[..<colon])).trimmingCharacters(
                in: .cssWhitespace
            )
        )
        let raw = String(item[item.index(after: colon)...])
        let value = (name == "unicode-range" ? raw : CSSComponentScanner.strippingComments(raw))
            .trimmingCharacters(in: .cssWhitespace)
        return (name, value)
    }
}

func firstTopLevelColon(_ text: String) -> String.Index? {
    CSSComponentScanner.firstTopLevelColon(in: text)
}
func matchingBrace(in source: String, from open: String.Index) -> String.Index? {
    matching(in: source, from: open, open: "{", close: "}")
}
func matchingParen(in source: String, from open: String.Index) -> String.Index? {
    matching(in: source, from: open, open: "(", close: ")")
}
private func matching(
    in source: String,
    from open: String.Index,
    open openCharacter: Character,
    close closeCharacter: Character
) -> String.Index? {
    CSSComponentScanner.matching(in: source, from: open, open: openCharacter, close: closeCharacter)
}

private func nextBlockBoundary(in source: String, from start: String.Index) -> String.Index? {
    var index = start
    while let boundary = CSSComponentScanner.ruleBoundary(in: source, from: index) {
        if source[boundary] == "{" { return boundary }
        index = source.index(after: boundary)
    }
    return nil
}
