import DOM
import Foundation
import Platform

/// A deliberately small, deterministic CSS cascade for the browser's first rendering milestone.
/// Values are preserved as CSS text because parsing every CSS value belongs to the layout and paint layers.
public struct StyleSheet: Sendable {
    private let rulesByKey: [String: [SelectorRule]]
    package let fontFaces: [FontFaceRule]
    private let registrationRules: [RegisteredPropertyRule]
    private var registeredProperties: [String: PropertyRegistration]
    package private(set) var userActions: UserActionState = []
    private var generatedElements = Set<String>()
    private var viewportWidth: Double
    private var shadowSheets: [ObjectIdentifier: StyleSheet] = [:]

    package func withShadowSheets(_ sheets: [ObjectIdentifier: StyleSheet]) -> StyleSheet {
        var result = self
        result.shadowSheets = sheets
        for sheet in sheets.values { result.userActions.formUnion(sheet.userActions) }
        return result
    }

    /// Media queries remain attached to the parsed rules and are evaluated when
    /// computing style, so changing the viewport never reparses the stylesheet.
    public func resized(to width: Double) -> StyleSheet {
        var updated = self
        updated.viewportWidth = width
        updated.shadowSheets = shadowSheets.mapValues { $0.resized(to: width) }
        updated.registeredProperties = Self.activeRegistrations(updated.registrationRules, at: width)
        return updated
    }

    /// Crossing a media boundary may add or remove boxes, including currently
    /// hidden elements. Between boundaries reflow can reuse the cascaded styles.
    public func mediaChanges(at width: Double) -> Bool {
        guard width != viewportWidth else { return false }
        if shadowSheets.values.contains(where: { $0.mediaChanges(at: width) }) { return true }
        if registeredProperties != Self.activeRegistrations(registrationRules, at: width) { return true }
        return rulesByKey.values.contains { rules in
            rules.contains { rule in
                guard let media = rule.media else { return false }
                return media.matches(viewportWidth) != media.matches(width)
            }
        }
    }

    public init(_ css: String, viewportWidth: Double) {
        self.viewportWidth = viewportWidth
        let parsed = CSSParser(css, viewportWidth: viewportWidth).parse()
        fontFaces = parsed.fontFaces
        registrationRules = parsed.registrations
        registeredProperties = Self.activeRegistrations(parsed.registrations, at: viewportWidth)
        rulesByKey = Self.index(parsed.rules, actions: &userActions, generated: &generatedElements)
    }

    /// Builds a sheet with an explicit user-agent origin. User-agent normal rules
    /// have lower cascade priority than author rules, so author `color: inherit`
    /// correctly replaces a default link color.
    public init(author css: String, userAgent userAgentCSS: String, viewportWidth: Double) {
        self.init(authorSources: [css], userAgent: userAgentCSS, viewportWidth: viewportWidth)
    }

    package init(
        authorSheets: [ParsedAuthorStyleSheet],
        userAgent userAgentCSS: String,
        viewportWidth: Double
    ) {
        var author = ParsedStyleSheet()
        var layers = LayerRegistry()
        for sheet in authorSheets { author += sheet.resolved(in: &layers) }
        self.init(author: author, userAgent: userAgentCSS, viewportWidth: viewportWidth)
    }

    package init(authorSources: [String], userAgent userAgentCSS: String, viewportWidth: Double) {
        self.init(
            author: Self.parseAuthorSources(authorSources, viewportWidth: viewportWidth),
            userAgent: userAgentCSS,
            viewportWidth: viewportWidth
        )
    }

    private init(author: ParsedStyleSheet, userAgent userAgentCSS: String, viewportWidth: Double) {
        self.viewportWidth = viewportWidth
        let ua = CSSParser(userAgentCSS, viewportWidth: viewportWidth).parse(origin: .userAgent)
        fontFaces = ua.fontFaces + author.fontFaces
        registrationRules = ua.registrations + author.registrations
        registeredProperties = Self.activeRegistrations(registrationRules, at: viewportWidth)
        rulesByKey = Self.index(ua.rules + author.rules, actions: &userActions, generated: &generatedElements)
    }

    package static func parseAuthorSheet(
        _ css: String,
        viewportWidth: Double,
        unsupported: ((String, Int, Int) -> Void)? = nil
    ) -> ParsedAuthorStyleSheet {
        var parser = CSSParser(css, viewportWidth: viewportWidth)
        if let unsupported {
            // Walk the normalized input once, up to the last reported property.
            let source = parser.input
            var cursor = source.startIndex
            var line = 1
            var column = 1
            parser.unsupported = { name, offset in
                let end = source.utf8.index(source.startIndex, offsetBy: offset)
                for scalar in source.unicodeScalars[cursor..<end] {
                    if scalar == "\n" {
                        line += 1
                        column = 1
                    } else {
                        column += scalar.utf16.count
                    }
                }
                cursor = end
                unsupported(name, line, column)
            }
        }
        var layers = LayerRegistry()
        let parsed = parser.parse(origin: .author, layers: &layers)
        return ParsedAuthorStyleSheet(parsed: parsed, layers: layers.entries)
    }

    private static func parseAuthorSources(_ sources: [String], viewportWidth: Double) -> ParsedStyleSheet {
        var layers = LayerRegistry()
        var parsed = ParsedStyleSheet()
        for source in sources {
            parsed += CSSParser(source, viewportWidth: viewportWidth).parse(origin: .author, layers: &layers)
        }
        return parsed
    }

