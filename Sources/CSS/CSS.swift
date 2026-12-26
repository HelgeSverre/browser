import CoreGraphics
import DOM
import Foundation
import Platform
import Synchronization

/// A deliberately small, deterministic CSS cascade for the browser's first rendering milestone.
/// Values are preserved as CSS text because parsing every CSS value belongs to the layout and paint layers.
public struct StyleSheet: Sendable {
    // Bounded cache for static user-agent sheets; prevents unbounded growth if callers pass dynamic UA text.
    private static let userAgentCache = Mutex<[String: ParsedStyleSheet]>([:])

    private let rules: RuleBuckets
    private let pseudoElementRules: [String: RuleBuckets]
    private let slottedRules: RuleBuckets
    private let slottedPseudoElementRules: [String: RuleBuckets]
    private let partRulesByName: [String: [SelectorRule]]
    private let partPseudoElementRules: [String: [String: [SelectorRule]]]
    package private(set) var hasContainerQueries: Bool = false
    package private(set) var hasStartingStyle: Bool = false
    package let fontFaces: [FontFaceRule]
    private let counterStyleRules: [CounterStyleRule]
    package private(set) var counterStyles: [String: CounterStyle]
    private var layerDeclarations: [LayerRegistry.Declaration] = []
    private var layerCount = 0
    private var layerRanks: [Int] = []
    private let registrationRules: [RegisteredPropertyRule]
    private var scriptRegistrations: [String: PropertyRegistration] = [:]
    private let keyframeRules: [KeyframesRule]
    private var keyframes: [String: KeyframesRule]
    private var registeredProperties: [String: PropertyRegistration]
    package private(set) var userActions: UserActionState = []
    private var viewportWidth: Double
    private var viewportHeight: Double?
    /// The preferred color scheme, for elements that support both schemes.
    package private(set) var prefersDark = false
    private var shadowSheets: [ObjectIdentifier: StyleSheet] = [:]
    private let userStyles: UserStyles?

    /// Include inactive media rules and relative selectors. A later viewport
    /// or interaction change may activate them without replacing the sheet.
    package var attributeSelectorNames: Set<String> {
        var names: Set<String> = []
        rules.forEachRule { names.formUnion($0.selector.attributeNames) }
        for buckets in pseudoElementRules.values {
            buckets.forEachRule { names.formUnion($0.selector.attributeNames) }
        }
        slottedRules.forEachRule { names.formUnion($0.selector.attributeNames) }
        for buckets in slottedPseudoElementRules.values {
            buckets.forEachRule { names.formUnion($0.selector.attributeNames) }
        }
        for list in partRulesByName.values {
            for rule in list { names.formUnion(rule.selector.attributeNames) }
        }
        for byName in partPseudoElementRules.values {
            for list in byName.values {
                for rule in list { names.formUnion(rule.selector.attributeNames) }
            }
        }
        for shadow in shadowSheets.values { names.formUnion(shadow.attributeSelectorNames) }
        if let index = userStyles?.index { names.formUnion(index.attributeNames) }
        return names
    }

    /// Highlight styles are resolved during paint, outside the box cascade.
    package var hasSelectionRules: Bool {
        pseudoElementRules["selection"] != nil
            || slottedPseudoElementRules["selection"] != nil
            || partPseudoElementRules["selection"] != nil
            || shadowSheets.values.contains(where: \.hasSelectionRules)
    }

    private func rankedLayer(_ layer: Layer, origin: Origin) -> Layer {
        guard origin == .author, !layerRanks.isEmpty, !layer.path.isEmpty else { return layer }
        return Layer(path: layer.path.map { $0 < layerRanks.count ? layerRanks[$0] : $0 })
    }

    package func withShadowSheets(_ sheets: [ObjectIdentifier: StyleSheet]) -> StyleSheet {
        var result = self
        result.shadowSheets = sheets.mapValues { $0.preferring(dark: prefersDark) }
        for sheet in sheets.values {
            result.userActions.formUnion(sheet.userActions)
            if sheet.hasContainerQueries { result.hasContainerQueries = true }
            if sheet.hasStartingStyle { result.hasStartingStyle = true }
        }
        return result
    }

    package func preferring(dark: Bool) -> StyleSheet {
        guard dark != prefersDark else { return self }
        var result = self
        result.prefersDark = dark
        result.shadowSheets = shadowSheets.mapValues { $0.preferring(dark: dark) }
        return result
    }

    /// Media queries remain attached to the parsed rules and are evaluated when
    /// computing style, so changing the viewport never reparses the stylesheet.
    public func resized(to width: Double) -> StyleSheet {
        resized(width: width, height: viewportHeight)
    }

    public func resized(to size: CGSize) -> StyleSheet {
        resized(width: size.width, height: size.height)
    }

    private func resized(width: Double, height: Double?) -> StyleSheet {
        var updated = self
        updated.viewportWidth = width
        updated.viewportHeight = height
        updated.shadowSheets = shadowSheets.mapValues { $0.resized(width: width, height: height) }
        updated.registeredProperties = Self.activeRegistrations(
            updated.registrationRules,
            at: width,
            height: height,
            overridingWith: updated.scriptRegistrations
        )
        updated.layerRanks = LayerRegistry.activeRanks(
            updated.layerDeclarations,
            entryCount: updated.layerCount,
            at: width,
            height: height
        )
        updated.keyframes = KeyframesRule.active(
            keyframeRules,
            at: width,
            height: height,
            layerRanks: updated.layerRanks
        )
        updated.counterStyles = CounterStyleRule.active(counterStyleRules, at: width, height: height)
        return updated
    }

    /// Merges script-registered properties from `CSS.registerProperty()`,
    /// which take precedence over `@property` rules for the same name.
    package func registering(_ registrations: [String: PropertyRegistration]) -> StyleSheet {
        guard !registrations.isEmpty else { return self }
        var updated = self
        updated.scriptRegistrations = registrations
        updated.shadowSheets = shadowSheets.mapValues { $0.registering(registrations) }
        updated.registeredProperties = Self.activeRegistrations(
            updated.registrationRules,
            at: updated.viewportWidth,
            height: updated.viewportHeight,
            overridingWith: registrations
        )
        return updated
    }

    /// Crossing a media boundary may add or remove boxes, including currently
    /// hidden elements. Between boundaries reflow can reuse the cascaded styles.
    public func mediaChanges(at width: Double) -> Bool {
        mediaChanges(width: width, height: viewportHeight)
    }

    public func mediaChanges(at size: CGSize) -> Bool {
        mediaChanges(width: size.width, height: size.height)
    }

    private func mediaChanges(width: Double, height: Double?) -> Bool {
        guard width != viewportWidth || height != viewportHeight else { return false }
        if shadowSheets.values.contains(where: { $0.mediaChanges(width: width, height: height) }) {
            return true
        }
        if !layerDeclarations.isEmpty,
            layerRanks
                != LayerRegistry.activeRanks(
                    layerDeclarations,
                    entryCount: layerCount,
                    at: width,
                    height: height
                )
        {
            return true
        }
        if registeredProperties
            != Self.activeRegistrations(
                registrationRules,
                at: width,
                height: height,
                overridingWith: scriptRegistrations
            )
        {
            return true
        }
        if keyframeRules.contains(where: {
            $0.media?.matches(viewportWidth, height: viewportHeight)
                != $0.media?.matches(width, height: height)
        }) {
            return true
        }
        let hasMediaChange: (SelectorRule) -> Bool = { rule in
            guard let media = rule.media else { return false }
            return media.matches(viewportWidth, height: viewportHeight)
                != media.matches(width, height: height)
        }
        if rules.containsRule(where: hasMediaChange) { return true }
        if pseudoElementRules.values.contains(where: { $0.containsRule(where: hasMediaChange) }) {
            return true
        }
        if slottedRules.containsRule(where: hasMediaChange) { return true }
        if slottedPseudoElementRules.values.contains(where: { $0.containsRule(where: hasMediaChange) }) {
            return true
        }
        if partRulesByName.values.contains(where: { $0.contains(where: hasMediaChange) }) { return true }
        return partPseudoElementRules.values.contains { byName in
            byName.values.contains { $0.contains(where: hasMediaChange) }
        }
    }

    public init(_ css: String, viewportWidth: Double) {
        self.init(css, viewportWidth: viewportWidth, viewportHeight: nil)
    }

    public init(_ css: String, viewport: CGSize) {
        self.init(css, viewportWidth: viewport.width, viewportHeight: viewport.height)
    }

