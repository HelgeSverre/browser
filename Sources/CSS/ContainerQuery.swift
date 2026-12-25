import CoreGraphics
import Foundation
import Platform

/// A snapshot of an ancestor query container's names, content-box dimensions,
/// and font size used to evaluate `@container` queries.
package struct ContainerSnapshot: Sendable, Equatable {
    package let names: [String]
    package let width: Double?
    package let height: Double?
    package let fontSize: Double

    package init(names: [String], width: Double?, height: Double?, fontSize: Double = 16) {
        self.names = names
        self.width = width
        self.height = height
        self.fontSize = fontSize
    }
}

/// CSS Containment 3 §3: a parsed `@container [<name>] <condition>` query.
package struct ContainerQuery: Sendable {
    package let name: String?
    package let queryText: String
    package var preludeText: String {
        if let name { return queryText.isEmpty ? name : "\(name) \(queryText)" }
        return queryText
    }
    private let expression: ContainerConditionExpression
    private let requiresInline: Bool
    private let requiresBlock: Bool

    package init?(_ source: String) {
        let trimmed = CSSComponentScanner.strippingComments(CSSInput.preprocess(source))
            .trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return nil }
        var parsedName: String?
        let conditionSource: String
        if trimmed.first == "(" || startsWithGeneralEnclosedFunction(trimmed.asciiLowercased) {
            conditionSource = trimmed
        } else if let (ident, remainder) = leadingIdentifier(in: trimmed) {
            let lower = ident.asciiLowercased
            if lower == "not" {
                conditionSource = trimmed
            } else {
                guard !["and", "or", "none"].contains(lower),
                    !CSSPropertyValue.cssWideKeywords.contains(lower)
                else { return nil }
                if remainder.isEmpty {
                    name = ident
                    queryText = ""
                    expression = .constant(.true)
                    requiresInline = false
                    requiresBlock = false
                    return
                }
                parsedName = ident
                conditionSource = remainder
            }
        } else {
            return nil
        }
        var parser = ContainerQueryParser(conditionSource)
        guard let parsed = parser.parse() else { return nil }
        name = parsedName
        queryText = conditionSource
        expression = parsed.expression
        requiresInline = parsed.requiresInline
        requiresBlock = parsed.requiresBlock
    }

    package func matches(in containers: [ContainerSnapshot], rootFontSize: Double = 16) -> Bool {
        let queriesSize = requiresInline || requiresBlock
        for container in containers {
            if let name, !container.names.contains(name) { continue }
            if queriesSize {
                // CSS Containment 3 §3.1: orientation/aspect-ratio require both
                // axes on the same container; boolean combinations qualify when
                // at least one leaf can be evaluated so missing axes yield
                // `unknown` inside Kleene `and`/`or`/`not`.
                guard expression.hasAvailableAxis(width: container.width, height: container.height) else {
                    continue
                }
            }
            return expression.evaluate(
                width: container.width,
                height: container.height,
                fontSize: container.fontSize,
                rootFontSize: rootFontSize
            ).matches
        }
        return false
    }
}

private struct ContainerLengthValue: Sendable {
    let raw: String

    func resolve(fontSize: Double, rootFontSize: Double) -> Double? {
        let context = CSSLength(
            fontSize: fontSize,
            viewport: CGSize(width: Double.nan, height: Double.nan),
            rootFontSize: rootFontSize
        )
        return context.resolve(raw, basis: 0)
    }
}

