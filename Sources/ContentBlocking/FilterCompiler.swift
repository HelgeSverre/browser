import Foundation

struct RuleFlags: OptionSet, Sendable {
    let rawValue: UInt8
    static let endsAtEnd = Self(rawValue: 1)
    static let important = Self(rawValue: 2)
}

/// One network rule without its text. A list holds a hundred thousand, so it owns no memory.
struct CompiledRule: Sendable {
    var types: FilterTypes
    var reference: FilterReference
    /// The start of the pattern, or the number of a host.
    var pattern: UInt32
    var length: UInt32
    /// A position in the engine's options, or -1.
    var options: Int32
    var kind: FilterPattern.Kind
    var anchor: FilterPattern.Anchor
    var party: FilterParty
    var flags: RuleFlags
}

/// The parts that few rules have. A class, because copying this many arrays for each candidate
/// costs more than the test itself.
final class RuleOptions: Sendable {
    let source: HostCheck?
    let target: HostCheck?
    let top: HostCheck?
    let allowedTargets: [UInt32]
    let methods: [String]
    let excludedMethods: [String]
    let expression: NSRegularExpression?
    let modifier: FilterModifier?

    init?(_ rule: NetworkRule) {
        source = HostCheck(rule.source)
        target = HostCheck(rule.target)
        top = HostCheck(rule.top)
        allowedTargets = rule.allowedTargets
        methods = rule.methods
        excludedMethods = rule.excludedMethods
        modifier = rule.modifier
        if rule.pattern.kind == .regularExpression {
            guard
                let expression = try? NSRegularExpression(
                    pattern: rule.pattern.bytes.text,
                    options: rule.matchCase ? [] : [.caseInsensitive]
                )
            else { return nil }
            self.expression = expression
        } else {
            expression = nil
        }
    }
}

/// Tests a host against `domain=` and similar options.
struct HostCheck: Sendable {
    let hosts: HostSet
    private let included: [NSRegularExpression]
    private let excluded: [NSRegularExpression]

    init?(_ hosts: HostSet) {
        guard !hosts.isEmpty else { return nil }
        self.hosts = hosts
        included = hosts.includedPatterns.compactMap { try? NSRegularExpression(pattern: $0) }
        excluded = hosts.excludedPatterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }

    /// - Parameter numbers: The host, its parents and their `.*` forms, as numbers of known names.
    func contains(_ numbers: [UInt32], host: FilterHost?) -> Bool {
        if numbers.contains(where: { Self.find($0, in: hosts.excluded) }) { return false }
        let name = included.isEmpty && excluded.isEmpty ? "" : host?.bytes.text ?? ""
        if excluded.contains(where: { Self.matches($0, name) }) { return false }
        guard hosts.hasIncluded else { return true }
        return numbers.contains { Self.find($0, in: hosts.included) }
            || included.contains { Self.matches($0, name) }
    }

    private static func matches(_ expression: NSRegularExpression, _ name: String) -> Bool {
        expression.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) != nil
    }

    /// Some rules name thousands of hosts.
    private static func find(_ number: UInt32, in sorted: [UInt32]) -> Bool {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < number { low = middle + 1 } else { high = middle }
        }
        return low < sorted.count && sorted[low] == number
    }
}

/// Collects the parsed rules of all lists.
struct FilterCompiler {
    enum Kind { case important, blocking, exception, modifier, modifierException }

    /// A rule that waits for the frequency of its tokens to be known.
    struct Pending {
        var rule: UInt32
        var tokens: [UInt32]
        var sources: [UInt32]
        var targets: [UInt32]
    }

    struct Skip: Error { let reason: FilterSkipReason }

    var parser = LineParser()
    private(set) var rules: [CompiledRule] = []
    private(set) var options: [RuleOptions] = []
    private(set) var patterns: [UInt8] = []
    private(set) var pending: [Kind: [Pending]] = [:]
    private(set) var cosmetics = CosmeticRules()
    private var cancellations: [NetworkRule] = []

    /// Nil for a comment, otherwise how many rules the line made.
    mutating func add(_ line: Bytes, _ reference: FilterReference) -> Result<Int, Skip>? {
        switch parser.parse(line) {
        case .comment: return nil
        case .skipped(let reason): return .failure(Skip(reason: reason))
        case .cosmetic(let rule):
            cosmetics.add(rule)
            return .success(1)
        case .cancellation(let rule):
            cancellations.append(rule)
            return .success(1)
        case .network(let rule):
            return append(rule, reference) ? .success(1) : .failure(Skip(reason: .invalidPattern))
        case .hosts(let hosts):
            for host in hosts {
                var rule = NetworkRule()
                rule.pattern = FilterPattern(kind: .host, bytes: Array(host))
                rule.types = [.subresources, .document]
                _ = append(rule, reference)
            }
            return .success(hosts.count)
        }
    }

