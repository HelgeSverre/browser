import CoreGraphics
import Foundation
import Platform

/// A media query binds to one appearance and accessibility snapshot.
/// Headless documents use a light canvas with no accessibility preference.
package struct MediaPreferences: Sendable, Hashable {
    package let dark: Bool
    let reducedMotion: Bool
    let reducedTransparency: Bool
    let increasedContrast: Bool
    let fullscreen: Bool
    /// Device pixels per CSS pixel.
    private(set) var scale = 1.0
    private(set) var scripting = true
    private(set) var deviceWidth: Double?
    private(set) var deviceHeight: Double?

    package init(
        dark: Bool = false,
        reducedMotion: Bool = false,
        reducedTransparency: Bool = false,
        increasedContrast: Bool = false,
        fullscreen: Bool = false,
        deviceWidth: Double? = nil,
        deviceHeight: Double? = nil
    ) {
        self.dark = dark
        self.reducedMotion = reducedMotion
        self.reducedTransparency = reducedTransparency
        self.increasedContrast = increasedContrast
        self.fullscreen = fullscreen
        self.deviceWidth = deviceWidth
        self.deviceHeight = deviceHeight
    }

    package func updated(
        fullscreen: Bool,
        scale: Double,
        scripting: Bool,
        deviceSize: CGSize? = nil
    ) -> Self {
        var result = Self(
            dark: dark,
            reducedMotion: reducedMotion,
            reducedTransparency: reducedTransparency,
            increasedContrast: increasedContrast,
            fullscreen: fullscreen,
            deviceWidth: deviceSize.map { Double($0.width) } ?? deviceWidth,
            deviceHeight: deviceSize.map { Double($0.height) } ?? deviceHeight
        )
        result.scale = scale
        result.scripting = scripting
        return result
    }
}

/// A parsed media query evaluated against the viewport supplied by the embedding document.
///
/// Media condition parsing preserves the `unknown` value used by Media Queries Level 4 until
/// the complete condition is evaluated. This matters when a supported branch makes an unknown
/// branch irrelevant, such as `unknown or true`.
public struct MediaQuery: Sendable {
    private let expression: MediaQueryExpression
    package let usesDisplayMode: Bool

    public init(_ source: String) {
        self.init(source, preferences: .init())
    }

    package init(_ source: String, preferences: MediaPreferences) {
        var usesDisplayMode = false
        expression = .alternatives(
            splitTopLevel(source, separator: ",").map { source in
                let parser = MediaQueryParser(source, preferences: preferences)
                guard let expression = parser.parse() else { return .constant(.false) }
                usesDisplayMode = usesDisplayMode || parser.usesDisplayMode
                return expression
            }
        )
        self.usesDisplayMode = usesDisplayMode
    }

    static func isValid(_ raw: String) -> Bool {
        MediaQueryParser(raw, preferences: .init()).parse() != nil
    }

    public func matches(viewport: CGSize) -> Bool {
        expression.evaluate(width: viewport.width, height: viewport.height).matches
    }

    public func matches(viewportWidth: Double, viewportHeight: Double? = nil) -> Bool {
        expression.evaluate(width: viewportWidth, height: viewportHeight).matches
    }

    func matches(_ viewportWidth: Double, height viewportHeight: Double? = nil) -> Bool {
        matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
    }

    func matches(_ viewport: CGSize) -> Bool {
        matches(viewport: viewport)
    }

    func combined(with other: MediaQuery) -> MediaQuery {
        if case .conjunction(var list) = expression {
            list.append(other.expression)
            return MediaQuery(
                expression: .conjunction(list),
                usesDisplayMode: usesDisplayMode || other.usesDisplayMode
            )
        }
        return MediaQuery(
            expression: .conjunction([expression, other.expression]),
            usesDisplayMode: usesDisplayMode || other.usesDisplayMode
        )
    }

    static func combining(_ outer: MediaQuery?, _ inner: MediaQuery?) -> MediaQuery? {
        guard let outer, let inner else { return outer ?? inner }
        return outer.combined(with: inner)
    }

    private init(expression: MediaQueryExpression, usesDisplayMode: Bool = false) {
        self.expression = expression
        self.usesDisplayMode = usesDisplayMode
    }
}