private indirect enum ContainerConditionExpression: Sendable {
    case constant(MediaTruth)
    case width(ContainerLengthValue, MediaComparison, Bool)
    case height(ContainerLengthValue, MediaComparison, Bool)
    case orientation(Bool?)
    case aspectRatio(numerator: Double, denominator: Double, comparison: MediaComparison, reversed: Bool)
    case hasAspectRatio
    case negated(ContainerConditionExpression)
    case conjunction(ContainerConditionExpression, ContainerConditionExpression)
    case disjunction(ContainerConditionExpression, ContainerConditionExpression)

    func hasAvailableAxis(width: Double?, height: Double?) -> Bool {
        switch self {
        case .constant:
            return false
        case .width:
            return width != nil
        case .height:
            return height != nil
        case .orientation, .aspectRatio, .hasAspectRatio:
            return width != nil && height != nil
        case .negated(let inner):
            return inner.hasAvailableAxis(width: width, height: height)
        case .conjunction(let lhs, let rhs), .disjunction(let lhs, let rhs):
            return lhs.hasAvailableAxis(width: width, height: height)
                || rhs.hasAvailableAxis(width: width, height: height)
        }
    }

    func evaluate(width: Double?, height: Double?, fontSize: Double, rootFontSize: Double) -> MediaTruth {
        switch self {
        case .constant(let truth):
            return truth
        case .width(let length, let comparison, let reversed):
            guard let width, let target = length.resolve(fontSize: fontSize, rootFontSize: rootFontSize)
            else { return .unknown }
            return (reversed ? comparison.matches(target, width) : comparison.matches(width, target))
                ? .true : .false
        case .height(let length, let comparison, let reversed):
            guard let height, let target = length.resolve(fontSize: fontSize, rootFontSize: rootFontSize)
            else { return .unknown }
            return (reversed ? comparison.matches(target, height) : comparison.matches(height, target))
                ? .true : .false
        case .orientation(let portrait):
            guard let width, let height else { return .unknown }
            guard let portrait else { return .true }
            return ((height >= width) == portrait) ? .true : .false
        case .aspectRatio(let numerator, let denominator, let comparison, let reversed):
            guard let width, let height else { return .unknown }
            return evaluateAspectRatio(
                width: width,
                height: height,
                numerator: numerator,
                denominator: denominator,
                comparison: comparison,
                reversed: reversed
            )
        case .hasAspectRatio:
            guard let width, let height else { return .unknown }
            return width > 0 && height > 0 ? .true : .false
        case .negated(let inner):
            return inner.evaluate(
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize
            ).negated()
        case .conjunction(let lhs, let rhs):
            return lhs.evaluate(
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize
            ).and(
                rhs.evaluate(width: width, height: height, fontSize: fontSize, rootFontSize: rootFontSize)
            )
        case .disjunction(let lhs, let rhs):
            return lhs.evaluate(
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize
            ).or(
                rhs.evaluate(width: width, height: height, fontSize: fontSize, rootFontSize: rootFontSize)
            )
        }
    }
}

private struct ContainerQueryParser {
    private let stack = NativeStackLimit()
    private let source: String
    private var requiresInline = false
    private var requiresBlock = false

    init(_ source: String) {
        self.source = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    mutating func parse() -> (
        expression: ContainerConditionExpression, requiresInline: Bool, requiresBlock: Bool
    )? {
        guard let expr = parseCondition(source) else { return nil }
        return (expr, requiresInline, requiresBlock)
    }

    private mutating func parseCondition(_ source: String) -> ContainerConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let remainder = consumingKeyword("not", from: text) {
            return parseQueryInParens(remainder).map(ContainerConditionExpression.negated)
        }
        guard let parts = splitMediaCondition(text), let first = parts.terms.first else { return nil }
        guard Set(parts.connectors).count <= 1 else { return nil }
        var result = parseQueryInParens(first)
        for (connector, term) in zip(parts.connectors, parts.terms.dropFirst()) {
            guard let termResult = parseQueryInParens(term), let prior = result else { return nil }
            result = connector == "and" ? .conjunction(prior, termResult) : .disjunction(prior, termResult)
        }
        return result
    }