    private mutating func append(_ rule: NetworkRule, _ reference: FilterReference) -> Bool {
        let hasOptions =
            !rule.source.isEmpty || !rule.target.isEmpty || !rule.top.isEmpty || !rule.allowedTargets.isEmpty
            || !rule.methods.isEmpty || !rule.excludedMethods.isEmpty || rule.modifier != nil
            || rule.pattern.kind == .regularExpression
        var optionNumber: Int32 = -1
        if hasOptions {
            guard let compiled = RuleOptions(rule) else { return false }
            optionNumber = Int32(options.count)
            options.append(compiled)
        }
        var flags: RuleFlags = []
        if rule.pattern.endsAtEnd { flags.insert(.endsAtEnd) }
        if rule.isImportant { flags.insert(.important) }

        var tokens: [UInt32] = []
        var targets = rule.target.includedPatterns.isEmpty ? rule.target.included : []
        var start = UInt32(patterns.count)
        switch rule.pattern.kind {
        case .everything: break
        case .host:
            start = parser.names.insert(rule.pattern.bytes[...])
            targets = [start]
        case .text:
            patterns += rule.pattern.bytes
            tokens = PatternTokens.text(rule.pattern)
        case .regularExpression: tokens = PatternTokens.expression(rule.pattern.bytes)
        }
        let number = UInt32(rules.count)
        rules.append(
            CompiledRule(
                types: rule.types,
                reference: reference,
                pattern: start,
                length: UInt32(rule.pattern.bytes.count),
                options: optionNumber,
                kind: rule.pattern.kind,
                anchor: rule.pattern.anchor,
                party: rule.party,
                flags: flags
            )
        )
        let entry = Pending(
            rule: number,
            tokens: tokens,
            sources: rule.source.includedPatterns.isEmpty ? rule.source.included : [],
            targets: targets
        )
        if rule.modifier != nil {
            pending[rule.isException ? .modifierException : .modifier, default: []].append(entry)
        } else if rule.isException {
            pending[.exception, default: []].append(entry)
        }
        if rule.blocks, !rule.isException {
            pending[rule.isImportant ? .important : .blocking, default: []].append(entry)
        }
        return true
    }

    /// `badfilter` cancels the rule that says the same, however its options are written.
    mutating func applyCancellations(text: (FilterReference) -> Bytes) {
        guard !cancellations.isEmpty else { return }
        var hosts: Set<UInt32> = []
        var others: Set<[UInt8]> = []
        for rule in cancellations {
            if rule.pattern.kind == .host {
                if let number = parser.names.number(of: rule.pattern.bytes[...]) { hosts.insert(number) }
            } else if rule.pattern.kind == .text {
                others.insert(rule.pattern.bytes)
            }
        }
        for index in rules.indices {
            let rule = rules[index]
            switch rule.kind {
            case .host: guard hosts.contains(rule.pattern) else { continue }
            case .text:
                let start = Int(rule.pattern)
                guard others.contains(Array(patterns[start..<(start + Int(rule.length))])) else { continue }
            case .everything, .regularExpression: break
            }
            if case .network(let parsed) = parser.parse(text(rule.reference)), cancellations.contains(parsed)
            {
                rules[index].types = []
            }
        }
    }

    /// How often each token occurs, so that a rule can wait in the shortest queue.
    func tokenFrequencies() -> [UInt32: Int] {
        var frequencies = PatternTokens.common
        for entries in pending.values {
            for entry in entries { for token in entry.tokens { frequencies[token, default: 0] += 1 } }
        }
        return frequencies
    }
}

/// Finds the rules that can match a request without trying them all.
struct RuleIndex: Sendable {
    /// The first entry for each key. Every entry names the next one.
    private var tokens: [UInt32: Int32] = [:]
    private var targets: [UInt32: Int32] = [:]
    private var sources: [UInt32: Int32] = [:]
    private var entries: [(rule: UInt32, next: Int32)] = []
    /// Rules that every request must try.
    private(set) var unindexed: [UInt32] = []

    var isEmpty: Bool { entries.isEmpty && unindexed.isEmpty }

    init(_ pending: [FilterCompiler.Pending], rules: [CompiledRule], frequencies: [UInt32: Int]) {
        entries.reserveCapacity(pending.count)
        for entry in pending where !rules[Int(entry.rule)].types.isEmpty {
            if rules[Int(entry.rule)].kind == .host {
                add(entry.rule, to: \.targets, entry.targets[0])
                continue
            }
            let token = entry.tokens.min { frequencies[$0, default: 0] < frequencies[$1, default: 0] }
            let isCommon = token.map { PatternTokens.common[$0] != nil } ?? true
            if let token, !isCommon || (entry.sources.isEmpty && entry.targets.isEmpty) {
                add(entry.rule, to: \.tokens, token)
            } else if !entry.sources.isEmpty {
                for source in entry.sources { add(entry.rule, to: \.sources, source) }
            } else if !entry.targets.isEmpty {
                for target in entry.targets { add(entry.rule, to: \.targets, target) }
            } else {
                unindexed.append(entry.rule)
            }
        }
    }

