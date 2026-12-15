import DOM
import Foundation

/// A deliberately small, deterministic CSS cascade for the browser's first rendering milestone.
/// Values are preserved as CSS text because parsing every CSS value belongs to the layout and paint layers.
public struct StyleSheet: Sendable {
    private let rulesByKey: [String: [SelectorRule]]
    private var viewportWidth: Double

    /// Media queries remain attached to the parsed rules and are evaluated when
    /// computing style, so changing the viewport never reparses the stylesheet.
    public func resized(to width: Double) -> StyleSheet {
        var updated = self
        updated.viewportWidth = width
        return updated
    }

    /// Crossing a media boundary may add or remove boxes, including currently
    /// hidden elements. Between boundaries reflow can reuse the cascaded styles.
    public func mediaChanges(at width: Double) -> Bool {
        guard width != viewportWidth else { return false }
        return rulesByKey.values.contains { rules in
            rules.contains { rule in
                guard let media = rule.media else { return false }
                return media.matches(viewportWidth) != media.matches(width)
            }
        }
    }

    public init(_ css: String, viewportWidth: Double) {
        self.viewportWidth = viewportWidth
        self.rulesByKey = Self.index(CSSParser(css, viewportWidth: viewportWidth).parse())
    }

    /// Builds a sheet with an explicit user-agent origin. User-agent normal rules
    /// have lower cascade priority than author rules, so author `color: inherit`
    /// correctly replaces a default link color.
    public init(author css: String, userAgent userAgentCSS: String, viewportWidth: Double) {
        self.viewportWidth = viewportWidth
        let ua = CSSParser(userAgentCSS, viewportWidth: viewportWidth).parse(origin: .userAgent)
        let author = CSSParser(css, viewportWidth: viewportWidth).parse(origin: .author)
        self.rulesByKey = Self.index(ua + author)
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
    }

