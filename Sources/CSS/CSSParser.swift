import DOM
import Foundation
import Platform

final class CSSParser {
    enum Purpose { case cascade, cssOM }
    var unsupported: ((String, Int) -> Void)?
    let purpose: Purpose
    let input: String
    let viewportWidth: Double
    var preferences = MediaPreferences()
    private let stack = NativeStackLimit()
    private(set) var usesDisplayMode = false

    init(_ input: String, viewportWidth: Double, purpose: Purpose = .cascade) {
        self.purpose = purpose
        self.input = CSSInput.preprocess(input)
        self.viewportWidth = viewportWidth
    }

    func parse(origin: Origin = .author) -> ParsedStyleSheet {
        var layers = LayerRegistry()
        return parse(origin: origin, layers: &layers)
    }

    private struct RuleFrame {
        let source: Substring
        var index: String.Index
        let offset: Int
        let layer: Layer
        let media: MediaQuery?
        let containers: [ContainerQuery]
        let scopes: [ScopeCondition]
        let depth: Int
        var isStartingStyle: Bool = false
    }

    /// Imported rules precede the sheet's own. The parser ignores the statements.
    func parse(
        origin: Origin = .author,
        layers: inout LayerRegistry,
        media: String = "",
        imports: (sequence: ImportSequence, sheets: [ParsedAuthorStyleSheet])? = nil,
        implicitScopeRoot: ObjectIdentifier? = nil,
        namespaces initialNamespaces: NamespaceMap = NamespaceMap()
    ) -> ParsedStyleSheet {
        var parsed = ParsedStyleSheet()
        let media = mediaQuery(media)
        if let imports {
            compose(imports.sequence, sheets: imports.sheets, media: media, layers: &layers, into: &parsed)
        }
        var namespaces = initialNamespaces
        parseRules(
            input[...],
            layer: .unlayered,
            media: media,
            containers: [],
            scopes: [],
            layers: &layers,
            namespaces: &namespaces,
            implicitScopeRoot: implicitScopeRoot,
            origin: origin,
            depth: 0,
            into: &parsed
        )
        return parsed
    }

    private func mediaQuery(_ list: String) -> MediaQuery? {
        let text = CSSComponentScanner.strippingComments(list).trimmingCSSWhitespace()
        guard !text.isEmpty, text.asciiLowercased != "all" else { return nil }
        let query = MediaQuery(text, preferences: preferences)
        usesDisplayMode = usesDisplayMode || query.usesDisplayMode
        return query
    }

    /// Replays the layers and sheets of an import sequence in the owner's layer order.
    private func compose(
        _ sequence: ImportSequence,
        sheets: [ParsedAuthorStyleSheet],
        media: MediaQuery?,
        layers: inout LayerRegistry,
        into parsed: inout ParsedStyleSheet
    ) {
        var opened: [Layer] = []
        var queries: [String: MediaQuery?] = [:]
        for step in sequence.steps {
            switch step {
            case .layer(let name, let parent):
                let outer = parent.map { opened[$0] } ?? .unlayered
                opened.append(layers.resolve(name, in: outer, media: media) ?? outer)
            case .sheet(let index, let layer, let conditions):
                let sheet = sheets[index]
                usesDisplayMode = usesDisplayMode || sheet.usesDisplayMode
                parsed += sheet.imported(
                    as: index,
                    into: layer.map { opened[$0] } ?? .unlayered,
                    media: conditions.reduce(media) { outer, condition in
                        let query = queries[condition] ?? mediaQuery(condition)
                        queries[condition] = .some(query)
                        return MediaQuery.combining(outer, query)
                    },
                    layers: &layers
                )
            }
        }
    }

    static func topLevelPrelude(_ source: Substring) -> String {
        CSSComponentScanner.rulePrelude(source) { text in
            var prelude = text
            while prelude.hasPrefix("<!--") || prelude.hasPrefix("-->") {
                prelude = prelude.dropFirst(prelude.hasPrefix("<!--") ? 4 : 3).trimmingCSSWhitespace()
            }
            return prelude
        }
    }

    /// The names of an `@layer` statement, or nil if any of them is invalid.
    static func layerNames(_ list: String) -> [String]? {
        let names = splitTopLevel(list, separator: ",")
        guard !names.isEmpty, !list.hasSuffix(","),
            names.allSatisfy({ !$0.isEmpty && LayerRegistry.validName($0) })
        else { return nil }
        return names
    }

