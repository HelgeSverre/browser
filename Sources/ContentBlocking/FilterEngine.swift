import Foundation

/// A line of a list.
package struct FilterReference: Hashable, Sendable {
    fileprivate let file: UInt16
    fileprivate let start: UInt32
    fileprivate let length: UInt32
}

package enum FilterDecision: Equatable, Sendable {
    case allow
    case block(FilterReference, StandIn?)
    case allowedByException(FilterReference, wouldBlock: FilterReference)

    package var isBlock: Bool { if case .block = self { true } else { false } }
}

/// What a compiled list contributes, for settings and tests.
package struct FilterSummary: Equatable, Sendable {
    package fileprivate(set) var applied = 0
    package fileprivate(set) var skipped: [FilterSkipReason: Int] = [:]
    /// Included files that were not supplied.
    package fileprivate(set) var missing: [String] = []
}

/// What hides on one page. Selectors are text, because the CSS engine parses and matches them.
package struct HidingRules: Equatable, Sendable {
    package struct Style: Equatable, Sendable {
        package let selector: String
        package let declarations: String
    }

    /// False when a list exempts the page from rules that apply everywhere.
    package var usesGenericSelectors = true
    /// Generic selectors that do not apply on this page.
    package var excludedGenericSelectors: Set<String> = []
    package var selectors: [String] = []
    package var styles: [Style] = []
    /// Each one is a `ProceduralSelector`.
    package var procedural: [String] = []
    package var scriptlets: [Scriptlet] = []

    package init() {}

    /// Whether no style sheet is needed.
    package var hasNoStyles: Bool { !usesGenericSelectors && selectors.isEmpty && styles.isEmpty }
}