private indirect enum MediaQueryExpression: Sendable {
    case alternatives([MediaConditionExpression])
    case conjunction([MediaQueryExpression])

    func evaluate(width: Double, height: Double?) -> MediaTruth {
        switch self {
        case .alternatives(let clauses):
            clauses.isEmpty
                ? .true : clauses.reduce(.false) { $0.or($1.evaluate(width: width, height: height)) }
        case .conjunction(let expressions):
            expressions.reduce(.true) { $0.and($1.evaluate(width: width, height: height)) }
        }
    }
}

enum MediaTruth: Sendable {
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
    case height(Double, MediaComparison, Bool)
    case orientation(Bool?)  // true = portrait, false = landscape, nil = boolean presence
    case aspectRatio(numerator: Double, denominator: Double, comparison: MediaComparison, reversed: Bool)
    case hasAspectRatio
    /// A device capability with a fixed integer value, such as `color`.
    case capability(actual: Double, value: Double, MediaComparison, reversed: Bool)
    case negated(MediaConditionExpression)
    case conjunction(MediaConditionExpression, MediaConditionExpression)
    case disjunction(MediaConditionExpression, MediaConditionExpression)

    func evaluate(width: Double, height: Double?) -> MediaTruth {
        switch self {
        case .constant(let result):
            return result
        case .width(let value, let comparison, let reversed):
            return (reversed ? comparison.matches(value, width) : comparison.matches(width, value))
                ? .true : .false
        case .height(let value, let comparison, let reversed):
            guard let height else { return .unknown }
            return (reversed ? comparison.matches(value, height) : comparison.matches(height, value))
                ? .true : .false
        case .orientation(let portrait):
            guard let height else { return .unknown }
            guard let portrait else { return .true }
            return ((height >= width) == portrait) ? .true : .false
        case .aspectRatio(let numerator, let denominator, let comparison, let reversed):
            guard let height else { return .unknown }
            return evaluateAspectRatio(
                width: width,
                height: height,
                numerator: numerator,
                denominator: denominator,
                comparison: comparison,
                reversed: reversed
            )
        case .hasAspectRatio:
            guard let height else { return .unknown }
            return width > 0 && height > 0 ? .true : .false
        case .capability(let actual, let value, let comparison, let reversed):
            return (reversed ? comparison.matches(value, actual) : comparison.matches(actual, value))
                ? .true : .false
        case .negated(let expression):
            return expression.evaluate(width: width, height: height).negated()
        case .conjunction(let lhs, let rhs):
            return lhs.evaluate(width: width, height: height).and(
                rhs.evaluate(width: width, height: height)
            )
        case .disjunction(let lhs, let rhs):
            return lhs.evaluate(width: width, height: height).or(
                rhs.evaluate(width: width, height: height)
            )
        }
    }
}

func evaluateAspectRatio(
    width: Double,
    height: Double,
    numerator: Double,
    denominator: Double,
    comparison: MediaComparison,
    reversed: Bool
) -> MediaTruth {
    guard width >= 0, height >= 0, !(width == 0 && height == 0) else { return .false }
    let lhs = width * denominator
    let rhs = height * numerator
    return (reversed ? comparison.matches(rhs, lhs) : comparison.matches(lhs, rhs)) ? .true : .false
}

private final class MediaQueryParser {
    private let stack = NativeStackLimit()
    private let source: String
    private let preferences: MediaPreferences
    private(set) var usesDisplayMode = false

    init(_ source: String, preferences: MediaPreferences) {
        self.source = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.preferences = preferences
    }