    /// Gather possible consumers once, including media and user actions which
    /// can become active without another document load. Only match selectors
    /// for rules that actually reference an image resource.
    package func referencedResources(in nodes: [Node]) -> (images: Set<String>, fonts: [FontFaceRule]) {
        var imageValues: [String: Set<String>] = [:]
        var fontValues = Set<String>()
        var widths: Set<Double> = [CSSFontWidth.normal]
        var variableWidth = false
        var pending: [String: [(selector: Selector, declaration: Declaration)]] = [:]

        func collect(_ declarations: [Declaration], for selector: Selector? = nil) {
            for declaration in declarations {
                let name = declaration.name
                if name == "font-family", !fontFaces.isEmpty {
                    fontValues.insert(declaration.value)
                } else if name == "font-width", !fontFaces.isEmpty {
                    if let width = CSSFontWidth.number(declaration.value) {
                        widths.insert(width)
                    } else if declaration.value.lowercased().contains("var(") {
                        variableWidth = true
                    }
                } else if name == "background-image" || name == "mask-image" || name.hasPrefix("--") {
                    let value = declaration.value
                    guard value.contains("(") else { continue }
                    let folded = value.lowercased()
                    guard folded.contains("url(") || folded.contains("var(") else { continue }
                    if let selector {
                        pending[selector.indexKey, default: []].append((selector, declaration))
                    } else {
                        imageValues[name, default: []].insert(value)
                    }
                }
            }
        }

        for rules in rulesByKey.values {
            for rule in rules where rule.origin == .author && rule.selector.pseudoElement != "selection" {
                collect(rule.declarations, for: rule.selector)
            }
        }
        for node in nodes where !node.tag.hasPrefix("#") {
            if let style = node["style"] { collect(CSSParser.declarations(style)) }
            guard !pending.isEmpty else { continue }
            for key in ruleKeys(for: node) where pending[key] != nil {
                pending[key]?.removeAll { candidate in
                    let selector = candidate.selector
                    guard !selector.userActions.isEmpty || selector.matchesOriginating(node) else {
                        return false
                    }
                    let declaration = candidate.declaration
                    imageValues[declaration.name, default: []].insert(declaration.value)
                    return true
                }
                if pending[key]?.isEmpty == true { pending[key] = nil }
            }
        }

        // A URL in a custom property only becomes a potential image through
        // substitution. Consume each property once, even for cyclic definitions.
        var images = Set<String>()
        var needed = ["background-image", "mask-image"]
        while let name = needed.popLast() {
            guard let values = imageValues.removeValue(forKey: name) else { continue }
            for value in values {
                images.formUnion(cssResourceURLs(in: value).map(\.value))
                needed.append(contentsOf: value.referencedCustomProperties)
            }
        }

        var families = Set<String>()
        for value in fontValues {
            if value.lowercased().contains("var(") {
                families = Set(fontFaces.map { $0.family.lowercased() })
                break
            }
            families.formUnion(cssFontFamilies(value).map { $0.lowercased() })
        }
        let faces = fontFaces.filter { families.contains($0.family.lowercased()) }
        guard !variableWidth else { return (images, faces) }
        // A media rule can become active on resize. Only unconditional
        // alternatives can rule out a face for every future viewport.
        let groups = Dictionary(grouping: faces.filter { $0.media == nil }) { $0.family.lowercased() }
        let possible = groups.mapValues { group in
            let ranges = group.map(\.matchingWidth)
            return Set(widths.map { CSSFontWidth.match($0, in: ranges) })
        }
        let selected = faces.filter { face in
            guard face.media == nil, let candidates = possible[face.family.lowercased()] else { return true }
            return candidates.contains(where: face.matchingWidth.contains)
        }
        return (images, selected)
    }

    /// The specified declarations in ordinary style rules. This is separate
    /// from cascade output because CSSOM exposes author input before matching,
    /// inheritance, shorthand expansion, and value resolution.
    package static func cssRules(in source: String, viewportWidth: Double) -> [CSSRule] {
        CSSParser(source, viewportWidth: viewportWidth, purpose: .cssOM).parse().styleRules
    }

    /// Unlike parsing a sheet, insertRule requires exactly one complete rule.
    package static func cssRule(_ text: String, viewportWidth: Double, nestingDepth: Int = 0) -> CSSRule? {
        let source = CSSComponentScanner.strippingComments(text).trimmingCharacters(in: .cssWhitespace)
        guard let open = CSSComponentScanner.ruleBoundary(in: source, from: source.startIndex) else {
            return nil
        }
        let end = source[open] == "{" ? matchingBrace(in: source, from: open) : open
        if let end, source.index(after: end) != source.endIndex { return nil }
        if nestingDepth > 0 {
            guard source[open] == "{" else { return nil }
            let prelude = source[..<open].trimmingCSSWhitespace()
            let body = String(source[source.index(after: open)..<(end ?? source.endIndex)])
            return CSSParser.declarationRule(prelude: prelude, body: body, depth: nestingDepth)
        }
        let rules = cssRules(in: text, viewportWidth: viewportWidth)
        return rules.count == 1 ? rules.first : nil
    }

    /// CSSOM property setters consume a single value with priority supplied separately.
    package static func propertyValue(
        _ text: String,
        for property: String,
        in kind: CSSRule.Kind = .style
    ) -> String? {
        let custom = property.hasPrefix("--")
        let name = canonicalCSSProperty(property)
        let descriptor = kind == .fontFace
        guard descriptor || isSupportedProperty(name) else { return nil }
        let text = (custom || descriptor ? text : CSSComponentScanner.strippingComments(text))
            .trimmingCharacters(in: .cssWhitespace)
        guard let value = CSSComponentScanner.declarationValue(text, custom: custom), !value.important,
            !rejectsNonzeroUnitlessLength(property: name, value: value.text)
        else { return nil }
        if descriptor { return FontFaceRule.descriptor(value.text, named: name) }
        return custom ? value.text : CSSParser.normalizedValue(value.text, for: name)
    }

    /// The one-argument form of CSS.supports also accepts a bare declaration.
    package static func supports(_ source: String) -> Bool {
        var text = source.trimmingCharacters(in: .cssWhitespace)
        if text.first == "(", matchingParen(in: text, from: text.startIndex) == text.indices.last {
            text = text.dropFirst().dropLast().trimmingCharacters(in: .cssWhitespace)
        }
        if text.prefix(9).lowercased() == "selector(", text.last == ")" {
            return ElementSelector(validating: String(text.dropFirst(9).dropLast())) != nil
        }
        guard let index = firstTopLevelColon(text) else { return false }
        let property = text[..<index].trimmingCharacters(in: .cssWhitespace)
        let value = String(text[text.index(after: index)...])
        return propertyValue(value, for: property) != nil
    }

    /// Parses the declarations represented by an element's `style` attribute.
    /// It retains specified values for script access while the cascade separately
    /// expands properties suitable for layout.
    package static func inlineStyle(_ source: String, in kind: CSSRule.Kind = .style) -> CSSStyleDeclaration {
        if kind == .fontFace {
            return CSSStyleDeclaration(
                cssDescriptors(in: source).compactMap { name, text in
                    guard let value = propertyValue(text, for: name, in: kind) else { return nil }
                    return CSSSpecifiedDeclaration(name: name, value: value, important: false)
                }
            )
        }
        return CSSStyleDeclaration(CSSParser.specifiedDeclarations(source))
    }

