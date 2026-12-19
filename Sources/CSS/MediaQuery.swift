import Foundation
import Platform

/// A media query binds to one appearance and accessibility snapshot.
/// Headless documents use a light canvas with no accessibility preference.
package struct MediaPreferences: Sendable, Hashable {
    let dark: Bool
    let reducedMotion: Bool
    let reducedTransparency: Bool
    let increasedContrast: Bool

    package init(
        dark: Bool = false,
        reducedMotion: Bool = false,
        reducedTransparency: Bool = false,
        increasedContrast: Bool = false
    ) {
        self.dark = dark
        self.reducedMotion = reducedMotion
        self.reducedTransparency = reducedTransparency
        self.increasedContrast = increasedContrast
    }
}

/// A parsed media query evaluated against the viewport supplied by the embedding document.
///
/// Media condition parsing preserves the `unknown` value used by Media Queries Level 4 until
/// the complete condition is evaluated. This matters when a supported branch makes an unknown
/// branch irrelevant, such as `unknown or true`.
public struct MediaQuery: Sendable {
    private let expression: MediaQueryExpression

    public init(_ source: String) {
        self.init(source, preferences: .init())
    }

    package init(_ source: String, preferences: MediaPreferences) {
        expression = .alternatives(
            splitTopLevel(source, separator: ",").map {
                MediaQueryParser($0, preferences: preferences).parse() ?? .constant(.false)
            }
        )
    }

    static func isValid(_ raw: String) -> Bool {
        MediaQueryParser(raw, preferences: .init()).parse() != nil
    }

    public func matches(viewportWidth: Double) -> Bool {
        expression.evaluate(viewportWidth).matches
    }

    func matches(_ viewportWidth: Double) -> Bool {
        matches(viewportWidth: viewportWidth)
    }

    func combined(with other: MediaQuery) -> MediaQuery {
        MediaQuery(expression: .conjunction([expression, other.expression]))
    }

    private init(expression: MediaQueryExpression) {
        self.expression = expression
    }
}

private indirect enum MediaQueryExpression: Sendable {
    case alternatives([MediaConditionExpression])
    case conjunction([MediaQueryExpression])

    func evaluate(_ viewportWidth: Double) -> MediaTruth {
        switch self {
        case .alternatives(let clauses):
            clauses.isEmpty ? .true : clauses.reduce(.false) { $0.or($1.evaluate(viewportWidth)) }
        case .conjunction(let expressions):
            expressions.reduce(.true) { $0.and($1.evaluate(viewportWidth)) }
        }
    }
}

private enum MediaTruth: Sendable {
    case `true`
    case `false`
    case unknown

    var matches: Bool { self == .true }

    func negated() -> Self {
        switch self {
        case .true: .false
        case .false: .true
        case .unknown: .unknown
        }
    }

    func and(_ other: Self) -> Self {
        if self == .false || other == .false { return .false }
        if self == .unknown || other == .unknown { return .unknown }
        return .true
    }

    func or(_ other: Self) -> Self {
        if self == .true || other == .true { return .true }
        if self == .unknown || other == .unknown { return .unknown }
        return .false
    }
}

private indirect enum MediaConditionExpression: Sendable {
    case constant(MediaTruth)
    case width(Double, MediaComparison, Bool)
    case negated(MediaConditionExpression)
    case conjunction(MediaConditionExpression, MediaConditionExpression)
    case disjunction(MediaConditionExpression, MediaConditionExpression)

    func evaluate(_ viewportWidth: Double) -> MediaTruth {
        switch self {
        case .constant(let result): result
        case .width(let value, let comparison, let reversed):
            (reversed ? comparison.matches(value, viewportWidth) : comparison.matches(viewportWidth, value))
                ? .true : .false
        case .negated(let expression): expression.evaluate(viewportWidth).negated()
        case .conjunction(let lhs, let rhs): lhs.evaluate(viewportWidth).and(rhs.evaluate(viewportWidth))
        case .disjunction(let lhs, let rhs): lhs.evaluate(viewportWidth).or(rhs.evaluate(viewportWidth))
        }
    }
}

private struct MediaQueryParser {
    private let stack = NativeStackLimit()
    private let source: String
    private let preferences: MediaPreferences

    init(_ source: String, preferences: MediaPreferences) {
        self.source = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.preferences = preferences
    }

    func parse() -> MediaConditionExpression? {
        guard !source.isEmpty else { return nil }

        if let remainder = consumingKeyword("only", from: source) {
            return parseTypeQuery(remainder, negated: false)
        }
        if let remainder = consumingKeyword("not", from: source), remainder.first != "(" {
            return parseTypeQuery(remainder, negated: true)
        }
        if source.first == "(" || isGeneralEnclosedFunction(source) {
            return parseCondition(source, allowsOr: true)
        }
        return parseTypeQuery(source, negated: false)
    }

