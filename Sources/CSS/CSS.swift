import DOM
import Foundation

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

    /// Media queries remain attached to the parsed rules and are evaluated when
    /// computing style, so changing the viewport never reparses the stylesheet.
    public func resized(to width: Double) -> StyleSheet {
        var updated = self
        updated.viewportWidth = width
        updated.registeredProperties = Self.activeRegistrations(updated.registrationRules, at: width)
        return updated
    }

    /// Crossing a media boundary may add or remove boxes, including currently
    /// hidden elements. Between boundaries reflow can reuse the cascaded styles.
    public func mediaChanges(at width: Double) -> Bool {
        guard width != viewportWidth else { return false }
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
        self.viewportWidth = viewportWidth
        let ua = CSSParser(userAgentCSS, viewportWidth: viewportWidth).parse(origin: .userAgent)
        let author = CSSParser(css, viewportWidth: viewportWidth).parse(origin: .author)
        fontFaces = ua.fontFaces + author.fontFaces
        registrationRules = ua.registrations + author.registrations
        registeredProperties = Self.activeRegistrations(registrationRules, at: viewportWidth)
        rulesByKey = Self.index(ua.rules + author.rules, actions: &userActions, generated: &generatedElements)
    }

    /// The specified declarations in ordinary style rules. This is separate
    /// from cascade output because CSSOM exposes author input before matching,
    /// inheritance, shorthand expansion, and value resolution.
    package static func cssRules(in source: String, viewportWidth: Double) -> [CSSStyleRule] {
        CSSParser(source, viewportWidth: viewportWidth).parse().rules.filter(\.isTopLevel).map { rule in
            CSSStyleRule(
                selectorText: rule.selectorText,
                style: CSSStyleDeclaration(rule.specifiedDeclarations)
            )
        }
    }

    /// Returns computed textual values. Custom properties are included so a caller can inherit them.
    public func style(for node: Node, inheriting parent: [String: String] = [:]) -> [String: String] {
        style(for: match(node), inheriting: parent)
    }

    /// Selector matches depend on the DOM. Keep them separate from media
    /// conditions, which change as the same document is resized.
    public struct MatchedRules: Sendable {
        fileprivate let rules: [SelectorRule]
        fileprivate let inline: [Declaration]
        package var isEmpty: Bool { rules.isEmpty && inline.isEmpty }
    }

    /// Matches ordinary element rules or the generated pseudo-element attached
    /// to this element. Generated boxes are layout artifacts, so selectors
    /// continue to match the originating DOM node.
    public func match(_ node: Node, pseudoElement: String? = nil) -> MatchedRules {
        if let pseudoElement, node.tag.hasPrefix("#") || !generatedElements.contains(pseudoElement) {
            return MatchedRules(rules: [], inline: [])
        }
        return MatchedRules(
            rules: matchingRules(for: node).filter {
                $0.selector.pseudoElement == pseudoElement && $0.selector.matchesOriginating(node)
            },
            inline: pseudoElement == nil ? node["style"].map(CSSParser.declarations) ?? [] : []
        )
    }

    public func style(for matched: MatchedRules, inheriting parent: [String: String]) -> [String: String] {
        var candidates: [String: [Candidate]] = [:]
        var sourceOrder = 0
        for rule in matched.rules where rule.mediaMatches(viewportWidth) {
            let specificity = rule.selector.specificity
            for declaration in rule.declarations {
                sourceOrder += 1
                candidates[declaration.name, default: []].append(
                    Candidate(
                        declaration: declaration,
                        layer: rule.layer,
                        inline: false,
                        origin: rule.origin,
                        specificity: specificity,
                        order: sourceOrder
                    )
                )
            }
        }

        for declaration in matched.inline {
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
        var result: [String: String] = [:]
        var deferred: [Declaration] = []
        for property in inheritedProperties {
            if let value = parent[property] { result[property] = value }
        }
        // Unregistered custom properties inherit universally. A registration can
        // opt out while still exposing its initial value to var().
        for (name, value) in parent where name.hasPrefix("--") {
            if registeredProperties[name]?.inherits ?? true { result[name] = value }
        }
        for (name, choices) in candidates {
            guard let winner = choices.max(by: { $0.precedes($1) }) else { continue }
            let keyword = winner.declaration.value.lowercased()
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
        guard !deferred.isEmpty else { return result }
        var resolver = CustomPropertyResolver(values: result, registrations: registeredProperties)
        // A shorthand with var() participates in the cascade as individual
        // longhands, but its token stream can only be parsed after substitution.
        var expansions: [String: [Declaration]] = [:]
        for declaration in deferred {
            let name = declaration.name
            let inherited = inheritedProperties.contains(name) ? parent[name] : nil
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
        return result
    }

    /// Captures the dynamic selectors that can apply to this tree. The result
    /// can cheaply reject unrelated interaction updates without recascading.
    package func userActionMatcher(in document: Node) -> UserActionMatcher {
        guard !userActions.isEmpty else { return UserActionMatcher([]) }
        return UserActionMatcher(
            document.descendants.filter { !$0.tag.hasPrefix("#") }.flatMap { element in
                matchingRules(for: element).compactMap { rule in
                    guard !rule.selector.userActions.isEmpty, rule.mediaMatches(viewportWidth) else {
                        return nil
                    }
                    return UserActionMatcher.Candidate(node: element, selector: rule.selector)
                }
            }
        )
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

    private func matchingRules(for node: Node) -> [SelectorRule] {
        var keys = ["*"]
        if let id = node["id"], !id.isEmpty { keys.append("i:\(id)") }
        for `class` in (node["class"] ?? "").split(whereSeparator: { $0.isWhitespace }) {
            keys.append("c:\(`class`)")
        }
        keys.append("t:\(node.tag.lowercased())")
        return keys.flatMap { rulesByKey[$0] ?? [] }.sorted { $0.sourceOrder < $1.sourceOrder }
    }
}

package struct UserActionMatcher {
    fileprivate struct Candidate {
        let node: Node
        let selector: Selector
        let actions: UserActionState
        var matches: Bool

        init(node: Node, selector: Selector) {
            self.node = node
            self.selector = selector
            actions = selector.userActions
            matches = selector.matchesOriginating(node)
        }
    }

    private var candidates: [Candidate]
    private let actions: UserActionState

    fileprivate init(_ candidates: [Candidate]) {
        self.candidates = candidates
        actions = candidates.reduce(into: []) { $0.formUnion($1.actions) }
    }

    /// Updates only selectors that observe the changed state. A false result
    /// leaves the existing layout and display list valid.
    package mutating func matchesChanged(for changes: UserActionState) -> Bool {
        guard !actions.isDisjoint(with: changes) else { return false }
        var changed = false
        for index in candidates.indices where !candidates[index].actions.isDisjoint(with: changes) {
            let matches = candidates[index].selector.matchesOriginating(candidates[index].node)
            changed = changed || matches != candidates[index].matches
            candidates[index].matches = matches
        }
        return changed
    }
}

private let inheritedProperties: Set<String> = [
    "color", "cursor", "pointer-events", "direction", "font-family", "font-size", "font-style",
    "font-variant",
    "font-weight", "font-stretch", "letter-spacing", "line-height", "text-align", "text-indent",
    "text-transform", "visibility", "white-space-collapse", "text-wrap-mode", "text-wrap-style",
    "word-spacing", "word-break", "overflow-wrap",
    "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes",
]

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
    private struct Name: Hashable {
        let parent: Int?
        let value: String
    }

    private var named: [Name: Int] = [:]
    private var nextID = 0

    mutating func resolve(_ name: String, in parent: Layer) -> Layer? {
        var path = parent.path
        if name.isEmpty {
            path.append(nextID)
            nextID += 1
        } else {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count + path.count <= 64,
                parts.allSatisfy({ !$0.isEmpty && !$0.contains(where: { $0.isWhitespace || $0 == "," }) })
            else { return nil }
            for part in parts {
                let key = Name(parent: path.last, value: String(part))
                if let id = named[key] {
                    path.append(id)
                } else {
                    named[key] = nextID
                    path.append(nextID)
                    nextID += 1
                }
            }
        }
        return Layer(path: path)
    }
}

private struct Rule: Sendable {
    let selectorText: String
    let selectors: [Selector]
    let declarations: [Declaration]
    let specifiedDeclarations: [CSSSpecifiedDeclaration]
    let isTopLevel: Bool
    let layer: Layer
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
    var rules: [Rule] = []
    var registrations: [RegisteredPropertyRule] = []
    var fontFaces: [FontFaceRule] = []

    static func += (lhs: inout ParsedStyleSheet, rhs: ParsedStyleSheet) {
        lhs.rules += rhs.rules
        lhs.registrations += rhs.registrations
        lhs.fontFaces += rhs.fontFaces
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

private enum Origin: Int, Sendable { case userAgent, author }
private struct Candidate {
    let declaration: Declaration
    var important: Bool { declaration.important }
    let layer: Layer
    let inline: Bool
    let origin: Origin
    let specificity: Int
    let order: Int
    func precedes(_ other: Candidate) -> Bool {
        if important != other.important { return !important && other.important }
        if origin != other.origin {
            return important
                ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
        }
        if inline != other.inline { return !inline && other.inline }
        // Important declarations reverse layer precedence. Unlayered normal declarations come last.
        if layer != other.layer { return important ? layer > other.layer : layer < other.layer }
        if specificity != other.specificity { return specificity < other.specificity }
        return order < other.order
    }
}

/// A parsed media query whose width predicates can be evaluated repeatedly as
/// the viewport changes. Relative units use the media-query initial font size.
public struct MediaQuery: Sendable {
    private let expression: MediaExpression

    public init(_ source: String) {
        let alternatives = splitTopLevel(source, separator: ",").map(MediaQueryClause.init)
        expression = .any(alternatives)
    }

    public func matches(viewportWidth: Double) -> Bool {
        expression.matches(viewportWidth)
    }

    fileprivate func matches(_ width: Double) -> Bool {
        matches(viewportWidth: width)
    }

    fileprivate func combined(with other: MediaQuery) -> MediaQuery {
        MediaQuery(expression: .all([expression, other.expression]))
    }

    private init(expression: MediaExpression) {
        self.expression = expression
    }
}

private indirect enum MediaExpression: Sendable {
    case any([MediaQueryClause])
    case all([MediaExpression])

    func matches(_ width: Double) -> Bool {
        switch self {
        case .any(let clauses): return clauses.contains { $0.matches(width) }
        case .all(let expressions): return expressions.allSatisfy { $0.matches(width) }
        }
    }
}

private struct MediaQueryClause: Sendable {
    let negate: Bool
    let mediaType: MediaType
    let conditions: [MediaCondition]
    let valid: Bool

    init(_ source: String) {
        var text = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var negate = false
        if let remainder = consumeMediaKeyword("not", from: text) {
            negate = true
            text = remainder
        }
        if let remainder = consumeMediaKeyword("only", from: text) {
            text = remainder
        }
        let terms = splitMediaAnd(text)
        guard let terms, !terms.isEmpty else {
            self = .invalid
            return
        }
        var mediaType: MediaType = .all
        var conditionTerms = terms
        if !terms[0].hasPrefix("(") {
            guard let parsedType = MediaType(terms[0]) else {
                self = .invalid
                return
            }
            mediaType = parsedType
            conditionTerms.removeFirst()
        }
        let conditions = conditionTerms.compactMap(MediaCondition.init)
        guard conditions.count == conditionTerms.count else {
            self = .invalid
            return
        }
        self.negate = negate
        self.mediaType = mediaType
        self.conditions = conditions
        valid = true
    }

    static let invalid = MediaQueryClause(negate: false, mediaType: .unknown, conditions: [], valid: false)

    private init(negate: Bool, mediaType: MediaType, conditions: [MediaCondition], valid: Bool) {
        self.negate = negate
        self.mediaType = mediaType
        self.conditions = conditions
        self.valid = valid
    }

    func matches(_ width: Double) -> Bool {
        guard valid else { return false }
        let result = mediaType.matches && conditions.allSatisfy { $0.matches(width) }
        return negate ? !result : result
    }
}

private enum MediaType: Sendable {
    case all
    case screen
    case print
    case unknown

    init?(_ source: String) {
        switch source {
        case "all": self = .all
        case "screen": self = .screen
        case "print": self = .print
        default: return nil
        }
    }

    var matches: Bool {
        switch self {
        case .all, .screen: return true
        case .print, .unknown: return false
        }
    }
}

private enum MediaCondition: Sendable {
    case width([(Double, MediaComparison, Bool)])
    case capability(Bool)

    init?(_ source: String) {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.first == "(", text.last == ")",
            let close = matchingParen(in: text, from: text.startIndex),
            text.index(after: close) == text.endIndex
        else { return nil }
        let content = String(text[text.index(after: text.startIndex)..<close])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let condition = Self.feature(content) ?? Self.range(content)
        else { return nil }
        self = condition
    }

    private static func feature(_ content: String) -> Self? {
        let parts = content.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let name = parts.first else { return nil }
        let argument = parts.count == 2 ? parts[1] : nil
        // A desktop mouse or trackpad supports precise hovering at any width.
        switch name {
        case "hover", "any-hover":
            guard let argument else { return .capability(true) }
            guard ["hover", "none"].contains(argument) else { return nil }
            return .capability(argument == "hover")
        case "pointer", "any-pointer":
            guard let argument else { return .capability(true) }
            guard ["fine", "coarse", "none"].contains(argument) else { return nil }
            return .capability(argument == "fine")
        default: break
        }
        guard let argument, let value = mediaLength(argument) else { return nil }
        switch name {
        case "min-width":
            return .width([(value, .greaterThanOrEqual, false)])
        case "max-width":
            return .width([(value, .lessThanOrEqual, false)])
        case "width": return .width([(value, .equal, false)])
        default: return nil
        }
    }

    private static func range(_ content: String) -> MediaCondition? {
        let tokens = mediaComparisonTokens(content)
        if tokens.count == 3 {
            if tokens[0] == "width", let comparison = MediaComparison(rawValue: tokens[1]),
                let value = mediaLength(tokens[2])
            {
                return .width([(value, comparison, false)])
            }
            if let value = mediaLength(tokens[0]), let comparison = MediaComparison(rawValue: tokens[1]),
                tokens[2] == "width"
            {
                return .width([(value, comparison, true)])
            }
        }
        if tokens.count == 5,
            let lower = mediaLength(tokens[0]), let lowerComparison = MediaComparison(rawValue: tokens[1]),
            tokens[2] == "width", let upperComparison = MediaComparison(rawValue: tokens[3]),
            let upper = mediaLength(tokens[4])
        {
            return .width([(lower, lowerComparison, true), (upper, upperComparison, false)])
        }
        return nil
    }

    func matches(_ width: Double) -> Bool {
        switch self {
        case .capability(let supported): return supported
        case .width(let comparisons):
            return comparisons.allSatisfy { value, comparison, reversed in
                reversed ? comparison.matches(value, width) : comparison.matches(width, value)
            }
        }
    }
}

private enum MediaComparison: String, Sendable {
    case lessThan = "<"
    case lessThanOrEqual = "<="
    case greaterThan = ">"
    case greaterThanOrEqual = ">="
    case equal = "="

    func matches(_ lhs: Double, _ rhs: Double) -> Bool {
        switch self {
        case .lessThan: return lhs < rhs
        case .lessThanOrEqual: return lhs <= rhs
        case .greaterThan: return lhs > rhs
        case .greaterThanOrEqual: return lhs >= rhs
        case .equal: return lhs == rhs
        }
    }
}

private struct CSSParser {
    let input: String
    let viewportWidth: Double
    private static let maximumRuleNesting = 64

    init(_ input: String, viewportWidth: Double) {
        self.input = CSSParser.stripComments(input)
        self.viewportWidth = viewportWidth
    }

    func parse(origin: Origin = .author) -> ParsedStyleSheet {
        var layers = LayerRegistry()
        return parseRules(input, layer: .unlayered, media: nil, layers: &layers, origin: origin, depth: 0)
    }

    private func parseRules(
        _ source: String,
        layer: Layer,
        media: MediaQuery?,
        layers: inout LayerRegistry,
        origin: Origin,
        depth: Int
    ) -> ParsedStyleSheet {
        guard depth < Self.maximumRuleNesting else { return ParsedStyleSheet() }
        var parsed = ParsedStyleSheet()
        var index = source.startIndex
        while let boundary = ruleBoundary(in: source, from: index) {
            let prelude = source[index..<boundary].trimmingCharacters(in: .whitespacesAndNewlines)
            index = source.index(after: boundary)
            let keyword = prelude.prefix(6).lowercased()
            let suffix = prelude.dropFirst(6)
            let isLayer = keyword == "@layer" && (suffix.isEmpty || suffix.first?.isWhitespace == true)
            if source[boundary] == ";" {
                // Statements and blocks establish order at their first appearance.
                if isLayer {
                    for part in suffix.split(separator: ",") {
                        let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty { _ = layers.resolve(name, in: layer) }
                    }
                } else if !prelude.hasPrefix("@") {
                    guard let open = nextBlockBoundary(in: source, from: index),
                        let close = matchingBrace(in: source, from: open)
                    else { break }
                    index = source.index(after: close)
                }
                continue
            }
            guard let close = matchingBrace(in: source, from: boundary) else { break }
            let body = String(source[index..<close])
            index = source.index(after: close)
            if keyword == "@media" {
                let query = MediaQuery(String(suffix))
                let combined = media.map { $0.combined(with: query) } ?? query
                parsed += parseRules(
                    body,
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
                    layer: child,
                    media: media,
                    layers: &layers,
                    origin: origin,
                    depth: depth + 1
                )
            } else if keyword == "@font-", prelude.lowercased() == "@font-face" {
                if let face = FontFaceRule(body: body, media: media) { parsed.fontFaces.append(face) }
            } else if let propertyName = registeredPropertyName(in: prelude) {
                if let registration = Self.propertyRegistration(in: body) {
                    parsed.registrations.append(
                        RegisteredPropertyRule(name: propertyName, registration: registration, media: media)
                    )
                }
            } else if !prelude.hasPrefix("@") {
                let declarations = Self.declarations(body)
                let selectors = Selector.list(prelude)
                if !selectors.isEmpty && !declarations.isEmpty {
                    parsed.rules.append(
                        Rule(
                            selectorText: String(prelude),
                            selectors: selectors,
                            declarations: declarations,
                            specifiedDeclarations: Self.specifiedDeclarations(body),
                            isTopLevel: depth == 0,
                            layer: layer,
                            media: media,
                            origin: origin
                        )
                    )
                }
            }
        }
        return parsed
    }

    private func registeredPropertyName(in prelude: String) -> String? {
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
        var output: [Declaration] = []
        for item in splitTopLevel(text, separator: ";") {
            guard let colon = firstTopLevelColon(item) else { continue }
            let rawName = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.hasPrefix("--") ? rawName : rawName.lowercased()
            var value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSupportedProperty(name), !value.isEmpty else { continue }
            guard let priority = extractImportant(from: value) else { continue }
            value = priority.value
            output += expand(name: name, value: value, important: priority.important)
        }
        return output
    }

    /// Parses declarations once for CSSOM's specified-value view. Rendering
    /// intentionally uses `declarations(_:)`, which expands shorthands into
    /// the properties the layout engine understands.
    static func specifiedDeclarations(_ text: String) -> [CSSSpecifiedDeclaration] {
        splitTopLevel(text, separator: ";").compactMap { item in
            guard let colon = firstTopLevelColon(item) else { return nil }
            let rawName = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.hasPrefix("--") ? String(rawName) : rawName.lowercased()
            var value = String(
                item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard isSupportedProperty(name), !value.isEmpty, let priority = extractImportant(from: value)
            else { return nil }
            value = priority.value
            return CSSSpecifiedDeclaration(name: name, value: value, important: priority.important)
        }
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
        case "background":
            if value.lowercased().contains("var(") {
                return backgroundLonghands.map {
                    Declaration(name: $0, value: value, important: important, pendingShorthand: name)
                }
            }
            return background(value, make: declaration)
        case "font" where ["inherit", "initial", "unset"].contains(value.lowercased()):
            return [
                "font-style", "font-variant", "font-weight", "font-stretch", "font-size", "line-height",
                "font-family",
            ].map {
                declaration($0, value)
            }
        case "font": return font(value, make: declaration)
        default: return [declaration(name, value)]
        }
    }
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
            let properties =
                whitespace
                ? ["white-space-collapse", "text-wrap-mode", "white-space-trim"]
                : ["text-wrap-style", "text-wrap-mode"]
            return properties.map { make($0, value) }
        }
        if whitespace {
            let legacy: (collapse: String, mode: String)? =
                switch value {
                case "normal": ("collapse", "wrap")
                case "pre": ("preserve", "nowrap")
                case "pre-wrap": ("preserve", "wrap")
                case "pre-line": ("preserve-breaks", "wrap")
                default: nil
                }
            if let legacy {
                return [
                    make("white-space-collapse", legacy.collapse), make("text-wrap-mode", legacy.mode),
                    make("white-space-trim", "none"),
                ]
            }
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

private struct DeclarationPriority {
    let value: String
    let important: Bool
}

private func extractImportant(from value: String) -> DeclarationPriority? {
    var importantIndex: String.Index?
    var depth = 0
    var quote: Character?
    var escaped = false
    for index in value.indices {
        let character = value[index]
        if escaped {
            escaped = false
            continue
        }
        if character == "\\" {
            escaped = true
            continue
        }
        if character == "\"" || character == "'" {
            quote = quote == character ? nil : (quote ?? character)
            continue
        }
        guard quote == nil else { continue }
        if character == "(" || character == "[" { depth += 1 }
        if character == ")" || character == "]" { depth = max(0, depth - 1) }
        if character == "!" && depth == 0 {
            guard importantIndex == nil else { return nil }
            importantIndex = index
        }
    }
    guard let importantIndex else {
        return DeclarationPriority(
            value: value.trimmingCharacters(in: .whitespacesAndNewlines),
            important: false
        )
    }
    let suffix = value[value.index(after: importantIndex)...]
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard suffix == "important" else { return nil }
    let ordinaryValue = value[..<importantIndex].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !ordinaryValue.isEmpty else { return nil }
    return DeclarationPriority(value: ordinaryValue, important: true)
}

private func isSupportedProperty(_ name: String) -> Bool {
    if name.hasPrefix("--") {
        return name.count > 2 && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }
    return CSSProperty(rawValue: name) != nil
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
private func expandedQuad(_ values: [String]) -> [String] {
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
        case "ultra-condensed", "extra-condensed", "condensed", "semi-condensed",
            "semi-expanded", "expanded", "extra-expanded", "ultra-expanded":
            stretch = token
        default:
            if let number = Double(token), (1...1000).contains(number) {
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
                make("font-stretch", stretch), make("font-size", token), make("line-height", lineHeight),
                make("font-family", family.joined(separator: " ")),
            ]
        }
    }
    return []
}

package func splitTopLevel(_ text: String, separator: Character) -> [String] {
    var result: [String] = []
    var token = ""
    var depth = 0
    var quote: Character? = nil
    var escaped = false
    for character in text {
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
        }
        if character == separator && depth == 0 && quote == nil {
            result.append(token.trimmingCharacters(in: .whitespacesAndNewlines))
            token = ""
        } else {
            token.append(character)
        }
    }
    if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        result.append(token.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return result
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
    splitTopLevel(body, separator: ";").compactMap { item in
        guard let colon = firstTopLevelColon(item) else { return nil }
        let name = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, value)
    }
}

private func firstTopLevelColon(_ text: String) -> String.Index? {
    var depth = 0
    var quote: Character? = nil
    var escaped = false
    for index in text.indices {
        let c = text[index]
        if escaped {
            escaped = false
            continue
        }
        if c == "\\" {
            escaped = true
            continue
        }
        if c == "\"" || c == "'" { quote = quote == c ? nil : (quote ?? c) }
        if quote == nil {
            if c == "(" { depth += 1 }
            if c == ")" { depth -= 1 }
            if c == ":" && depth == 0 { return index }
        }
    }
    return nil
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
    var depth = 0
    var quote: Character? = nil
    var escaped = false
    for index in source[open...].indices {
        let c = source[index]
        if escaped {
            escaped = false
            continue
        }
        if c == "\\" {
            escaped = true
            continue
        }
        if c == "\"" || c == "'" { quote = quote == c ? nil : (quote ?? c) }
        guard quote == nil else { continue }
        if c == openCharacter { depth += 1 }
        if c == closeCharacter {
            depth -= 1
            if depth == 0 { return index }
        }
    }
    return nil
}

private func ruleBoundary(in source: String, from start: String.Index) -> String.Index? {
    var quote: Character?
    var escaped = false
    var parentheses = 0
    var brackets = 0
    var index = start
    while index < source.endIndex {
        let character = source[index]
        if escaped {
            escaped = false
        } else if character == "\\" {
            escaped = true
        } else if character == "\"" || character == "'" {
            quote = quote == character ? nil : (quote ?? character)
        } else if quote == nil {
            switch character {
            case "(": parentheses += 1
            case ")": parentheses = max(0, parentheses - 1)
            case "[": brackets += 1
            case "]": brackets = max(0, brackets - 1)
            default:
                if character == "{" || character == ";", parentheses == 0, brackets == 0 { return index }
            }
        }
        index = source.index(after: index)
    }
    return nil
}

private func nextBlockBoundary(in source: String, from start: String.Index) -> String.Index? {
    var index = start
    while let boundary = ruleBoundary(in: source, from: index) {
        if source[boundary] == "{" { return boundary }
        index = source.index(after: boundary)
    }
    return nil
}

private func consumeMediaKeyword(_ keyword: String, from source: String) -> String? {
    guard source.hasPrefix(keyword) else { return nil }
    let index = source.index(source.startIndex, offsetBy: keyword.count)
    guard index == source.endIndex || source[index].isWhitespace else { return nil }
    return source[index...].trimmingCharacters(in: .whitespacesAndNewlines)
}

private func splitMediaAnd(_ source: String) -> [String]? {
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    var terms: [String] = []
    var start = text.startIndex
    var index = text.startIndex
    var depth = 0
    var quote: Character?
    var escaped = false
    while index < text.endIndex {
        let character = text[index]
        if escaped {
            escaped = false
        } else if character == "\\" {
            escaped = true
        } else if character == "\"" || character == "'" {
            quote = quote == character ? nil : (quote ?? character)
        } else if quote == nil {
            if character == "(" { depth += 1 }
            if character == ")" { depth = max(0, depth - 1) }
            if depth == 0, let end = mediaWordEnd("and", in: text, at: index) {
                let term = text[start..<index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { return nil }
                terms.append(term)
                start = end
                index = end
                continue
            }
            if depth == 0, mediaWordEnd("or", in: text, at: index) != nil {
                return nil
            }
        }
        index = text.index(after: index)
    }
    let final = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !final.isEmpty else { return nil }
    terms.append(final)
    return terms
}

private func mediaWordEnd(_ word: String, in source: String, at index: String.Index) -> String.Index? {
    guard source[index...].hasPrefix(word) else { return nil }
    let end = source.index(index, offsetBy: word.count)
    let beforeIsBoundary = index == source.startIndex || source[source.index(before: index)].isWhitespace
    let afterIsBoundary = end == source.endIndex || source[end].isWhitespace
    return beforeIsBoundary && afterIsBoundary ? end : nil
}

private func mediaComparisonTokens(_ source: String) -> [String] {
    var tokens: [String] = []
    var token = ""
    var index = source.startIndex
    func flush() {
        if !token.isEmpty {
            tokens.append(token)
            token = ""
        }
    }
    while index < source.endIndex {
        let character = source[index]
        if character.isWhitespace {
            flush()
            index = source.index(after: index)
            continue
        }
        if character == "<" || character == ">" || character == "=" {
            flush()
            var comparison = String(character)
            let next = source.index(after: index)
            if next < source.endIndex, source[next] == "=" {
                comparison.append("=")
                index = source.index(after: next)
            } else {
                index = next
            }
            tokens.append(comparison)
            continue
        }
        token.append(character)
        index = source.index(after: index)
    }
    flush()
    return tokens
}

private func mediaLength(_ source: String) -> Double? {
    guard let (value, unit) = lengthComponent(source.trimmingCharacters(in: .whitespacesAndNewlines)),
        value >= 0
    else { return nil }
    switch unit {
    case "px": return value
    case "em", "rem": return value * 16
    case "" where value == 0: return 0
    default: return nil
    }
}
extension CSSParser {
    fileprivate static func stripComments(_ source: String) -> String {
        var output = ""
        var index = source.startIndex
        var quote: Character?
        var escaped = false
        while index < source.endIndex {
            let character = source[index]
            if escaped {
                output.append(character)
                escaped = false
                index = source.index(after: index)
                continue
            }
            if character == "\\" {
                output.append(character)
                escaped = true
                index = source.index(after: index)
                continue
            }
            if character == "\"" || character == "'" {
                quote = quote == character ? nil : (quote ?? character)
                output.append(character)
                index = source.index(after: index)
                continue
            }
            if quote == nil, character == "/",
                let next = source.index(index, offsetBy: 1, limitedBy: source.endIndex),
                next < source.endIndex, source[next] == "*"
            {
                var cursor = source.index(after: next)
                while cursor < source.endIndex {
                    guard source[cursor] == "*",
                        source.index(after: cursor) < source.endIndex,
                        source[source.index(after: cursor)] == "/"
                    else {
                        cursor = source.index(after: cursor)
                        continue
                    }
                    index = source.index(after: source.index(after: cursor))
                    break
                }
                if cursor == source.endIndex { break }
                output.append(" ")
                continue
            }
            output.append(character)
            index = source.index(after: index)
        }
        return output
    }
}