    /// Returns computed textual values. Custom properties are included so a caller can inherit them.
    public func style(for node: Node, inheriting parent: [String: String] = [:]) -> [String: String] {
        style(for: match(node), inheriting: parent)
    }

    /// Selector matches depend on the DOM. Keep them separate from media
    /// conditions, which change as the same document is resized.
    public struct MatchedRules: Sendable {
        fileprivate let scope: ObjectIdentifier?
        fileprivate let rules: [SelectorRule]
        fileprivate var hostRules: [SelectorRule] = []
        fileprivate let inline: [Declaration]
        fileprivate let presentation: [Declaration]
        package var isEmpty: Bool {
            rules.isEmpty && hostRules.isEmpty && inline.isEmpty && presentation.isEmpty
        }
    }

    /// Matches ordinary element rules or the generated pseudo-element attached
    /// to this element. Generated boxes are layout artifacts, so selectors
    /// continue to match the originating DOM node.
    public func match(_ node: Node, pseudoElement: String? = nil) -> MatchedRules {
        let root = shadowSheets.isEmpty ? nil : node.root(composed: false)
        let scope = root.map(ObjectIdentifier.init)
        let local = scope.flatMap { shadowSheets[$0] }
        var result = MatchedRules(
            scope: local == nil ? nil : scope,
            rules: (local ?? self).matchedRules(
                for: node,
                pseudoElement: pseudoElement,
                host: local == nil ? nil : root?.documentFragmentHost
            ),
            inline: pseudoElement == nil ? node["style"].map(CSSParser.declarations) ?? [] : [],
            presentation: node.namespace == .svg && pseudoElement == nil ? svgPresentation(node) : []
        )
        // A nested component is both an element in its parent's tree and
        // the host in its own. Each tree contributes rules independently.
        if let shadow = node.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
            result.hostRules = inner.matchedRules(for: node, pseudoElement: pseudoElement, host: node)
        }
        return result
    }

    private func matchedRules(for node: Node, pseudoElement: String?, host: Node?) -> [SelectorRule] {
        if let pseudoElement, !node.isElement || !generatedElements.contains(pseudoElement) { return [] }
        var matches: [SelectorRule] = []
        forEachCandidate(for: node) { rule in
            if rule.selector.pseudoElement == pseudoElement,
                rule.selector.matchesOriginating(node, shadowHost: host)
            {
                matches.append(rule)
            }
        }
        // Each index bucket is ordered, but matches can come from several buckets.
        matches.sort { $0.sourceOrder < $1.sourceOrder }
        return matches
    }

    /// Resolve highlight colors for a DOM element after its ordinary style.
    package func selectionStyle(
        for node: Node,
        originatingStyle: [String: String],
        inheriting parent: SelectionStyle = SelectionStyle()
    ) -> SelectionStyle {
        let matched = match(node, pseudoElement: "selection")
        guard !matched.isEmpty else { return parent }
        var candidates = cascadeCandidates(for: matched) { declaration in
            let name = declaration.name
            return name == "all" || name == "color" || name == "background-color" || name.hasPrefix("--")
        }
        if let resets = candidates.removeValue(forKey: "all") {
            applyAll(resets, to: &candidates, inheriting: originatingStyle, highlight: true)
        }
        return SelectionStyle(
            declarations: candidates.compactMapValues { Candidate.winner($0)?.declaration },
            originatingStyle: originatingStyle,
            inheriting: parent,
            registrations: registeredProperties
        )
    }

    private func cascadeCandidates(
        for matched: MatchedRules,
        including includes: (Declaration) -> Bool = { _ in true }
    ) -> [String: [Candidate]] {
        var candidates: [String: [Candidate]] = [:]
        // SVG 2 §6.6. Presentation attributes precede every author rule, including layered rules.
        for declaration in matched.presentation where includes(declaration) {
            candidates[declaration.name] = [
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: false,
                    origin: .presentation,
                    specificity: 0,
                    order: 0
                )
            ]
        }
        var sourceOrder = 0
        func appendRules(_ rules: [SelectorRule], fromHost: Bool) {
            for rule in rules where rule.mediaMatches(viewportWidth) {
                let specificity = rule.selector.specificity
                for declaration in rule.declarations where includes(declaration) {
                    sourceOrder += 1
                    candidates[declaration.name, default: []].append(
                        Candidate(
                            declaration: declaration,
                            layer: rule.layer,
                            inline: false,
                            origin: rule.origin,
                            specificity: specificity,
                            order: sourceOrder,
                            fromHost: fromHost
                        )
                    )
                }
            }
        }
        appendRules(matched.rules, fromHost: false)
        appendRules(matched.hostRules, fromHost: true)
        for declaration in matched.inline where includes(declaration) {
            sourceOrder += 1
            candidates[declaration.name, default: []].append(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: true,
                    origin: .author,
                    specificity: 1_000_000,
                    order: sourceOrder
                )
            )
        }
        return candidates
    }

    /// CSS Cascade §3.2. A reset can affect only properties declared here
    /// or supplied by the parent. Keep its original rank and source order.
    private func applyAll(
        _ declarations: [Candidate],
        to candidates: inout [String: [Candidate]],
        inheriting parent: [String: String],
        highlight: Bool = false
    ) {
        var resets = declarations
        // Custom properties are independent of the reset. Resolve a pending
        // substitution once before deciding which layer or origin it affects.
        if resets.contains(where: { $0.declaration.value.contains("(") }) {
            let custom = candidates.filter { $0.key.hasPrefix("--") }
            var values = cascadedValues(custom, inheriting: parent)
            for index in resets.indices where resets[index].declaration.value.contains("(") {
                values["all"] = resets[index].declaration.value
                var resolver = CustomPropertyResolver(values: values, registrations: registeredProperties)
                let value = resolver.resolve("all")?.lowercased() ?? ""
                resets[index].declaration = Declaration(
                    name: "all",
                    value: CSSPropertyValue.cssWideKeywords.contains(value) ? value : "unset",
                    important: resets[index].important
                )
            }
        }
        let properties: Set<String> =
            highlight
            ? ["color", "background-color"] : Set(candidates.keys).union(parent.keys)
        for name in properties
        where name != "direction" && name != "unicode-bidi" && !name.hasPrefix("--") {
            if let choices = candidates[name] {
                candidates[name] = Candidate.winner(choices + resets).map { [$0] }
            } else {
                candidates[name] = resets
            }
        }
    }

    private func cascadedValues(_ candidates: [String: [Candidate]], inheriting parent: [String: String])
        -> [String: String]
    {
        // Unregistered custom properties inherit universally. A registration can
        // opt out while still exposing its initial value to var().
        var result = parent.filter { name, _ in
            if name.hasPrefix("--") { return registeredProperties[name]?.inherits ?? true }
            return inheritedProperties.contains(name)
        }
        var deferred: [Declaration] = []
        for (name, choices) in candidates {
            guard var winner = choices.max(by: { $0.precedes($1) }) else { continue }
            var keyword = winner.declaration.value.lowercased()
            if keyword == "revert" || keyword == "revert-layer" {
                guard let previous = Candidate.winner(choices) else { continue }
                winner = previous
                keyword = winner.declaration.value.lowercased()
            }
            switch keyword {
            case "inherit":
                result[name] = parent[name] ?? registeredProperties[name]?.initialValue
            case "initial":
                result[name] = registeredProperties[name]?.initialValue
            case "unset":
                let registration = registeredProperties[name]
                let inherits =
                    registration?.inherits ?? (name.hasPrefix("--") || inheritedProperties.contains(name))
                result[name] = (inherits ? parent[name] : nil) ?? registration?.initialValue
            default:
                result[name] = winner.declaration.value
                if keyword.contains("var(") { deferred.append(winner.declaration) }
            }
        }
        if !deferred.isEmpty {
            resolveVariables(deferred, in: &result, inheriting: parent)
        }
        return result
    }

    public func style(for matched: MatchedRules, inheriting parent: [String: String]) -> [String: String] {
        if let scope = matched.scope, let sheet = shadowSheets[scope] {
            return sheet.style(for: matched, inheriting: parent)
        }
        var candidates = cascadeCandidates(for: matched)
        if let resets = candidates.removeValue(forKey: "all") {
            applyAll(resets, to: &candidates, inheriting: parent)
        }
        var result = cascadedValues(candidates, inheriting: parent)
        result["font-width"] = CSSFontWidth.computed(result["font-width"], inheriting: parent["font-width"])
        result["font-weight"] = CSSFontWeight.computed(
            result["font-weight"],
            inheriting: parent["font-weight"]
        )
        if result["overflow-x"] != nil || result["overflow-y"] != nil {
            // CSS Overflow §3. A scrollable axis prevents visible or clip on its opposite axis.
            let x = result["overflow-x"] ?? "visible"
            let y = result["overflow-y"] ?? "visible"
            func computed(_ value: String, opposite: String) -> String {
                guard opposite != "visible", opposite != "clip" else { return value }
                switch value {
                case "visible": return "auto"
                case "clip": return "hidden"
                default: return value
                }
            }
            result["overflow-x"] = computed(x, opposite: y)
            result["overflow-y"] = computed(y, opposite: x)
        }
        return resolvingFloat(in: result)
    }

    private func resolveVariables(
        _ deferred: [Declaration],
        in result: inout [String: String],
        inheriting parent: [String: String]
    ) {
        var resolver = CustomPropertyResolver(values: result, registrations: registeredProperties)
        // A shorthand with var() participates in the cascade as individual
        // longhands, but its token stream can only be parsed after substitution.
        var expansions: [String: [Declaration]] = [:]
        for declaration in deferred {
            let name = declaration.name
            let inherited = inheritedProperties.contains(name) ? parent[name] : nil
            if declaration.pendingShorthand == nil,
                name == "image-rendering" || name == "overflow-x" || name == "overflow-y"
                    || name == "text-overflow"
            {
                let resolved = resolver.resolve(name).flatMap { CSSPropertyValue.normalized($0, for: name) }
                switch resolved {
                case "initial": result[name] = nil
                case "inherit", "unset", nil: result[name] = inherited
                default: result[name] = resolved
                }
                continue
            }
            guard let shorthand = declaration.pendingShorthand else {
                result[name] = resolver.resolve(name) ?? inherited
                continue
            }
            if expansions[shorthand] == nil {
                expansions[shorthand] =
                    resolver.resolve(name).map {
                        CSSParser.expand(name: shorthand, value: $0, important: declaration.important)
                    } ?? []
            }
            result[name] = expansions[shorthand]?.first { $0.name == name }?.value ?? inherited
        }
    }

    private func resolvingFloat(in style: [String: String]) -> [String: String] {
        guard let value = style["float"] else { return style }
        var result = style
        switch style["position"]?.lowercased() {
        case "absolute", "fixed":
            result["float"] = "none"
        default:
            result["float"] = CSSPropertyValue.normalized(value, for: "float")
        }
        return result
    }

    /// Captures the dynamic selectors that can apply to this tree. The result
    /// can cheaply reject unrelated interaction updates without recascading.
    package func userActionMatcher(in document: Node) -> UserActionMatcher {
        guard !userActions.isEmpty else { return UserActionMatcher([]) }
        var candidates: [UserActionMatcher.Candidate] = []
        var roots = [(document, self)]
        while let (root, sheet) = roots.popLast() {
            let host = root.documentFragmentHost
            func collect(_ element: Node) {
                sheet.forEachCandidate(for: element) { rule in
                    guard !rule.selector.userActions.isEmpty, rule.mediaMatches(viewportWidth) else { return }
                    candidates.append(.init(node: element, selector: rule.selector, host: host))
                }
            }
            if let host { collect(host) }
            for element in root.descendants where element.isElement {
                collect(element)
                if let shadow = element.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
                    roots.append((shadow, inner))
                }
            }
        }
        return UserActionMatcher(candidates)
    }

    private static func index(
        _ parsed: [Rule],
        actions: inout UserActionState,
        generated: inout Set<String>
    ) -> [String: [SelectorRule]] {
        var index: [String: [SelectorRule]] = [:]
        var sourceOrder = 0
        for rule in parsed {
            for selector in rule.selectors {
                actions.formUnion(selector.userActions)
                if let pseudo = selector.pseudoElement { generated.insert(pseudo) }
                sourceOrder += 1
                index[selector.indexKey, default: []].append(
                    SelectorRule(
                        selector: selector,
                        declarations: rule.declarations,
                        layer: rule.layer,
                        media: rule.media,
                        origin: rule.origin,
                        sourceOrder: sourceOrder
                    )
                )
            }
        }
        return index
    }

    private static func activeRegistrations(
        _ rules: [RegisteredPropertyRule],
        at width: Double
    ) -> [String: PropertyRegistration] {
        rules.reduce(into: [:]) { registrations, rule in
            if rule.mediaMatches(width) { registrations[rule.name] = rule.registration }
        }
    }

    private func ruleKeys(for node: Node) -> [String] {
        var keys = ["*"]
        if let id = node["id"], !id.isEmpty { keys.append("i:\(id)") }
        for `class` in selectorTokens(node["class"] ?? "") {
            keys.append("c:\(`class`)")
        }
        keys.append("t:\(node.tag.lowercased())")
        return keys
    }

    private func forEachCandidate(for node: Node, _ visit: (SelectorRule) -> Void) {
        for key in ruleKeys(for: node) {
            guard let rules = rulesByKey[key] else { continue }
            for rule in rules { visit(rule) }
        }
    }
}

