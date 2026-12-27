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
    package let customProperties: [String: String]

    package init(
        names: [String],
        width: Double?,
        height: Double?,
        fontSize: Double = 16,
        customProperties: [String: String] = [:]
    ) {
        self.names = names
        self.width = width
        self.height = height
        self.fontSize = fontSize
        self.customProperties = customProperties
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
        for (index, container) in containers.enumerated() {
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
            let parentCustomProperties =
                index + 1 < containers.count ? containers[index + 1].customProperties : nil
            return expression.evaluate(
                width: container.width,
                height: container.height,
                fontSize: container.fontSize,
                rootFontSize: rootFontSize,
                customProperties: container.customProperties,
                parentCustomProperties: parentCustomProperties
            ).matches
        }
        return false
    }
}

private struct ContainerLengthValue: Sendable {
    let raw: String

    func resolve(fontSize: Double, rootFontSize: Double) -> Double? {
        mediaLength(raw, fontSize: fontSize, rootFontSize: rootFontSize)
    }
}

private enum StyleRangeValue: Equatable, Sendable {
    case number(Double)
    case length(Double)
    case percentage(Double)
    case angle(Double)

    func compare(to other: Self, using comparison: MediaComparison) -> MediaTruth {
        switch (self, other) {
        case (.number(let a), .number(let b)),
            (.length(let a), .length(let b)),
            (.percentage(let a), .percentage(let b)),
            (.angle(let a), .angle(let b)):
            return comparison.matches(a, b) ? .true : .false
        default:
            return .unknown
        }
    }

    static func evaluate(
        _ raw: String,
        fontSize: Double,
        rootFontSize: Double,
        width: Double?,
        height: Double?
    ) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lengths = CSSLength(
            fontSize: fontSize,
            viewport: CGSize(width: Double.nan, height: Double.nan),
            rootFontSize: rootFontSize,
            containerWidth: width,
            containerHeight: height
        )
        guard let value = CSSMathContext(lengths: lengths, percentageBasis: nil).evaluate(trimmed) else {
            return nil
        }
        guard value.number.isFinite else { return nil }
        if let plain = value.value(as: nil) { return .number(plain) }
        if let pixels = value.value(as: .length) { return .length(pixels) }
        if let percent = value.value(as: .percent) { return .percentage(percent) }
        if let degrees = value.value(as: .angle) { return .angle(degrees) }
        return nil
    }
}

private enum StyleRangeOperand: Sendable {
    case property(String)
    case varReference(name: String, fallback: String?)
    case expression(String)
    case literal(String)

    func resolve(
        customProperties: [String: String],
        fontSize: Double,
        rootFontSize: Double,
        width: Double?,
        height: Double?
    ) -> StyleRangeValue? {
        let resolvedText: String
        switch self {
        case .property(let name):
            guard let raw = customProperties[name] else { return nil }
            var visited: Set<String> = [name]
            guard
                let expanded = Self.expandVars(in: raw, customProperties: customProperties, visited: &visited)
            else { return nil }
            resolvedText = expanded
        case .varReference(let name, let fallback):
            var visited: Set<String> = []
            guard
                let expanded = Self.resolveVar(
                    name: name,
                    fallback: fallback,
                    customProperties: customProperties,
                    visited: &visited
                )
            else { return nil }
            resolvedText = expanded
        case .expression(let source):
            var visited: Set<String> = []
            guard
                let expanded = Self.expandVars(
                    in: source,
                    customProperties: customProperties,
                    visited: &visited
                )
            else { return nil }
            resolvedText = expanded
        case .literal(let source):
            resolvedText = source
        }
        return StyleRangeValue.evaluate(
            resolvedText,
            fontSize: fontSize,
            rootFontSize: rootFontSize,
            width: width,
            height: height
        )
    }