    func parse() -> MediaConditionExpression? {
        guard !source.isEmpty else { return nil }

        if let remainder = consumingKeyword("only", from: source) {
            return parseTypeQuery(remainder, negated: false)
        }
        if let remainder = consumingKeyword("not", from: source) {
            if remainder.first == "(" || startsWithGeneralEnclosedFunction(remainder) {
                return parseCondition(source, allowsOr: true)
            }
            return parseTypeQuery(remainder, negated: true)
        }
        if source.first == "(" || startsWithGeneralEnclosedFunction(source) {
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
        guard let parts = splitMediaCondition(text), let first = parts.terms.first else { return nil }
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

    /// Media Queries §6: a headless document renders to an 8-bit-per-component
    /// colour display without a colour lookup table or a monochrome mode.
    private static let capabilities: [String: Double] = ["color": 8, "color-index": 0, "monochrome": 0]

    /// Media Queries 5 §4 to §6, and the pixel ratio features of the Compatibility standard.
    private static let resolutions: [String: (MediaComparison, isRatio: Bool)] = [
        "resolution": (.equal, false), "min-resolution": (.greaterThanOrEqual, false),
        "max-resolution": (.lessThanOrEqual, false), "-webkit-device-pixel-ratio": (.equal, true),
        "-webkit-min-device-pixel-ratio": (.greaterThanOrEqual, true),
        "-webkit-max-device-pixel-ratio": (.lessThanOrEqual, true),
    ]

    private func resolution(
        _ value: String,
        _ comparison: MediaComparison,
        isRatio: Bool,
        reversed: Bool
    ) -> MediaConditionExpression {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .constant(.unknown) }
        let resolved: Double?
        if isRatio {
            resolved = mediaNumber(trimmed)
        } else if trimmed.utf8.contains(0x28) {
            if let evaluated = CSSMathContext().evaluate(trimmed),
                !evaluated.isRelative,
                let dppx = evaluated.value(as: .resolution),
                dppx.isFinite
            {
                resolved = dppx
            } else {
                resolved = nil
            }
        } else {
            let units: [(String, Double)] = [("dppx", 1), ("dpcm", 2.54 / 96), ("dpi", 1.0 / 96), ("x", 1)]
            if let (unit, size) = units.first(where: { trimmed.hasSuffix($0.0) }),
                let parsed = cssNumber(String(trimmed.dropLast(unit.count)))
            {
                resolved = parsed * size
            } else {
                resolved = nil
            }
        }
        guard let target = resolved, target.isFinite, target >= 0 else { return .constant(.unknown) }
        return .capability(
            actual: preferences.scale,
            value: target,
            comparison,
            reversed: reversed
        )
    }

    /// The accepted keywords of a feature and the one that describes this browser.
    private func keywords(_ name: String) -> (values: [String], current: String)? {
        switch name {
        case "inverted-colors": (["none", "inverted"], "none")
        case "color-gamut": (["srgb", "p3", "rec2020"], "srgb")
        case "dynamic-range", "video-dynamic-range": (["standard", "high"], "standard")
        case "update": (["none", "slow", "fast"], "fast")
        case "scripting": (["none", "initial-only", "enabled"], preferences.scripting ? "enabled" : "none")
        case "overflow-block": (["none", "scroll", "paged"], "scroll")
        case "overflow-inline": (["none", "scroll"], "scroll")
        default: nil
        }
    }

    /// Splits `min-`/`max-` prefixes from a capability feature name.
    private func capability(_ name: String) -> (actual: Double, comparison: MediaComparison)? {
        if let actual = Self.capabilities[name] { return (actual, .equal) }
        if name.hasPrefix("min-"), let actual = Self.capabilities[String(name.dropFirst(4))] {
            return (actual, .greaterThanOrEqual)
        }
        if name.hasPrefix("max-"), let actual = Self.capabilities[String(name.dropFirst(4))] {
            return (actual, .lessThanOrEqual)
        }
        return nil
    }

    private func mediaInteger(_ source: String) -> Double? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.contains(0x28) {
            guard let evaluated = CSSMathContext().evaluate(trimmed),
                !evaluated.isRelative,
                let number = evaluated.value(as: nil),
                number.isFinite
            else { return nil }
            let rounded = CSSMathValue.integer(number)
            guard rounded >= 0 else { return nil }
            return Double(rounded)
        }
        guard CSSPropertyValue.isASCIIInteger(trimmed),
            let number = cssNumber(trimmed),
            number >= 0
        else { return nil }
        return number
    }