package struct UserActionMatcher {
    fileprivate struct Candidate {
        let node: Node
        let selector: Selector
        let host: Node?
        let actions: UserActionState
        var matches: Bool

        init(node: Node, selector: Selector, host: Node?) {
            self.node = node
            self.selector = selector
            self.host = host
            actions = selector.userActions
            matches = selector.matchesOriginating(node, shadowHost: host)
        }
    }

    private var candidates: [Candidate]
    private let actions: UserActionState

    fileprivate init(_ candidates: [Candidate]) {
        self.candidates = candidates
        actions = candidates.reduce(into: []) { $0.formUnion($1.actions) }
    }

    /// Report the elements whose selector matches changed, including those without layout boxes.
    package mutating func changedElements(for changes: UserActionState) -> [Node] {
        guard !actions.isDisjoint(with: changes) else { return [] }
        var changed: [Node] = []
        for index in candidates.indices where !candidates[index].actions.isDisjoint(with: changes) {
            let candidate = candidates[index]
            let matches = candidate.selector.matchesOriginating(candidate.node, shadowHost: candidate.host)
            if matches != candidates[index].matches { changed.append(candidates[index].node) }
            candidates[index].matches = matches
        }
        return changed
    }
}

private let svgPaintProperties: Set<String> = [
    "fill", "fill-opacity", "fill-rule", "stroke", "stroke-opacity", "stroke-width",
    "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
]
private let svgPresentationProperties = svgPaintProperties.union([
    "color", "display", "visibility", "opacity",
])