    static func parseVarCall(_ text: String) -> (name: String, fallback: String?)? {
        guard text.count >= 5, String(text.prefix(4)).asciiLowercased == "var(" else { return nil }
        let open = text.index(text.startIndex, offsetBy: 3)
        guard let close = matchingParen(in: text, from: open),
            text.index(after: close) == text.endIndex
        else { return nil }
        let body = String(text[text.index(after: open)..<close])
        if let comma = firstTopLevelComma(in: body) {
            let name = body[..<comma].trimmingCSSWhitespace()
            let fallback = String(body[body.index(after: comma)...]).trimmingCSSWhitespace()
            guard name.isCustomPropertyName, isSupportedProperty(name) else { return nil }
            return (name, fallback)
        }
        let name = body.trimmingCSSWhitespace()
        guard name.isCustomPropertyName, isSupportedProperty(name) else { return nil }
        return (name, nil)
    }

    static func resolveProperty(
        _ name: String,
        in customProperties: [String: String]
    ) -> String? {
        guard let raw = customProperties[name] else { return nil }
        var visited: Set<String> = [name]
        return expandVars(in: raw, customProperties: customProperties, visited: &visited)
    }

    static func expandValue(
        _ source: String,
        customProperties: [String: String]
    ) -> String? {
        var visited: Set<String> = []
        return expandVars(in: source, customProperties: customProperties, visited: &visited)
    }

    private static func resolveVar(
        name: String,
        fallback: String?,
        customProperties: [String: String],
        visited: inout Set<String>
    ) -> String? {
        guard NativeStackLimit().hasSpace else { return nil }
        if let raw = customProperties[name] {
            guard visited.insert(name).inserted else { return nil }
            defer { visited.remove(name) }
            return expandVars(in: raw, customProperties: customProperties, visited: &visited)
        }
        guard let fallback else { return nil }
        return expandVars(in: fallback, customProperties: customProperties, visited: &visited)
    }

    private static func expandVars(
        in source: String,
        customProperties: [String: String],
        visited: inout Set<String>
    ) -> String? {
        guard NativeStackLimit().hasSpace else { return nil }
        guard source.containsFunction({ $0 == "var" }) else { return source }
        var result = ""
        var index = source.startIndex
        while index < source.endIndex {
            let ch = source[index]
            if ch == "\"" || ch == "'" {
                if let quoted = quotedString(in: source, from: index) {
                    result += source[index..<quoted.end]
                    index = quoted.end
                    continue
                }
            }
            if ch == "v" || ch == "V",
                String(source[index...].prefix(4)).asciiLowercased == "var(",
                index == source.startIndex
                    || !isStyleIdentChar(source[source.index(before: index)])
            {
                let open = source.index(index, offsetBy: 3)
                guard let close = matchingParen(in: source, from: open) else { return nil }
                let call = String(source[index...close])
                guard let parsed = parseVarCall(call),
                    let replacement = resolveVar(
                        name: parsed.name,
                        fallback: parsed.fallback,
                        customProperties: customProperties,
                        visited: &visited
                    )
                else { return nil }
                result += replacement
                index = source.index(after: close)
                continue
            }
            result.append(ch)
            index = source.index(after: index)
        }
        return result
    }

    private static func isStyleIdentChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "-" || ch == "_"
    }

    private static func firstTopLevelComma(in text: String) -> String.Index? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "(" || ch == "[" || ch == "{" {
                depth += 1
            } else if ch == ")" || ch == "]" || ch == "}" {
                depth = max(0, depth - 1)
            } else if ch == ",", depth == 0 {
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }
}

