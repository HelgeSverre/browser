import Foundation

/// Which selectors hide on which sites.
struct CosmeticRules: Sendable {
    private enum Kind { case selector, style, steps, scriptlet }

    private struct Rule: Sendable {
        var key: UInt32
        var isException: Bool
        var kind: Kind
        var sites: HostCheck?
    }

    /// Selectors, and styles as `selector NUL declarations`.
    private var keys = ByteTable()
    private var rules: [Rule] = []
    private var bySite: [UInt32: [UInt32]] = [:]
    /// Rules with a pattern for the site, or an exception with only negated sites.
    private var unindexed: [UInt32] = []
    /// Selectors for every page.
    private var generic: Set<UInt32> = []
    /// Selectors for every page except the given sites.
    private var conditional: [UInt32: [HostCheck]] = [:]
    private var excludedEverywhere: Set<UInt32> = []

    mutating func add(_ rule: CosmeticRule) {
        var kind = Kind.selector
        let key: UInt32
        switch rule.action {
        case .hide: key = keys.insert(rule.selector)
        case .style(let declarations):
            kind = .style
            key = keys.insert((Array(rule.selector) + [0] + Array(declarations.utf8))[...])
        case .steps:
            kind = .steps
            key = keys.insert(rule.selector)
        case .scriptlet:
            kind = .scriptlet
            // The first byte keeps the key apart from the key of a selector.
            key = keys.insert([1] + rule.selector)
        }
        let sites = HostCheck(rule.sites)
        guard rule.sites.hasIncluded || (rule.isException && sites != nil) else {
            if rule.isException {
                excludedEverywhere.insert(key)
            } else if let sites {
                conditional[key, default: []].append(sites)
            } else {
                generic.insert(key)
            }
            return
        }
        let number = UInt32(rules.count)
        rules.append(Rule(key: key, isException: rule.isException, kind: kind, sites: sites))
        if rule.sites.hasIncluded, rule.sites.includedPatterns.isEmpty {
            for site in rule.sites.included { bySite[site, default: []].append(number) }
        } else {
            unindexed.append(number)
        }
    }

    var genericSelectors: [String] {
        generic.union(conditional.keys).subtracting(excludedEverywhere).map { keys[$0].text }
    }

    func apply(to hiding: inout HidingRules, host: String, numbers: [UInt32], specific: Bool) {
        var hidden: Set<UInt32> = []
        var styles: Set<UInt32> = []
        var steps: Set<UInt32> = []
        var scriptlets: Set<UInt32> = []
        var exceptions: Set<UInt32> = []
        let page = FilterHost(Array(host.utf8)[...])
        for number in numbers.flatMap({ bySite[$0] ?? [] }) + unindexed {
            let rule = rules[Int(number)]
            guard rule.sites?.contains(numbers, host: page) ?? true else { continue }
            if rule.isException {
                exceptions.insert(rule.key)
            } else {
                switch rule.kind {
                case .selector: hidden.insert(rule.key)
                case .style: styles.insert(rule.key)
                case .steps: steps.insert(rule.key)
                case .scriptlet: scriptlets.insert(rule.key)
                }
            }
        }
        if hiding.usesGenericSelectors {
            for (key, checks) in conditional
            where !generic.contains(key) && !checks.contains(where: { $0.contains(numbers, host: page) }) {
                hiding.excludedGenericSelectors.insert(keys[key].text)
            }
            for key in exceptions where generic.contains(key) || conditional[key] != nil {
                hiding.excludedGenericSelectors.insert(keys[key].text)
            }
        }
        exceptions.formUnion(excludedEverywhere)
        // An exemption from hiding leaves scriptlets alone.
        if keys.number(of: [1]).map(exceptions.contains) != true {
            hiding.scriptlets = scriptlets.subtracting(exceptions).map { keys[$0].dropFirst().text }.sorted()
                .map(Scriptlet.init(key:))
        }
        guard specific else { return }
        hiding.selectors = hidden.subtracting(exceptions).map { keys[$0].text }.sorted()
        hiding.procedural = steps.subtracting(exceptions).map { keys[$0].text }.sorted()
        hiding.styles = styles.subtracting(exceptions).sorted().map { key in
            // Declarations hold no zero byte, but nothing keeps one out of a selector.
            let bytes = keys[key]
            let separator = bytes.lastIndex(of: 0) ?? bytes.endIndex
            return HidingRules.Style(
                selector: bytes[..<separator].text,
                declarations: bytes[separator...].dropFirst().text
            )
        }
    }
}