private func svgPresentation(_ node: Node) -> [Declaration] {
    svgPresentationProperties.compactMap { name in
        guard let raw = node[name] else { return nil }
        let text = CSSComponentScanner.strippingComments(raw).trimmingCharacters(in: .cssWhitespace)
        guard let value = CSSComponentScanner.declarationValue(text, custom: false), !value.important,
            let normalized = CSSPropertyValue.normalized(value.text, for: name)
        else { return nil }
        return Declaration(name: name, value: normalized, important: false)
    }
}

private let inheritedProperties = svgPaintProperties.union([
    "accent-color", "color", "cursor", "pointer-events", "direction", "font-family", "font-size",
    "font-style",
    "font-variant",
    "font-weight", "font-width", "letter-spacing", "line-height", "text-align", "text-indent",
    "text-transform", "visibility", "white-space-collapse", "text-wrap-mode", "text-wrap-style",
    "text-underline-offset", "text-underline-position",
    "word-spacing", "word-break", "overflow-wrap",
    "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes",
    "image-rendering",
])

struct Declaration: Sendable {
    let name: String
    let value: String
    let important: Bool
    var pendingShorthand: String?
}
/// In normal order the unlayered declarations in each scope follow its
/// children. Reversing this comparison also reverses nested important layers.
private struct Layer: Comparable, Sendable {
    static let unlayered = Layer(path: [])
    let path: [Int]

    static func < (lhs: Layer, rhs: Layer) -> Bool {
        for (left, right) in zip(lhs.path, rhs.path) where left != right {
            return left < right
        }
        return lhs.path.count > rhs.path.count
    }
}

private struct LayerRegistry {
    struct Entry: Hashable, Sendable {
        let parent: Int?
        let name: String
    }

    private var named: [Entry: Int] = [:]
    private(set) var entries: [Entry] = []

    mutating func register(_ name: String, parent: Int?) -> Int {
        let entry = Entry(parent: parent, name: name)
        if let id = named[entry] { return id }
        let id = entries.count
        entries.append(entry)
        if !name.isEmpty { named[entry] = id }
        return id
    }

    static func validName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace || $0 == "," }) }
    }

    mutating func resolve(_ name: String, in parent: Layer) -> Layer? {
        var path = parent.path
        if name.isEmpty {
            path.append(register(name, parent: path.last))
        } else {
            guard Self.validName(name) else { return nil }
            for part in name.split(separator: ".") {
                path.append(register(String(part), parent: path.last))
            }
        }
        return Layer(path: path)
    }
}

private struct Rule: Sendable {
    let selectors: [Selector]
    let declarations: [Declaration]
    var layer: Layer
    let media: MediaQuery?
    let origin: Origin
    func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}

struct PropertyRegistration: Sendable, Equatable {
    let inherits: Bool
    let initialValue: String?
}

private struct RegisteredPropertyRule: Sendable {
    let name: String
    let registration: PropertyRegistration
    let media: MediaQuery?

    func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}

private struct ParsedStyleSheet: Sendable {
    var styleRules: [CSSRule] = []
    var rules: [Rule] = []
    var registrations: [RegisteredPropertyRule] = []
    var fontFaces: [FontFaceRule] = []

    static func += (lhs: inout ParsedStyleSheet, rhs: ParsedStyleSheet) {
        lhs.rules += rhs.rules
        lhs.registrations += rhs.registrations
        lhs.fontFaces += rhs.fontFaces
    }
}

package struct ParsedAuthorStyleSheet: Sendable {
    fileprivate let parsed: ParsedStyleSheet
    fileprivate let layers: [LayerRegistry.Entry]

    /// Layer IDs are local to this parse. Replay declarations in source order, including
    /// empty statements, so named layers reopen and anonymous layers get distinct IDs.
    fileprivate func resolved(in registry: inout LayerRegistry) -> ParsedStyleSheet {
        guard !layers.isEmpty else { return parsed }
        var ids: [Int] = []
        ids.reserveCapacity(layers.count)
        for layer in layers {
            let parent = layer.parent.map { ids[$0] }
            ids.append(registry.register(layer.name, parent: parent))
        }
        guard !ids.elementsEqual(layers.indices) else { return parsed }

        var result = parsed
        for i in result.rules.indices where result.rules[i].layer != .unlayered {
            let path = result.rules[i].layer.path.map { ids[$0] }
            result.rules[i].layer = Layer(path: path)
        }
        return result
    }
}