    private func feature(name: String, value: String) -> MediaConditionExpression {
        if let (actual, comparison) = capability(name) {
            guard let integer = mediaInteger(value) else { return .constant(.unknown) }
            return .capability(actual: actual, value: integer, comparison, reversed: false)
        }
        if let (comparison, isRatio) = Self.resolutions[name] {
            return resolution(value, comparison, isRatio: isRatio, reversed: false)
        }
        if let (values, current) = keywords(name) {
            return .constant(values.contains(value) ? (value == current ? .true : .false) : .unknown)
        }
        switch name {
        case "grid":
            guard let integer = mediaInteger(value), integer <= 1 else { return .constant(.unknown) }
            return .capability(actual: 0, value: integer, .equal, reversed: false)
        case "scan":
            guard value == "progressive" || value == "interlace" else { return .constant(.unknown) }
            return .constant(value == "progressive" ? .true : .false)
        case "min-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .greaterThanOrEqual, false)
        case "max-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .lessThanOrEqual, false)
        case "width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, .equal, false)
        case "min-device-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceWidthExpression(length, .greaterThanOrEqual, reversed: false)
        case "max-device-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceWidthExpression(length, .lessThanOrEqual, reversed: false)
        case "device-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceWidthExpression(length, .equal, reversed: false)
        case "min-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .height(length, .greaterThanOrEqual, false)
        case "max-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .height(length, .lessThanOrEqual, false)
        case "height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .height(length, .equal, false)
        case "min-device-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceHeightExpression(length, .greaterThanOrEqual, reversed: false)
        case "max-device-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceHeightExpression(length, .lessThanOrEqual, reversed: false)
        case "device-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceHeightExpression(length, .equal, reversed: false)
        case "orientation":
            switch value {
            case "portrait": return .orientation(true)
            case "landscape": return .orientation(false)
            default: return .constant(.unknown)
            }
        case "min-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(
                numerator: n,
                denominator: d,
                comparison: .greaterThanOrEqual,
                reversed: false
            )
        case "max-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: .lessThanOrEqual, reversed: false)
        case "aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: .equal, reversed: false)
        case "min-device-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return deviceAspectRatioExpression(
                numerator: n,
                denominator: d,
                comparison: .greaterThanOrEqual,
                reversed: false
            )
        case "max-device-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return deviceAspectRatioExpression(
                numerator: n,
                denominator: d,
                comparison: .lessThanOrEqual,
                reversed: false
            )
        case "device-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return deviceAspectRatioExpression(
                numerator: n,
                denominator: d,
                comparison: .equal,
                reversed: false
            )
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
        case "display-mode":
            guard
                ["application", "fullscreen", "standalone", "minimal-ui", "browser", "picture-in-picture"]
                    .contains(value)
            else { return .constant(.unknown) }
            usesDisplayMode = true
            let matches =
                value == "fullscreen" ? preferences.fullscreen : value == "browser" && !preferences.fullscreen
            return .constant(matches ? .true : .false)
        default:
            return .constant(.unknown)
        }
    }

    private func booleanFeature(_ name: String) -> MediaConditionExpression {
        if name == "resolution" || name == "-webkit-device-pixel-ratio" { return .constant(.true) }
        if let (_, current) = keywords(name) { return .constant(current == "none" ? .false : .true) }
        switch name {
        case "width": return .width(0, .greaterThan, false)
        case "device-width": return deviceWidthExpression(0, .greaterThan, reversed: false)
        case "height": return .height(0, .greaterThan, false)
        case "device-height": return deviceHeightExpression(0, .greaterThan, reversed: false)
        case "orientation": return .orientation(nil)
        case "aspect-ratio": return .hasAspectRatio
        case "device-aspect-ratio":
            if let deviceWidth = preferences.deviceWidth, let deviceHeight = preferences.deviceHeight {
                return .constant(deviceWidth > 0 && deviceHeight > 0 ? .true : .false)
            }
            return .hasAspectRatio
        case "hover", "any-hover", "pointer", "any-pointer", "prefers-color-scheme": return .constant(.true)
        case "prefers-contrast": return .constant(preferences.increasedContrast ? .true : .false)
        case "forced-colors": return .constant(.false)
        case "color", "color-index", "monochrome":
            return .capability(actual: Self.capabilities[name] ?? 0, value: 0, .greaterThan, reversed: false)
        case "grid": return .constant(.false)
        case "scan": return .constant(.true)
        case "prefers-reduced-motion", "prefers-reduced-transparency":
            return feature(name: name, value: "reduce")
        case "display-mode": return .constant(.true)
        default: return .constant(.unknown)
        }
    }

    private func rangeFeature(
        name: String,
        value: String,
        comparison: MediaComparison,
        reversed: Bool
    ) -> MediaConditionExpression {
        switch name {
        case "width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .width(length, comparison, reversed)
        case "device-width":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceWidthExpression(length, comparison, reversed: reversed)
        case "height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return .height(length, comparison, reversed)
        case "device-height":
            guard let length = mediaLength(value) else { return .constant(.unknown) }
            return deviceHeightExpression(length, comparison, reversed: reversed)
        case "aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return .aspectRatio(numerator: n, denominator: d, comparison: comparison, reversed: reversed)
        case "device-aspect-ratio":
            guard let (n, d) = parseMediaRatio(value) else { return .constant(.unknown) }
            return deviceAspectRatioExpression(
                numerator: n,
                denominator: d,
                comparison: comparison,
                reversed: reversed
            )
        case "color", "color-index", "monochrome":
            guard let integer = mediaInteger(value), let actual = Self.capabilities[name] else {
                return .constant(.unknown)
            }
            return .capability(actual: actual, value: integer, comparison, reversed: reversed)
        case "resolution":
            return resolution(value, comparison, isRatio: false, reversed: reversed)
        default:
            return .constant(.unknown)
        }
    }

    private func chainedRangeFeature(
        name: String,
        lowerValue: String,
        lowerComparison: MediaComparison,
        upperValue: String,
        upperComparison: MediaComparison
    ) -> MediaConditionExpression {
        switch name {
        case "width":
            guard let lower = mediaLength(lowerValue), let upper = mediaLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(.width(lower, lowerComparison, true), .width(upper, upperComparison, false))
        case "device-width":
            guard let lower = mediaLength(lowerValue), let upper = mediaLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(
                deviceWidthExpression(lower, lowerComparison, reversed: true),
                deviceWidthExpression(upper, upperComparison, reversed: false)
            )
        case "height":
            guard let lower = mediaLength(lowerValue), let upper = mediaLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(.height(lower, lowerComparison, true), .height(upper, upperComparison, false))
        case "device-height":
            guard let lower = mediaLength(lowerValue), let upper = mediaLength(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(
                deviceHeightExpression(lower, lowerComparison, reversed: true),
                deviceHeightExpression(upper, upperComparison, reversed: false)
            )
        case "color", "color-index", "monochrome":
            guard let lower = mediaInteger(lowerValue), let upper = mediaInteger(upperValue),
                let actual = Self.capabilities[name]
            else { return .constant(.unknown) }
            return .conjunction(
                .capability(actual: actual, value: lower, lowerComparison, reversed: true),
                .capability(actual: actual, value: upper, upperComparison, reversed: false)
            )
        case "resolution":
            return .conjunction(
                resolution(lowerValue, lowerComparison, isRatio: false, reversed: true),
                resolution(upperValue, upperComparison, isRatio: false, reversed: false)
            )
        case "aspect-ratio":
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
        case "device-aspect-ratio":
            guard let lower = parseMediaRatio(lowerValue), let upper = parseMediaRatio(upperValue)
            else { return .constant(.unknown) }
            return .conjunction(
                deviceAspectRatioExpression(
                    numerator: lower.0,
                    denominator: lower.1,
                    comparison: lowerComparison,
                    reversed: true
                ),
                deviceAspectRatioExpression(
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

    private func deviceWidthExpression(
        _ length: Double,
        _ comparison: MediaComparison,
        reversed: Bool
    ) -> MediaConditionExpression {
        guard let deviceWidth = preferences.deviceWidth else {
            return .width(length, comparison, reversed)
        }
        return .capability(actual: deviceWidth, value: length, comparison, reversed: reversed)
    }

    private func deviceHeightExpression(
        _ length: Double,
        _ comparison: MediaComparison,
        reversed: Bool
    ) -> MediaConditionExpression {
        guard let deviceHeight = preferences.deviceHeight else {
            return .height(length, comparison, reversed)
        }
        return .capability(actual: deviceHeight, value: length, comparison, reversed: reversed)
    }

    private func deviceAspectRatioExpression(
        numerator: Double,
        denominator: Double,
        comparison: MediaComparison,
        reversed: Bool
    ) -> MediaConditionExpression {
        guard let deviceWidth = preferences.deviceWidth, let deviceHeight = preferences.deviceHeight else {
            return .aspectRatio(
                numerator: numerator,
                denominator: denominator,
                comparison: comparison,
                reversed: reversed
            )
        }
        return .constant(
            evaluateAspectRatio(
                width: deviceWidth,
                height: deviceHeight,
                numerator: numerator,
                denominator: denominator,
                comparison: comparison,
                reversed: reversed
            )
        )
    }
}

enum MediaComparison: String, Sendable {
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

    func compatibleChain(with other: MediaComparison) -> Bool {
        switch (self, other) {
        case (.lessThan, .lessThan), (.lessThan, .lessThanOrEqual),
            (.lessThanOrEqual, .lessThan), (.lessThanOrEqual, .lessThanOrEqual),
            (.greaterThan, .greaterThan), (.greaterThan, .greaterThanOrEqual),
            (.greaterThanOrEqual, .greaterThan), (.greaterThanOrEqual, .greaterThanOrEqual):
            return true
        default:
            return false
        }
    }
}

enum MediaRange {
    case single(String)
    case binary(String, MediaComparison, String)
    case chained(String, MediaComparison, String, MediaComparison, String)
}

func splitMediaRange(_ source: String) -> MediaRange? {
    var operands: [String] = []
    var operators: [MediaComparison] = []
    var start = source.startIndex
    var index = source.startIndex
    var depth = 0
    while index < source.endIndex {
        let character = source[index]
        if character == "(" {
            depth += 1
        } else if character == ")" {
            depth = max(0, depth - 1)
        } else if depth == 0 && (character == "<" || character == ">" || character == "=") {
            let operand = source[start..<index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !operand.isEmpty else { return nil }
            operands.append(operand)
            var opText = String(character)
            let next = source.index(after: index)
            if next < source.endIndex, source[next] == "=", character != "=" {
                opText.append("=")
                index = source.index(after: next)
            } else {
                index = next
            }
            guard let comparison = MediaComparison(rawValue: opText) else { return nil }
            operators.append(comparison)
            start = index
            continue
        }
        index = source.index(after: index)
    }
    let final = source[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    guard !final.isEmpty else { return nil }
    operands.append(final)
    switch operators.count {
    case 0:
        return .single(operands[0])
    case 1:
        return .binary(operands[0], operators[0], operands[1])
    case 2:
        return .chained(operands[0], operators[0], operands[1], operators[1], operands[2])
    default:
        return nil
    }
}

private func mediaNumber(_ source: String) -> Double? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let literal = cssNumber(trimmed) { return literal }
    guard trimmed.utf8.contains(0x28),
        let evaluated = CSSMathContext().evaluate(trimmed),
        !evaluated.isRelative,
        let number = evaluated.value(as: nil),
        number.isFinite
    else { return nil }
    return number
}

func parseMediaRatio(_ source: String) -> (Double, Double)? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = CSSComponentScanner.splitTopLevel(trimmed, separator: "/", keepEmptyLast: true)
    guard (1...2).contains(parts.count) else { return nil }
    guard let numerator = mediaNumber(parts[0]), numerator >= 0 else { return nil }
    if parts.count == 1 {
        return numerator > 0 ? (numerator, 1) : nil
    }
    guard let denominator = mediaNumber(parts[1]), denominator >= 0, numerator > 0 || denominator > 0 else {
        return nil
    }
    return (numerator, denominator)
}

func consumingKeyword(_ keyword: String, from source: String) -> String? {
    guard source.hasPrefix(keyword) else { return nil }
    let end = source.index(source.startIndex, offsetBy: keyword.count)
    guard end == source.endIndex || source[end].isWhitespace else { return nil }
    return source[end...].trimmingCharacters(in: .whitespacesAndNewlines)
}

func leadingIdentifier(in source: String) -> (String, String)? {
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

func isMediaIdentifier(_ source: String) -> Bool {
    guard let (identifier, remainder) = leadingIdentifier(in: source) else { return false }
    return identifier == source && remainder.isEmpty
}

func startsWithGeneralEnclosedFunction(_ source: String) -> Bool {
    generalEnclosedFunctionEnd(in: source) != nil
}

func isGeneralEnclosedFunction(_ source: String) -> Bool {
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    return generalEnclosedFunctionEnd(in: text) == text.endIndex
}

private func generalEnclosedFunctionEnd(in source: String) -> String.Index? {
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = text.first, first.isLetter || first == "_" || first == "-" else { return nil }
    var end = text.startIndex
    while end < text.endIndex {
        let character = text[end]
        guard character.isLetter || character.isNumber || character == "_" || character == "-" else { break }
        end = text.index(after: end)
    }
    guard end < text.endIndex, text[end] == "(",
        let close = matchingParen(in: text, from: end)
    else { return nil }
    return text.index(after: close)
}

func splitMediaCondition(_ source: String) -> (terms: [String], connectors: [String])? {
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

func mediaLength(_ source: String, fontSize: Double = 16, rootFontSize: Double = 16) -> Double? {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let lengths = CSSLength(
        fontSize: fontSize,
        viewport: CGSize(width: Double.nan, height: Double.nan),
        rootFontSize: rootFontSize
    )
    guard let value = CSSMathContext(lengths: lengths, percentageBasis: nil).evaluate(trimmed) else {
        return nil
    }
    if let pixels = value.value(as: .length), pixels.isFinite { return pixels }
    // MQ4 / CQ3 accept bare unitless `0` as a length, but not `calc(0)` or non-zero numbers.
    if value.type.matches(nil), value.number == 0, CSSPropertyValue.mathFunction(trimmed) == nil {
        return 0
    }
    return nil
}