    private func parseRules(
        _ source: Substring,
        offset: Int = 0,
        layer: Layer,
        media: MediaQuery?,
        containers: [ContainerQuery],
        scopes: [ScopeCondition],
        layers: inout LayerRegistry,
        namespaces: inout NamespaceMap,
        implicitScopeRoot: ObjectIdentifier?,
        origin: Origin,
        depth: Int,
        into parsed: inout ParsedStyleSheet
    ) {
        guard stack.hasSpace else { return }
        var acceptsNamespaces = depth == 0
        var seenNamespace = false
        var frames = [
            RuleFrame(
                source: source,
                index: source.startIndex,
                offset: offset,
                layer: layer,
                media: media,
                containers: containers,
                scopes: scopes,
                depth: depth
            )
        ]
        while let frame = frames.last {
            let source = frame.source
            guard let boundary = CSSComponentScanner.ruleBoundary(in: source, from: frame.index) else {
                frames.removeLast()
                continue
            }
            let text = source[frame.index..<boundary]
            let prelude =
                frame.depth == 0
                ? Self.topLevelPrelude(text)
                : CSSComponentScanner.rulePrelude(text)
            var nextIndex = source.index(after: boundary)
            let isAtRule = prelude.utf8.first == 0x40
            let keyword = isAtRule ? String(prelude.prefix(6)).asciiLowercased : ""
            let suffix = isAtRule ? prelude.dropFirst(6) : prelude[...]
            let isLayer =
                isAtRule && keyword == "@layer" && (suffix.isEmpty || suffix.first?.isWhitespace == true)
            let isImport =
                isAtRule && prelude.count >= 7 && String(prelude.prefix(7)).asciiLowercased == "@import"
            let isCharset =
                isAtRule && prelude.count >= 8 && String(prelude.prefix(8)).asciiLowercased == "@charset"
            let isNamespace =
                isAtRule && prelude.count >= 10
                && String(prelude.prefix(10)).asciiLowercased == "@namespace"
                && (prelude.count == 10
                    || isCSSWhitespace(prelude[prelude.index(prelude.startIndex, offsetBy: 10)]))
            if source.utf8[boundary] == 0x3B {
                // Statements and blocks establish order at their first appearance.
                if isNamespace {
                    if frame.depth == 0, acceptsNamespaces, let rule = CSSNamespaceRuleValue.parse(prelude) {
                        seenNamespace = true
                        namespaces.register(rule)
                        if purpose == .cssOM {
                            parsed.styleRules.append(CSSRule(rule))
                        }
                    }
                } else if isLayer {
                    if let names = Self.layerNames(String(suffix)) {
                        if frame.depth == 0 && seenNamespace { acceptsNamespaces = false }
                        if purpose == .cssOM {
                            var statement = CSSRule(kind: .layerStatement, selectorText: "", style: nil)
                            statement.layerNames = names
                            parsed.styleRules.append(statement)
                        } else {
                            for name in names {
                                _ = layers.resolve(name, in: frame.layer, media: frame.media)
                            }
                        }
                    }
                } else if isImport || isCharset {
                    // Valid prelude at-rules before @namespace (imports are handled separately).
                } else if !isAtRule {
                    if frame.depth == 0 { acceptsNamespaces = false }
                    if let open = nextBlockBoundary(in: source, from: nextIndex),
                        let close = CSSComponentScanner.matching(
                            in: source,
                            from: open,
                            open: 0x7B,
                            close: 0x7D
                        )
                    {
                        nextIndex = source.index(after: close)
                    } else {
                        frames.removeLast()
                        continue
                    }
                }
                frames[frames.count - 1].index = nextIndex
                continue
            }
            let close =
                CSSComponentScanner.matching(in: source, from: boundary, open: 0x7B, close: 0x7D)
                ?? source.endIndex
            let bodyOffset = frame.offset + source.utf8.distance(from: source.startIndex, to: nextIndex)
            let body = source[nextIndex..<close]
            frames[frames.count - 1].index = close == source.endIndex ? close : source.index(after: close)
            // The qualified-rule algorithm discards a dashed identifier
            // followed by a colon to avoid interpreting a custom property as a rule.
            if Selector.startsWithCustomProperty(prelude) { continue }
            if frame.depth == 0 { acceptsNamespaces = false }
            if purpose == .cssOM {
                parseCSSOMRule(
                    prelude: prelude,
                    body: body,
                    layer: frame.layer,
                    layers: &layers,
                    namespaces: namespaces,
                    inScope: !frame.scopes.isEmpty,
                    origin: origin,
                    depth: frame.depth,
                    into: &parsed
                )
                continue
            }
            if isAtRule {
                if keyword == "@media" {
                    let query = MediaQuery(String(suffix), preferences: preferences)
                    usesDisplayMode = usesDisplayMode || query.usesDisplayMode
                    let combined = frame.media.map { $0.combined(with: query) } ?? query
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: frame.layer,
                            media: combined,
                            containers: frame.containers,
                            scopes: frame.scopes,
                            depth: frame.depth + 1,
                            isStartingStyle: frame.isStartingStyle
                        )
                    )
                } else if let query = Self.containerPrelude(prelude) {
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: frame.layer,
                            media: frame.media,
                            containers: frame.containers + [query],
                            scopes: frame.scopes,
                            depth: frame.depth + 1,
                            isStartingStyle: frame.isStartingStyle
                        )
                    )
                } else if isLayer {
                    let name = suffix.trimmingASCIIWhitespace()
                    guard let child = layers.resolve(name, in: frame.layer, media: frame.media) else {
                        continue
                    }
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: child,
                            media: frame.media,
                            containers: frame.containers,
                            scopes: frame.scopes,
                            depth: frame.depth + 1,
                            isStartingStyle: frame.isStartingStyle
                        )
                    )
                } else if let holds = Self.supportsPrelude(prelude) {
                    // The condition does not depend on the document, so a false
                    // block never enters the cascade.
                    guard holds else { continue }
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: frame.layer,
                            media: frame.media,
                            containers: frame.containers,
                            scopes: frame.scopes,
                            depth: frame.depth + 1,
                            isStartingStyle: frame.isStartingStyle
                        )
                    )
                } else if let scope = Self.scopeCondition(
                    in: prelude,
                    namespaces: namespaces,
                    implicitRoot: implicitScopeRoot
                ) {
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: frame.layer,
                            media: frame.media,
                            containers: frame.containers,
                            scopes: frame.scopes + [scope],
                            depth: frame.depth + 1,
                            isStartingStyle: frame.isStartingStyle
                        )
                    )
                } else if prelude.asciiLowercased == "@starting-style" {
                    frames.append(
                        RuleFrame(
                            source: body,
                            index: body.startIndex,
                            offset: bodyOffset,
                            layer: frame.layer,
                            media: frame.media,
                            containers: frame.containers,
                            scopes: frame.scopes,
                            depth: frame.depth + 1,
                            isStartingStyle: true
                        )
                    )
                } else {
                    parseLeafAtRule(
                        prelude: prelude,
                        keyword: keyword,
                        body: body,
                        layer: frame.layer,
                        media: frame.media,
                        origin: origin,
                        into: &parsed
                    )
                }
            } else {
                let selectors =
                    frame.scopes.isEmpty
                    ? Selector.list(prelude, namespaces: namespaces)
                    : Selector.scopedList(prelude, namespaces: namespaces)
                guard !selectors.isEmpty else { continue }
                appendStyleRules(
                    in: body,
                    offset: bodyOffset,
                    selectors: selectors,
                    to: &parsed.rules,
                    layer: frame.layer,
                    media: frame.media,
                    containers: frame.containers,
                    scopes: frame.scopes,
                    layers: &layers,
                    namespaces: namespaces,
                    implicitScopeRoot: implicitScopeRoot,
                    origin: origin,
                    depth: frame.depth,
                    isStartingStyle: frame.isStartingStyle
                )
            }
        }
    }

    private func parseCSSOMRule(
        prelude: String,
        body: Substring,
        layer: Layer,
        layers: inout LayerRegistry,
        namespaces: NamespaceMap,
        inScope: Bool,
        origin: Origin,
        depth: Int,
        into parsed: inout ParsedStyleSheet
    ) {
        guard
            var rule = Self.declarationRule(
                prelude: prelude,
                body: String(body),
                namespaces: namespaces,
                inScope: inScope
            )
        else { return }
        if rule.kind.isGroup {
            var nested = ParsedStyleSheet()
            var nestedNamespaces = namespaces
            let childScopes: [ScopeCondition] =
                rule.kind == .scope || inScope
                ? [ScopeCondition(start: nil, end: nil, implicitRoot: nil)] : []
            parseRules(
                body,
                layer: layer,
                media: nil,
                containers: [],
                scopes: childScopes,
                layers: &layers,
                namespaces: &nestedNamespaces,
                implicitScopeRoot: nil,
                origin: origin,
                depth: depth + 1,
                into: &nested
            )
            rule.children = nested.styleRules
        }
        parsed.styleRules.append(rule)
    }

    private func parseLeafAtRule(
        prelude: String,
        keyword: String,
        body: Substring,
        layer: Layer,
        media: MediaQuery?,
        origin: Origin,
        into parsed: inout ParsedStyleSheet
    ) {
        if keyword == "@font-", prelude.asciiLowercased == "@font-face" {
            if let face = FontFaceRule(body: String(body), media: media) {
                parsed.fontFaces.append(face)
            }
        } else if keyword == "@font-",
            prelude.count > "@font-feature-values".count,
            let value = CSSFontFeatureValuesRuleValue.parse(prelude: prelude, body: String(body))
        {
            parsed.fontFeatureValues.append(FontFeatureValuesRule(value: value, media: media))
        } else if keyword == "@count",
            let rule = CounterStyleRule.parse(prelude: prelude, body: body, media: media)
        {
            parsed.counterStyles.append(rule)
        } else if keyword == "@posit",
            let rule = PositionTryRule.parse(prelude: prelude, body: body, media: media)
        {
            parsed.positionTries.append(rule)
        } else if let rule = KeyframesRule(
            prelude,
            body: String(body),
            layer: layer,
            media: media,
            origin: origin
        ) {
            parsed.keyframes.append(rule)
        } else if let propertyName = Self.registeredPropertyName(in: prelude) {
            if let registration = Self.propertyRegistration(in: body) {
                parsed.registrations.append(
                    RegisteredPropertyRule(
                        name: propertyName,
                        registration: registration,
                        media: media
                    )
                )
            }
        }
    }

    private func appendStyleRules(
        in body: Substring,
        offset: Int,
        selectors: [Selector],
        to rules: inout [Rule],
        layer: Layer,
        media: MediaQuery?,
        containers: [ContainerQuery],
        scopes: [ScopeCondition],
        layers: inout LayerRegistry,
        namespaces: NamespaceMap,
        implicitScopeRoot: ObjectIdentifier?,
        origin: Origin,
        depth: Int,
        isStartingStyle: Bool = false
    ) {
        guard stack.hasSpace else { return }
        for item in CSSComponentScanner.styleBlock(body) {
            switch item {
            case .declarations(let text):
                let declarations = Self.declarations(
                    text,
                    offset: offset + body.utf8.distance(from: body.startIndex, to: text.startIndex),
                    unsupported: unsupported
                )
                if !declarations.isEmpty {
                    rules.append(
                        Rule(
                            selectors: selectors,
                            declarations: declarations,
                            layer: layer,
                            media: media,
                            containers: containers,
                            scopes: scopes,
                            origin: origin,
                            isStartingStyle: isStartingStyle
                        )
                    )
                }
            case .rule(let prelude, let content):
                if prelude.utf8.first == 0x40 {
                    let keyword = String(prelude.prefix(6)).asciiLowercased
                    let suffix = prelude.dropFirst(6)
                    if keyword == "@media" {
                        let query = MediaQuery(String(suffix), preferences: preferences)
                        usesDisplayMode = usesDisplayMode || query.usesDisplayMode
                        let combined = media.map { $0.combined(with: query) } ?? query
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: layer,
                            media: combined,
                            containers: containers,
                            scopes: scopes,
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: isStartingStyle
                        )
                    } else if keyword == "@layer" && (suffix.isEmpty || suffix.first?.isWhitespace == true) {
                        let name = suffix.trimmingASCIIWhitespace()
                        guard let child = layers.resolve(name, in: layer, media: media) else { continue }
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: child,
                            media: media,
                            containers: containers,
                            scopes: scopes,
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: isStartingStyle
                        )
                    } else if let query = Self.containerPrelude(prelude) {
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: layer,
                            media: media,
                            containers: containers + [query],
                            scopes: scopes,
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: isStartingStyle
                        )
                    } else if let holds = Self.supportsPrelude(prelude) {
                        guard holds else { continue }
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: layer,
                            media: media,
                            containers: containers,
                            scopes: scopes,
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: isStartingStyle
                        )
                    } else if let scope = Self.scopeCondition(
                        in: prelude,
                        namespaces: namespaces,
                        implicitRoot: implicitScopeRoot
                    ) {
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: layer,
                            media: media,
                            containers: containers,
                            scopes: scopes + [scope],
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: isStartingStyle
                        )
                    } else if prelude.asciiLowercased == "@starting-style" {
                        appendStyleRules(
                            in: content,
                            offset: offset
                                + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                            selectors: selectors,
                            to: &rules,
                            layer: layer,
                            media: media,
                            containers: containers,
                            scopes: scopes,
                            layers: &layers,
                            namespaces: namespaces,
                            implicitScopeRoot: implicitScopeRoot,
                            origin: origin,
                            depth: depth + 1,
                            isStartingStyle: true
                        )
                    }
                } else {
                    let children = Selector.nestedList(prelude, parents: selectors, namespaces: namespaces)
                    guard !children.isEmpty else { continue }
                    appendStyleRules(
                        in: content,
                        offset: offset + body.utf8.distance(from: body.startIndex, to: content.startIndex),
                        selectors: children,
                        to: &rules,
                        layer: layer,
                        media: media,
                        containers: containers,
                        scopes: scopes,
                        layers: &layers,
                        namespaces: namespaces,
                        implicitScopeRoot: implicitScopeRoot,
                        origin: origin,
                        depth: depth + 1,
                        isStartingStyle: isStartingStyle
                    )
                }
            }
        }
    }

    /// Parses `@scope [ ( <scope-start> ) ]? [ to ( <scope-end> ) ]?` raw clauses.
    private static func scopePreludeClauses(_ prelude: String) -> (start: String?, end: String?)? {
        let name = "@scope"
        guard String(prelude.prefix(name.count)).asciiLowercased == name else { return nil }
        let afterName = prelude.dropFirst(name.count)
        if let first = afterName.first, !isCSSWhitespace(first), first != "(" { return nil }
        var rest = String(afterName).trimmingCSSWhitespace()
        var startText: String? = nil
        var endText: String? = nil
        if rest.first == "(" {
            guard let close = matchingParen(in: rest, from: rest.startIndex) else { return nil }
            startText = String(rest[rest.index(after: rest.startIndex)..<close]).trimmingCSSWhitespace()
            rest = String(rest[rest.index(after: close)...]).trimmingCSSWhitespace()
        }
        if !rest.isEmpty {
            guard rest.count >= 2, String(rest.prefix(2)).asciiLowercased == "to" else { return nil }
            let afterTo = rest.dropFirst(2)
            guard let first = afterTo.first, isCSSWhitespace(first) || first == "(" else { return nil }
            let limit = String(afterTo).trimmingCSSWhitespace()
            guard limit.first == "(",
                let close = matchingParen(in: limit, from: limit.startIndex),
                limit.index(after: close) == limit.endIndex
            else { return nil }
            endText = String(limit[limit.index(after: limit.startIndex)..<close]).trimmingCSSWhitespace()
        }
        return (startText, endText)
    }

    private static func scopeCondition(
        in prelude: String,
        namespaces: NamespaceMap,
        implicitRoot: ObjectIdentifier?
    ) -> ScopeCondition? {
        guard let clauses = scopePreludeClauses(prelude) else { return nil }
        let start = clauses.start.map { Selector.list($0, forgiving: true, namespaces: namespaces) }
        let end = clauses.end.map { Selector.scopedList($0, forgiving: true, namespaces: namespaces) }
        return ScopeCondition(start: start, end: end, implicitRoot: implicitRoot)
    }

    private static func serializedForgivingScopeList(
        _ source: String,
        namespaces: NamespaceMap,
        relative: Bool
    ) -> String {
        let trimmed = source.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return "" }
        let parts = CSSComponentScanner.splitTopLevel(
            CSSInput.preprocess(trimmed),
            separator: ",",
            keepEmptyLast: true
        )
        return parts.compactMap { component -> String? in
            let item = component.trimmingCSSWhitespace()
            guard !item.isEmpty else { return nil }
            return ElementSelector.serialized(item, namespaces: namespaces, relative: relative)
        }.joined(separator: ", ")
    }

    private static func containerPrelude(_ prelude: String) -> ContainerQuery? {
        let name = "@container"
        guard String(prelude.prefix(name.count)).asciiLowercased == name else { return nil }
        let condition = prelude.dropFirst(name.count)
        guard let first = condition.first, isCSSWhitespace(first) || first == "(" else { return nil }
        return ContainerQuery(String(condition))
    }

    /// Evaluates an `@supports` prelude, or returns nil for any other at-rule.
    /// An invalid condition is false, which ignores the rule.
    private static func supportsPrelude(_ prelude: String) -> Bool? {
        let name = "@supports"
        guard String(prelude.prefix(name.count)).asciiLowercased == name else { return nil }
        let condition = prelude.dropFirst(name.count)
        guard let first = condition.first, isCSSWhitespace(first) || first == "(" else { return nil }
        return StyleSheet.supportsCondition(String(condition)) ?? false
    }

    private static func registeredPropertyName(in prelude: String) -> String? {
        let text = prelude.trimmingASCIIWhitespace()
        guard
            text.utf8.count > 9,
            String(text.prefix(9)).asciiLowercased == "@property",
            text[text.index(text.startIndex, offsetBy: 9)].isWhitespace
        else { return nil }
        let name = text.dropFirst(9).trimmingASCIIWhitespace()
        guard isSupportedProperty(name), name.hasPrefix("--") else { return nil }
        return name
    }

    private static func propertyDescriptors(in body: Substring)
        -> (syntax: String, inherits: Bool, initialValue: String?)?
    {
        var syntax: String?
        var inherits: Bool?
        var initialValue: String?
        for (name, value) in cssDescriptors(in: body) {
            switch name {
            case "syntax":
                syntax = value
            case "inherits":
                switch value.asciiLowercased {
                case "true": inherits = true
                case "false": inherits = false
                default: return nil
                }
            case "initial-value":
                initialValue = value
            default:
                continue
            }
        }
        guard let syntax, let inherits else { return nil }
        return (syntax, inherits, initialValue)
    }

    private static func propertyRegistration(in body: Substring) -> PropertyRegistration? {
        propertyDescriptors(in: body).flatMap {
            PropertyRegistration(syntax: $0.syntax, inherits: $0.inherits, initialValue: $0.initialValue)
        }
    }

    /// The descriptors as written, for a rule whose registration is valid.
    private static func propertyDefinition(named name: String, in body: Substring) -> CSSPropertyRuleValue? {
        guard let descriptors = propertyDescriptors(in: body), propertyRegistration(in: body) != nil else {
            return nil
        }
        return CSSPropertyRuleValue(
            name: name,
            syntax: String(descriptors.syntax.dropFirst().dropLast()),
            inherits: descriptors.inherits,
            initialValue: descriptors.initialValue
        )
    }

    static func declarations(_ text: String) -> [Declaration] {
        declarations(text[...], offset: 0, unsupported: nil)
    }

    private static func declarations(_ text: Substring, offset: Int, unsupported: ((String, Int) -> Void)?)
        -> [Declaration]
    {
        var output: [Declaration] = []
        forEachDeclaration(in: text, offset: offset, unsupported: unsupported) { declaration in
            expand(
                name: declaration.name,
                value: declaration.value,
                important: declaration.important,
                checkUnitless: false,
                into: &output
            )
        }
        return output
    }

    static func declarationRule(
        prelude: String,
        body: String,
        depth: Int = 0,
        namespaces: NamespaceMap = NamespaceMap(),
        inScope: Bool = false
    ) -> CSSRule? {
        guard NativeStackLimit().hasSpace else { return nil }
        if prelude.hasPrefix("@") {
            let name = prelude.prefix { $0.isLetter || $0 == "-" || $0 == "@" }.lowercased()
            if depth > 0
                && !["@media", "@container", "@supports", "@layer", "@scope", "@starting-style"].contains(
                    name
                )
            {
                return nil
            }
            switch name {
            case "@font-face" where name == prelude.lowercased():
                return CSSRule(
                    kind: .fontFace,
                    selectorText: "",
                    style: StyleSheet.inlineStyle(body, in: .fontFace)
                )
            case "@font-feature-values":
                guard let value = CSSFontFeatureValuesRuleValue.parse(prelude: prelude, body: String(body))
                else { return nil }
                var rule = CSSRule(kind: .fontFeatureValues, selectorText: "", style: nil)
                rule.fontFeatureValuesRule = value
                return rule
            case "@counter-style":
                guard let value = CSSCounterStyleRuleValue.parse(prelude: prelude, body: String(body))
                else { return nil }
                var rule = CSSRule(kind: .counterStyle, selectorText: "", style: nil)
                rule.counterStyleRule = value
                return rule
            case "@page":
                guard let pages = CSSRule.parsePageSelectors(String(prelude.dropFirst(name.count))) else {
                    return nil
                }
                var page = CSSRule(kind: .page, selectorText: pages, style: nil)
                var declarations: [CSSSpecifiedDeclaration] = []
                for item in CSSComponentScanner.styleBlock(body) {
                    switch item {
                    case .declarations(let text):
                        declarations.append(contentsOf: specifiedDeclarations(text))
                    case .rule(let prelude, let content):
                        if let margin = pageMarginRule(prelude, body: content) {
                            page.children.append(margin)
                        }
                    }
                }
                page.style = CSSStyleDeclaration(declarations)
                return page
            case "@media":
                var rule = CSSRule(kind: .media, selectorText: "", style: nil)
                rule.mediaQueries = CSSRule.parseMediaQueries(String(prelude.dropFirst(name.count)))
                // A group inside a style rule may also contain bare declarations.
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@container":
                guard let query = ContainerQuery(String(prelude.dropFirst(name.count))) else { return nil }
                var rule = CSSRule(kind: .container, selectorText: query.preludeText, style: nil)
                rule.containerName = query.name ?? ""
                rule.containerQuery = query.queryText
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@supports":
                let condition = String(prelude.dropFirst(name.count)).trimmingCSSWhitespace()
                guard StyleSheet.supportsCondition(condition) != nil else { return nil }
                var rule = CSSRule(kind: .supports, selectorText: condition, style: nil)
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@layer":
                let layer = String(prelude.dropFirst(name.count)).trimmingCSSWhitespace()
                guard layer.isEmpty || LayerRegistry.validName(layer) else { return nil }
                var rule = CSSRule(kind: .layerBlock, selectorText: layer, style: nil)
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@scope":
                guard let clauses = scopePreludeClauses(prelude) else { return nil }
                var rule = CSSRule(kind: .scope, selectorText: "", style: nil)
                rule.scopeStart = clauses.start.map {
                    serializedForgivingScopeList($0, namespaces: namespaces, relative: false)
                }
                rule.scopeEnd = clauses.end.map {
                    serializedForgivingScopeList($0, namespaces: namespaces, relative: true)
                }
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@starting-style" where name == prelude.lowercased():
                var rule = CSSRule(kind: .startingStyle, selectorText: "", style: nil)
                if depth > 0 { parseStyleBlock(body, into: &rule, depth: depth, namespaces: namespaces) }
                return rule
            case "@position-try":
                let rest = prelude.dropFirst(name.count)
                guard rest.first?.isWhitespace == true else { return nil }
                let tryName = String(rest.trimmingCSSWhitespace())
                guard CSSAnchorName.isDashedIdent(tryName) else { return nil }
                return CSSRule(
                    kind: .positionTry,
                    selectorText: tryName,
                    style: StyleSheet.inlineStyle(body, in: .positionTry)
                )
            case "@property":
                guard let property = registeredPropertyName(in: prelude),
                    let definition = propertyDefinition(named: property, in: body[...])
                else { return nil }
                var rule = CSSRule(kind: .property, selectorText: "", style: nil)
                rule.propertyRule = definition
                return rule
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
        }
        let serialized =
            depth == 0
            ? ElementSelector.serialized(prelude, namespaces: namespaces, relative: inScope)
            : ElementSelector.serializedNested(prelude, namespaces: namespaces)
        guard let serialized else { return nil }
        var rule = CSSRule(kind: .style, selectorText: serialized, style: nil)
        parseStyleBlock(body, into: &rule, depth: depth + 1, namespaces: namespaces)
        return rule
    }

    /// CSS Paged Media §5. The only rules allowed inside @page are the sixteen margin boxes.
    static func pageMarginRule(_ prelude: String, body: Substring) -> CSSRule? {
        guard prelude.first == "@", let name = cssIdentifier(String(prelude.dropFirst()))?.asciiLowercased
        else {
            return nil
        }
        switch name {
        case "top-left-corner", "top-left", "top-center", "top-right", "top-right-corner",
            "bottom-left-corner", "bottom-left", "bottom-center", "bottom-right", "bottom-right-corner",
            "left-top", "left-middle", "left-bottom", "right-top", "right-middle", "right-bottom":
            return CSSRule(
                kind: .margin,
                selectorText: name,
                style: CSSStyleDeclaration(specifiedDeclarations(body))
            )
        default: return nil
        }
    }

    private static func parseStyleBlock(
        _ body: String,
        into rule: inout CSSRule,
        depth: Int,
        namespaces: NamespaceMap = NamespaceMap()
    ) {
        var leading: [CSSSpecifiedDeclaration] = []
        for item in CSSComponentScanner.styleBlock(body) {
            switch item {
            case .declarations(let text):
                let declarations = specifiedDeclarations(text)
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
                if let nested = declarationRule(
                    prelude: child,
                    body: String(content),
                    depth: depth,
                    namespaces: namespaces,
                    inScope: rule.kind == .scope
                ) {
                    rule.children.append(nested)
                }
            }
        }
        if rule.kind == .style { rule.style = CSSStyleDeclaration(leading) }
    }

    static func specifiedDeclarations(_ text: String) -> [CSSSpecifiedDeclaration] {
        specifiedDeclarations(text[...])
    }

    static func specifiedDeclarations(_ text: Substring) -> [CSSSpecifiedDeclaration] {
        var output: [CSSSpecifiedDeclaration] = []
        forEachDeclaration(in: text, serialize: true) { output.append($0) }
        return output
    }

    /// Both CSSOM and the cascade consume the same declarations. Only the
    /// cascade expands shorthand values into the properties used for layout.
    private static func forEachDeclaration(
        in text: Substring,
        serialize: Bool = false,
        offset: Int = 0,
        unsupported: ((String, Int) -> Void)? = nil,
        _ visit: (CSSSpecifiedDeclaration) -> Void
    ) {
        for slice in CSSComponentScanner.declarationItems(in: text) {
            guard let colon = CSSComponentScanner.firstTopLevelColon(in: slice) else { continue }
            let rawName = CSSComponentScanner.strippingComments(slice[..<colon])
                .trimmingASCIIWhitespaceSlice()
            guard let unescaped = cssUnescapeIdentifier(rawName) else { continue }
            let custom = unescaped.hasPrefix("--")
            let name = canonicalCSSProperty(unescaped)
            guard isSupportedProperty(name) else {
                unsupported?(name, offset + text.utf8.distance(from: text.startIndex, to: slice.startIndex))
                continue
            }
            let raw = slice[slice.index(after: colon)...]
            let rawValue = (custom ? raw : CSSComponentScanner.strippingComments(raw))
                .trimmingASCIIWhitespaceSlice()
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
        guard validateShorthand else { return normalized }
        if CSSStyleDeclaration.isExpandedShorthand(name) {
            if CSSPropertyValue.cssWideKeywords.contains(normalized)
                || containsSubstitutionFunction(normalized)
            {
                return normalized
            }
            guard
                let expanded = CSSStyleDeclaration.expandShorthand(
                    name: name,
                    value: normalized,
                    important: false
                ),
                !expanded.isEmpty
            else { return nil }
            let declaration = CSSStyleDeclaration(expanded)
            let serialized = declaration.value(for: name)
            return serialized.isEmpty ? normalized : serialized
        }
        guard validatedShorthands.contains(name), !CSSPropertyValue.cssWideKeywords.contains(normalized)
        else {
            return normalized
        }
        guard !expand(name: name, value: normalized, important: false).isEmpty else { return nil }
        return normalized
    }

}

/// The shorthands whose expansion rejects every invalid value.
private let validatedShorthands: Set<String> = [
    "white-space", "animation", "transition", "grid", "grid-template", "place-content", "place-items",
    "place-self", "list-style", "-webkit-text-stroke",
]

private let supportedPropertyNames = Set(CSSProperty.allCases.map(\.rawValue))

func isSupportedProperty(_ name: String) -> Bool {
    if name.hasPrefix("--") {
        guard name.utf8.count > 2 else { return false }
        var hasNonASCII = false
        for byte in name.utf8 {
            if byte >= 0x80 {
                hasNonASCII = true
                continue
            }
            if byte <= 0x20 { return false }
            switch byte {
            case 0x22, 0x27, 0x28, 0x29, 0x3B, 0x5B, 0x5D, 0x7B, 0x7D: return false
            default: break
            }
        }
        if hasNonASCII {
            return name.unicodeScalars.allSatisfy { $0.value < 0x80 || !$0.properties.isWhitespace }
        }
        return true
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
    guard let number = Double(value.trimmingASCIIWhitespaceSlice()) else { return false }
    return number != 0
}

func cssDescriptors(in body: String) -> [(name: String, value: String)] {
    cssDescriptors(in: body[...])
}

func cssDescriptors(in body: Substring) -> [(name: String, value: String)] {
    CSSComponentScanner.declarationItems(in: body).compactMap { slice in
        guard let colon = CSSComponentScanner.firstTopLevelColon(in: slice) else { return nil }
        let name = canonicalCSSProperty(
            CSSComponentScanner.strippingComments(slice[..<colon]).trimmingASCIIWhitespace()
        )
        let raw = slice[slice.index(after: colon)...]
        let value = (name == "unicode-range" ? raw : CSSComponentScanner.strippingComments(raw))
            .trimmingASCIIWhitespace()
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

func nextBlockBoundary(in source: Substring, from start: String.Index) -> String.Index? {
    var index = start
    while let boundary = CSSComponentScanner.ruleBoundary(in: source, from: index) {
        if source.utf8[boundary] == 0x7B { return boundary }
        index = source.index(after: boundary)
    }
    return nil
}