private struct SelectorRule: Sendable {
    let selector: Selector
    let declarations: [Declaration]
    let layer: Layer
    let media: MediaQuery?
    let origin: Origin
    let sourceOrder: Int
    func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}

private enum Origin: Int, Sendable { case userAgent, presentation, author }
private struct Candidate {
    var declaration: Declaration
    var important: Bool { declaration.important }
    let layer: Layer
    let inline: Bool
    let origin: Origin
    let specificity: Int
    let order: Int
    var fromHost = false

    static func winner(_ candidates: [Candidate]) -> Candidate? {
        var remaining = candidates
        while let winner = remaining.max(by: { $0.precedes($1) }) {
            switch winner.declaration.value.lowercased() {
            case "revert":
                remaining.removeAll { $0.origin.rawValue >= winner.origin.rawValue }
            case "revert-layer":
                // Skip this layer and the cascade levels between its important
                // and normal declarations.
                remaining.removeAll {
                    // The outer context falls between the inner context's
                    // normal and important layers, never the reverse.
                    if $0.origin == winner.origin, $0.fromHost != winner.fromHost { return winner.fromHost }
                    if winner.inline { return $0.inline }
                    return $0.important || ($0.origin == winner.origin && $0.layer >= winner.layer)
                }
            default:
                return winner
            }
        }
        return nil
    }

    func precedes(_ other: Candidate) -> Bool {
        if important != other.important { return !important && other.important }
        if origin != other.origin {
            return important
                ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
        }
        // CSS Cascade §6.1. Encapsulation context precedes inline style,
        // layers and specificity. Inner declarations win only when important.
        if fromHost != other.fromHost { return important ? !fromHost : fromHost }
        if inline != other.inline { return !inline && other.inline }
        // Important declarations reverse layer precedence. Unlayered normal declarations come last.
        if layer != other.layer { return important ? layer > other.layer : layer < other.layer }
        if specificity != other.specificity { return specificity < other.specificity }
        return order < other.order
    }
}