    private func parseTypeQuery(_ source: String, negated: Bool) -> MediaConditionExpression? {
        guard let (type, remainder) = leadingIdentifier(in: source) else { return nil }
        guard !["not", "only", "and", "or", "layer"].contains(type) else { return nil }

        var result: MediaConditionExpression =
            switch type {
            case "all", "screen": .constant(.true)
            default: .constant(.false)
            }
        guard !remainder.isEmpty else { return negated ? .negated(result) : result }
        guard let condition = consumingKeyword("and", from: remainder) else { return nil }
        guard let conditionResult = parseCondition(condition, allowsOr: false) else { return nil }
        result = .conjunction(result, conditionResult)
        return negated ? .negated(result) : result
    }

    private func parseCondition(_ source: String, allowsOr: Bool) -> MediaConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let remainder = consumingKeyword("not", from: text) {
            return parseMediaInParens(remainder).map(MediaConditionExpression.negated)
        }
        guard let parts = splitCondition(text), let first = parts.terms.first else { return nil }
        if parts.connectors.contains("or"), !allowsOr { return nil }
        guard Set(parts.connectors).count <= 1 else { return nil }
        var result = parseMediaInParens(first)
        for (connector, term) in zip(parts.connectors, parts.terms.dropFirst()) {
            guard let termResult = parseMediaInParens(term), let prior = result else {
                return nil
            }
            result = connector == "and" ? .conjunction(prior, termResult) : .disjunction(prior, termResult)
        }
        return result
    }

    private func parseMediaInParens(_ source: String) -> MediaConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "(", let close = matchingParen(in: text, from: text.startIndex),
            text.index(after: close) == text.endIndex
        {
            let contents = String(text[text.index(after: text.startIndex)..<close])
            if let condition = parseCondition(contents, allowsOr: true) {
                return condition
            }
            return parseFeature(contents) ?? .constant(.unknown)
        }
        return isGeneralEnclosedFunction(text) ? .constant(.unknown) : nil
    }

    private func parseFeature(_ source: String) -> MediaConditionExpression? {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let colon = CSSComponentScanner.firstTopLevelColon(in: text) {
            let name = text[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isIdentifier(String(name)), !value.isEmpty else { return nil }
            return feature(name: String(name), value: String(value))
        }

        let tokens = mediaComparisonTokens(text)
        if tokens.count == 1, isIdentifier(tokens[0]) { return booleanFeature(tokens[0]) }
        if tokens.count == 3 {
            if isIdentifier(tokens[0]), MediaComparison(rawValue: tokens[1]) != nil {
                return rangeFeature(name: tokens[0], value: tokens[2], comparison: tokens[1], reversed: false)
            }
            if MediaComparison(rawValue: tokens[1]) != nil, isIdentifier(tokens[2]) {
                return rangeFeature(name: tokens[2], value: tokens[0], comparison: tokens[1], reversed: true)
            }
        }
        if tokens.count == 5,
            let lower = MediaComparison(rawValue: tokens[1]), isIdentifier(tokens[2]),
            let upper = MediaComparison(rawValue: tokens[3])
        {
            return chainedRangeFeature(
                name: tokens[2],
                lowerValue: tokens[0],
                lowerComparison: lower,
                upperValue: tokens[4],
                upperComparison: upper
            )
        }
        return nil
    }

    private func feature(name: String, value: String) -> MediaConditionExpression {
        switch name {
        case "min-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .greaterThanOrEqual, false)
        case "max-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .lessThanOrEqual, false)
        case "width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .equal, false)
        case "hover", "any-hover":
            guard ["hover", "none"].contains(value) else { return .constant(.unknown) }
            return .constant(value == "hover" ? .true : .false)
        case "pointer", "any-pointer":
            guard ["fine", "coarse", "none"].contains(value) else { return .constant(.unknown) }
            return .constant(value == "fine" ? .true : .false)
        case "prefers-color-scheme":
            guard value == "dark" || value == "light" else { return .constant(.unknown) }
            return .constant((value == "dark") == preferences.dark ? .true : .false)
        case "prefers-contrast":
            guard ["no-preference", "more", "less", "custom"].contains(value) else {
                return .constant(.unknown)
            }
            let contrast = preferences.increasedContrast ? "more" : "no-preference"
            return .constant(value == contrast ? .true : .false)
        case "forced-colors":
            guard value == "none" || value == "active" else { return .constant(.unknown) }
            return .constant(value == "none" ? .true : .false)
        case "prefers-reduced-motion", "prefers-reduced-transparency":
            guard value == "reduce" || value == "no-preference" else { return .constant(.unknown) }
            let reduce =
                name == "prefers-reduced-motion" ? preferences.reducedMotion : preferences.reducedTransparency
            return .constant((value == "reduce") == reduce ? .true : .false)
        default:
            return .constant(.unknown)
        }
    }

    private func booleanFeature(_ name: String) -> MediaConditionExpression {
        switch name {
        case "width": return .width(0, .greaterThan, false)
        case "hover", "any-hover", "pointer", "any-pointer", "prefers-color-scheme": return .constant(.true)
        case "prefers-contrast": return .constant(preferences.increasedContrast ? .true : .false)
        case "forced-colors": return .constant(.false)
        case "prefers-reduced-motion", "prefers-reduced-transparency":
            return feature(name: name, value: "reduce")
        default: return .constant(.unknown)
        }
    }

    private func rangeFeature(
        name: String,
        value: String,
        comparison: String,
        reversed: Bool
    ) -> MediaConditionExpression {
        guard name == "width", let comparison = MediaComparison(rawValue: comparison),
            let length = mediaLength(value)
        else { return .constant(.unknown) }
        return .width(length, comparison, reversed)
    }

    private func chainedRangeFeature(
        name: String,
        lowerValue: String,
        lowerComparison: MediaComparison,
        upperValue: String,
        upperComparison: MediaComparison
    ) -> MediaConditionExpression {
        guard name == "width", let lower = mediaLength(lowerValue), let upper = mediaLength(upperValue)
        else { return .constant(.unknown) }
        return .conjunction(.width(lower, lowerComparison, true), .width(upper, upperComparison, false))
    }
}