private indirect enum ContainerConditionExpression: Sendable {
    case constant(MediaTruth)
    case width(ContainerLengthValue, MediaComparison, Bool)
    case height(ContainerLengthValue, MediaComparison, Bool)
    case orientation(Bool?)
    case aspectRatio(numerator: Double, denominator: Double, comparison: MediaComparison, reversed: Bool)
    case hasAspectRatio
    case styleExists(String)
    case styleEquals(name: String, value: String)
    case styleRange(StyleRangeOperand, MediaComparison, StyleRangeOperand)
    case styleChainedRange(
        StyleRangeOperand,
        MediaComparison,
        StyleRangeOperand,
        MediaComparison,
        StyleRangeOperand
    )
    case negated(ContainerConditionExpression)
    case conjunction(ContainerConditionExpression, ContainerConditionExpression)
    case disjunction(ContainerConditionExpression, ContainerConditionExpression)

    func hasAvailableAxis(width: Double?, height: Double?) -> Bool {
        switch self {
        case .constant, .styleExists, .styleEquals, .styleRange, .styleChainedRange:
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

    func evaluate(
        width: Double?,
        height: Double?,
        fontSize: Double,
        rootFontSize: Double,
        customProperties: [String: String],
        parentCustomProperties: [String: String]? = nil
    ) -> MediaTruth {
        switch self {
        case .constant(let truth):
            return truth
        case .styleExists(let name):
            return StyleRangeOperand.resolveProperty(name, in: customProperties) != nil ? .true : .false
        case .styleEquals(let name, let expected):
            return Self.evaluateStyleEquals(
                name: name,
                expected: expected,
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize,
                customProperties: customProperties,
                parentCustomProperties: parentCustomProperties
            )
        case .styleRange(let lhs, let comparison, let rhs):
            guard
                let leftValue = lhs.resolve(
                    customProperties: customProperties,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    width: width,
                    height: height
                ),
                let rightValue = rhs.resolve(
                    customProperties: customProperties,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    width: width,
                    height: height
                )
            else { return .unknown }
            return leftValue.compare(to: rightValue, using: comparison)
        case .styleChainedRange(let lower, let lowerOp, let middle, let upperOp, let upper):
            guard
                let lowerValue = lower.resolve(
                    customProperties: customProperties,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    width: width,
                    height: height
                ),
                let middleValue = middle.resolve(
                    customProperties: customProperties,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    width: width,
                    height: height
                ),
                let upperValue = upper.resolve(
                    customProperties: customProperties,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    width: width,
                    height: height
                )
            else { return .unknown }
            let first = lowerValue.compare(to: middleValue, using: lowerOp)
            let second = middleValue.compare(to: upperValue, using: upperOp)
            if first == .unknown || second == .unknown { return .unknown }
            return first.and(second)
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
                rootFontSize: rootFontSize,
                customProperties: customProperties,
                parentCustomProperties: parentCustomProperties
            ).negated()
        case .conjunction(let lhs, let rhs):
            return lhs.evaluate(
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize,
                customProperties: customProperties,
                parentCustomProperties: parentCustomProperties
            ).and(
                rhs.evaluate(
                    width: width,
                    height: height,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    customProperties: customProperties,
                    parentCustomProperties: parentCustomProperties
                )
            )
        case .disjunction(let lhs, let rhs):
            return lhs.evaluate(
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize,
                customProperties: customProperties,
                parentCustomProperties: parentCustomProperties
            ).or(
                rhs.evaluate(
                    width: width,
                    height: height,
                    fontSize: fontSize,
                    rootFontSize: rootFontSize,
                    customProperties: customProperties,
                    parentCustomProperties: parentCustomProperties
                )
            )
        }
    }

    /// CSS Conditional 5 §2: evaluates `style(--prop: value)` with `var()` substitution
    /// on both sides, CSS-wide keywords (`initial`, `unset`, `inherit`, `revert`, `revert-layer`),
    /// and computed-value equality for compatible numeric/length/percentage/angle values.
    private static func evaluateStyleEquals(
        name: String,
        expected: String,
        width: Double?,
        height: Double?,
        fontSize: Double,
        rootFontSize: Double,
        customProperties: [String: String],
        parentCustomProperties: [String: String]?
    ) -> MediaTruth {
        let actualResolved = StyleRangeOperand.resolveProperty(name, in: customProperties)
        let keyword = expected.trimmingCSSWhitespace().asciiLowercased
        switch keyword {
        case "initial":
            return actualResolved == nil ? .true : .false
        case "inherit", "unset", "revert", "revert-layer":
            let parentResolved = parentCustomProperties.flatMap {
                StyleRangeOperand.resolveProperty(name, in: $0)
            }
            if actualResolved == nil && parentResolved == nil { return .true }
            guard let actual = actualResolved, let parent = parentResolved else { return .false }
            return compareStyleValues(
                actual,
                parent,
                width: width,
                height: height,
                fontSize: fontSize,
                rootFontSize: rootFontSize
            )
        default:
            break
        }

        guard let actual = actualResolved,
            let expectedResolved = StyleRangeOperand.expandValue(expected, customProperties: customProperties)
        else { return .false }

        return compareStyleValues(
            actual,
            expectedResolved,
            width: width,
            height: height,
            fontSize: fontSize,
            rootFontSize: rootFontSize
        )
    }

    private static func compareStyleValues(
        _ lhs: String,
        _ rhs: String,
        width: Double?,
        height: Double?,
        fontSize: Double,
        rootFontSize: Double
    ) -> MediaTruth {
        if let leftValue = StyleRangeValue.evaluate(
            lhs,
            fontSize: fontSize,
            rootFontSize: rootFontSize,
            width: width,
            height: height
        ),
            let rightValue = StyleRangeValue.evaluate(
                rhs,
                fontSize: fontSize,
                rootFontSize: rootFontSize,
                width: width,
                height: height
            )
        {
            let truth = leftValue.compare(to: rightValue, using: .equal)
            return truth == .true ? .true : .false
        }
        return normalizeStyleTokens(lhs) == normalizeStyleTokens(rhs) ? .true : .false
    }

    /// Normalizes token whitespace outside quoted strings while preserving case sensitivity.
    private static func normalizeStyleTokens(_ source: String) -> String {
        let trimmed = source.trimmingCSSWhitespace()
        guard !trimmed.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(trimmed.count)
        var pendingSpace = false
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if ch == "\"" || ch == "'" {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                if let quoted = quotedString(in: trimmed, from: index) {
                    result += trimmed[index..<quoted.end]
                    index = quoted.end
                    continue
                }
            }
            if isCSSWhitespace(ch) {
                pendingSpace = true
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.append(ch)
            }
            index = trimmed.index(after: index)
        }
        return result
    }
}