    public init(_ css: String, viewportWidth: Double, viewportHeight: Double?) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        userStyles = nil
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewportWidth).parse(layers: &layers)
        fontFaces = parsed.fontFaces
        counterStyleRules = parsed.counterStyles
        counterStyles = CounterStyleRule.active(counterStyleRules, at: viewportWidth, height: viewportHeight)
        layerDeclarations = layers.declarations
        layerCount = layers.entries.count
        layerRanks = LayerRegistry.activeRanks(
            layerDeclarations,
            entryCount: layerCount,
            at: viewportWidth,
            height: viewportHeight
        )
        registrationRules = parsed.registrations
        keyframeRules = parsed.keyframes
        keyframes = KeyframesRule.active(
            keyframeRules,
            at: viewportWidth,
            height: viewportHeight,
            layerRanks: layerRanks
        )
        registeredProperties = Self.activeRegistrations(
            parsed.registrations,
            at: viewportWidth,
            height: viewportHeight
        )
        let indexed = Self.index(parsed.rules, actions: &userActions)
        rules = indexed.ordinary
        pseudoElementRules = indexed.pseudo
        slottedRules = indexed.slotted
        slottedPseudoElementRules = indexed.slottedPseudo
        partRulesByName = indexed.part
        partPseudoElementRules = indexed.partPseudo
        hasContainerQueries = indexed.hasContainerQueries
        hasStartingStyle = indexed.hasStartingStyle
    }

    /// Builds a sheet with an explicit user-agent origin. User-agent normal rules
    /// have lower cascade priority than author rules, so author `color: inherit`
    /// correctly replaces a default link color.
    public init(author css: String, userAgent userAgentCSS: String, viewportWidth: Double) {
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewportWidth).parse(layers: &layers)
        self.init(
            author: parsed,
            layers: layers,
            userAgent: userAgentCSS,
            viewportWidth: viewportWidth,
            viewportHeight: nil
        )
    }

    public init(author css: String, userAgent userAgentCSS: String, viewport: CGSize) {
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewport.width).parse(layers: &layers)
        self.init(
            author: parsed,
            layers: layers,
            userAgent: userAgentCSS,
            viewportWidth: viewport.width,
            viewportHeight: viewport.height
        )
    }

    package init(
        authorSheets: [ParsedAuthorStyleSheet],
        userAgent userAgentCSS: String,
        user: UserStyles? = nil,
        viewportWidth: Double,
        viewportHeight: Double? = nil
    ) {
        var author = ParsedStyleSheet()
        var layers = LayerRegistry()
        for sheet in authorSheets { author += sheet.resolved(in: &layers) }
        self.init(
            author: author,
            layers: layers,
            userAgent: userAgentCSS,
            user: user,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight
        )
    }

    private static func parsedUserAgent(_ css: String) -> ParsedStyleSheet {
        guard !css.isEmpty else { return ParsedStyleSheet() }
        if let cached = userAgentCache.withLock({ $0[css] }) { return cached }
        let parsed = CSSParser(css, viewportWidth: 0).parse(origin: .userAgent)
        userAgentCache.withLock { cache in
            if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
            cache[css] = parsed
        }
        return parsed
    }

    private init(
        author: ParsedStyleSheet,
        layers: LayerRegistry,
        userAgent userAgentCSS: String,
        user: UserStyles? = nil,
        viewportWidth: Double,
        viewportHeight: Double?
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        userStyles = user
        let ua = Self.parsedUserAgent(userAgentCSS)
        fontFaces = ua.fontFaces + author.fontFaces
        counterStyleRules = ua.counterStyles + author.counterStyles
        counterStyles = CounterStyleRule.active(counterStyleRules, at: viewportWidth, height: viewportHeight)
        layerDeclarations = layers.declarations
        layerCount = layers.entries.count
        layerRanks = LayerRegistry.activeRanks(
            layerDeclarations,
            entryCount: layerCount,
            at: viewportWidth,
            height: viewportHeight
        )
        registrationRules = ua.registrations + author.registrations
        keyframeRules = ua.keyframes + author.keyframes
        keyframes = KeyframesRule.active(
            keyframeRules,
            at: viewportWidth,
            height: viewportHeight,
            layerRanks: layerRanks
        )
        registeredProperties = Self.activeRegistrations(
            registrationRules,
            at: viewportWidth,
            height: viewportHeight
        )
        let indexed = Self.index(ua.rules + (user?.rules ?? []) + author.rules, actions: &userActions)
        if let index = user?.index { userActions.formUnion(index.userActions) }
        rules = indexed.ordinary
        pseudoElementRules = indexed.pseudo
        slottedRules = indexed.slotted
        slottedPseudoElementRules = indexed.slottedPseudo
        partRulesByName = indexed.part
        partPseudoElementRules = indexed.partPseudo
        hasContainerQueries = indexed.hasContainerQueries
        hasStartingStyle = indexed.hasStartingStyle
    }

    /// `imports` supplies the sheets that `ImportGraph` numbers for the owner.
    /// Without them, as in a constructed sheet, imports are ignored.
    package static func parseAuthorSheet(
        _ css: String,
        media: String = "",
        imports: (sequence: ImportSequence, sheets: [ParsedAuthorStyleSheet])? = nil,
        viewportWidth: Double,
        preferences: MediaPreferences = .init(),
        implicitScopeRoot: ObjectIdentifier? = nil,
        unsupported: ((String, Int, Int) -> Void)? = nil
    ) -> ParsedAuthorStyleSheet {
        let parser = CSSParser(css, viewportWidth: viewportWidth)
        parser.preferences = preferences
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
        let parsed = parser.parse(
            origin: .author,
            layers: &layers,
            media: media,
            imports: imports,
            implicitScopeRoot: implicitScopeRoot
        )
        return ParsedAuthorStyleSheet(
            parsed: parsed,
            layers: layers.entries,
            layerDeclarations: layers.declarations,
            usesDisplayMode: parser.usesDisplayMode
        )
    }

    /// SVG `image` elements and every image a declaration can show.
    /// Include images in media and interaction rules which can become active
    /// without another document load. Font requests depend on shaped text.
    package func referencedImages(in nodes: [Node]) -> Set<String> {
        var imageValues: [String: Set<String>] = [:]
        var svgImages = Set<String>()
        var pending: [RuleBucketKey: [(selector: Selector, declaration: Declaration)]] = [:]

        func collect(_ declarations: [Declaration], for selector: Selector? = nil) {
            for declaration in declarations {
                let name = declaration.name
                if imageProperties.contains(name) || name.hasPrefix("--") {
                    let value = declaration.value
                    guard value.utf8.contains(0x28) else { continue }
                    let lowerValue = value.asciiLowercased
                    guard
                        declaration.hasSubstitution || lowerValue.contains("url(")
                            || lowerValue.contains("image-set(")
                    else {
                        continue
                    }
                    if let selector {
                        pending[selector.bucketKey, default: []].append((selector, declaration))
                    } else {
                        imageValues[name, default: []].insert(value)
                    }
                }
            }
        }

        rules.forEachRule { rule in
            if rule.origin == .author { collect(rule.declarations, for: rule.selector) }
        }
        for (pseudo, buckets) in pseudoElementRules
        where pseudo != "selection" && !pseudo.hasPrefix("highlight(") {
            buckets.forEachRule { rule in
                if rule.origin == .author { collect(rule.declarations, for: rule.selector) }
            }
        }
        for node in nodes where node.isElement {
            if let style = node.attributeList["style"] { collect(CSSParser.declarations(style)) }
            if let source = node.svgImageSource { svgImages.insert(source) }
            guard !pending.isEmpty else { continue }
            func drain(_ key: RuleBucketKey) {
                guard pending[key] != nil else { return }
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
            drain(.universal)
            if let id = node.attributeList["id"], !id.isEmpty { drain(.id(id.asciiLowercased)) }
            if let classAttr = node.attributeList["class"], !classAttr.isEmpty {
                forEachSelectorToken(classAttr) { token in
                    drain(.class(String(token).asciiLowercased))
                }
            }
            drain(.tag(node.tag.asciiLowercased))
        }

        // A URL in a custom property only becomes a potential image through
        // substitution. Consume each property once, even for cyclic definitions.
        var images = svgImages
        var needed = imageProperties
        while let name = needed.popLast() {
            guard let values = imageValues.removeValue(forKey: name) else { continue }
            for value in values {
                images.formUnion(cssImageResourceURLs(in: value).map(\.value))
                needed.append(contentsOf: value.referencedCustomProperties)
            }
        }

        return images
    }

    /// The specified declarations in ordinary style rules. This is separate
    /// from cascade output because CSSOM exposes author input before matching,
    /// inheritance, shorthand expansion, and value resolution.
    package static func cssRules(in source: String, viewportWidth: Double) -> [CSSRule] {
        var rules = CSSParser(source, viewportWidth: viewportWidth, purpose: .cssOM).parse().styleRules
        let prelude = ImportPrelude(css: source)
        if !prelude.imports.isEmpty {
            rules.insert(contentsOf: prelude.imports.map(CSSRule.init), at: prelude.leadingLayerCount)
        }
        return rules
    }

    /// Unlike parsing a sheet, insertRule requires exactly one complete rule.
    package static func cssRule(
        _ text: String,
        viewportWidth: Double,
        nestingDepth: Int = 0,
        namespaces: NamespaceMap = NamespaceMap(),
        inScope: Bool = false
    ) -> CSSRule? {
        let source = CSSComponentScanner.strippingComments(text).trimmingASCIIWhitespace()
        let boundary = CSSComponentScanner.ruleBoundary(in: source, from: source.startIndex)
        let statement = source[..<(boundary ?? source.endIndex)]
        if statement.prefix(7).lowercased() == "@import" {
            // The end of the text also completes the statement.
            if let boundary, source[boundary...] != ";" { return nil }
            return StyleSheetImport(String(statement.dropFirst(7))).map(CSSRule.init)
        }
        if statement.prefix(10).lowercased() == "@namespace" {
            if let boundary, source[boundary...] != ";" { return nil }
            return CSSNamespaceRuleValue.parse(String(statement)).map(CSSRule.init)
        }
        guard let open = boundary else { return nil }
        let end = source[open] == "{" ? matchingBrace(in: source, from: open) : open
        if let end, source.index(after: end) != source.endIndex { return nil }
        if nestingDepth > 0 || inScope || !namespaces.prefixes.isEmpty || namespaces.defaultNamespace != nil {
            if source[open] == "{" {
                let prelude = source[..<open].trimmingCSSWhitespace()
                let body = String(source[source.index(after: open)..<(end ?? source.endIndex)])
                if var rule = CSSParser.declarationRule(
                    prelude: prelude,
                    body: body,
                    depth: nestingDepth,
                    namespaces: namespaces,
                    inScope: inScope
                ) {
                    if nestingDepth == 0, rule.kind.isGroup {
                        var layers = LayerRegistry()
                        let parsed = CSSParser(body, viewportWidth: viewportWidth, purpose: .cssOM).parse(
                            layers: &layers,
                            namespaces: namespaces
                        )
                        rule.children = parsed.styleRules
                    }
                    return rule
                }
                return nil
            }
            guard nestingDepth == 0 else { return nil }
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
        let trimmed = (custom || descriptor ? text[...] : CSSComponentScanner.strippingComments(text[...]))
            .trimmingASCIIWhitespaceSlice()
        guard let value = CSSComponentScanner.declarationValue(trimmed, custom: custom), !value.important,
            !rejectsNonzeroUnitlessLength(property: name, value: value.text)
        else { return nil }
        if descriptor { return FontFaceRule.descriptor(value.text, named: name) }
        return custom ? value.text : CSSParser.normalizedValue(value.text, for: name)
    }

    /// A specified value with its calculations as plain numbers and angles, for keyframes from script.
    package static func cascadedValue(_ value: String, for property: String) -> String {
        guard !containsSubstitutionFunction(value) else { return value }
        return CSSCascadedValue(value, for: property)?.text ?? value
    }

    /// The one-argument form of CSS.supports takes a supports condition, or a
    /// bare declaration that is evaluated as if it were enclosed in parentheses.
    package static func supports(_ source: String) -> Bool {
        supportsCondition(source) ?? supportsCondition("(" + source + ")") ?? false
    }

    /// CSS Conditional 3 §6. Returns nil when the text is not a valid
    /// `<supports-condition>`, which makes an `@supports` rule ignored.
    /// Unknown parenthesized or functional tests parse as false.
    package static func supportsCondition(_ source: String) -> Bool? {
        guard NativeStackLimit().hasSpace else { return nil }
        let text = source.trimmingASCIIWhitespace()
        var index = text.startIndex
        func skipWhitespace() {
            while index < text.endIndex, isCSSWhitespace(text[index]) { index = text.index(after: index) }
        }
        // Consumes a keyword followed by whitespace.
        func keyword(_ word: String) -> Bool {
            guard String(text[index...].prefix(word.count)).asciiLowercased == word else { return false }
            let next = text.index(index, offsetBy: word.count)
            guard next < text.endIndex, isCSSWhitespace(text[next]) else { return false }
            index = next
            return true
        }
        func inParens() -> Bool? {
            skipWhitespace()
            guard index < text.endIndex else { return nil }
            var name = ""
            if text[index] != "(" {
                let start = index
                while index < text.endIndex,
                    text[index].isLetter || text[index].isNumber || text[index] == "-"
                {
                    index = text.index(after: index)
                }
                name = String(text[start..<index]).asciiLowercased
                guard !name.isEmpty, index < text.endIndex, text[index] == "(" else { return nil }
            }
            guard let close = matchingParen(in: text, from: index) else { return nil }
            let inner = String(text[text.index(after: index)..<close])
            index = text.index(after: close)
            switch name {
            case "":
                if let nested = supportsCondition(inner) { return nested }
                return firstTopLevelColon(inner) != nil && supportsDeclaration(inner)
            case "selector": return ElementSelector.supports(inner)
            case "font-format": return supportsIdent(inner).map(FontFaceSource.supportsFormat) ?? false
            case "font-tech": return supportsIdent(inner).map(FontFaceSource.supportsTechnology) ?? false
            case "at-rule": return supportsAtRule(inner).map(supportedAtRules.contains) ?? false
            default: return false
            }
        }
        if keyword("not") {
            guard let operand = inParens() else { return nil }
            skipWhitespace()
            return index == text.endIndex ? !operand : nil
        }
        guard var result = inParens() else { return nil }
        var combinator: String?
        while true {
            skipWhitespace()
            if index == text.endIndex { return result }
            guard let word = ["and", "or"].first(where: keyword), combinator ?? word == word,
                let operand = inParens()
            else { return nil }
            combinator = word
            result = word == "and" ? result && operand : result || operand
        }
    }

    /// At-rules implemented by the cascade and stylesheet parser. `@charset` is excluded per
    /// CSS Conditional 5, and `@page` is CSSOM-only rather than implemented in layout.
    private static let supportedAtRules: Set<String> = [
        "@import", "@namespace", "@layer", "@media", "@container", "@supports",
        "@scope", "@starting-style", "@font-face", "@keyframes", "@-webkit-keyframes", "@property",
        "@counter-style",
    ]

    /// Parses a single `<ident-token>` inside `@supports` functions like `font-format()` / `font-tech()`.
    private static func supportsIdent(_ raw: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(raw, separator: " ").trimmingCSSWhitespace()
        return singleCSSIdentifier(trimmed[...])
    }

    /// Parses a single `<at-keyword-token>` inside `@supports at-rule()`.
    private static func supportsAtRule(_ raw: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(raw, separator: " ").trimmingCSSWhitespace()
        guard trimmed.utf8.first == 0x40 else { return nil }
        return singleCSSIdentifier(trimmed.dropFirst()).map { "@" + $0 }
    }

    private static func singleCSSIdentifier(_ source: Substring) -> String? {
        guard let first = source.first else { return nil }
        // CSS Syntax §4.3.10: an identifier cannot start with a digit, "--" is valid, lone "-" is not.
        if first.isASCII && first.isNumber { return nil }
        if first == "-", source.count == 1 { return nil }
        var output = ""
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character == "\\" {
                guard let escaped = cssEscape(in: source, at: index) else { return nil }
                output.append(escaped.character)
                index = escaped.end
            } else if !character.isASCII || character.isLetter || character.isNumber
                || character == "-" || character == "_"
            {
                output.append(character)
                index = source.index(after: index)
            } else {
                return nil
            }
        }
        return output.isEmpty ? nil : output.asciiLowercased
    }

    private static func supportsDeclaration(_ source: String) -> Bool {
        let text = source.trimmingASCIIWhitespaceSlice()
        guard let index = CSSComponentScanner.firstTopLevelColon(in: text) else { return false }
        let property = text[..<index].trimmingASCIIWhitespace()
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
        let declarations = CSSParser.specifiedDeclarations(source)
        if kind == .keyframe {
            return CSSStyleDeclaration(declarations.filter { !$0.important })
        }
        return CSSStyleDeclaration(declarations)
    }

    /// Returns computed textual values. Custom properties are included so a caller can inherit them.
    public func style(for node: Node, inheriting parent: ComputedStyle = [:]) -> ComputedStyle {
        style(for: match(node), inheriting: parent, containers: [])
    }

    package func style(
        for node: Node,
        inheriting parent: ComputedStyle = [:],
        containers: [ContainerSnapshot],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        style(for: match(node), inheriting: parent, containers: containers, rootFontSize: rootFontSize)
    }

    /// CSS Transitions 2 §5: resolves the before-change style of an element by
    /// merging matching `@starting-style` rules with regular rules in cascade order.
    package func startingStyle(
        for node: Node,
        pseudoElement: String? = nil,
        inheriting parent: ComputedStyle = [:],
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        style(
            for: match(node, pseudoElement: pseudoElement, visited: false, includeStartingStyle: true),
            inheriting: parent,
            containers: containers,
            rootFontSize: rootFontSize
        )
    }

    /// Returns all matched multi-property CSS Animations 1 effects on `node`
    /// along with the subset of animated properties overridden by an `!important`
    /// cascade declaration (which suppresses only those properties' animations).
    package func cssAnimations(
        for node: Node,
        style: ComputedStyle,
        pseudoElement: String? = nil,
        parentStyle: ComputedStyle = [:]
    ) -> (rules: [CSSAnimationEffect], importantProperties: Set<String>) {
        guard let names = style["animation-name"], names.asciiLowercased != "none",
            style["display"]?.asciiLowercased != "none"
        else { return ([], []) }

        let matched = match(node, pseudoElement: pseudoElement)
        var nameCandidates = cascadeCandidates(for: matched) {
            $0.name == "animation-name" || $0.name == "all"
        }
        if let resets = nameCandidates.removeValue(forKey: "all") {
            nameCandidates["animation-name", default: []] += resets
        }
        var scope = matched.scope
        if Candidate.winner(nameCandidates["animation-name"] ?? [])?.fromHost == true {
            scope = node.shadowRoot.map(ObjectIdentifier.init)
        }
        let sheet = scope.flatMap { shadowSheets[$0] } ?? self
        let rules = Self.cssAnimationEffects(
            style: style,
            parentStyle: parentStyle,
            rules: sheet.keyframes,
            registrations: sheet.registeredProperties,
            element: sheet.elementContext(for: style, inheriting: parentStyle)
        )
        guard !rules.isEmpty else { return ([], []) }

        var animatedProps = Set<String>()
        for rule in rules {
            animatedProps.formUnion(rule.animatedProperties)
        }
        guard !animatedProps.isEmpty else { return (rules, []) }

        let flexLonghands = ["flex-grow", "flex-shrink", "flex-basis"]
        let animatesFlex = flexLonghands.contains { animatedProps.contains($0) }
        var propCandidates = cascadeCandidates(for: matched) {
            animatedProps.contains($0.name) || $0.name == "all" || (animatesFlex && $0.name == "flex")
        }
        if let flexDecls = propCandidates.removeValue(forKey: "flex") {
            for prop in flexLonghands where animatedProps.contains(prop) {
                propCandidates[prop, default: []] += flexDecls
            }
        }
        if let resets = propCandidates.removeValue(forKey: "all") {
            for prop in animatedProps {
                propCandidates[prop, default: []] += resets
            }
        }
        var importantProperties = Set<String>()
        for prop in animatedProps {
            if Candidate.winner(propCandidates[prop] ?? [])?.important == true {
                importantProperties.insert(prop)
            }
        }
        return (rules, importantProperties)
    }

    /// Selector matches depend on the DOM. Keep them separate from media
    /// conditions, which change as the same document is resized.
    public struct MatchedRules: Sendable {
        fileprivate struct ScopedRules: Sendable {
            let rules: [SelectorRule]
            let contextOrder: Int
            let fromHost: Bool
        }

        fileprivate let scope: ObjectIdentifier?
        fileprivate let rules: [SelectorRule]
        fileprivate var scopedRules: [ScopedRules] = []
        fileprivate let inline: [Declaration]
        fileprivate let presentation: [Declaration]
        fileprivate let isHTMLTable: Bool
        fileprivate let quirksMode: Bool
        /// The element is collapsed, or the shared index hides it. Rules of the index have no number
        /// among those of the sheet.
        fileprivate var isHidden = false
        package var isEmpty: Bool {
            !isHidden && rules.isEmpty && scopedRules.isEmpty && inline.isEmpty && presentation.isEmpty
        }

        /// Source order uniquely identifies a selector within one indexed sheet.
        /// Element-specific declarations and additional scopes need their own cascade.
        package func matchesSameRules(as other: MatchedRules) -> Bool {
            scope == other.scope && isHidden == other.isHidden && isHTMLTable == other.isHTMLTable
                && quirksMode == other.quirksMode && scopedRules.isEmpty
                && other.scopedRules.isEmpty
                && inline.isEmpty && other.inline.isEmpty
                && presentation.isEmpty && other.presentation.isEmpty
                && rules.count == other.rules.count
                && rules.elementsEqual(other.rules) {
                    $0.sourceOrder == $1.sourceOrder && $0.scopeProximity == $1.scopeProximity
                }
        }
    }

    /// Matches ordinary element rules or the generated pseudo-element attached
    /// to this element. Generated boxes are layout artifacts, so selectors
    /// continue to match the originating DOM node.
    public func match(_ node: Node, pseudoElement: String? = nil) -> MatchedRules {
        match(node, pseudoElement: pseudoElement, visited: false)
    }

    /// Only box construction can skip a matched pseudo-element's style. CSSOM
    /// still needs its other properties even when no box is generated.
    package func matchGeneratedContent(_ node: Node, pseudoElement: String) -> MatchedRules? {
        let matched = match(node, pseudoElement: pseudoElement)
        // Content is not inherited by default, but 'all: inherit' can set it.
        // Inline and presentation declarations only apply to the element itself.
        func setsContent(_ rule: SelectorRule) -> Bool {
            rule.declarations.contains { $0.name == "content" || $0.name == "all" }
        }
        guard
            matched.rules.contains(where: setsContent)
                || matched.scopedRules.contains(where: { $0.rules.contains(where: setsContent) })
        else { return nil }
        return matched
    }

    /// Keep history-dependent selector matches out of style queries, layout,
    /// resource discovery and the ordinary matched-rule cache.
    package func visitedTextColor(
        for node: Node,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot]
    ) -> String? {
        let rules = match(node, pseudoElement: nil, visited: true)
        return style(for: rules, inheriting: parent, containers: containers)["color"]
    }

    private func match(
        _ node: Node,
        pseudoElement: String?,
        visited: Bool,
        includeStartingStyle: Bool = false
    ) -> MatchedRules {
        let root = node.root(composed: false)
        let inShadow = root.shadowOptions != nil
        let scope = inShadow ? ObjectIdentifier(root) : nil
        let local = scope.flatMap { shadowSheets[$0] }
        let ownRules: [SelectorRule]
        if inShadow {
            if let local {
                ownRules = local.matchedRules(
                    for: node,
                    pseudoElement: pseudoElement,
                    host: root.documentFragmentHost,
                    visited: visited,
                    includeStartingStyle: includeStartingStyle
                )
            } else {
                // CSS Scoping §3: user-agent and user rules still apply inside
                // shadow trees even when no shadow-scoped author sheet exists.
                ownRules = matchedRules(
                    for: node,
                    pseudoElement: pseudoElement,
                    host: root.documentFragmentHost,
                    visited: visited,
                    userAgentOnly: true,
                    includeStartingStyle: includeStartingStyle
                )
            }
        } else {
            ownRules = matchedRules(
                for: node,
                pseudoElement: pseudoElement,
                host: nil,
                visited: visited,
                includeStartingStyle: includeStartingStyle
            )
        }
        var result = MatchedRules(
            scope: local == nil ? nil : scope,
            rules: ownRules,
            inline: pseudoElement == nil ? node.attributeList["style"].map(CSSParser.declarations) ?? [] : [],
            presentation: pseudoElement == nil ? presentationDeclarations(node) : [],
            isHTMLTable: pseudoElement == nil && node.namespace == .html && node.tag == "table",
            quirksMode: node.nodeDocument?.quirksMode == true
        )
        if !node.hidingReasons.isEmpty {
            result.isHidden = pseudoElement == nil
        } else if !inShadow, let userStyles {
            result.isHidden = userStyles.hides(node, pseudoElement: pseudoElement)
        }
        // A nested component is both an element in its parent's tree and
        // the host in its own. Each tree contributes rules independently.
        if let shadow = node.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
            let hostMatched = inner.matchedRules(
                for: node,
                pseudoElement: pseudoElement,
                host: node,
                includeStartingStyle: includeStartingStyle
            )
            if !hostMatched.isEmpty {
                result.scopedRules.append(.init(rules: hostMatched, contextOrder: 1, fromHost: true))
            }
        }
        // CSS Scoping §3.2: match `::slotted()` rules from shadow trees the element is slotted into.
        if !shadowSheets.isEmpty, node.isElement {
            var slot = node.assignedSlot
            var depth = 1
            while let currentSlot = slot {
                let slotRoot = currentSlot.root(composed: false)
                if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)] {
                    let matched = slotSheet.matchedSlottedRules(
                        for: node,
                        slot: currentSlot,
                        pseudoElement: pseudoElement,
                        host: slotRoot.documentFragmentHost,
                        includeStartingStyle: includeStartingStyle
                    )
                    if !matched.isEmpty {
                        result.scopedRules.append(
                            .init(rules: matched, contextOrder: depth, fromHost: false)
                        )
                    }
                }
                slot = currentSlot.assignedSlot
                depth += 1
            }
        }
        // CSS Shadow Parts §2: match `::part()` rules from outer trees (including `exportparts`).
        if inShadow, node.isElement, let partAttr = node.attributeList["part"], !partAttr.isEmpty {
            var exposed = Set<String>()
            forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
            var currentShadowRoot: Node? = root
            var depth = -1
            while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                let host = shadowRoot.documentFragmentHost
            {
                let outerRoot = host.root(composed: false)
                let outerInShadow = outerRoot.shadowOptions != nil
                let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                if let outerSheet {
                    let matched = outerSheet.matchedPartRules(
                        for: node,
                        host: host,
                        exposedParts: exposed,
                        pseudoElement: pseudoElement,
                        outerShadowHost: outerInShadow ? outerRoot.documentFragmentHost : nil,
                        includeStartingStyle: includeStartingStyle
                    )
                    if !matched.isEmpty {
                        result.scopedRules.append(
                            .init(rules: matched, contextOrder: depth, fromHost: false)
                        )
                    }
                }
                if outerInShadow, let exportAttr = host.attributeList["exportparts"], !exportAttr.isEmpty {
                    exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                    currentShadowRoot = outerRoot
                    depth -= 1
                } else {
                    break
                }
            }
        }
        return result
    }

    private func matchedRules(
        for node: Node,
        pseudoElement: String?,
        host: Node?,
        visited: Bool = false,
        userAgentOnly: Bool = false,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let buckets: RuleBuckets
        if let pseudoElement {
            guard node.isElement, let pseudoBuckets = pseudoElementRules[pseudoElement] else { return [] }
            buckets = pseudoBuckets
        } else {
            buckets = rules
        }
        guard !buckets.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        var ancestors = AncestorCheck(node, shadowHost: host)
        buckets.forEachCandidate(for: node) { rule in
            if rule.isStartingStyle, !includeStartingStyle { return }
            if userAgentOnly, rule.origin != .userAgent, rule.origin != .user { return }
            guard ancestors.mayMatch(rule.selector) else { return }
            if rule.scopes.isEmpty {
                if rule.selector.matchesOriginating(node, shadowHost: host, visited: visited) {
                    matches.append(rule)
                }
            } else if let proximity = Self.matchScopes(
                rule.scopes,
                for: node,
                selector: rule.selector,
                shadowHost: host,
                visited: visited
            ) {
                var matchedRule = rule
                matchedRule.scopeProximity = proximity
                matches.append(matchedRule)
            }
        }
        // Each index bucket is ordered, but matches can come from several buckets.
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    /// CSS Scoping 1 §2.5: evaluates `@scope` boundaries and returns the hop distance from `node`
    /// to its nearest matching innermost scope root, or `nil` if `node` is outside scope.
    private static func matchScopes(
        _ scopes: [ScopeCondition],
        for node: Node,
        selector: Selector,
        shadowHost: Node?,
        visited: Bool
    ) -> Int? {
        var chain: [Node] = []
        var current: Node? = node
        while let element = current {
            if element.isElement { chain.append(element) }
            if let shadowHost {
                if element === shadowHost { break }
                current = element.parent === shadowHost.shadowRoot ? shadowHost : element.parent
            } else {
                current = element.parent
            }
        }
        guard !chain.isEmpty else { return nil }

        func isScopeRoot(_ condition: ScopeCondition, at rootIndex: Int) -> Bool {
            let root = chain[rootIndex]
            if let start = condition.start {
                guard
                    start.contains(where: {
                        $0.matchesOriginating(root, shadowHost: shadowHost, visited: visited)
                    })
                else { return false }
            } else if let implicitRoot = condition.implicitRoot {
                guard ObjectIdentifier(root) == implicitRoot else { return false }
            } else {
                guard rootIndex == chain.count - 1 else { return false }
            }
            if let end = condition.end {
                for index in 0...rootIndex {
                    if end.contains(where: {
                        $0.matchesOriginating(
                            chain[index],
                            scope: root,
                            shadowHost: shadowHost,
                            visited: visited
                        )
                    }) {
                        return false
                    }
                }
            }
            return true
        }

        func outerScopesHold(from scopeIndex: Int, minRootIndex: Int) -> Bool {
            guard scopeIndex >= 0 else { return true }
            let condition = scopes[scopeIndex]
            for index in minRootIndex..<chain.count where isScopeRoot(condition, at: index) {
                if outerScopesHold(from: scopeIndex - 1, minRootIndex: index) { return true }
            }
            return false
        }

        let innermost = scopes[scopes.count - 1]
        for rootIndex in chain.indices where isScopeRoot(innermost, at: rootIndex) {
            guard
                selector.matchesOriginating(
                    node,
                    scope: chain[rootIndex],
                    shadowHost: shadowHost,
                    visited: visited
                )
            else { continue }
            if scopes.count == 1 || outerScopesHold(from: scopes.count - 2, minRootIndex: rootIndex) {
                return rootIndex
            }
        }
        return nil
    }

    private func matchedSlottedRules(
        for node: Node,
        slot: Node,
        pseudoElement: String?,
        host: Node?,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let buckets: RuleBuckets
        if let pseudoElement {
            guard let pseudoBuckets = slottedPseudoElementRules[pseudoElement] else { return [] }
            buckets = pseudoBuckets
        } else {
            buckets = slottedRules
        }
        guard !buckets.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        buckets.forEachCandidate(for: node) { rule in
            if rule.isStartingStyle, !includeStartingStyle { return }
            if rule.selector.matchesSlotted(node, slot: slot, shadowHost: host) {
                matches.append(rule)
            }
        }
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    private func matchedPartRules(
        for partElement: Node,
        host: Node,
        exposedParts: Set<String>,
        pseudoElement: String?,
        outerShadowHost: Node?,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let byName: [String: [SelectorRule]]
        if let pseudoElement {
            guard let pseudoMap = partPseudoElementRules[pseudoElement] else { return [] }
            byName = pseudoMap
        } else {
            byName = partRulesByName
        }
        guard !byName.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        for token in exposedParts {
            guard let candidates = byName[token] else { continue }
            for rule in candidates
            where (includeStartingStyle || !rule.isStartingStyle)
                && rule.selector.matchesPart(
                    partElement,
                    host: host,
                    exposedParts: exposedParts,
                    outerShadowHost: outerShadowHost
                )
            {
                matches.append(rule)
            }
        }
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    /// CSS Shadow Parts §3: maps exposed part names through a host's `exportparts`
    /// comma-separated `ident` / `inner : outer` list.
    private static func mappedExportParts(_ exposed: Set<String>, exportAttr: String) -> Set<String> {
        var result = Set<String>()
        for entry in exportAttr.split(separator: ",") {
            let trimmed = entry.trimmingASCIIWhitespaceSlice()
            guard !trimmed.isEmpty else { continue }
            if let colon = trimmed.firstIndex(of: ":") {
                let inner = String(trimmed[..<colon].trimmingASCIIWhitespaceSlice())
                let outer = String(trimmed[trimmed.index(after: colon)...].trimmingASCIIWhitespaceSlice())
                if !inner.isEmpty, !outer.isEmpty, exposed.contains(inner) {
                    result.insert(outer)
                }
            } else {
                let name = String(trimmed)
                if exposed.contains(name) {
                    result.insert(name)
                }
            }
        }
        return result
    }

    package func hasHighlightStyle(named name: String) -> Bool {
        pseudoElementRules["highlight(\(name))"] != nil
    }

    /// Resolve highlight colors for a DOM element after its ordinary style.
    package func selectionStyle(
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle = SelectionStyle()
    ) -> SelectionStyle {
        highlightStyle(
            pseudoElement: "selection",
            for: node,
            originatingStyle: originatingStyle,
            inheriting: parent
        )
    }

    /// Resolve `::highlight(<name>)` colors for a DOM element after its ordinary style.
    package func highlightStyle(
        named name: String,
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle = SelectionStyle()
    ) -> SelectionStyle {
        highlightStyle(
            pseudoElement: "highlight(\(name))",
            for: node,
            originatingStyle: originatingStyle,
            inheriting: parent
        )
    }

    private func highlightStyle(
        pseudoElement: String,
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle
    ) -> SelectionStyle {
        let matched = match(node, pseudoElement: pseudoElement)
        guard !matched.isEmpty else { return parent }
        var candidates = cascadeCandidates(for: matched) { declaration in
            let name = declaration.name
            return name == "all" || name == "color" || name == "background-color" || name.hasPrefix("--")
        }
        if let resets = candidates.removeValue(forKey: "all") {
            applyAll(resets, to: &candidates, inheriting: originatingStyle, highlight: true)
        }
        let rollback = SubstitutedRollback { candidates[$0] ?? [] }
        return SelectionStyle(
            declarations: candidates.compactMapValues { Candidate.winner($0)?.declaration },
            originatingStyle: originatingStyle,
            inheriting: parent,
            registrations: registeredProperties,
            isDark: CSSElementContext.usesDarkScheme(
                originatingStyle["color-scheme"],
                prefersDark: prefersDark
            ),
            rollBack: rollback.next
        )
    }

    private func cascadeCandidates(
        for matched: MatchedRules,
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16,
        including includes: (Declaration) -> Bool = { _ in true }
    ) -> [String: [Candidate]] {
        var candidates: [String: [Candidate]] = [:]
        if matched.isHidden, includes(Candidate.hiding.declaration) {
            candidates["display"] = [.hiding]
        }
        // HTML §15.3.10: quirks-mode tables reset inherited typography and alignment.
        if matched.isHTMLTable && matched.quirksMode {
            for declaration in tableQuirksResetDeclarations where includes(declaration) {
                candidates[declaration.name, default: []].append(
                    Candidate(
                        declaration: declaration,
                        layer: .unlayered,
                        inline: false,
                        origin: .userAgent,
                        specificity: 0,
                        order: 0
                    )
                )
            }
        }
        // SVG 2 §6.6. Presentation attributes precede every author rule, including layered rules.
        for declaration in matched.presentation where includes(declaration) {
            candidates[declaration.name, default: []].append(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: false,
                    origin: .presentation,
                    specificity: 0,
                    order: 0
                )
            )
        }
        var sourceOrder = 0
        func appendRules(_ rules: [SelectorRule], contextOrder: Int, fromHost: Bool) {
            for rule in rules
            where rule.mediaMatches(viewportWidth, height: viewportHeight)
                && rule.containerMatches(containers, rootFontSize: rootFontSize)
            {
                let specificity = rule.selector.specificity
                for declaration in rule.declarations where includes(declaration) {
                    sourceOrder += 1
                    candidates[declaration.name, default: []].append(
                        Candidate(
                            declaration: declaration,
                            layer: rankedLayer(rule.layer, origin: rule.origin),
                            inline: false,
                            origin: rule.origin,
                            specificity: specificity,
                            scopeProximity: rule.scopeProximity,
                            order: sourceOrder,
                            rule: rule.styleRule,
                            contextOrder: contextOrder,
                            fromHost: fromHost
                        )
                    )
                }
            }
        }
        appendRules(matched.rules, contextOrder: 0, fromHost: false)
        for scoped in matched.scopedRules {
            appendRules(scoped.rules, contextOrder: scoped.contextOrder, fromHost: scoped.fromHost)
        }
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
        inheriting parent: ComputedStyle,
        highlight: Bool = false
    ) {
        var resets = declarations
        // Custom properties are independent of the reset. Resolve a pending
        // substitution once before deciding which layer or origin it affects.
        if resets.contains(where: { $0.declaration.value.contains("(") }) {
            let custom = candidates.filter { $0.key.hasPrefix("--") }
            // Custom properties keep their tokens.
            var needingElement: [String] = []
            let values = cascadedValues(custom, inheriting: parent, needingElement: &needingElement)
            for index in resets.indices where resets[index].declaration.value.contains("(") {
                var resolver = CustomPropertyResolver(
                    values: values.customProperties,
                    registrations: registeredProperties
                )
                let value = resolver.substituting(resets[index].declaration.value)?.lowercased() ?? ""
                resets[index].declaration = Declaration(
                    name: "all",
                    value: CSSPropertyValue.cssWideKeywords.contains(value) ? value : "unset",
                    important: resets[index].important
                )
            }
        }
        var properties: Set<String> =
            highlight
            ? ["color", "background-color"] : Set(candidates.keys).union(parent.names)
        if !highlight { properties.insert("color") }
        for name in properties
        where name != "direction" && name != "unicode-bidi" && !name.hasPrefix("--") {
            candidates[name, default: []] += resets
        }
    }

    /// Flat single-pass cascade that tracks only the winning candidate per property.
    /// Falls back to per-property history only when a keyword that rolls back or an `all` declaration appears.
    private func cascadeWinners(
        for matched: MatchedRules,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> (winners: [String: Candidate], hasAll: Bool) {
        var winners: [String: Candidate] = [:]
        var needsHistory = Set<String>()
        var hasAll = false

        @inline(__always)
        func record(_ candidate: Candidate) {
            let name = candidate.declaration.name
            if name == "all" {
                hasAll = true
                return
            }
            if candidate.declaration.wideKeyword?.rollsBack == true { needsHistory.insert(name) }
            if let existing = winners[name] {
                if existing.precedes(candidate) { winners[name] = candidate }
            } else {
                winners[name] = candidate
            }
        }

        if matched.isHidden { record(.hiding) }
        // HTML §15.3.10: quirks-mode tables reset inherited typography and alignment.
        if matched.isHTMLTable && matched.quirksMode {
            for declaration in tableQuirksResetDeclarations {
                record(
                    Candidate(
                        declaration: declaration,
                        layer: .unlayered,
                        inline: false,
                        origin: .userAgent,
                        specificity: 0,
                        order: 0
                    )
                )
            }
        }
        // SVG 2 §6.6. Presentation attributes precede every author rule, including layered rules.
        for declaration in matched.presentation {
            record(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: false,
                    origin: .presentation,
                    specificity: 0,
                    order: 0
                )
            )
        }
        var sourceOrder = 0
        func appendRules(_ rules: [SelectorRule], contextOrder: Int, fromHost: Bool) {
            for rule in rules
            where rule.mediaMatches(viewportWidth, height: viewportHeight)
                && rule.containerMatches(containers, rootFontSize: rootFontSize)
            {
                let specificity = rule.selector.specificity
                for declaration in rule.declarations {
                    sourceOrder += 1
                    record(
                        Candidate(
                            declaration: declaration,
                            layer: rankedLayer(rule.layer, origin: rule.origin),
                            inline: false,
                            origin: rule.origin,
                            specificity: specificity,
                            scopeProximity: rule.scopeProximity,
                            order: sourceOrder,
                            rule: rule.styleRule,
                            contextOrder: contextOrder,
                            fromHost: fromHost
                        )
                    )
                }
            }
        }
        appendRules(matched.rules, contextOrder: 0, fromHost: false)
        for scoped in matched.scopedRules {
            appendRules(scoped.rules, contextOrder: scoped.contextOrder, fromHost: scoped.fromHost)
        }
        for declaration in matched.inline {
            sourceOrder += 1
            record(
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
        if !hasAll && !needsHistory.isEmpty {
            let history = cascadeCandidates(
                for: matched,
                containers: containers,
                rootFontSize: rootFontSize
            ) { needsHistory.contains($0.name) }
            for name in needsHistory {
                if let resolved = Candidate.winner(history[name] ?? []) {
                    winners[name] = resolved
                } else {
                    winners.removeValue(forKey: name)
                }
            }
        }
        return (winners, hasAll)
    }

    private func cascadedValues(
        _ candidates: [String: [Candidate]],
        inheriting parent: ComputedStyle,
        needingElement: inout [String]
    ) -> ComputedStyle {
        var winners: [String: Candidate] = [:]
        winners.reserveCapacity(candidates.count)
        for (name, choices) in candidates {
            winners[name] = Candidate.winner(choices)
        }
        return cascadedValues(winners: winners, inheriting: parent, needingElement: &needingElement) {
            candidates[$0] ?? []
        }
    }

    /// `history` supplies every candidate of a property, for a substitution that rolls back.
    /// `needingElement` receives the properties whose values `CSSElementContext` has to compute.
    private func cascadedValues(
        winners: [String: Candidate],
        inheriting parent: ComputedStyle,
        needingElement: inout [String],
        history: (String) -> [Candidate]
    ) -> ComputedStyle {
        let hasRegistrations = !registeredProperties.isEmpty
        // Unregistered custom properties inherit universally. A registration can
        // opt out while still exposing its initial value to var().
        var result = ComputedStyle(
            properties: parent.properties.filter { inheritedProperties.contains($0.key) },
            customProperties: parent.customProperties
        )
        for (name, registration) in registeredProperties {
            if !registration.inherits || result[name] == nil {
                result[name] = registration.initialValue
                if registration.needsElement(result[name]) { needingElement.append(name) }
            }
        }
        var deferred: [Declaration] = []
        for (name, winner) in winners {
            let declaration = winner.declaration
            switch declaration.wideKeyword {
            case .inherit:
                result[name] =
                    parent[name] ?? (hasRegistrations ? registeredProperties[name]?.initialValue : nil)
                if hasRegistrations, let registration = registeredProperties[name],
                    registration.needsElement(result[name])
                {
                    needingElement.append(name)
                }
            case .initial:
                result[name] =
                    name == "color"
                    ? "black"
                    : (hasRegistrations ? registeredProperties[name]?.initialValue : nil)
                if hasRegistrations, let registration = registeredProperties[name],
                    registration.needsElement(result[name])
                {
                    needingElement.append(name)
                }
            case .unset:
                let registration = hasRegistrations ? registeredProperties[name] : nil
                let inherits =
                    registration?.inherits ?? (name.hasPrefix("--") || inheritedProperties.contains(name))
                result[name] = (inherits ? parent[name] : nil) ?? registration?.initialValue
                if let registration, registration.needsElement(result[name]) {
                    needingElement.append(name)
                }
            case .revert, .revertLayer, .revertRule:
                break
            case nil:
                if declaration.hasSubstitution {
                    result[name] = declaration.value
                    deferred.append(declaration)
                } else if hasRegistrations, let registration = registeredProperties[name] {
                    result[name] =
                        registration.normalizedValue(declaration.value)
                        ?? (registration.inherits ? parent[name] : nil)
                        ?? registration.initialValue
                    if registration.needsElement(result[name]) { needingElement.append(name) }
                } else {
                    result[name] = declaration.value
                    if declaration.needsElement { needingElement.append(name) }
                }
            }
        }
        if !deferred.isEmpty {
            withoutActuallyEscaping(history) {
                resolveVariables(
                    deferred,
                    in: &result,
                    inheriting: parent,
                    needingElement: &needingElement,
                    rollback: SubstitutedRollback(history: $0)
                )
            }
        }
        return result
    }

    public func style(for matched: MatchedRules, inheriting parent: ComputedStyle) -> ComputedStyle {
        style(for: matched, inheriting: parent, containers: [])
    }

    package func style(
        for matched: MatchedRules,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        if let scope = matched.scope, let sheet = shadowSheets[scope] {
            return sheet.style(
                for: matched,
                inheriting: parent,
                containers: containers,
                rootFontSize: rootFontSize
            )
        }
        var result: ComputedStyle
        var needingElement: [String] = []
        let cascade = cascadeWinners(
            for: matched,
            containers: containers,
            rootFontSize: rootFontSize
        )
        var winners = cascade.winners
        if cascade.hasAll {
            var candidates = cascadeCandidates(
                for: matched,
                containers: containers,
                rootFontSize: rootFontSize
            )
            if let resets = candidates.removeValue(forKey: "all") {
                applyAll(resets, to: &candidates, inheriting: parent)
            }
            result = cascadedValues(candidates, inheriting: parent, needingElement: &needingElement)
            for name in ["font-family", "font-size", "padding-left", "padding-right", "text-align"] {
                winners[name] = Candidate.winner(candidates[name] ?? [])
            }
        } else {
            result = cascadedValues(
                winners: winners,
                inheriting: parent,
                needingElement: &needingElement
            ) { name in
                cascadeCandidates(for: matched, containers: containers, rootFontSize: rootFontSize) {
                    $0.name == name
                }[name] ?? []
            }
        }
        let fontSize = winners["font-size"]?.declaration
        if fontSize != nil || winners["font-family"] != nil {
            CSSFontSize.compute(in: &result, inheriting: parent, declaration: fontSize)
        } else {
            result.fontSizeBasis = parent.fontSizeBasis
        }
        if !needingElement.isEmpty {
            let element = elementContext(
                for: result,
                inheriting: parent,
                containers: containers,
                rootFontSize: rootFontSize
            )
            // Compute `color` before registered custom properties so `<color>` values using `currentColor`
            // observe the element's final computed color (e.g. after `light-dark()`).
            var computedColor = false
            for name in needingElement where name == "color" && !computedColor {
                element.compute(name, in: &result)
                computedColor = true
            }
            for name in needingElement where name != "color" && !name.hasPrefix("--") {
                element.compute(name, in: &result)
            }
            var computedCustom = Set<String>()
            for name in needingElement where name.hasPrefix("--") && computedCustom.insert(name).inserted {
                if let registration = registeredProperties[name], let value = result[name] {
                    result[name] = registration.computedValue(
                        value,
                        using: element,
                        elementColor: result["color"]
                    )
                }
            }
        }
        result["font-width"] = CSSFontWidth.computed(result["font-width"], inheriting: parent["font-width"])
        result["font-weight"] = CSSFontWeight.computed(
            result["font-weight"],
            inheriting: parent["font-weight"]
        )
        if matched.isHTMLTable, winners["text-align"] == nil,
            let inherited = result["text-align"],
            inherited == "-webkit-left" || inherited == "-webkit-right" || inherited == "-webkit-center"
        {
            result["text-align"] = "start"
        }
        if result["text-align"] == "match-parent" {
            // CSS Text 3 §6.1. The direction of the parent decides the side.
            let inherited = parent["text-align"] ?? "start"
            let rtl = parent["direction"] == "rtl"
            result["text-align"] =
                switch inherited {
                // HTML §15.3.10. Only the default style of header cells declares this value. They are
                // centered unless the parent sets another alignment.
                case _ where winners["text-align"]?.origin == .userAgent:
                    inherited == "start" ? "center" : inherited
                case "start": rtl ? "right" : "left"
                case "end": rtl ? "left" : "right"
                default: inherited
                }
        }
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
        // HTML §15.3.8 pads a list at its inline start. The cascade stores that side as the left one, so
        // the default moves when the list is right to left, unless the page sets the right side.
        if result["direction"]?.asciiLowercased == "rtl", let start = winners["padding-left"],
            start.origin == .userAgent, start.declaration.isInlineStart
        {
            result["padding-left"] = nil
            if winners["padding-right"] == nil { result["padding-right"] = start.declaration.value }
        }
        return resolvingFloat(in: result)
    }

    private func elementContext(
        for style: ComputedStyle,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16
    ) -> CSSElementContext {
        func lengths(fontSize: Double) -> CSSLength {
            CSSLength(
                fontSize: fontSize,
                viewport: CGSize(width: viewportWidth, height: viewportHeight ?? 0),
                rootFontSize: rootFontSize,
                containerWidth: containers.first { $0.width != nil }?.width,
                containerHeight: containers.first { $0.height != nil }?.height
            )
        }
        let initial = lengths(fontSize: 16)
        let parentSize = parent["font-size"].flatMap { initial.resolve($0, basis: 16) } ?? 16
        let size = style["font-size"].flatMap { lengths(fontSize: parentSize).resolve($0, basis: parentSize) }
        let elementSize = size ?? parentSize
        let effectiveRoot = parent.isEmpty ? elementSize : rootFontSize
        let elementLengths = CSSLength(
            fontSize: elementSize,
            viewport: CGSize(width: viewportWidth, height: viewportHeight ?? 0),
            rootFontSize: effectiveRoot,
            containerWidth: containers.first { $0.width != nil }?.width,
            containerHeight: containers.first { $0.height != nil }?.height
        )
        return CSSElementContext(
            lengths: elementLengths,
            isDark: CSSElementContext.usesDarkScheme(style["color-scheme"], prefersDark: prefersDark),
            inheritedColor: parent["color"]
        )
    }

    private func resolveVariables(
        _ deferred: [Declaration],
        in result: inout ComputedStyle,
        inheriting parent: ComputedStyle,
        needingElement: inout [String],
        rollback: SubstitutedRollback
    ) {
        var resolver = CustomPropertyResolver(
            values: result.customProperties,
            inherited: parent.customProperties,
            registrations: registeredProperties,
            rollBack: rollback.next
        )
        for declaration in deferred where declaration.name.hasPrefix("--") {
            let name = declaration.name
            let registration = registeredProperties[name]
            result[name] =
                resolver.resolve(name) ?? (registration?.inherits == true ? parent[name] : nil)
                ?? registration?.initialValue
            if registration?.needsElement(result[name]) == true { needingElement.append(name) }
        }
        // A shorthand with a pending substitution participates in the cascade as individual
        // longhands, but its token stream can only be parsed after substitution.
        var expansions: [PendingShorthand: [Declaration]] = [:]
        for var declaration in deferred where !declaration.name.hasPrefix("--") {
            let name = declaration.name
            let inherited = inheritedProperties.contains(name) ? parent[name] : nil
            // A substitution can roll back to a declaration that needs its own substitution.
            while true {
                let value: String?
                var needsElement = false
                if let shorthand = declaration.pendingShorthand {
                    let pending = PendingShorthand(name: shorthand, value: declaration.value)
                    if expansions[pending] == nil {
                        expansions[pending] =
                            resolver.substituting(declaration.value).map {
                                CSSParser.expand(name: shorthand, value: $0, important: declaration.important)
                            } ?? []
                    }
                    let longhand = expansions[pending]?.first { $0.name == name }
                    value = longhand?.value
                    needsElement = longhand?.needsElement ?? false
                } else if declaration.hasSubstitution {
                    // A substituted value must still match the property's grammar.
                    // If it doesn't, the cascade has already selected the winner.
                    let cascaded = resolver.substituting(declaration.value).flatMap { value in
                        CSSPropertyValue.normalized(value, for: name).flatMap {
                            CSSCascadedValue(storesNormalizedSubstitution(name) ? $0 : value, for: name)
                        }
                    }
                    value = cascaded?.text
                    needsElement = cascaded?.needsElement ?? false
                } else {
                    value = declaration.value
                    needsElement = declaration.needsElement
                }
                switch value.flatMap(CSSWideKeyword.init(substituted:)) {
                case .inherit: result[name] = parent[name]
                case .initial:
                    result[name] = name == "color" ? "black" : nil
                    if name == "font-size" { result.declaredFontSize = CSSFontSize.initial }
                case .unset: result[name] = inherited
                case let keyword?:
                    if let next = rollback.next(name, keyword) {
                        declaration = next
                        continue
                    }
                    result[name] = inherited
                case nil:
                    result[name] = value ?? inherited
                    if name == "font-size" { result.declaredFontSize = value }
                    if needsElement { needingElement.append(name) }
                }
                break
            }
        }
    }

    private func storesNormalizedSubstitution(_ name: String) -> Bool {
        name == "display" || name == "image-rendering" || name == "overflow-x" || name == "overflow-y"
            || name == "text-overflow"
            || name == "position"
            || name.hasPrefix("animation-") || name.hasPrefix("transition-")
            || CSSFontProperties.validates(name)
            || CSSPropertyValue.lineProperties.contains(name)
            || name.hasPrefix("counter-") || name.hasPrefix("list-style-")
    }

    private func resolvingFloat(in style: ComputedStyle) -> ComputedStyle {
        guard let value = style["float"] else { return style }
        var result = style
        switch style["position"]?.asciiLowercased {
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
                var ancestors = AncestorCheck(element, shadowHost: host)
                sheet.forEachCandidateIncludingPseudoElements(for: element) { rule in
                    guard !rule.selector.userActions.isEmpty,
                        rule.mediaMatches(viewportWidth, height: viewportHeight),
                        ancestors.mayMatch(rule.selector)
                    else { return }
                    candidates.append(.init(node: element, selector: rule.selector, host: host))
                }
                sheet.userStyles?.forEachCandidate(for: element) { rule in
                    guard !rule.selector.userActions.isEmpty else { return }
                    candidates.append(.init(node: element, selector: rule.selector, host: nil))
                }
                if element.isElement {
                    var slot = element.assignedSlot
                    while let currentSlot = slot {
                        let slotRoot = currentSlot.root(composed: false)
                        if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)] {
                            slotSheet.forEachSlottedCandidateIncludingPseudoElements(for: element) { rule in
                                guard !rule.selector.userActions.isEmpty,
                                    rule.mediaMatches(viewportWidth, height: viewportHeight)
                                else { return }
                                candidates.append(
                                    .init(
                                        slottedNode: element,
                                        slot: currentSlot,
                                        selector: rule.selector,
                                        host: slotRoot.documentFragmentHost
                                    )
                                )
                            }
                        }
                        slot = currentSlot.assignedSlot
                    }
                    if root.shadowOptions != nil, let partAttr = element.attributeList["part"],
                        !partAttr.isEmpty
                    {
                        var exposed = Set<String>()
                        forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
                        var currentShadowRoot: Node? = root
                        while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                            let shadowHost = shadowRoot.documentFragmentHost
                        {
                            let outerRoot = shadowHost.root(composed: false)
                            let outerInShadow = outerRoot.shadowOptions != nil
                            let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                            outerSheet?.forEachPartCandidateIncludingPseudoElements(for: exposed) { rule in
                                guard !rule.selector.userActions.isEmpty,
                                    rule.mediaMatches(viewportWidth, height: viewportHeight)
                                else { return }
                                candidates.append(
                                    .init(
                                        partElement: element,
                                        partHost: shadowHost,
                                        exposedParts: exposed,
                                        selector: rule.selector,
                                        outerShadowHost: outerInShadow ? outerRoot.documentFragmentHost : nil
                                    )
                                )
                            }
                            if outerInShadow, let exportAttr = shadowHost.attributeList["exportparts"],
                                !exportAttr.isEmpty
                            {
                                exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                                currentShadowRoot = outerRoot
                            } else {
                                break
                            }
                        }
                    }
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

    private struct IndexedRules {
        var ordinary = RuleBuckets()
        var pseudo: [String: RuleBuckets] = [:]
        var slotted = RuleBuckets()
        var slottedPseudo: [String: RuleBuckets] = [:]
        var part: [String: [SelectorRule]] = [:]
        var partPseudo: [String: [String: [SelectorRule]]] = [:]
        var hasContainerQueries = false
        var hasStartingStyle = false
    }

    private static func index(
        _ parsed: [Rule],
        actions: inout UserActionState
    ) -> IndexedRules {
        var result = IndexedRules()
        var sourceOrder = 0
        for (styleRule, rule) in parsed.enumerated() {
            if !rule.containers.isEmpty { result.hasContainerQueries = true }
            if rule.isStartingStyle { result.hasStartingStyle = true }
            for selector in rule.selectors where !selector.isUnsupported {
                actions.formUnion(selector.userActions)
                sourceOrder += 1
                let selectorRule = SelectorRule(
                    selector: selector,
                    declarations: rule.declarations,
                    layer: rule.layer,
                    media: rule.media,
                    containers: rule.containers,
                    scopes: rule.scopes,
                    origin: rule.origin,
                    sourceOrder: sourceOrder,
                    styleRule: styleRule,
                    isStartingStyle: rule.isStartingStyle
                )
                if selector.isSlotted {
                    if let pseudoElement = selector.pseudoElement {
                        result.slottedPseudo[pseudoElement, default: RuleBuckets()].append(selectorRule)
                    } else {
                        result.slotted.append(selectorRule)
                    }
                } else if let partSelector = selector.partSelector, let firstName = partSelector.names.first {
                    if let pseudoElement = selector.pseudoElement {
                        result.partPseudo[pseudoElement, default: [:]][firstName, default: []].append(
                            selectorRule
                        )
                    } else {
                        result.part[firstName, default: []].append(selectorRule)
                    }
                } else if let pseudoElement = selector.pseudoElement {
                    result.pseudo[pseudoElement, default: RuleBuckets()].append(selectorRule)
                } else {
                    result.ordinary.append(selectorRule)
                }
            }
        }
        return result
    }

    private static func activeRegistrations(
        _ rules: [RegisteredPropertyRule],
        at width: Double,
        height: Double? = nil,
        overridingWith scriptRegistrations: [String: PropertyRegistration] = [:]
    ) -> [String: PropertyRegistration] {
        var registrations = rules.reduce(into: [String: PropertyRegistration]()) { result, rule in
            if rule.mediaMatches(width, height: height) { result[rule.name] = rule.registration }
        }
        // CSS Properties and Values API 1 §4.1: CSS.registerProperty() takes
        // precedence over @property rules for the same custom property name.
        for (name, registration) in scriptRegistrations {
            registrations[name] = registration
        }
        return registrations
    }

    private func forEachCandidateIncludingPseudoElements(for node: Node, _ visit: (SelectorRule) -> Void) {
        rules.forEachCandidate(for: node, visit)
        for buckets in pseudoElementRules.values {
            buckets.forEachCandidate(for: node, visit)
        }
    }

    private func forEachSlottedCandidateIncludingPseudoElements(
        for node: Node,
        _ visit: (SelectorRule) -> Void
    ) {
        slottedRules.forEachCandidate(for: node, visit)
        for buckets in slottedPseudoElementRules.values {
            buckets.forEachCandidate(for: node, visit)
        }
    }

    private func forEachPartCandidateIncludingPseudoElements(
        for exposed: Set<String>,
        _ visit: (SelectorRule) -> Void
    ) {
        for token in exposed {
            if let list = partRulesByName[token] {
                for rule in list { visit(rule) }
            }
            for byName in partPseudoElementRules.values {
                if let list = byName[token] {
                    for rule in list { visit(rule) }
                }
            }
        }
    }
}

struct RuleBuckets: Sendable {
    var universal: [SelectorRule] = []
    var byID: [String: [SelectorRule]] = [:]
    var byClass: [String: [SelectorRule]] = [:]
    var byTag: [String: [SelectorRule]] = [:]

    var isEmpty: Bool {
        universal.isEmpty && byID.isEmpty && byClass.isEmpty && byTag.isEmpty
    }

    mutating func append(_ rule: SelectorRule) {
        switch rule.selector.bucketKey {
        case .universal: universal.append(rule)
        case .id(let id): byID[id, default: []].append(rule)
        case .class(let name): byClass[name, default: []].append(rule)
        case .tag(let tag): byTag[tag, default: []].append(rule)
        }
    }

    func forEachRule(_ visit: (SelectorRule) -> Void) {
        for rule in universal { visit(rule) }
        for rules in byID.values { for rule in rules { visit(rule) } }
        for rules in byClass.values { for rule in rules { visit(rule) } }
        for rules in byTag.values { for rule in rules { visit(rule) } }
    }

    func containsRule(where predicate: (SelectorRule) -> Bool) -> Bool {
        if universal.contains(where: predicate) { return true }
        if byID.values.contains(where: { $0.contains(where: predicate) }) { return true }
        if byClass.values.contains(where: { $0.contains(where: predicate) }) { return true }
        if byTag.values.contains(where: { $0.contains(where: predicate) }) { return true }
        return false
    }

    func forEachCandidate(for node: Node, _ visit: (SelectorRule) -> Void) {
        for rule in universal { visit(rule) }
        if !byID.isEmpty, let id = node.attributeList["id"], !id.isEmpty,
            let rules = byID[id.asciiLowercased]
        {
            for rule in rules { visit(rule) }
        }
        if !byClass.isEmpty, let classAttr = node.attributeList["class"], !classAttr.isEmpty {
            forEachSelectorToken(classAttr) { token in
                if let rules = byClass[String(token).asciiLowercased] {
                    for rule in rules { visit(rule) }
                }
            }
        }
        if !byTag.isEmpty, let rules = byTag[node.tag.asciiLowercased] {
            for rule in rules { visit(rule) }
        }
    }
}

package struct UserActionMatcher {
    fileprivate struct Candidate {
        enum Kind {
            case originating(host: Node?)
            case slotted(slot: Node, host: Node?)
            case part(partHost: Node, exposedParts: Set<String>, outerShadowHost: Node?)
        }

        let node: Node
        let selector: Selector
        let kind: Kind
        let actions: UserActionState
        var matches: Bool

        init(node: Node, selector: Selector, host: Node?) {
            self.node = node
            self.selector = selector
            self.kind = .originating(host: host)
            actions = selector.userActions
            matches = selector.matchesOriginating(node, shadowHost: host)
        }

        init(slottedNode: Node, slot: Node, selector: Selector, host: Node?) {
            self.node = slottedNode
            self.selector = selector
            self.kind = .slotted(slot: slot, host: host)
            actions = selector.userActions
            matches = selector.matchesSlotted(slottedNode, slot: slot, shadowHost: host)
        }

        init(
            partElement: Node,
            partHost: Node,
            exposedParts: Set<String>,
            selector: Selector,
            outerShadowHost: Node?
        ) {
            self.node = partElement
            self.selector = selector
            self.kind = .part(
                partHost: partHost,
                exposedParts: exposedParts,
                outerShadowHost: outerShadowHost
            )
            actions = selector.userActions
            matches = selector.matchesPart(
                partElement,
                host: partHost,
                exposedParts: exposedParts,
                outerShadowHost: outerShadowHost
            )
        }

        func evaluate() -> Bool {
            switch kind {
            case .originating(let host):
                selector.matchesOriginating(node, shadowHost: host)
            case .slotted(let slot, let host):
                selector.matchesSlotted(node, slot: slot, shadowHost: host)
            case .part(let partHost, let exposedParts, let outerShadowHost):
                selector.matchesPart(
                    node,
                    host: partHost,
                    exposedParts: exposedParts,
                    outerShadowHost: outerShadowHost
                )
            }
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
            let matches = candidates[index].evaluate()
            if matches != candidates[index].matches { changed.append(candidates[index].node) }
            candidates[index].matches = matches
        }
        return changed
    }
}

private let tableQuirksResetDeclarations: [Declaration] =
    ([
        "font-weight", "font-style", "font-size", "line-height",
        "white-space-collapse", "text-wrap-mode", "text-wrap-style", "text-align",
    ] + CSSFontVariant.longhands).map { Declaration(name: $0, value: "initial", important: false) }

private let imageProperties = [
    "background-image", "border-image-source", "mask-image", "list-style-image", "content",
]

private func presentationDeclarations(_ node: Node) -> [Declaration] {
    switch node.namespace {
    case .html: htmlPresentation(node)
    case .svg: svgPresentation(node)
    default: []
    }
}

let inheritedProperties = svgPaintProperties.union([
    "-webkit-text-fill-color", "-webkit-text-stroke-width", "-webkit-text-stroke-color",
    "-webkit-font-smoothing", "-webkit-tap-highlight-color",
    "accent-color", "border-spacing", "caption-side", "color", "color-scheme", "cursor", "pointer-events",
    "direction",
    "empty-cells",
    "font-family",
    "font-size", "font-style",
    "font-weight", "font-width", "letter-spacing", "line-height", "text-align", "text-indent", "text-shadow",
    "text-align-last", "text-justify", "text-transform", "visibility", "white-space-collapse",
    "text-wrap-mode", "text-wrap-style",
    "text-underline-offset", "text-underline-position", "text-decoration-skip-ink",
    "text-box-edge",
    "text-emphasis", "text-emphasis-style", "text-emphasis-color", "text-emphasis-position",
    "text-emphasis-skip",
    "word-spacing", "word-break", "overflow-wrap", "line-break", "hyphens", "hyphenate-character",
    "hyphenate-limit-chars",
    "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes", "tab-size",
    "scrollbar-color",
    "image-rendering", "image-orientation", "text-anchor", "dominant-baseline",
]).union(CSSFontProperties.details)

enum CSSWideKeyword: UInt8, Sendable {
    case inherit
    case initial
    case unset
    case revert
    case revertLayer
    case revertRule

    /// Whether the value comes from a lower declaration in the cascade.
    var rollsBack: Bool {
        switch self {
        case .revert, .revertLayer, .revertRule: true
        case .inherit, .initial, .unset: false
        }
    }

    init?(_ value: String) {
        let count = value.utf8.count
        guard count >= 5 && count <= 12 else { return nil }
        switch value.asciiLowercased {
        case "inherit": self = .inherit
        case "initial": self = .initial
        case "unset": self = .unset
        case "revert": self = .revert
        case "revert-layer": self = .revertLayer
        case "revert-rule": self = .revertRule
        default: return nil
        }
    }

    /// CSS Values 5, Appendix A. A keyword that is all a substitution leaves acts as if it were declared.
    init?(substituted value: String) {
        let text = CSSComponentScanner.strippingComments(value[...]).trimmingASCIIWhitespaceSlice()
        guard (5...12).contains(text.utf8.count) else { return nil }
        self.init(String(text))
    }
}

struct Declaration: Sendable {
    let name: String
    let value: String
    let important: Bool
    var pendingShorthand: String?
    /// Whether a declaration of the left side names the inline start.
    var isInlineStart = false
    let hasSubstitution: Bool
    private(set) var wideKeyword: CSSWideKeyword?
    /// Whether `CSSElementContext` has to compute the value.
    var needsElement = false

    /// The same declaration for a value that is the initial one. Computed styles do not store it.
    var resettingToInitial: Declaration {
        var result = self
        result.wideKeyword = .initial
        return result
    }

    init(name: String, value: String, important: Bool, pendingShorthand: String? = nil) {
        self.name = name
        self.value = value
        self.important = important
        self.pendingShorthand = pendingShorthand
        let wide = CSSWideKeyword(value)
        self.wideKeyword = wide
        self.hasSubstitution = wide == nil && containsSubstitutionFunction(value)
    }
}
/// In normal order the unlayered declarations in each scope follow its
/// children. Reversing this comparison also reverses nested important layers.
struct Layer: Comparable, Sendable {
    static let unlayered = Layer(path: [])
    let path: [Int]

    static func < (lhs: Layer, rhs: Layer) -> Bool {
        for (left, right) in zip(lhs.path, rhs.path) where left != right {
            return left < right
        }
        return lhs.path.count > rhs.path.count
    }
}

struct LayerRegistry {
    struct Entry: Hashable, Sendable {
        let parent: Int?
        let name: String
    }

    struct Declaration: Sendable {
        let id: Int
        let media: MediaQuery?
    }

    private var named: [Entry: Int] = [:]
    private(set) var entries: [Entry] = []
    private(set) var declarations: [Declaration] = []
    private var unconditional: Set<Int> = []

    mutating func register(
        _ name: String,
        parent: Int?,
        media: MediaQuery? = nil,
        record shouldRecord: Bool = true
    ) -> Int {
        let entry = Entry(parent: parent, name: name)
        let id: Int
        if let existing = named[entry] {
            id = existing
        } else {
            id = entries.count
            entries.append(entry)
            if !name.isEmpty { named[entry] = id }
        }
        if shouldRecord { record(id, media: media) }
        return id
    }

    mutating func record(_ id: Int, media: MediaQuery?) {
        if unconditional.contains(id) { return }
        if media == nil { unconditional.insert(id) }
        declarations.append(Declaration(id: id, media: media))
    }

    static func validName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace || $0 == "," }) }
    }

    mutating func resolve(_ name: String, in parent: Layer, media: MediaQuery? = nil) -> Layer? {
        var path = parent.path
        if name.isEmpty {
            path.append(register(name, parent: path.last, media: media))
        } else {
            guard Self.validName(name) else { return nil }
            for part in name.split(separator: ".") {
                path.append(register(String(part), parent: path.last, media: media))
            }
        }
        return Layer(path: path)
    }

    /// Computes active layer ranks for the given viewport per CSS Cascade 5 §6.4.3.
    /// Layer declarations inside non-matching `@media` do not establish order.
    /// Returns `[]` when no conditional layer declarations exist.
    static func activeRanks(
        _ declarations: [Declaration],
        entryCount: Int,
        at width: Double,
        height: Double?
    ) -> [Int] {
        guard declarations.contains(where: { $0.media != nil }), entryCount > 0 else { return [] }
        var ranks = [Int](repeating: -1, count: entryCount)
        var nextRank = 0
        for decl in declarations where decl.id < entryCount && ranks[decl.id] < 0 {
            if decl.media?.matches(width, height: height) != false {
                ranks[decl.id] = nextRank
                nextRank += 1
            }
        }
        for id in 0..<entryCount where ranks[id] < 0 {
            ranks[id] = nextRank
            nextRank += 1
        }
        return ranks
    }
}