/// The compiled rules of every enabled list. Immutable, and shared by all pages.
package final class FilterEngine: Sendable {
    private struct File: Sendable {
        var list: String
        var bytes: [UInt8]
    }

    private let files: [File]
    private let names: ByteTable
    private let rules: [CompiledRule]
    private let options: [RuleOptions]
    private let patterns: [UInt8]
    private let important: RuleIndex
    private let blocking: RuleIndex
    private let exceptions: RuleIndex
    private let modifiers: RuleIndex
    private let modifierExceptions: RuleIndex
    private let cosmetics: CosmeticRules
    package let summaries: [String: FilterSummary]

    package init(_ lists: [FilterList], environment: FilterEnvironment = .current) {
        var compiler = FilterCompiler()
        var files: [File] = []
        var summaries: [String: FilterSummary] = [:]
        for list in lists {
            compiler.parser.trust = list.trust
            var summary = FilterSummary()
            var numbers: [String?: UInt16] = [:]
            FilterPreprocessor.visit(
                list,
                environment,
                missing: { summary.missing.append($0) },
                line: { path, range in
                    let file: UInt16
                    if let known = numbers[path] {
                        file = known
                    } else {
                        file = UInt16(files.count)
                        numbers[path] = file
                        files.append(File(list: list.id, bytes: path.map { list.includes[$0]! } ?? list.main))
                    }
                    let reference = FilterReference(
                        file: file,
                        start: UInt32(range.lowerBound),
                        length: UInt32(range.count)
                    )
                    switch compiler.add(files[Int(file)].bytes[range], reference) {
                    case nil: break
                    case .success(let count): summary.applied += count
                    case .failure(let skip): summary.skipped[skip.reason, default: 0] += 1
                    }
                }
            )
            summaries[list.id] = summary
        }
        compiler.applyCancellations { reference in
            files[Int(reference.file)].bytes[
                Int(reference.start)..<Int(reference.start + reference.length)
            ]
        }
        self.files = files
        self.summaries = summaries
        names = compiler.parser.names
        rules = compiler.rules
        options = compiler.options
        patterns = compiler.patterns
        let frequencies = compiler.tokenFrequencies()
        func index(_ kind: FilterCompiler.Kind) -> RuleIndex {
            RuleIndex(compiler.pending[kind] ?? [], rules: compiler.rules, frequencies: frequencies)
        }
        important = index(.important)
        blocking = index(.blocking)
        exceptions = index(.exception)
        modifiers = index(.modifier)
        modifierExceptions = index(.modifierException)
        cosmetics = compiler.cosmetics
    }

    /// The list and the text of a rule, for the developer panel and the blocked page.
    package func describe(_ reference: FilterReference) -> (list: String, rule: String) {
        let file = files[Int(reference.file)]
        let start = Int(reference.start)
        return (file.list, file.bytes[start..<(start + Int(reference.length))].trimmed.text)
    }

    /// How many rules every request must try. This sets the least that a request costs.
    var unindexedCount: Int {
        [important, blocking, exceptions, modifiers, modifierExceptions].map(\.unindexed.count).reduce(0, +)
    }

    func unindexedRules() -> [String] {
        (important.unindexed + blocking.unindexed).map { describe(rules[Int($0)].reference).rule }
    }

    // MARK: Requests

    package func decision(for request: FilterRequest) -> FilterDecision {
        var match = RequestMatch(request, names: names)
        let block: CompiledRule
        if let rule = first(in: important, &match) {
            block = rule
        } else if let rule = first(in: blocking, &match) {
            if let exception = first(in: exceptions, &match) {
                return .allowedByException(exception.reference, wouldBlock: rule.reference)
            }
            block = rule
        } else {
            return .allow
        }
        return .block(block.reference, standIn(&match))
    }

    private func standIn(_ match: inout RequestMatch) -> StandIn? {
        var best: (name: String, isImportant: Bool, priority: Int)?
        let cancelled = cancelledModifiers(&match)
        all(in: modifiers, &match) { rule, modifier in
            guard case .redirect(let name, let priority) = modifier,
                !Self.isCancelled(rule, modifier, by: cancelled)
            else { return }
            let isImportant = rule.flags.contains(.important)
            if let best, (best.isImportant ? 1 : 0, best.priority) >= (isImportant ? 1 : 0, priority) {
                return
            }
            best = (name, isImportant, priority)
        }
        return best.flatMap { StandIn(named: $0.name) }
    }

    /// The address without the parameters that the lists remove, or nil when nothing changes.
    package func removingParameters(from request: FilterRequest) -> URL? {
        guard request.bytes.contains(.character("?")) else { return nil }
        var match = RequestMatch(request, names: names)
        let cancelled = cancelledModifiers(&match)
        var url: URL?
        all(in: modifiers, &match) { rule, modifier in
            guard case .removeParameter(let value) = modifier,
                !Self.isCancelled(rule, modifier, by: cancelled),
                let result = QueryParameterFilter(value)?.apply(to: url ?? request.url)
            else { return }
            url = result
        }
        return url
    }

    /// Response fields that the lists add to a document.
    package func addedFields(for request: FilterRequest) -> [(name: String, value: String)] {
        guard !modifiers.isEmpty else { return [] }
        var match = RequestMatch(request, names: names)
        let cancelled = cancelledModifiers(&match)
        var fields: [(name: String, value: String)] = []
        all(in: modifiers, &match) { rule, modifier in
            let field: (name: String, value: String)
            switch modifier {
            case .contentSecurityPolicy(let value): field = ("content-security-policy", value)
            case .permissionsPolicy(let value): field = ("permissions-policy", value)
            default: return
            }
            guard !Self.isCancelled(rule, modifier, by: cancelled),
                !fields.contains(where: { $0 == field })
            else { return }
            fields.append(field)
        }
        return fields
    }

    private func cancelledModifiers(_ match: inout RequestMatch) -> [FilterModifier] {
        var found: [FilterModifier] = []
        all(in: modifierExceptions, &match) { _, modifier in found.append(modifier) }
        return found
    }

    /// No exception reaches a rule with `important`.
    private static func isCancelled(
        _ rule: CompiledRule,
        _ modifier: FilterModifier,
        by exceptions: [FilterModifier]
    ) -> Bool {
        !rule.flags.contains(.important) && exceptions.contains { cancels($0, modifier) }
    }

    /// An exception with a value cancels that value, and one without cancels all of its kind.
    private static func cancels(_ exception: FilterModifier, _ modifier: FilterModifier) -> Bool {
        switch (exception, modifier) {
        case (.redirect(let name, _), .redirect(let other, _)): name.isEmpty || name == other
        case (.removeParameter(let value), .removeParameter(let other)),
            (.contentSecurityPolicy(let value), .contentSecurityPolicy(let other)),
            (.permissionsPolicy(let value), .permissionsPolicy(let other)):
            value.isEmpty || value == other
        default: false
        }
    }

    // MARK: Pages

    /// Selectors for every page. The CSS engine builds one index from them.
    package var genericSelectors: [String] { cosmetics.genericSelectors }

    package func hidingRules(for page: URL) -> HidingRules {
        var hiding = HidingRules()
        func isExempt(_ type: FilterTypes) -> Bool {
            guard let request = FilterRequest(url: page, source: page, types: type) else { return true }
            var match = RequestMatch(request, names: names)
            return first(in: exceptions, &match) != nil
        }
        let isHidingOff = isExempt(.elementHide)
        guard let host = FilterHost(page) else {
            hiding.usesGenericSelectors = false
            return hiding
        }
        hiding.usesGenericSelectors = !isHidingOff && !isExempt(.genericHide)
        cosmetics.apply(
            to: &hiding,
            host: host.bytes.text,
            numbers: host.numbers(in: names),
            specific: !isHidingOff && !isExempt(.specificHide)
        )
        return hiding
    }

    // MARK: Matching

    private func first(in index: RuleIndex, _ match: inout RequestMatch) -> CompiledRule? {
        var found: CompiledRule?
        index.visit(&match) { number, match in
            let rule = rules[Int(number)]
            guard matches(rule, &match) else { return true }
            found = rule
            return false
        }
        return found
    }

    private func all(
        in index: RuleIndex,
        _ match: inout RequestMatch,
        _ body: (CompiledRule, FilterModifier) -> Void
    ) {
        index.visit(&match) { number, match in
            let rule = rules[Int(number)]
            if matches(rule, &match), let modifier = options[Int(rule.options)].modifier {
                body(rule, modifier)
            }
            return true
        }
    }

    private func matches(_ rule: CompiledRule, _ match: inout RequestMatch) -> Bool {
        if rule.types.isDisjoint(with: match.request.types) {
            // A rule for a whole host covers its pages too, although it names no type.
            guard match.request.types == .document, rule.kind == .host, rule.types == .subresources
            else { return false }
        }
        if rule.party != .any, !match.hasParty(rule.party) { return false }
        guard rule.options >= 0 else { return matchesPattern(rule, nil, &match) }
        let options = options[Int(rule.options)]
        if !options.methods.isEmpty, !options.methods.contains(match.request.method) { return false }
        if options.excludedMethods.contains(match.request.method) { return false }
        if !options.allowedTargets.isEmpty,
            options.allowedTargets.contains(where: match.targets.contains)
        {
            return false
        }
        if let source = options.source, !source.contains(match.sources, host: match.request.source) {
            return false
        }
        if let target = options.target, !target.contains(match.targets, host: match.target) { return false }
        if let top = options.top, !top.contains(match.tops, host: match.request.top) { return false }
        return matchesPattern(rule, options.expression, &match)
    }

    private func matchesPattern(
        _ rule: CompiledRule,
        _ expression: NSRegularExpression?,
        _ match: inout RequestMatch
    ) -> Bool {
        switch rule.kind {
        case .everything: return true
        case .host: return match.targets.contains(rule.pattern)
        case .regularExpression:
            guard let expression else { return false }
            let range = NSRange(location: 0, length: match.request.text.utf16.count)
            return expression.firstMatch(in: match.request.text, range: range) != nil
        case .text:
            return patterns.withUnsafeBufferPointer { patterns in
                match.request.bytes.withUnsafeBufferPointer { url in
                    let start = Int(rule.pattern)
                    return PatternMatcher(
                        pattern: UnsafeBufferPointer(rebasing: patterns[start..<(start + Int(rule.length))]),
                        url: url,
                        endsAtEnd: rule.flags.contains(.endsAtEnd)
                    ).matches(rule.anchor, host: match.request.hostRange)
                }
            }
        }
    }
}