private struct CSSParser {
    enum Purpose { case cascade, cssOM }
    var unsupported: ((String, Int) -> Void)?
    let purpose: Purpose
    let input: String
    let viewportWidth: Double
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
                if let rule = Self.declarationRule(prelude: prelude, body: body) {
                    parsed.styleRules.append(rule)
                }
                continue
            }
            if keyword == "@media" {
                let query = MediaQuery(String(suffix))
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
            } else if keyword == "@font-", prelude.lowercased() == "@font-face" {
                if let face = FontFaceRule(body: body, media: media) { parsed.fontFaces.append(face) }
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
                    let query = MediaQuery(String(prelude.dropFirst(6)))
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
        guard let syntax, isUniversalSyntax(syntax), let inherits else { return nil }
        return PropertyRegistration(inherits: inherits, initialValue: initialValue)
    }

    private static func isUniversalSyntax(_ value: String) -> Bool {
        guard value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote
        else { return false }
        return value.dropFirst().dropLast() == "*"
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
            case "@media": kind = .media
            case "@supports": kind = .supports
            case "@layer": kind = .other
            case "@property"
            where registeredPropertyName(in: prelude) != nil && propertyRegistration(in: body) != nil:
                kind = .other
            case "@keyframes": kind = .keyframes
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
            var leading: [CSSSpecifiedDeclaration] = []
            var children: [CSSRule] = []
            for item in CSSComponentScanner.styleBlock(body) {
                switch item {
                case .declarations(let text):
                    let declarations = specifiedDeclarations(String(text))
                    if children.isEmpty {
                        leading.append(contentsOf: declarations)
                    } else if !declarations.isEmpty {
                        children.append(
                            CSSRule(
                                kind: .nestedDeclarations,
                                selectorText: "",
                                style: CSSStyleDeclaration(declarations)
                            )
                        )
                    }
                case .rule(let child, let content):
                    if let rule = declarationRule(prelude: child, body: String(content), depth: depth + 1) {
                        children.append(rule)
                    }
                }
            }
            return CSSRule(
                kind: .style,
                selectorText: serialized,
                style: CSSStyleDeclaration(leading),
                children: children
            )
        }
        return CSSRule(
            kind: kind,
            selectorText: selector,
            style: StyleSheet.inlineStyle(body, in: kind)
        )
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
            guard let normalized = custom ? value.text : normalizedValue(value.text, for: name)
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

    static func normalizedValue(_ value: String, for name: String) -> String? {
        guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return nil }
        guard name == "white-space", !CSSPropertyValue.cssWideKeywords.contains(normalized) else {
            return normalized
        }
        guard !expand(name: name, value: normalized, important: false).isEmpty else { return nil }
        return normalized
    }

    static func expand(name: String, value: String, important: Bool) -> [Declaration] {
        guard !rejectsNonzeroUnitlessLength(property: name, value: value) else { return [] }
        func declaration(_ name: String, _ value: String) -> Declaration {
            Declaration(name: name, value: value, important: important)
        }
        let values = splitWhitespace(value)
        func quad(_ prefix: String) -> [Declaration] {
            guard !values.isEmpty else { return [] }
            return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
                declaration("\(prefix)-\($0.0)", $0.1)
            }
        }
        switch name {
        case "-webkit-appearance":
            return [declaration("appearance", value)]
        case "user-select", "-webkit-user-select":
            let keyword = value.lowercased()
            guard
                ["auto", "text", "none", "all", "contain"].contains(keyword)
                    || CSSPropertyValue.cssWideKeywords.contains(keyword) || keyword.contains("var(")
            else { return [] }
            return [declaration("user-select", value)]
        case "overflow":
            if value.lowercased().contains("var(") {
                return ["overflow-x", "overflow-y"].map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            guard let normalized = CSSPropertyValue.normalized(value, for: name) else { return [] }
            let axes = splitWhitespace(normalized)
            return [declaration("overflow-x", axes[0]), declaration("overflow-y", axes[axes.count - 1])]
        case "overflow-x", "overflow-y", "text-overflow", "float", "image-rendering", "object-position",
            "object-fit":
            guard let value = CSSPropertyValue.normalized(value, for: name) else { return [] }
            return [declaration(name, value)]
        case "filter", "aspect-ratio":
            let lower = value.lowercased()
            guard
                lower.contains("var(")
                    || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(lower)
                    || (name == "filter" ? CSSColorFilter.parse(value) != nil : CSSAspectRatio(value) != nil)
            else { return [] }
            return [declaration(name, value)]
        case "outline":
            if value.lowercased().contains("var(") {
                return ["outline-width", "outline-style", "outline-color"].map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            let cssWide = ["inherit", "initial", "unset", "revert", "revert-layer"]
            if cssWide.contains(value.lowercased()) {
                return ["outline-width", "outline-style", "outline-color"].map { declaration($0, value) }
            }
            return outline(values: values, make: declaration)
        case "text-wrap", "white-space":
            if value.lowercased().contains("var(") {
                return wrappingLonghands[name, default: []].map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            return wrapping(name, values: values, make: declaration)
        case "margin", "padding": return quad(name)
        case "inset":
            return quad(name).map { declaration(String($0.name.dropFirst(6)), $0.value) }
        case "inline-size": return [declaration("width", value)]
        case "block-size": return [declaration("height", value)]
        case "min-inline-size": return [declaration("min-width", value)]
        case "max-inline-size": return [declaration("max-width", value)]
        case "min-block-size": return [declaration("min-height", value)]
        case "max-block-size": return [declaration("max-height", value)]
        case "margin-inline-start": return [declaration("margin-left", value)]
        case "margin-inline-end": return [declaration("margin-right", value)]
        case "margin-block-start": return [declaration("margin-top", value)]
        case "margin-block-end": return [declaration("margin-bottom", value)]
        case "margin-inline":
            return twoAxis(prefix: "margin", values: values, inline: true, make: declaration)
        case "margin-block":
            return twoAxis(prefix: "margin", values: values, inline: false, make: declaration)
        case "padding-inline":
            return twoAxis(prefix: "padding", values: values, inline: true, make: declaration)
        case "padding-block":
            return twoAxis(prefix: "padding", values: values, inline: false, make: declaration)
        case "padding-inline-start": return [declaration("padding-left", value)]
        case "padding-inline-end": return [declaration("padding-right", value)]
        case "padding-block-start": return [declaration("padding-top", value)]
        case "padding-block-end": return [declaration("padding-bottom", value)]
        case "inset-inline": return twoAxis(prefix: "", values: values, inline: true, make: declaration)
        case "inset-block": return twoAxis(prefix: "", values: values, inline: false, make: declaration)
        case "inset-inline-start": return [declaration("left", value)]
        case "inset-inline-end": return [declaration("right", value)]
        case "inset-block-start": return [declaration("top", value)]
        case "inset-block-end": return [declaration("bottom", value)]
        case "gap":
            let row = values.first ?? value
            let column = values.dropFirst().first ?? row
            return [declaration("row-gap", row), declaration("column-gap", column)]
        case "border-radius", "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius":
            let shorthand = name == "border-radius"
            let properties =
                shorthand
                ? [
                    "border-top-left-radius", "border-top-right-radius",
                    "border-bottom-right-radius", "border-bottom-left-radius",
                ] : [name]
            let lower = value.lowercased()
            if lower.contains("var(") {
                return properties.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            if ["inherit", "initial", "unset", "revert", "revert-layer"].contains(lower) {
                return properties.map { declaration($0, value) }
            }
            func valid(_ component: String) -> Bool {
                isLengthOrPercentage(component, allowNegative: false)
            }
            if !shorthand {
                guard (1...2).contains(values.count), values.allSatisfy(valid) else { return [] }
                return [declaration(name, value)]
            }
            let axes = splitTopLevel(value, separator: "/").map(splitWhitespace)
            guard !value.hasSuffix("/"), (1...2).contains(axes.count),
                axes.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy(valid) })
            else { return [] }
            let x = expandedQuad(axes[0])
            let y = axes.count == 2 ? expandedQuad(axes[1]) : x
            return properties.indices.map { index in
                declaration(properties[index], x[index] == y[index] ? x[index] : x[index] + " " + y[index])
            }
        case "border":
            let allSides = border(prefix: "border", values: values, make: declaration)
            let sideValues = allSides.flatMap { item -> [Declaration] in
                guard let component = item.name.split(separator: "-", maxSplits: 1).last else { return [] }
                return ["top", "right", "bottom", "left"].map {
                    declaration("border-\($0)-\(component)", item.value)
                }
            }
            return allSides + sideValues
        case "border-top", "border-right", "border-bottom", "border-left":
            return border(prefix: name, values: values, make: declaration)
        case "border-inline":
            return logicalBorder(sides: ["left", "right"], values: values, make: declaration)
        case "border-block":
            return logicalBorder(sides: ["top", "bottom"], values: values, make: declaration)
        case "border-inline-start":
            return border(prefix: "border-left", values: values, make: declaration)
        case "border-inline-end":
            return border(prefix: "border-right", values: values, make: declaration)
        case "border-block-start":
            return border(prefix: "border-top", values: values, make: declaration)
        case "border-block-end":
            return border(prefix: "border-bottom", values: values, make: declaration)
        case let property where property.hasPrefix("border-inline-start-"):
            return [declaration("border-left-\(property.dropFirst("border-inline-start-".count))", value)]
        case let property where property.hasPrefix("border-inline-end-"):
            return [declaration("border-right-\(property.dropFirst("border-inline-end-".count))", value)]
        case let property where property.hasPrefix("border-block-start-"):
            return [declaration("border-top-\(property.dropFirst("border-block-start-".count))", value)]
        case let property where property.hasPrefix("border-block-end-"):
            return [declaration("border-bottom-\(property.dropFirst("border-block-end-".count))", value)]
        case "border-width", "border-style", "border-color":
            return borderQuad(
                component: String(name.dropFirst("border-".count)),
                values: values,
                make: declaration
            )
        case "-webkit-mask-image", "-webkit-mask-position", "-webkit-mask-size", "-webkit-mask-repeat",
            "-webkit-mask-origin", "-webkit-mask-clip":
            return [declaration(String(name.dropFirst("-webkit-".count)), value)]
        case "mask", "-webkit-mask":
            if value.lowercased().contains("var(") {
                return maskLonghands.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: "mask")
                }
            }
            return mask(value, make: declaration)
        case "background":
            if value.lowercased().contains("var(") {
                return backgroundLonghands.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            return background(value, make: declaration)
        case "font":
            let properties = [
                "font-style", "font-variant", "font-weight", "font-width", "font-size", "line-height",
                "font-family",
            ]
            let lower = value.lowercased()
            if lower.contains("var(") {
                return properties.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            if CSSPropertyValue.cssWideKeywords.contains(lower) {
                return properties.map { declaration($0, value) }
            }
            return font(value, make: declaration)
        default: return [declaration(name, value)]
        }
    }
}