    private mutating func parseQueryInParens(_ source: String) -> ContainerConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "(", let close = matchingParen(in: text, from: text.startIndex),
            text.index(after: close) == text.endIndex
        {
            let contents = String(text[text.index(after: text.startIndex)..<close])
            if let condition = parseCondition(contents) {
                return condition
            }
            return parseFeature(contents) ?? .constant(.unknown)
        }
        return isGeneralEnclosedFunction(text) ? .constant(.unknown) : nil
    }

    private mutating func parseFeature(_ source: String) -> ContainerConditionExpression? {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let colon = CSSComponentScanner.firstTopLevelColon(in: text) {
            let name = text[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isMediaIdentifier(String(name)), !value.isEmpty else { return nil }
            return feature(name: String(name), value: String(value))
        }

        guard let range = splitMediaRange(text) else { return nil }
        switch range {
        case .single(let name):
            return isMediaIdentifier(name) ? booleanFeature(name) : nil
        case .binary(let lhs, let op, let rhs):
            if isMediaIdentifier(lhs) {
                return rangeFeature(name: lhs, value: rhs, comparison: op, reversed: false)
            }
            if isMediaIdentifier(rhs) {
                return rangeFeature(name: rhs, value: lhs, comparison: op, reversed: true)
            }
            return nil
        case .chained(let lower, let lowerOp, let name, let upperOp, let upper):
            guard isMediaIdentifier(name), lowerOp.compatibleChain(with: upperOp) else { return nil }
            return chainedRangeFeature(
                name: name,
                lowerValue: lower,
                lowerComparison: lowerOp,
                upperValue: upper,
                upperComparison: upperOp
            )
        }
    }

    private mutating func feature(name: String, value: String) -> ContainerConditionExpression {
        switch name {
        case "min-width", "min-inline-size":
            requiresInline = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .width(length, .greaterThanOrEqual, false)
        case "max-width", "max-inline-size":
            requiresInline = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .width(length, .lessThanOrEqual, false)
        case "width", "inline-size":
            requiresInline = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .width(length, .equal, false)
        case "min-height", "min-block-size":
            requiresBlock = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .height(length, .greaterThanOrEqual, false)
        case "max-height", "max-block-size":
            requiresBlock = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .height(length, .lessThanOrEqual, false)
        case "height", "block-size":
            requiresBlock = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .height(length, .equal, false)
        case "orientation":
            requiresInline = true
            requiresBlock = true
            switch value {
            case "portrait": return .orientation(true)
            case "landscape": return .orientation(false)
            default: return .constant(.unknown)
            }
        case "min-aspect-ratio":
            requiresInline = true
            requiresBlock = true
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(
                numerator: n,
                denominator: d,
                comparison: .greaterThanOrEqual,
                reversed: false
            )
        case "max-aspect-ratio":
            requiresInline = true
            requiresBlock = true
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: .lessThanOrEqual, reversed: false)
        case "aspect-ratio":
            requiresInline = true
            requiresBlock = true
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: .equal, reversed: false)
        default:
            return .constant(.unknown)
        }
    }

    private mutating func booleanFeature(_ name: String) -> ContainerConditionExpression {
        switch name {
        case "width", "inline-size":
            requiresInline = true
            return .width(ContainerLengthValue(raw: "0px"), .greaterThan, false)
        case "height", "block-size":
            requiresBlock = true
            return .height(ContainerLengthValue(raw: "0px"), .greaterThan, false)
        case "orientation":
            requiresInline = true
            requiresBlock = true
            return .orientation(nil)
        case "aspect-ratio":
            requiresInline = true
            requiresBlock = true
            return .hasAspectRatio
        default:
            return .constant(.unknown)
        }
    }

    private mutating func rangeFeature(
        name: String,
        value: String,
        comparison: MediaComparison,
        reversed: Bool
    ) -> ContainerConditionExpression {
        switch name {
        case "width", "inline-size":
            requiresInline = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .width(length, comparison, reversed)
        case "height", "block-size":
            requiresBlock = true
            guard let length = containerLength(value) else { return .constant(.unknown) }
            return .height(length, comparison, reversed)
        case "aspect-ratio":
            requiresInline = true
            requiresBlock = true
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: comparison, reversed: reversed)
        default:
            return .constant(.unknown)
        }
    }

    private mutating func chainedRangeFeature(
        name: String,
        lowerValue: String,
        lowerComparison: MediaComparison,
        upperValue: String,
        upperComparison: MediaComparison
    ) -> ContainerConditionExpression {
        switch name {
        case "width", "inline-size":
            requiresInline = true
            guard let lower = containerLength(lowerValue), let upper = containerLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(.width(lower, lowerComparison, true), .width(upper, upperComparison, false))
        case "height", "block-size":
            requiresBlock = true
            guard let lower = containerLength(lowerValue), let upper = containerLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(.height(lower, lowerComparison, true), .height(upper, upperComparison, false))
        case "aspect-ratio":
            requiresInline = true
            requiresBlock = true
            guard let lower = parseMediaRatio(lowerValue), let upper = parseMediaRatio(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(
                .aspectRatio(
                    numerator: lower.0,
                    denominator: lower.1,
                    comparison: lowerComparison,
                    reversed: true
                ),
                .aspectRatio(
                    numerator: upper.0,
                    denominator: upper.1,
                    comparison: upperComparison,
                    reversed: false
                )
            )
        default:
            return .constant(.unknown)
        }
    }

    private func containerLength(_ source: String) -> ContainerLengthValue? {
        guard mediaLength(source) != nil else { return nil }
        return ContainerLengthValue(raw: source.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