/// The parts of a request that several rules ask about, found once.
struct RequestMatch {
    let request: FilterRequest
    let target: FilterHost
    /// Numbers of the request's host and its parents.
    let targets: [UInt32]
    let tokens: [UInt32]
    private let names: ByteTable
    private(set) lazy var sources = request.source?.numbers(in: names) ?? []
    private(set) lazy var tops = request.top?.numbers(in: names) ?? []

    init(_ request: FilterRequest, names: ByteTable) {
        self.request = request
        self.names = names
        target = FilterHost(request.bytes[request.hostRange])
        targets = target.numbers(in: names)
        var tokens: [UInt32] = []
        tokens.reserveCapacity(32)
        var word = Fingerprint()
        var isInWord = false
        for byte in request.bytes + [0] {
            if byte.isTokenByte {
                word.add(byte)
                isInWord = true
            } else if isInWord {
                if !tokens.contains(word.value) { tokens.append(word.value) }
                word = Fingerprint()
                isInWord = false
            }
        }
        self.tokens = tokens
    }

    func hasParty(_ party: FilterParty) -> Bool {
        switch party {
        case .any: true
        case .first: request.source?.site == target.site
        case .third: request.source?.site != target.site
        case .strictFirst: request.source.map { $0.bytes.elementsEqual(target.bytes) } ?? false
        case .strictThird: request.source.map { !$0.bytes.elementsEqual(target.bytes) } ?? true
        }
    }
}