struct ScopeCondition: Sendable {
    /// `nil` represents a prelude-less `@scope` whose root is `<style>`'s parent element (or document root).
    let start: [Selector]?
    let end: [Selector]?
    let implicitRoot: ObjectIdentifier?
}

struct Rule: Sendable {
    let selectors: [Selector]
    let declarations: [Declaration]
    var layer: Layer
    var media: MediaQuery?
    let containers: [ContainerQuery]
    var scopes: [ScopeCondition] = []
    let origin: Origin
    var isStartingStyle: Bool = false
    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
}

struct RegisteredPropertyRule: Sendable {
    let name: String
    let registration: PropertyRegistration
    var media: MediaQuery?

    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
}

struct ParsedStyleSheet: Sendable {
    var styleRules: [CSSRule] = []
    var rules: [Rule] = []
    var registrations: [RegisteredPropertyRule] = []
    var keyframes: [KeyframesRule] = []
    var fontFaces: [FontFaceRule] = []
    var counterStyles: [CounterStyleRule] = []

    static func += (lhs: inout ParsedStyleSheet, rhs: ParsedStyleSheet) {
        lhs.rules += rhs.rules
        lhs.registrations += rhs.registrations
        lhs.keyframes += rhs.keyframes
        lhs.fontFaces += rhs.fontFaces
        lhs.counterStyles += rhs.counterStyles
    }
}