private let wrappingLonghands = [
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
    let tokens = values.map { $0.lowercased() }
    if tokens.count == 1, let value = tokens.first {
        if ["inherit", "initial", "unset"].contains(value) {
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

private let supportedPropertyNames = Set(CSSProperty.allCases.map(\.rawValue))

private func isSupportedProperty(_ name: String) -> Bool {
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

private func rejectsNonzeroUnitlessLength(property: String, value: String) -> Bool {
    guard widthLikeProperties.contains(property) else { return false }
    guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
    return number != 0
}

private func border(prefix: String, values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    let styles: Set<String> = [
        "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset",
    ]
    var output: [Declaration] = []
    var hasWidth = false
    var hasStyle = false
    var hasColor = false
    for value in values {
        if styles.contains(value.lowercased()) {
            output.append(make("\(prefix)-style", value))
            hasStyle = true
        } else if ["thin", "medium", "thick"].contains(value)
            || lengthComponent(value).map({ $0.number >= 0 && $0.unit != "%" }) == true
        {
            output.append(make("\(prefix)-width", value))
            hasWidth = true
        } else {
            output.append(make("\(prefix)-color", value))
            hasColor = true
        }
    }
    guard !output.isEmpty else { return [make(prefix, values.joined(separator: " "))] }
    if !hasWidth { output.append(make("\(prefix)-width", "medium")) }
    if !hasStyle { output.append(make("\(prefix)-style", "none")) }
    if !hasColor { output.append(make("\(prefix)-color", "currentcolor")) }
    return output
}

private func outline(values: [String], make: (String, String) -> Declaration) -> [Declaration] {
    let styles: Set<String> = [
        "none", "hidden", "dotted", "dashed", "solid", "double", "groove", "ridge", "inset", "outset", "auto",
    ]
    var output: [Declaration] = []
    var hasWidth = false
    var hasStyle = false
    var hasColor = false
    for value in values {
        if styles.contains(value.lowercased()) {
            output.append(make("outline-style", value))
            hasStyle = true
        } else if ["thin", "medium", "thick"].contains(value.lowercased())
            || lengthComponent(value).map({ $0.number >= 0 && $0.unit != "%" }) == true
        {
            output.append(make("outline-width", value))
            hasWidth = true
        } else {
            output.append(make("outline-color", value))
            hasColor = true
        }
    }
    guard !output.isEmpty else { return [] }
    if !hasWidth { output.append(make("outline-width", "medium")) }
    if !hasStyle { output.append(make("outline-style", "none")) }
    if !hasColor { output.append(make("outline-color", "currentcolor")) }
    return output
}

private func logicalBorder(sides: [String], values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    sides.flatMap { border(prefix: "border-\($0)", values: values, make: make) }
}

private let lengthUnits: Set<String> = [
    "px", "em", "rem", "ex", "rex", "cap", "rcap", "ch", "rch", "ic", "ric", "lh", "rlh",
    "cm", "mm", "q", "in", "pt", "pc", "%", "vw", "vh", "vi", "vb", "vmin", "vmax",
    "svw", "svh", "svi", "svb", "svmin", "svmax", "lvw", "lvh", "lvi", "lvb", "lvmin", "lvmax",
    "dvw", "dvh", "dvi", "dvb", "dvmin", "dvmax", "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax",
]

/// Validate a plain length or percentage before the cascade. Resolution of
/// relative units and math expressions requires a layout context.
func lengthComponent(_ token: String) -> (number: Double, unit: String)? {
    let count = token.reversed().prefix { $0.isLetter || $0 == "%" }.count
    let unit = token.suffix(count).lowercased()
    let number = token.dropLast(count)
    guard number.last?.isNumber == true, let value = Double(number), value.isFinite,
        unit.isEmpty ? value == 0 : lengthUnits.contains(unit)
    else { return nil }
    return (value, unit)
}

func isLengthOrPercentage(_ token: String, allowNegative: Bool = true) -> Bool {
    if let length = lengthComponent(token) { return allowNegative || length.number >= 0 }
    return token.last == ")"
        && ["calc(", "min(", "max(", "clamp("].contains(where: token.lowercased().hasPrefix)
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
    guard !values.isEmpty else { return [] }
    return zip(["top", "right", "bottom", "left"], expandedQuad(values)).map {
        make("border-\($0.0)-\(component)", $0.1)
    }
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
        switch token.lowercased() {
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
                make("font-style", style), make("font-variant", variant), make("font-weight", weight),
                make("font-width", stretch), make("font-size", token), make("line-height", lineHeight),
                make("font-family", family.joined(separator: " ")),
            ]
        }
    }
    return []
}

package func splitTopLevel(_ text: String, separator: Character) -> [String] {
    CSSComponentScanner.splitTopLevel(text, separator: separator)
}
package func splitWhitespace(_ value: String) -> [String] {
    var output: [String] = []
    var token = ""
    var depth = 0
    var quote: Character?
    var endedComponent = false
    var escaped = false
    for character in value {
        if escaped {
            token.append(character)
            escaped = false
            continue
        }
        if character == "\\" {
            token.append(character)
            escaped = true
            continue
        }
        if character == "\"" || character == "'" {
            quote = quote == character ? nil : (quote ?? character)
        }
        if quote == nil {
            if character == "(" || character == "[" { depth += 1 }
            if character == ")" || character == "]" { depth -= 1 }
            // A percentage or function can abut the next component without whitespace.
            if depth == 0 && endedComponent && !character.isWhitespace {
                output.append(token)
                token = ""
                endedComponent = false
            }
            if character.isWhitespace && depth == 0 {
                if !token.isEmpty {
                    output.append(token)
                    token = ""
                }
                endedComponent = false
                continue
            }
        }
        token.append(character)
        endedComponent = quote == nil && depth == 0 && (character == ")" || character == "%")
    }
    if !token.isEmpty { output.append(token) }
    return output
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

private func firstTopLevelColon(_ text: String) -> String.Index? {
    CSSComponentScanner.firstTopLevelColon(in: text)
}
private func matchingBrace(in source: String, from open: String.Index) -> String.Index? {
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