    public func match(_ node: Node) -> MatchedRules {
        MatchedRules(
            rules: matchingRules(for: node).filter { $0.selector.matches(node) },
            inline: node["style"].map(CSSParser.declarations) ?? [])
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
                        value: declaration.value, important: declaration.important,
                        layer: rule.layer, origin: rule.origin, specificity: specificity, order: sourceOrder
                    ))
            }
        }

        for declaration in matched.inline {
            sourceOrder += 1
            candidates[declaration.name, default: []].append(
                Candidate(
                    value: declaration.value, important: declaration.important,
                    layer: Int.max, origin: .author, specificity: 1_000_000, order: sourceOrder
                ))
        }
        var result: [String: String] = [:]
        for property in inheritedProperties {
            if let value = parent[property] { result[property] = value }
        }
        // Custom properties inherit universally, including properties unknown to this implementation.
        for (name, value) in parent where name.hasPrefix("--") {
            result[name] = value
        }
        for (name, choices) in candidates {
            guard let winner = choices.max(by: { $0.precedes($1) }) else { continue }
            switch winner.value.lowercased() {
            case "inherit":
                if let inherited = parent[name] {
                    result[name] = inherited
                } else {
                    result.removeValue(forKey: name)
                }
            case "initial":
                result.removeValue(forKey: name)
            case "unset":
                if name.hasPrefix("--") || inheritedProperties.contains(name), let inherited = parent[name] {
                    result[name] = inherited
                } else {
                    result.removeValue(forKey: name)
                }
            default:
                result[name] = winner.value
            }
        }
        return resolveVariables(in: result)
    }

    private static func index(_ parsed: [Rule]) -> [String: [SelectorRule]] {
        var index: [String: [SelectorRule]] = [:]
        var sourceOrder = 0
        for rule in parsed {
            for selector in rule.selectors {
                sourceOrder += 1
                index[selector.indexKey, default: []].append(
                    SelectorRule(
                        selector: selector, declarations: rule.declarations, layer: rule.layer,
                        media: rule.media, origin: rule.origin, sourceOrder: sourceOrder))
            }
        }
        return index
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

private let inheritedProperties: Set<String> = [
    "color", "cursor", "direction", "font-family", "font-size", "font-style", "font-variant",
    "font-weight", "font-stretch", "letter-spacing", "line-height", "text-align", "text-indent",
    "text-transform", "visibility", "white-space", "word-spacing", "word-break", "overflow-wrap",
    "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes",
]

private struct Declaration: Sendable {
    let name: String
    let value: String
    let important: Bool
}
private struct Rule: Sendable {
    let selectors: [Selector]
    let declarations: [Declaration]
    let layer: Int
    let media: MediaQuery?
    let origin: Origin
    func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}
private struct SelectorRule: Sendable {
    let selector: Selector
    let declarations: [Declaration]
    let layer: Int
    let media: MediaQuery?
    let origin: Origin
    let sourceOrder: Int
    func mediaMatches(_ width: Double) -> Bool { media?.matches(width) ?? true }
}

private enum Origin: Int, Sendable { case userAgent, author }
private struct Candidate {
    let value: String
    let important: Bool
    let layer: Int
    let origin: Origin
    let specificity: Int
    let order: Int
    func precedes(_ other: Candidate) -> Bool {
        if important != other.important { return !important && other.important }
        if origin != other.origin {
            return important
                ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
        }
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
    let conditions: [WidthCondition]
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
        let conditions = conditionTerms.map(WidthCondition.init)
        guard conditions.allSatisfy(\.isValid) else {
            self = .invalid
            return
        }
        self.negate = negate
        self.mediaType = mediaType
        self.conditions = conditions
        valid = true
    }

    static let invalid = MediaQueryClause(negate: false, mediaType: .unknown, conditions: [], valid: false)

    private init(negate: Bool, mediaType: MediaType, conditions: [WidthCondition], valid: Bool) {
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

private struct WidthCondition: Sendable {
    let comparisons: [(Double, MediaComparison, Bool)]
    let isValid: Bool

    init(_ source: String) {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.first == "(", text.last == ")",
            let close = matchingParen(in: text, from: text.startIndex),
            text.index(after: close) == text.endIndex
        else {
            self = .invalid
            return
        }
        let content = String(text[text.index(after: text.startIndex)..<close])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let condition = WidthCondition.legacy(content) ?? WidthCondition.range(content) {
            self = condition
        } else {
            self = .invalid
        }
    }

    static let invalid = WidthCondition(comparisons: [], isValid: false)

    private init(comparisons: [(Double, MediaComparison, Bool)], isValid: Bool) {
        self.comparisons = comparisons
        self.isValid = isValid
    }

    private static func legacy(_ content: String) -> WidthCondition? {
        let parts = content.split(separator: ":", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard parts.count == 2, let value = mediaLength(parts[1]) else { return nil }
        switch parts[0] {
        case "min-width":
            return WidthCondition(comparisons: [(value, .greaterThanOrEqual, false)], isValid: true)
        case "max-width":
            return WidthCondition(comparisons: [(value, .lessThanOrEqual, false)], isValid: true)
        case "width": return WidthCondition(comparisons: [(value, .equal, false)], isValid: true)
        default: return nil
        }
    }

    private static func range(_ content: String) -> WidthCondition? {
        let tokens = mediaComparisonTokens(content)
        if tokens.count == 3 {
            if tokens[0] == "width", let comparison = MediaComparison(rawValue: tokens[1]),
                let value = mediaLength(tokens[2])
            {
                return WidthCondition(comparisons: [(value, comparison, false)], isValid: true)
            }
            if let value = mediaLength(tokens[0]), let comparison = MediaComparison(rawValue: tokens[1]),
                tokens[2] == "width"
            {
                return WidthCondition(comparisons: [(value, comparison, true)], isValid: true)
            }
        }
        if tokens.count == 5,
            let lower = mediaLength(tokens[0]), let lowerComparison = MediaComparison(rawValue: tokens[1]),
            tokens[2] == "width", let upperComparison = MediaComparison(rawValue: tokens[3]),
            let upper = mediaLength(tokens[4])
        {
            return WidthCondition(
                comparisons: [(lower, lowerComparison, true), (upper, upperComparison, false)],
                isValid: true)
        }
        return nil
    }

    func matches(_ width: Double) -> Bool {
        isValid
            && comparisons.allSatisfy { value, comparison, reversed in
                reversed ? comparison.matches(value, width) : comparison.matches(width, value)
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

    func parse(origin: Origin = .author) -> [Rule] {
        parseRules(input, layer: Int.max, media: nil, layerNames: [:], origin: origin, depth: 0).rules
    }

    private func parseRules(
        _ source: String, layer: Int, media: MediaQuery?, layerNames: [String: Int], origin: Origin,
        depth: Int
    ) -> (rules: [Rule], names: [String: Int]) {
        guard depth < Self.maximumRuleNesting else { return ([], layerNames) }
        var rules: [Rule] = []
        var names = layerNames
        let extractedLayers = extractLayerStatements(from: source, names: names)
        let working = extractedLayers.source
        names = extractedLayers.names
        var index = working.startIndex
        while let open = firstTopLevelIndex(of: "{", in: working, from: index) {
            let prelude = working[index..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let close = matchingBrace(in: working, from: open) else { break }
            let body = String(working[working.index(after: open)..<close])
            index = working.index(after: close)
            if prelude.hasPrefix("@media") {
                let query = MediaQuery(String(prelude.dropFirst(6)))
                let combined = media.map { $0.combined(with: query) } ?? query
                let nested = parseRules(
                    body, layer: layer, media: combined, layerNames: names, origin: origin, depth: depth + 1)
                rules += nested.rules
                names = nested.names
            } else if prelude.hasPrefix("@layer") {
                let rawName = prelude.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
                let name = rawName.isEmpty ? "__anonymous_\(names.count)" : rawName
                let number = names[name] ?? names.count
                names[name] = number
                let nested = parseRules(
                    body, layer: number, media: media, layerNames: names, origin: origin, depth: depth + 1)
                rules += nested.rules
                names = nested.names
            } else if !prelude.hasPrefix("@") {
                let declarations = Self.declarations(body)
                let selectors = splitTopLevel(String(prelude), separator: ",").map(Selector.init)
                if !selectors.isEmpty && !declarations.isEmpty {
                    rules.append(
                        Rule(
                            selectors: selectors, declarations: declarations, layer: layer, media: media,
                            origin: origin))
                }
            }
        }
        return (rules, names)
    }

    static func declarations(_ text: String) -> [Declaration] {
        var output: [Declaration] = []
        for item in splitTopLevel(text, separator: ";") {
            guard let colon = firstTopLevelColon(item) else { continue }
            let name = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSupportedProperty(name), !value.isEmpty else { continue }
            guard let priority = extractImportant(from: value) else { continue }
            value = priority.value
            output += expand(name: name, value: value, important: priority.important)
        }
        return output
    }

    private static func expand(name: String, value: String, important: Bool) -> [Declaration] {
        guard !rejectsNonzeroUnitlessLength(property: name, value: value) else { return [] }
        func declaration(_ name: String, _ value: String) -> Declaration {
            Declaration(name: name, value: value, important: important)
        }
        let values = splitWhitespace(value)
        func quad(_ prefix: String) -> [Declaration] {
            guard !values.isEmpty else { return [] }
            let top = values[0]
            let right = values.count > 1 ? values[1] : top
            let bottom = values.count > 2 ? values[2] : top
            let left = values.count > 3 ? values[3] : right
            return [
                declaration("\(prefix)-top", top), declaration("\(prefix)-right", right),
                declaration("\(prefix)-bottom", bottom), declaration("\(prefix)-left", left),
            ]
        }
        switch name {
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
                component: String(name.dropFirst("border-".count)), values: values, make: declaration)
        case "background":
            guard backgroundIsValid(value) else { return [] }
            let backgroundColor =
                lastColor(in: value) ?? splitWhitespace(value).first(where: {
                    $0.hasPrefix("var(") || $0 == "currentcolor"
                }) ?? "transparent"
            return [
                declaration("background-color", backgroundColor),
                declaration("background-image", image(in: value) ?? "none"),
            ]
        case "font" where ["inherit", "initial", "unset"].contains(value.lowercased()):
            return [
                "font-style", "font-variant", "font-weight", "font-stretch", "font-size", "line-height",
                "font-family",
            ].map {
                declaration($0, value)
            }
        case "font": return font(values: values, original: value, make: declaration)
        default: return [declaration(name, value)]
        }
    }
}

private func twoAxis(
    prefix: String, values: [String], inline: Bool, make: (String, String) -> Declaration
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
            value: value.trimmingCharacters(in: .whitespacesAndNewlines), important: false)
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
        } else if value.hasSuffix("px") || value.hasSuffix("em") || value.hasSuffix("rem")
            || value == "thin" || value == "medium" || value == "thick" || isZero(value)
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

private func logicalBorder(sides: [String], values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    sides.flatMap { border(prefix: "border-\($0)", values: values, make: make) }
}

private func isZero(_ value: String) -> Bool {
    if Double(value) == 0 { return true }
    var index = value.startIndex
    if index < value.endIndex, value[index] == "+" || value[index] == "-" {
        index = value.index(after: index)
    }
    var sawZero = false
    while index < value.endIndex, value[index] == "0" {
        sawZero = true
        index = value.index(after: index)
    }
    if index < value.endIndex, value[index] == "." {
        index = value.index(after: index)
        while index < value.endIndex, value[index] == "0" {
            sawZero = true
            index = value.index(after: index)
        }
    }
    guard sawZero else { return false }
    let unit = value[index...].lowercased()
    return unit.isEmpty
        || [
            "px", "em", "rem", "ex", "ch", "ic", "lh", "rlh", "vw", "vh", "vmin", "vmax", "%",
            "cm", "mm", "q", "in", "pt", "pc",
        ].contains(unit)
}

private func borderQuad(component: String, values: [String], make: (String, String) -> Declaration)
    -> [Declaration]
{
    guard !values.isEmpty else { return [] }
    let top = values[0]
    let right = values.count > 1 ? values[1] : top
    let bottom = values.count > 2 ? values[2] : top
    let left = values.count > 3 ? values[3] : right
    return [
        make("border-top-\(component)", top), make("border-right-\(component)", right),
        make("border-bottom-\(component)", bottom), make("border-left-\(component)", left),
    ]
}

private func font(values: [String], original: String, make: (String, String) -> Declaration)
    -> [Declaration]
{
    guard
        let slash = values.firstIndex(where: {
            $0.contains("/") || $0.hasSuffix("px") || $0.hasSuffix("em") || $0.hasSuffix("rem")
                || $0.hasSuffix("%")
        })
    else { return [make("font", original)] }
    var output: [Declaration] = []
    for token in values[..<slash] {
        if token == "italic" || token == "oblique" || token == "normal" {
            output.append(make("font-style", token))
        } else if token == "bold" || Int(token) != nil {
            output.append(make("font-weight", token))
        }
    }
    let sizeLine = values[slash].split(separator: "/", maxSplits: 1).map(String.init)
    output.append(make("font-size", sizeLine[0]))
    if sizeLine.count > 1 { output.append(make("line-height", sizeLine[1])) }
    if slash + 1 < values.count {
        output.append(make("font-family", values[(slash + 1)...].joined(separator: " ")))
    }
    return output
}

private func lastColor(in value: String) -> String? {
    splitWhitespace(value).last(where: isColorToken)
}

private func backgroundIsValid(_ value: String) -> Bool {
    splitWhitespace(value).filter(isColorToken).count <= 1
}

private func isColorToken(_ token: String) -> Bool {
    let lower = token.lowercased()
    return lower.hasPrefix("#") || lower.hasPrefix("rgb(") || lower.hasPrefix("hsl(")
        || lower.hasPrefix("hwb(") || lower.hasPrefix("lab(") || lower.hasPrefix("lch(")
        || lower.hasPrefix("oklab(") || lower.hasPrefix("oklch(") || lower.hasPrefix("color(")
        || lower.hasPrefix("color-mix(") || namedColors.contains(lower)
}

private let namedColors: Set<String> = [
    "aqua", "black", "blue", "fuchsia", "gray", "green", "lime", "maroon", "navy", "olive",
    "orange", "purple", "red", "silver", "teal", "white", "yellow", "pink", "transparent",
    "currentcolor",
]
private func image(in value: String) -> String? {
    guard let start = value.range(of: "url("),
        let end = value[start.lowerBound...].firstIndex(of: ")")
    else { return value.contains("gradient(") ? value : nil }
    return String(value[start.lowerBound...end])
}

private func resolveVariables(in values: [String: String]) -> [String: String] {
    var result = values
    var visiting: Set<String> = []
    var resolved: Set<String> = []
    func compute(_ key: String) -> String? {
        if resolved.contains(key) { return result[key] }
        guard let value = values[key], visiting.count < 32, visiting.insert(key).inserted else { return nil }
        defer { visiting.remove(key) }
        let replacement = resolveVariables(in: value) { name, fallback in
            compute(name) ?? fallback
        }
        result[key] = replacement
        resolved.insert(key)
        return replacement
    }
    for (key, value) in values where value.contains("var(") {
        _ = compute(key)
    }
    return result
}

private func resolveVariables(in value: String, lookup: (String, String?) -> String?) -> String? {
    var result = value
    var expansions = 0
    while let range = result.range(of: "var(") {
        expansions += 1
        guard expansions <= 128 else { return nil }
        guard let end = matchingParen(in: result, from: range.lowerBound) else { break }
        let start = result.index(range.lowerBound, offsetBy: 4)
        let arguments = splitTopLevel(String(result[start..<end]), separator: ",")
        let name = arguments.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = arguments.dropFirst().joined(separator: ",").trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard let replacement = lookup(name, fallback.isEmpty ? nil : fallback),
            result.utf8.count + replacement.utf8.count <= 131_072
        else { return nil }
        result.replaceSubrange(range.lowerBound...end, with: replacement)
    }
    return result
}

func splitTopLevel(_ text: String, separator: Character) -> [String] {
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
private func splitWhitespace(_ value: String) -> [String] {
    var output: [String] = []
    var token = ""
    var depth = 0
    var quote: Character?
    var endedFunction = false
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
            // The input site has a few aggressively minified adjacent functional
            // values. Treat a new function after a complete function as a separator.
            if depth == 0 && endedFunction && character.isLetter {
                output.append(token)
                token = ""
                endedFunction = false
            }
            if character.isWhitespace && depth == 0 {
                if !token.isEmpty {
                    output.append(token)
                    token = ""
                }
                endedFunction = false
                continue
            }
        }
        token.append(character)
        endedFunction = quote == nil && depth == 0 && character == ")"
    }
    if !token.isEmpty { output.append(token) }
    return output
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
private func matchingParen(in source: String, from open: String.Index) -> String.Index? {
    matching(in: source, from: open, open: "(", close: ")")
}
private func matching(
    in source: String, from open: String.Index, open openCharacter: Character,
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

private func firstTopLevelIndex(of target: Character, in source: String, from start: String.Index)
    -> String.Index?
{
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
                if character == target && parentheses == 0 && brackets == 0 { return index }
            }
        }
        index = source.index(after: index)
    }
    return nil
}

private func extractLayerStatements(from source: String, names initialNames: [String: Int])
    -> (source: String, names: [String: Int])
{
    var names = initialNames
    var output = ""
    var index = source.startIndex
    var copiedThrough = source.startIndex
    while index < source.endIndex {
        guard source[index...].hasPrefix("@layer") else {
            index = source.index(after: index)
            continue
        }
        let afterKeyword = source.index(index, offsetBy: 6)
        guard afterKeyword == source.endIndex || source[afterKeyword].isWhitespace else {
            index = source.index(after: index)
            continue
        }
        var cursor = afterKeyword
        var quote: Character?
        var escaped = false
        var statementEnd: String.Index?
        while cursor < source.endIndex {
            let character = source[cursor]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" || character == "'" {
                quote = quote == character ? nil : (quote ?? character)
            } else if quote == nil {
                if character == "{" { break }
                if character == ";" {
                    statementEnd = cursor
                    break
                }
            }
            cursor = source.index(after: cursor)
        }
        guard let statementEnd else {
            index = afterKeyword
            continue
        }
        let nameRange = source[afterKeyword..<statementEnd]
        let layerNames = nameRange.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !layerNames.isEmpty, layerNames.allSatisfy({ !$0.isEmpty }) else {
            index = source.index(after: statementEnd)
            continue
        }
        for name in layerNames where names[name] == nil {
            names[name] = names.count
        }
        output += source[copiedThrough..<index]
        copiedThrough = source.index(after: statementEnd)
        index = copiedThrough
    }
    output += source[copiedThrough...]
    return (output, names)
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
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    var index = text.startIndex
    if text[index] == "+" || text[index] == "-" { index = text.index(after: index) }
    let numberStart = text.startIndex
    var sawDigit = false
    while index < text.endIndex, text[index].isNumber {
        sawDigit = true
        index = text.index(after: index)
    }
    if index < text.endIndex, text[index] == "." {
        index = text.index(after: index)
        while index < text.endIndex, text[index].isNumber {
            sawDigit = true
            index = text.index(after: index)
        }
    }
    guard sawDigit, let value = Double(text[numberStart..<index]), value >= 0 else { return nil }
    let unit = text[index...].lowercased()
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