package struct ParsedAuthorStyleSheet: Sendable {
    fileprivate let parsed: ParsedStyleSheet
    fileprivate let layers: [LayerRegistry.Entry]
    fileprivate let layerDeclarations: [LayerRegistry.Declaration]
    package let usesDisplayMode: Bool

    /// Bind resource references when attaching a sheet, without changing CSSOM text.
    /// The index identifies the imported sheet that declares the font.
    package func resolvingFontSources(_ resolve: (_ source: String, _ importedSheet: Int?) -> String) -> Self
    {
        guard !parsed.fontFaces.isEmpty else { return self }
        var result = parsed
        for index in result.fontFaces.indices {
            let face = parsed.fontFaces[index]
            result.fontFaces[index].sources = face.sources.map { source in
                guard case .url(let url) = source else { return source }
                return .url(resolve(url, face.importedSheet))
            }
        }
        return Self(
            parsed: result,
            layers: layers,
            layerDeclarations: layerDeclarations,
            usesDisplayMode: usesDisplayMode
        )
    }

    /// Layer IDs are local to this parse. Replay declarations in source order, including
    /// empty statements, so named layers reopen and anonymous layers get distinct IDs.
    /// An import nests all of them, and its unlayered rules, in the layer it names.
    fileprivate func resolved(
        in registry: inout LayerRegistry,
        under parent: Layer = .unlayered,
        media: MediaQuery? = nil
    ) -> ParsedStyleSheet {
        guard !layers.isEmpty || !layerDeclarations.isEmpty || parent != .unlayered else { return parsed }
        var ids: [Int] = []
        ids.reserveCapacity(layers.count)
        for layer in layers {
            let outer = layer.parent.map { ids[$0] } ?? parent.path.last
            ids.append(registry.register(layer.name, parent: outer, record: false))
        }
        for decl in layerDeclarations {
            registry.record(ids[decl.id], media: MediaQuery.combining(media, decl.media))
        }
        guard parent != .unlayered || !ids.elementsEqual(layers.indices) else { return parsed }

        func nested(_ layer: Layer) -> Layer { Layer(path: parent.path + layer.path.map { ids[$0] }) }
        var result = parsed
        for i in result.rules.indices { result.rules[i].layer = nested(result.rules[i].layer) }
        for i in result.keyframes.indices { result.keyframes[i].layer = nested(result.keyframes[i].layer) }
        return result
    }

    /// Applies the layer and media conditions of an import. The index identifies the sheet.
    func imported(
        as index: Int,
        into layer: Layer,
        media: MediaQuery?,
        layers registry: inout LayerRegistry
    ) -> ParsedStyleSheet {
        var result = resolved(in: &registry, under: layer, media: media)
        for i in result.fontFaces.indices { result.fontFaces[i].importedSheet = index }
        guard let media else { return result }
        func condition(_ inner: MediaQuery?) -> MediaQuery? { MediaQuery.combining(media, inner) }
        for i in result.rules.indices { result.rules[i].media = condition(result.rules[i].media) }
        for i in result.registrations.indices {
            result.registrations[i].media = condition(result.registrations[i].media)
        }
        for i in result.keyframes.indices { result.keyframes[i].media = condition(result.keyframes[i].media) }
        for i in result.fontFaces.indices { result.fontFaces[i].media = condition(result.fontFaces[i].media) }
        for i in result.counterStyles.indices {
            result.counterStyles[i].media = condition(result.counterStyles[i].media)
        }
        return result
    }
}