    private mutating func add(_ rule: UInt32, to key: WritableKeyPath<Self, [UInt32: Int32]>, _ value: UInt32)
    {
        entries.append((rule, self[keyPath: key][value] ?? -1))
        self[keyPath: key][value] = Int32(entries.count - 1)
    }

    /// Calls `body` for each candidate until it returns false.
    func visit(_ match: inout RequestMatch, _ body: (UInt32, inout RequestMatch) -> Bool) {
        func follow(_ first: Int32?, _ match: inout RequestMatch) -> Bool {
            var entry = first ?? -1
            while entry >= 0 {
                let (rule, next) = entries[Int(entry)]
                guard body(rule, &match) else { return false }
                entry = next
            }
            return true
        }
        if !targets.isEmpty {
            for key in match.targets { guard follow(targets[key], &match) else { return } }
        }
        if !tokens.isEmpty {
            for key in match.tokens { guard follow(tokens[key], &match) else { return } }
        }
        if !sources.isEmpty {
            for key in match.sources { guard follow(sources[key], &match) else { return } }
        }
        for rule in unindexed { guard body(rule, &match) else { return } }
    }
}

/// The words of a pattern that an address must contain whole.
enum PatternTokens {
    /// Words in so many addresses that a rule should wait under another key if it has one.
    static let common: [UInt32: Int] = Dictionary(
        uniqueKeysWithValues: [
            "http", "https", "www", "com", "net", "org", "js", "css", "html", "php", "png", "jpg", "gif",
            "svg", "webp", "images", "img", "static", "assets", "api", "cdn", "min", "v1", "v2", "1", "2",
        ].map { ($0.utf8.fingerprint, 1_000_000) }
    )

    static func text(_ pattern: FilterPattern) -> [UInt32] {
        let bytes = pattern.bytes
        var tokens: [UInt32] = []
        var index = 0
        while index < bytes.count {
            guard bytes[index].isTokenByte else {
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, bytes[index].isTokenByte { index += 1 }
            // A word at an open end or beside `*` can continue in the address.
            let startsWhole = start > 0 ? bytes[start - 1] != .character("*") : pattern.anchor != .none
            let endsWhole = index < bytes.count ? bytes[index] != .character("*") : pattern.endsAtEnd
            if startsWhole, endsWhole { tokens.append(bytes[start..<index].fingerprint) }
        }
        return tokens
    }

    /// Finds words between two literal separators, outside every group and class. Anything that is
    /// not understood ends a word, so a rule can miss the index but never a match.
    static func expression(_ source: [UInt8]) -> [UInt32] {
        /// A literal byte, or nil for the start of the address, its end or anything else.
        enum Unit: Equatable { case literal(UInt8), edge, other }
        var units: [Unit] = []
        var depth = 0
        var index = 0
        while index < source.count {
            let byte = source[index]
            index += 1
            var unit = Unit.other
            switch byte {
            case .character("\\"):
                guard index < source.count else { return [] }
                // An escaped letter or digit is a class, an assertion or a reference.
                let escaped = source[index]
                unit = escaped.isASCIILetter || escaped.isASCIIDigit ? .other : .literal(escaped)
                index += 1
            case .character("["):
                if index < source.count, source[index] == .character("^") { index += 1 }
                if index < source.count, source[index] == .character("]") { index += 1 }
                while index < source.count, source[index] != .character("]") {
                    index += source[index] == .character("\\") ? 2 : 1
                }
                index += 1
            case .character("("): depth += 1
            case .character(")"): depth -= 1
            case .character("|"):
                if depth == 0 { return [] }
            case .character("^"), .character("$"): unit = .edge
            case .character("?"), .character("*"), .character("+"), .character("{"):
                if byte == .character("{") {
                    while index < source.count, source[index] != .character("}") { index += 1 }
                    index += 1
                }
                // The unit before a quantifier can be absent or repeat.
                if !units.isEmpty { units[units.count - 1] = .other }
            case .character("."): break
            default: unit = .literal(byte.asciiLowercased)
            }
            units.append(depth > 0 ? .other : unit)
        }
        var tokens: [UInt32] = []
        var word: [UInt8] = []
        var isOpen = false
        for unit in units + [.other] {
            if case .literal(let byte) = unit, byte.isTokenByte {
                word.append(byte)
                continue
            }
            let isWhole = unit != .other
            if isOpen, isWhole, !word.isEmpty { tokens.append(word.fingerprint) }
            word = []
            isOpen = isWhole
        }
        return tokens
    }
}