/// Matches `*` and `^`. Only the last `*` needs to be tried again, because an earlier one that
/// takes more characters cannot leave a longer rest.
struct PatternMatcher {
    let pattern: UnsafeBufferPointer<UInt8>
    let url: UnsafeBufferPointer<UInt8>
    let endsAtEnd: Bool

    func matches(_ anchor: FilterPattern.Anchor, host: Range<Int>) -> Bool {
        switch anchor {
        case .none: return matches(from: 0, floating: true)
        case .start: return matches(from: 0, floating: false)
        case .host:
            var start = host.lowerBound
            while start < host.upperBound {
                if matches(from: start, floating: false) { return true }
                while start < host.upperBound, url[start] != .character(".") { start += 1 }
                start += 1
            }
            return false
        }
    }

    private func matches(from start: Int, floating: Bool) -> Bool {
        var position = start
        var index = 0
        var retryIndex = floating ? 0 : -1
        var retryPosition = start
        while true {
            if index == pattern.count {
                if !endsAtEnd || position == url.count { return true }
            } else if pattern[index] == .character("*") {
                index += 1
                retryIndex = index
                retryPosition = position
                continue
            } else if position < url.count {
                let expected = pattern[index]
                if expected == url[position] || (expected == .character("^") && url[position].isSeparator) {
                    index += 1
                    position += 1
                    continue
                }
            } else {
                // The end of the address counts as one separator.
                return pattern[index] == .character("^")
                    && pattern[(index + 1)...].allSatisfy { $0 == .character("*") }
            }
            guard retryIndex >= 0, retryPosition < url.count else { return false }
            retryPosition += 1
            // Most positions fail on the first byte, so pass over them quickly.
            if retryIndex < pattern.count, pattern[retryIndex] != .character("^") {
                let first = pattern[retryIndex]
                while retryPosition < url.count, url[retryPosition] != first { retryPosition += 1 }
            }
            position = retryPosition
            index = retryIndex
        }
    }
}