struct SelectorRule: Sendable {
    let selector: Selector
    let declarations: [Declaration]
    let layer: Layer
    let media: MediaQuery?
    let containers: [ContainerQuery]
    var scopes: [ScopeCondition] = []
    let origin: Origin
    let sourceOrder: Int
    /// The rule in the indexed sheet that this selector belongs to.
    let styleRule: Int
    /// Hop distance from matched element to innermost `@scope` root; `Int.max` when unscoped.
    var scopeProximity: Int = .max
    var isStartingStyle: Bool = false
    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
    func containerMatches(_ snapshots: [ContainerSnapshot], rootFontSize: Double) -> Bool {
        if containers.isEmpty { return true }
        guard !snapshots.isEmpty else { return false }
        return containers.allSatisfy { $0.matches(in: snapshots, rootFontSize: rootFontSize) }
    }
}

enum Origin: Int, Sendable { case userAgent, user, presentation, author }
private struct Candidate {
    var declaration: Declaration
    var important: Bool { declaration.important }
    let layer: Layer
    let inline: Bool
    let origin: Origin
    let specificity: Int
    var scopeProximity: Int = .max
    /// Unique among the candidates of one property.
    let order: Int
    /// Unique within a context. Inline and presentation declarations have no rule.
    var rule: Int?
    var contextOrder = 0
    var fromHost = false