private enum MediaComparison: String {
    case lessThan = "<"
    case lessThanOrEqual = "<="
    case greaterThan = ">"
    case greaterThanOrEqual = ">="
    case equal = "="

    func matches(_ lhs: Double, _ rhs: Double) -> Bool {
        switch self {
        case .lessThan: lhs < rhs
        case .lessThanOrEqual: lhs <= rhs
        case .greaterThan: lhs > rhs
        case .greaterThanOrEqual: lhs >= rhs
        case .equal: lhs == rhs
        }
    }
}

private func consumingKeyword(_ keyword: String, from source: String) -> String? {
    guard source.hasPrefix(keyword) else { return nil }
    let end = source.index(source.startIndex, offsetBy: keyword.count)
    guard end == source.endIndex || source[end].isWhitespace else { return nil }
    return source[end...].trimmingCharacters(in: .whitespacesAndNewlines)
}

private func leadingIdentifier(in source: String) -> (String, String)? {
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = text.first, first.isLetter || first == "_" || first == "-" else { return nil }
    var end = text.startIndex
    while end < text.endIndex {
        let character = text[end]
        guard character.isLetter || character.isNumber || character == "_" || character == "-" else { break }
        end = text.index(after: end)
    }
    return (String(text[..<end]), String(text[end...]).trimmingCharacters(in: .whitespacesAndNewlines))
}

private func isIdentifier(_ source: String) -> Bool {
    guard let (identifier, remainder) = leadingIdentifier(in: source) else { return false }
    return identifier == source && remainder.isEmpty
}

private func isGeneralEnclosedFunction(_ source: String) -> Bool {
    guard let (_, remainder) = leadingIdentifier(in: source), remainder.first == "(",
        let close = matchingParen(in: remainder, from: remainder.startIndex)
    else { return false }
    return remainder.index(after: close) == remainder.endIndex
}

private func splitCondition(_ source: String) -> (terms: [String], connectors: [String])? {
    var terms: [String] = []
    var connectors: [String] = []
    var start = source.startIndex
    var index = source.startIndex
    var state = CSSComponentScanner.State()
    while index < source.endIndex {
        let (top, _) = state.consume(source, at: index)
        guard !state.unmatchedClosing else { return nil }
        if top, state.blocks.isEmpty, state.quote == nil, state.commentEnd == nil,
            let end = mediaConnectorEnd(in: source, at: index)
        {
            let term = source[start..<index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return nil }
            terms.append(term)
            connectors.append(String(source[index..<end]))
            start = end
            index = end
            continue
        }
        index = source.index(after: index)
    }
    guard state.blocks.isEmpty, state.quote == nil, !state.unmatchedClosing else { return nil }
    let final = source[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !final.isEmpty else { return nil }
    terms.append(final)
    return (terms, connectors)
}

private func mediaConnectorEnd(in source: String, at index: String.Index) -> String.Index? {
    for word in ["and", "or"] {
        guard source[index...].hasPrefix(word) else { continue }
        let end = source.index(index, offsetBy: word.count)
        let before = index == source.startIndex || source[source.index(before: index)].isWhitespace
        let after = end == source.endIndex || source[end].isWhitespace
        if before && after { return end }
    }
    return nil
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
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let (value, unit) = lengthComponent(trimmed), value >= 0, unit != "%" else { return nil }
    let context = CSSLength(fontSize: 16, viewport: CGSize(width: Double.nan, height: Double.nan))
    return context.resolve(trimmed, basis: 0)
}