private struct ContainerQueryParser {
    private let stack = NativeStackLimit()
    private let source: String
    private var requiresInline = false
    private var requiresBlock = false

    init(_ source: String) {
        // Preserve casing so custom property names and values inside `style(...)` stay case-sensitive.
        self.source = source.trimmingCharacters(in: .whitespacesAndNewlines)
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
        if let remainder = consumingASCIIKeyword("not", from: text) {
            return parseQueryInParens(remainder).map(ContainerConditionExpression.negated)
        }
        guard let parts = splitContainerCondition(text), let first = parts.terms.first else { return nil }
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
        if let contents = styleFunctionContents(text) {
            return parseStyleCondition(contents) ?? .constant(.unknown)
        }
        return isGeneralEnclosedFunction(text) ? .constant(.unknown) : nil
    }

    private mutating func parseStyleCondition(_ source: String) -> ContainerConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let remainder = consumingASCIIKeyword("not", from: text),
            let inner = parseStyleQueryInParens(remainder)
        {
            return .negated(inner)
        }
        if let parts = splitContainerCondition(text), !parts.connectors.isEmpty,
            Set(parts.connectors).count <= 1,
            let first = parts.terms.first,
            var result = parseStyleQueryInParens(first)
        {
            var matchedAll = true
            for (connector, term) in zip(parts.connectors, parts.terms.dropFirst()) {
                guard let termResult = parseStyleQueryInParens(term) else {
                    matchedAll = false
                    break
                }
                result =
                    connector == "and" ? .conjunction(result, termResult) : .disjunction(result, termResult)
            }
            if matchedAll { return result }
        }
        if let parens = parseStyleQueryInParens(text) {
            return parens
        }
        return parseStyleFeature(text)
    }

    private mutating func parseStyleQueryInParens(_ source: String) -> ContainerConditionExpression? {
        guard stack.hasSpace else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "(", let close = matchingParen(in: text, from: text.startIndex),
            text.index(after: close) == text.endIndex
        {
            let contents = String(text[text.index(after: text.startIndex)..<close])
            return parseStyleCondition(contents) ?? .constant(.unknown)
        }
        return isGeneralEnclosedFunction(text) ? .constant(.unknown) : nil
    }

    private func parseStyleFeature(_ source: String) -> ContainerConditionExpression {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .constant(.unknown) }
        if let colon = CSSComponentScanner.firstTopLevelColon(in: text) {
            let name = text[..<colon].trimmingCSSWhitespace()
            let value = text[text.index(after: colon)...].trimmingCSSWhitespace()
            guard name.isCustomPropertyName, isSupportedProperty(name) else {
                return .constant(.unknown)
            }
            return .styleEquals(name: name, value: value)
        }
        guard let range = splitMediaRange(text) else { return .constant(.unknown) }
        switch range {
        case .single(let operand):
            guard operand.isCustomPropertyName, isSupportedProperty(operand) else {
                return .constant(.unknown)
            }
            return .styleExists(operand)
        case .binary(let lhs, let op, let rhs):
            guard let left = parseStyleRangeOperand(lhs),
                let right = parseStyleRangeOperand(rhs)
            else { return .constant(.unknown) }
            return .styleRange(left, op, right)
        case .chained(let lower, let lowerOp, let middle, let upperOp, let upper):
            guard lowerOp.compatibleChain(with: upperOp),
                let lowerOperand = parseStyleRangeOperand(lower),
                let middleOperand = parseStyleRangeOperand(middle),
                let upperOperand = parseStyleRangeOperand(upper)
            else { return .constant(.unknown) }
            return .styleChainedRange(lowerOperand, lowerOp, middleOperand, upperOp, upperOperand)
        }
    }

    private func parseStyleRangeOperand(_ raw: String) -> StyleRangeOperand? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.isCustomPropertyName, isSupportedProperty(text) {
            return .property(text)
        }
        if let varCall = StyleRangeOperand.parseVarCall(text) {
            return .varReference(name: varCall.name, fallback: varCall.fallback)
        }
        if text.containsFunction({ $0 == "var" }) {
            return .expression(text)
        }
        guard StyleRangeValue.evaluate(text, fontSize: 16, rootFontSize: 16, width: 100, height: 100) != nil
        else { return nil }
        return .literal(text)
    }

    private mutating func parseFeature(_ source: String) -> ContainerConditionExpression? {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased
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

private func styleFunctionContents(_ text: String) -> String? {
    guard text.count >= 7, String(text.prefix(6)).asciiLowercased == "style(" else { return nil }
    let open = text.index(text.startIndex, offsetBy: 5)
    guard let close = matchingParen(in: text, from: open),
        text.index(after: close) == text.endIndex
    else { return nil }
    return String(text[text.index(after: open)..<close])
}

private func consumingASCIIKeyword(_ keyword: String, from source: String) -> String? {
    guard source.count >= keyword.count else { return nil }
    let end = source.index(source.startIndex, offsetBy: keyword.count)
    guard String(source[..<end]).asciiLowercased == keyword else { return nil }
    guard end == source.endIndex || source[end].isWhitespace else { return nil }
    return source[end...].trimmingCharacters(in: .whitespacesAndNewlines)
}

private func splitContainerCondition(_ source: String) -> (terms: [String], connectors: [String])? {
    var terms: [String] = []
    var connectors: [String] = []
    var start = source.startIndex
    var index = source.startIndex
    var state = CSSComponentScanner.State()
    while index < source.endIndex {
        let (top, _) = state.consume(source, at: index)
        guard !state.unmatchedClosing else { return nil }
        if top, state.blocks.isEmpty, state.quote == nil, state.commentEnd == nil,
            let (word, end) = containerConnectorEnd(in: source, at: index)
        {
            let term = source[start..<index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return nil }
            terms.append(term)
            connectors.append(word)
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

private func containerConnectorEnd(in source: String, at index: String.Index) -> (String, String.Index)? {
    let before = index == source.startIndex || source[source.index(before: index)].isWhitespace
    guard before else { return nil }
    let remaining = source[index...]
    for word in ["and", "or"] {
        guard remaining.count >= word.count else { continue }
        let end = source.index(index, offsetBy: word.count)
        guard String(source[index..<end]).asciiLowercased == word else { continue }
        let after = end == source.endIndex || source[end].isWhitespace
        if after { return (word, end) }
    }
    return nil
}