    /// What a match in the shared index of user styles declares.
    static let hiding = Candidate(
        declaration: UserStyles.hiding,
        layer: .unlayered,
        inline: false,
        origin: .user,
        specificity: 0,
        order: -1
    )

    static func winner(_ candidates: [Candidate]) -> Candidate? {
        guard let first = candidates.max(by: { $0.precedes($1) }) else { return nil }
        guard first.declaration.wideKeyword?.rollsBack == true else { return first }
        return CascadeRollback(candidates).current
    }

    /// Whether a rollback of this declaration can reach the other one. Importance matters only
    /// to revert-rule: an origin or a layer includes its normal and its important declarations.
    func rollsBack(to other: Candidate, by keyword: CSSWideKeyword) -> Bool {
        switch keyword {
        case .revert:
            // CSS Cascade 5 §6.5. Only for this keyword, presentational hints belong to the author origin.
            return other.origin.rawValue < min(origin.rawValue, Origin.presentation.rawValue)
        case .revertLayer:
            if other.origin != origin { return other.origin.rawValue < origin.rawValue }
            // The outer context falls between the inner context's
            // normal and important layers, never the reverse.
            if other.contextOrder != contextOrder { return other.contextOrder > contextOrder }
            if inline { return !other.inline }
            return other.layer < layer
        case .revertRule:
            return other.precedes(self) && !isInSameRule(as: other)
        case .inherit, .initial, .unset:
            return false
        }
    }

    private func isInSameRule(as other: Candidate) -> Bool {
        origin == other.origin && inline == other.inline && rule == other.rule
            && contextOrder == other.contextOrder && fromHost == other.fromHost
    }

    func precedes(_ other: Candidate) -> Bool {
        if important != other.important { return !important && other.important }
        if origin != other.origin {
            return important
                ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
        }
        // CSS Cascade §6.1. Encapsulation context precedes inline style,
        // layers and specificity. Inner declarations win only when important.
        if contextOrder != other.contextOrder {
            return important ? contextOrder < other.contextOrder : contextOrder > other.contextOrder
        }
        if inline != other.inline { return !inline && other.inline }
        // Important declarations reverse layer precedence. Unlayered normal declarations come last.
        if layer != other.layer { return important ? layer > other.layer : layer < other.layer }
        if specificity != other.specificity { return specificity < other.specificity }
        // CSS Cascade 6 §6.1: smaller scope proximity wins; unscoped rules have infinite proximity.
        if scopeProximity != other.scopeProximity { return scopeProximity > other.scopeProximity }
        return order < other.order
    }
}

/// CSS Cascade 5 §7.3.4 to §7.3.6. Walks one property down from its winner
/// for as long as the reached declaration rolls back.
private struct CascadeRollback {
    private let candidates: [Candidate]
    /// nil when nothing is left, which leaves the property unset.
    private(set) var current: Candidate?
    private var visited: Set<Int> = []

    init(_ candidates: [Candidate]) {
        self.candidates = candidates
        current = candidates.max { $0.precedes($1) }
        followDeclaredKeywords()
    }

    /// Continues from the current declaration as if the keyword were its value.
    mutating func rollBack(by keyword: CSSWideKeyword) {
        step(keyword)
        followDeclaredKeywords()
    }

    private mutating func followDeclaredKeywords() {
        while let keyword = current?.declaration.wideKeyword, keyword.rollsBack { step(keyword) }
    }

    private mutating func step(_ keyword: CSSWideKeyword) {
        guard let from = current else { return }
        // revert-layer can reach an important declaration of a lower layer, which
        // can roll back to it in turn. Such a cycle has no value.
        guard visited.insert(from.order).inserted else {
            current = nil
            return
        }
        current = candidates.filter { from.rollsBack(to: $0, by: keyword) }.max { $0.precedes($1) }
    }
}

/// Rolls back declarations whose keyword is only known after substitution. Most styles never need it.
private final class SubstitutedRollback {
    private let history: (String) -> [Candidate]
    private var positions: [String: CascadeRollback] = [:]

    init(history: @escaping (String) -> [Candidate]) {
        self.history = history
    }

    func next(_ name: String, _ keyword: CSSWideKeyword) -> Declaration? {
        var position = positions[name] ?? CascadeRollback(history(name))
        position.rollBack(by: keyword)
        positions[name] = position
        return position.current?.declaration
    }
}

private struct PendingShorthand: Hashable {
    let name: String
    let value: String
}
