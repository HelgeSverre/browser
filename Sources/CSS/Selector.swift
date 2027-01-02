import DOM
import Foundation
import Platform

/// Active `@namespace` declarations in a single stylesheet (CSS Namespaces 3 §3).
package struct NamespaceMap: Sendable, Equatable {
    package var defaultNamespace: String?
    package var prefixes: [String: String] = [:]

    package init(defaultNamespace: String? = nil, prefixes: [String: String] = [:]) {
        self.defaultNamespace = defaultNamespace
        self.prefixes = prefixes
    }

    package mutating func register(_ rule: CSSNamespaceRuleValue) {
        if rule.prefix.isEmpty {
            defaultNamespace = rule.namespaceURI
        } else {
            prefixes[rule.prefix] = rule.namespaceURI
        }
    }
}

private enum NamespaceFilter: Sendable, Equatable {
    case any
    case none
    case exact(String)
}

/// A selector list shared by stylesheet matching and the DOM query API.
public struct ElementSelector: Sendable {
    private let selectors: [Selector]

    public init(_ source: String) {
        selectors = Selector.list(source)
    }

    /// CSSOM consumes a single pseudo-element selector, without trimming
    /// whitespace or admitting other selectors before or after the name.
    package static func pseudoElementName(_ source: String) -> String? {
        guard source.first == ":" else { return nil }
        let doubleColon = source.hasPrefix("::")
        let identifier = String(source.dropFirst(doubleColon ? 2 : 1))
        if doubleColon, identifier.asciiLowercased.hasPrefix("highlight("), identifier.hasSuffix(")") {
            let start = identifier.index(identifier.startIndex, offsetBy: "highlight(".count)
            let end = identifier.index(before: identifier.endIndex)
            guard let name = SelectorParser.parseHighlightName(String(identifier[start..<end])) else {
                return nil
            }
            return "highlight(\(name))"
        }
        guard let written = cssUnescapeIdentifier(identifier)?.asciiLowercased,
            case let name = pseudoElementAliases[written] ?? written, pseudoElements.contains(name),
            doubleColon || legacyPseudoElements.contains(name)
        else { return nil }
        return name
    }

    /// Parses a selector list for DOM APIs, where an invalid list is an error
    /// instead of a selector that simply has no matches.
    public init?(validating source: String) {
        let selectors = Selector.list(source)
        guard !selectors.isEmpty else { return nil }
        self.selectors = selectors
    }

    /// Whether the engine knows every part of the selectors. A list stays valid with an unknown
    /// `::-webkit-` pseudo-element, but `@supports selector()` must not promise one.
    var isSupported: Bool { !selectors.contains(where: \.isUnsupported) }

    /// CSS Conditional 4 §2.2: `selector()` accepts a single supported complex selector
    /// without forgiving list parsing inside `:is()` or `:where()`.
    static func supports(_ source: String) -> Bool {
        let selectors = Selector.list(source, strict: true)
        return selectors.count == 1 && !selectors[0].isUnsupported
    }

    /// Validates a selector list and serializes the syntax that CSSOM exposes.
    /// This is deliberately independent of matching, because callers can keep
    /// a valid selector whose current document has no matching elements.
    public static func serialized(_ source: String) -> String? {
        serializedList(source, parents: nil, namespaces: NamespaceMap())
    }

    static func serialized(
        _ source: String,
        namespaces: NamespaceMap,
        relative: Bool = false
    ) -> String? {
        serializedList(source, parents: nil, namespaces: namespaces, relative: relative)
    }

    /// Validates and serializes a selector list in a nested style rule.
    /// Selectors without an explicit nesting selector gain an implicit parent
    /// descendant, represented as `&` in the resulting CSSOM text.
    package static func serializedNested(_ source: String) -> String? {
        serializedList(source, parents: [Selector("*")], namespaces: NamespaceMap())
    }

    static func serializedNested(_ source: String, namespaces: NamespaceMap) -> String? {
        serializedList(source, parents: [Selector("*")], namespaces: namespaces)
    }

    fileprivate static func serializedList(
        _ source: String,
        parents: [Selector]?,
        depth: Int = 0,
        allowsHas: Bool = true,
        namespaces: NamespaceMap = NamespaceMap(),
        relative: Bool = false
    ) -> String? {
        var selectors: [String] = []
        for component in Selector.components(of: source) {
            let isNested = parents != nil && depth == 0
            var parser = SelectorParser(
                input: Array(isNested ? Selector.normalizedNestedSource(component) : component),
                depth: depth,
                allowsHas: allowsHas,
                parents: parents,
                namespaces: namespaces,
                serialized: ""
            )
            guard !parser.parse(relative: relative).isEmpty, let text = parser.serialized else { return nil }
            selectors.append(text)
        }
        return selectors.joined(separator: ", ")
    }

    public func matches(_ node: Node, scope: Node? = nil) -> Bool {
        node.isElement && selectors.contains { $0.matches(node, scope: scope) }
    }
}

private func isCSSSelectorWhitespace(_ character: Character) -> Bool {
    isCSSWhitespace(character)
}

/// Class and ~= tokens split on ASCII whitespace. These bytes never occur
/// within a multi-byte scalar, so their indices can slice the original text.
func forEachSelectorToken(_ text: String, _ visit: (Substring) -> Void) {
    let bytes = text.utf8
    let end = bytes.endIndex
    var cursor = bytes.startIndex
    while cursor < end {
        while cursor < end && isCSSWhitespaceByte(bytes[cursor]) {
            bytes.formIndex(after: &cursor)
        }
        guard cursor < end else { return }
        let start = cursor
        repeat {
            bytes.formIndex(after: &cursor)
        } while cursor < end && !isCSSWhitespaceByte(bytes[cursor])
        visit(text[start..<cursor])
    }
}

private func matchesASCII(_ lhs: some StringProtocol, _ rhs: some StringProtocol, caseInsensitive: Bool)
    -> Bool
{
    guard caseInsensitive else { return lhs == rhs }
    let a = lhs.utf8
    let b = rhs.utf8
    guard a.count == b.count else { return false }
    var ia = a.startIndex
    var ib = b.startIndex
    while ia < a.endIndex {
        var ba = a[ia]
        var bb = b[ib]
        if ba >= 0x41 && ba <= 0x5A { ba |= 0x20 }
        if bb >= 0x41 && bb <= 0x5A { bb |= 0x20 }
        if ba != bb { return false }
        a.formIndex(after: &ia)
        b.formIndex(after: &ib)
    }
    return true
}

/// Fast ASCII byte-equality membership check with canonical fallback for non-ASCII targets.
private func containsSelectorToken(
    _ list: String,
    _ target: String,
    asciiCaseInsensitive: Bool = false
) -> Bool {
    let targetBytes = target.utf8
    let targetCount = targetBytes.count
    guard targetCount > 0 else { return false }
    let isASCII = targetBytes.allSatisfy { $0 < 0x80 }
    let bytes = list.utf8
    let end = bytes.endIndex
    var cursor = bytes.startIndex
    while cursor < end {
        while cursor < end && isCSSWhitespaceByte(bytes[cursor]) {
            bytes.formIndex(after: &cursor)
        }
        guard cursor < end else { return false }
        let start = cursor
        repeat {
            bytes.formIndex(after: &cursor)
        } while cursor < end && !isCSSWhitespaceByte(bytes[cursor])
        if asciiCaseInsensitive {
            if matchesASCII(list[start..<cursor], target, caseInsensitive: true) { return true }
        } else if isASCII {
            if bytes.distance(from: start, to: cursor) == targetCount,
                bytes[start..<cursor].elementsEqual(targetBytes)
            {
                return true
            }
        } else if list[start..<cursor] == Substring(target) {
            return true
        }
    }
    return false
}

/// The An+B micro-syntax used by structural pseudo-classes. Keeping it typed
/// prevents selector matching from relying on lossy integer arithmetic.
private struct AnB: Sendable {
    let a: Int64
    let b: Int64

    init(a: Int64, b: Int64) {
        self.a = a
        self.b = b
    }

    func contains(_ position: Int64) -> Bool {
        if a == 0 { return position == b }
        let magnitude = a.magnitude
        guard magnitude <= Int64.max.magnitude else { return false }
        let divisor = Int64(magnitude)
        guard positiveRemainder(position, divisor) == positiveRemainder(b, divisor) else { return false }
        return a > 0 ? position >= b : position <= b
    }

    init?(_ source: String) {
        let characters = Array(CSSInput.preprocess(source).trimmingASCIIWhitespace())
        var cursor = 0

        func skipWhitespace() {
            while cursor < characters.count, isCSSSelectorWhitespace(characters[cursor]) { cursor += 1 }
        }
        func digits() -> String {
            let start = cursor
            while cursor < characters.count, characters[cursor].isASCII, characters[cursor].isNumber {
                cursor += 1
            }
            return String(characters[start..<cursor])
        }
        func signedInteger(sign: Character?, digits: String) -> Int64? {
            guard !digits.isEmpty else { return nil }
            let prefix = sign.map(String.init) ?? ""
            return Int64(prefix + digits)
        }

        skipWhitespace()
        guard cursor < characters.count else { return nil }
        let lower = String(characters[cursor...]).lowercased()
        if lower == "odd" {
            a = 2
            b = 1
            return
        }
        if lower == "even" {
            a = 2
            b = 0
            return
        }

        let leadingSign: Character?
        if cursor < characters.count, "+-".contains(characters[cursor]) {
            leadingSign = characters[cursor]
            cursor += 1
            guard cursor < characters.count, !isCSSSelectorWhitespace(characters[cursor]) else { return nil }
        } else {
            leadingSign = nil
        }
        let coefficientDigits = digits()
        if cursor < characters.count, characters[cursor].lowercased() == "n" {
            cursor += 1
            if coefficientDigits.isEmpty {
                a = leadingSign == "-" ? -1 : 1
            } else {
                guard let value = signedInteger(sign: leadingSign, digits: coefficientDigits) else {
                    return nil
                }
                a = value
            }

            skipWhitespace()
            guard cursor < characters.count else {
                b = 0
                return
            }
            guard "+-".contains(characters[cursor]) else { return nil }
            let offsetSign = characters[cursor]
            cursor += 1
            skipWhitespace()
            let offsetDigits = digits()
            guard let offset = signedInteger(sign: offsetSign, digits: offsetDigits) else { return nil }
            skipWhitespace()
            guard cursor == characters.count else { return nil }
            b = offset
            return
        }

        guard let value = signedInteger(sign: leadingSign, digits: coefficientDigits) else { return nil }
        skipWhitespace()
        guard cursor == characters.count else { return nil }
        a = 0
        b = value
    }

    var serialized: String {
        guard a != 0 else { return String(b) }
        let coefficient: String
        switch a {
        case 1: coefficient = "n"
        case -1: coefficient = "-n"
        default: coefficient = "\(a)n"
        }
        guard b != 0 else { return coefficient }
        return coefficient + (b > 0 ? "+\(b)" : "\(b)")
    }
}

private func positiveRemainder(_ value: Int64, _ modulus: Int64) -> Int64 {
    let remainder = value % modulus
    return remainder >= 0 ? remainder : remainder + modulus
}

private func addingSpecificity(_ lhs: Int, _ rhs: Int) -> Int {
    let (value, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? Int.max : value
}

/// A stylesheet checks many rules against the same subject. Long class lists make a repeated
/// byte walk expensive, while short lists are cheaper to scan than to cache. This value stays in
/// the match context, so ordinary style matching makes no reference or dictionary allocation.
private struct SubjectClassMembership {
    private static let cacheThreshold = 48

    let subject: ObjectIdentifier
    var tokens: [Substring]?

    init(_ subject: Node) {
        self.subject = ObjectIdentifier(subject)
    }

    mutating func contains(_ name: String, in node: Node, list: String, quirksMode: Bool) -> Bool {
        guard ObjectIdentifier(node) == subject, list.utf8.count >= Self.cacheThreshold else {
            return containsSelectorToken(list, name, asciiCaseInsensitive: quirksMode)
        }
        if tokens == nil {
            var parsed: [Substring] = []
            forEachSelectorToken(list) { parsed.append($0) }
            tokens = parsed
        }
        if quirksMode {
            return tokens!.contains { matchesASCII($0, name, caseInsensitive: true) }
        }
        // Keep the direct matcher's byte comparison for ASCII names. Swift equality
        // alone also accepts canonically equivalent non-ASCII characters.
        if name.utf8.allSatisfy({ $0 < 0x80 }) {
            return tokens!.contains { $0.utf8.elementsEqual(name.utf8) }
        }
        return tokens!.contains { $0 == name }
    }
}

struct MatchContext {
    let scope: Node?
    var shadowHost: Node?
    var visitedLink: Node?
    var renderedModal: Node?
    var isQuirksMode = false
    let stack = NativeStackLimit()
    private var classMembership: SubjectClassMembership?

    init(
        scope: Node?,
        shadowHost: Node?,
        visitedLink: Node? = nil,
        isQuirksMode: Bool = false,
        cacheClassesFor subject: Node? = nil
    ) {
        self.scope = scope
        self.shadowHost = shadowHost
        self.visitedLink = visitedLink
        self.isQuirksMode = isQuirksMode
        self.classMembership = subject.map(SubjectClassMembership.init)
    }

    mutating func containsClass(_ name: String, in node: Node, list: String) -> Bool {
        if classMembership != nil {
            return classMembership!.contains(name, in: node, list: list, quirksMode: isQuirksMode)
        }
        return containsSelectorToken(list, name, asciiCaseInsensitive: isQuirksMode)
    }

    // The host replaces the shadow root for child and descendant selectors,
    // but traversal from the shadow sheet cannot continue into the outer tree.
    func parent(of node: Node) -> Node? {
        guard let shadowHost else { return node.parent }
        if node === shadowHost { return nil }
        return node.parent === shadowHost.shadowRoot ? shadowHost : node.parent
    }
}

/// The tags, classes and IDs of an element's ancestors, as a Bloom filter. Most rules of a large
/// sheet name an ancestor that is absent, which this shows without walking the tree for each rule.
/// A name that is present is always reported, so a rule that passes still needs its full match.
struct AncestorFilter {
    /// A hash of one name that an ancestor must have.
    struct Key: Hashable, Sendable {
        enum Kind: UInt32 {
            case tag = 1
            case id, `class`
        }

        private let hash: UInt32

        init(_ kind: Kind, _ name: some StringProtocol) {
            var hash = (2_166_136_261 ^ kind.rawValue) &* 16_777_619
            for byte in name.utf8 {
                // Fold ASCII case for tags (SVG/XML keep case) and for quirks-mode IDs/classes.
                let isUppercaseASCII = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                hash = (hash ^ UInt32(isUppercaseASCII ? byte | 0x20 : byte)) &* 16_777_619
            }
            self.hash = hash ^ (hash >> 15)
        }

        fileprivate var bits: (Int, Int) { (Int(hash & 1023), Int((hash >> 10) & 1023)) }
    }

    private var words = SIMD16<UInt64>()

    init(ancestorsOf node: Node, shadowHost: Node?) {
        let context = MatchContext(scope: nil, shadowHost: shadowHost)
        var ancestor = context.parent(of: node)
        while let current = ancestor {
            if current.isElement { insert(current) }
            ancestor = context.parent(of: current)
        }
    }

    private mutating func insert(_ element: Node) {
        insert(Key(.tag, element.tag))
        if let id = element.attributeList["id"] { insert(Key(.id, id)) }
        if let list = element.attributeList["class"] {
            forEachSelectorToken(list) { insert(Key(.class, $0)) }
        }
    }

    private mutating func insert(_ key: Key) {
        let (first, second) = key.bits
        words[first >> 6] |= 1 << UInt64(first & 63)
        words[second >> 6] |= 1 << UInt64(second & 63)
    }

    func mayContain(_ key: Key) -> Bool {
        let (first, second) = key.bits
        return words[first >> 6] & (1 << UInt64(first & 63)) != 0
            && words[second >> 6] & (1 << UInt64(second & 63)) != 0
    }
}

/// Checks rules against the ancestors of one element. Many elements have no rule that names an
/// ancestor, so the filter is built for the first one that does.
struct AncestorCheck {
    let node: Node
    let shadowHost: Node?
    private var filter: AncestorFilter?

    init(_ node: Node, shadowHost: Node?) {
        self.node = node
        self.shadowHost = shadowHost
    }

    /// False when an ancestor that the selector names is missing, whatever state the element is in.
    mutating func mayMatch(_ selector: Selector) -> Bool {
        guard !selector.ancestorKeys.isEmpty else { return true }
        let ancestors = filter ?? AncestorFilter(ancestorsOf: node, shadowHost: shadowHost)
        filter = ancestors
        return selector.ancestorKeys.allSatisfy(ancestors.mayContain)
    }
}

enum RuleBucketKey: Hashable, Sendable {
    case universal
    case id(String)
    case `class`(String)
    case tag(String)
}

struct PartSelector: Sendable {
    let names: [String]
    fileprivate var conditions: [Condition] = []
}

/// Compile selectors once. A restyle only checks the predicates and relationships
/// against tree nodes, without reparsing pseudo-classes or attribute expressions.
struct Selector: Sendable {
    fileprivate let components: [Compound]
    private let slottedCompound: Compound?
    let partSelector: PartSelector?
    fileprivate var canMatchHost: Bool { components.last?.canMatchHost == true }
    private var isValid: Bool { !components.isEmpty }
    let specificity: Int
    let bucketKey: RuleBucketKey
    let pseudoElement: String?
    let userActions: UserActionState
    let attributeNames: Set<String>
    /// Whether the match depends on the scope or on the visited link as well as on the document.
    fileprivate let isContextual: Bool
    /// A `::-webkit-` pseudo-element without a box here, which keeps the selector valid but unmatched.
    let isUnsupported: Bool
    /// Names that ancestors of a matching element have. A rule can need more than these.
    let ancestorKeys: [AncestorFilter.Key]
    var isSlotted: Bool { slottedCompound != nil }
    var isPart: Bool { partSelector != nil }

    init(_ source: String) { self.init(source, depth: 0) }

    static func startsWithCustomProperty(_ prelude: String) -> Bool {
        guard prelude.hasPrefix("--") || prelude.first == "\\" else { return false }
        return SelectorParser.beginsCustomDeclaration(prelude)
    }

    fileprivate static func components(of source: String) -> [String] {
        let source = CSSComponentScanner.strippingSelectorComments(CSSInput.preprocess(source)[...])
        return CSSComponentScanner.splitTopLevel(String(source), separator: ",", keepEmptyLast: true)
    }

    static func list(
        _ source: String,
        forgiving: Bool = false,
        depth: Int = 0,
        relative: Bool = false,
        allowsHas: Bool = true,
        parents: [Selector]? = nil,
        namespaces: NamespaceMap = NamespaceMap(),
        strict: Bool = false
    ) -> [Selector] {
        var selectors = components(of: source).map {
            Selector(
                $0,
                depth: depth,
                relative: relative,
                allowsHas: allowsHas,
                parents: parents,
                namespaces: namespaces,
                strict: strict
            )
        }
        if forgiving {
            selectors.removeAll { !$0.isValid }
        } else if !selectors.allSatisfy(\.isValid) {
            return []
        }
        return selectors
    }

    /// Parses a selector list inside `@scope` or `<scope-end>`, prepending `:where(:scope) `
    /// to relative selectors that begin with a combinator (CSS Scoping 1 §2.4).
    static func scopedList(
        _ source: String,
        forgiving: Bool = false,
        namespaces: NamespaceMap = NamespaceMap()
    ) -> [Selector] {
        var selectors = components(of: source).map { component -> Selector in
            let trimmed = component.trimmingCSSWhitespace()
            let normalized =
                trimmed.first.map({ ">+~".contains($0) }) == true ? ":where(:scope) \(trimmed)" : trimmed
            return Selector(normalized, depth: 0, namespaces: namespaces)
        }
        if forgiving {
            selectors.removeAll { !$0.isValid }
        } else if !selectors.allSatisfy(\.isValid) {
            return []
        }
        return selectors
    }

    /// Compiles selectors within a nested style rule without expanding the
    /// parent selector list. Each nesting selector keeps the parent list as
    /// an alternative predicate, with the same maximum-specificity rule as
    /// `:is()`.
    static func nestedList(
        _ source: String,
        parents: [Selector],
        namespaces: NamespaceMap = NamespaceMap()
    ) -> [Selector] {
        guard !parents.isEmpty, parents.allSatisfy(\.isValid) else { return [] }
        let selectors = components(of: source).map {
            Selector(
                normalizedNestedSource($0),
                depth: 0,
                allowsHas: true,
                parents: parents,
                namespaces: namespaces
            )
        }
        return selectors.allSatisfy(\.isValid) ? selectors : []
    }

    /// The list scanner already trimmed and separated this component.
    static func normalizedNestedSource(_ source: String) -> String {
        guard let first = source.first else { return "" }
        if ">+~".contains(first) || !CSSComponentScanner.containsNestingSelector(source) {
            return "& \(source)"
        }
        return source
    }

    private init(
        _ source: String,
        depth: Int,
        relative: Bool = false,
        allowsHas: Bool = true,
        parents: [Selector]? = nil,
        namespaces: NamespaceMap = NamespaceMap(),
        strict: Bool = false
    ) {
        var parser = SelectorParser(
            input: Array(source),
            depth: depth,
            allowsHas: allowsHas,
            parents: parents,
            namespaces: namespaces,
            strict: strict
        )
        let parts = parser.parse(relative: relative)
        components = parts
        slottedCompound = parser.slottedCompound
        partSelector = parser.partSelector
        pseudoElement = parser.pseudoElement
        userActions = parser.userActions
        attributeNames = parser.attributeNames
        isContextual = parser.isContextual
        isUnsupported = parser.isUnsupported
        bucketKey = parser.slottedCompound?.bucketKey ?? parts.last?.bucketKey ?? .universal
        specificity = parts.reduce(0) { addingSpecificity($0, $1.specificity) }
        ancestorKeys = Self.ancestorKeys(of: parts)
    }

    /// Kept out of the initializer, whose stack frame repeats for each nested selector.
    private static func ancestorKeys(of parts: [Compound]) -> [AncestorFilter.Key] {
        var keys = Set(parts.last?.ancestorKeys ?? [])
        for (compound, next) in zip(parts, parts.dropFirst()) {
            // A sibling combinator leads to an element with the same ancestors.
            if next.relation != "+", next.relation != "~" { keys.formUnion(compound.keys) }
            keys.formUnion(compound.ancestorKeys)
        }
        return Array(keys)
    }

    fileprivate var matchesElementDirectly: Bool {
        pseudoElement == nil && slottedCompound == nil && partSelector == nil
    }

    /// A class change can alter another element's matched rules when the class
    /// participates in a relationship, such as an ancestor, sibling, relative
    /// selector, or an `of <selector-list>` sibling filter. Direct compound
    /// selectors only affect the element that owns the changed class.
    func classMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        guard !names.isEmpty else { return false }
        if components.dropLast().contains(where: { $0.mentionsAnyClass(in: names) }) {
            return true
        }
        return components.last?.classMutationCanAffectOtherElements(names) ?? false
    }

    func mentionsAnyClass(in names: Set<String>) -> Bool {
        components.contains { $0.mentionsAnyClass(in: names) }
    }

    /// An attribute change can alter another element's matched rules through
    /// the same relationships as a class change. A direct attribute compound
    /// only changes the element that owns that attribute.
    func attributeMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        guard !names.isEmpty else { return false }
        if components.dropLast().contains(where: { $0.mentionsAnyAttribute(in: names) }) {
            return true
        }
        return components.last?.attributeMutationCanAffectOtherElements(names) ?? false
    }

    func mentionsAnyAttribute(in names: Set<String>) -> Bool {
        !attributeNames.isDisjoint(with: names)
    }

    func matches(_ node: Node, scope: Node? = nil) -> Bool {
        guard matchesElementDirectly else { return false }
        return matchesOriginating(node, scope: scope)
    }

    func matchesOriginating(_ node: Node, scope: Node? = nil, shadowHost: Node? = nil, visited: Bool = false)
        -> Bool
    {
        guard !components.isEmpty else { return false }
        var context = MatchContext(
            scope: scope,
            shadowHost: shadowHost,
            visitedLink: visited ? node : nil,
            isQuirksMode: node.nodeDocument?.quirksMode == true
        )
        return matches(node, context: &context)
    }

    /// Reuses per-node predicate state while a stylesheet checks its candidates for one element.
    func matchesOriginating(_ node: Node, context: inout MatchContext) -> Bool {
        guard !components.isEmpty else { return false }
        return matches(node, context: &context)
    }

    /// CSS Scoping §3.2: `::slotted(<compound-selector>)` matches a light-DOM
    /// element assigned to a `<slot>` matching the preceding selector in the
    /// shadow tree, where the slotted element matches the compound argument.
    func matchesSlotted(_ node: Node, slot: Node, shadowHost: Node?) -> Bool {
        guard let slottedCompound, slot.namespace == .html, slot.tag == "slot" else { return false }
        var lightContext = MatchContext(
            scope: nil,
            shadowHost: nil,
            isQuirksMode: node.nodeDocument?.quirksMode == true
        )
        guard slottedCompound.matches(node, context: &lightContext) else { return false }
        return matchesOriginating(slot, shadowHost: shadowHost)
    }

    /// CSS Shadow Parts §2: `::part(<ident>+)` matches an element inside a
    /// shadow tree whose exposed part tokens include every listed identifier,
    /// whose shadow host matches the preceding selector in the outer tree, and
    /// which satisfies any trailing pseudo-class conditions.
    func matchesPart(
        _ partElement: Node,
        host: Node,
        exposedParts: Set<String>,
        outerShadowHost: Node?
    ) -> Bool {
        guard let partSelector, partSelector.names.allSatisfy({ exposedParts.contains($0) }) else {
            return false
        }
        guard matchesOriginating(host, shadowHost: outerShadowHost) else { return false }
        if !partSelector.conditions.isEmpty {
            var partContext = MatchContext(
                scope: nil,
                shadowHost: nil,
                isQuirksMode: partElement.nodeDocument?.quirksMode == true
            )
            for condition in partSelector.conditions {
                if !condition.matches(partElement, context: &partContext) { return false }
            }
        }
        return true
    }

    // Zero-allocation single-candidate fast path; spills to deduplicated BFS
    // only when a combinator step produces multiple surviving candidates.
    fileprivate func matches(_ node: Node, context: inout MatchContext) -> Bool {
        guard context.stack.hasSpace, let last = components.last, last.matches(node, context: &context)
        else { return false }
        let count = components.count
        if count == 1 { return true }
        var current = node
        var index = count - 1
        while index >= 1 {
            guard let parent = context.parent(of: current) else { return false }
            let relation = components[index].relation
            let target = components[index - 1]
            switch relation {
            case ">":
                guard target.matches(parent, context: &context) else { return false }
                if index == 1 { return true }
                current = parent
                index -= 1
            case "+":
                guard let previous = current.fastPreviousElementSibling(),
                    target.matches(previous, context: &context)
                else { return false }
                if index == 1 { return true }
                current = previous
                index -= 1
            case "~":
                if index == 1 {
                    var matched = false
                    current.forEachPreviousElementSibling { sibling in
                        if target.matches(sibling, context: &context) {
                            matched = true
                            return false
                        }
                        return true
                    }
                    return matched
                }
                var firstMatch: Node?
                var multiple: [Node]?
                current.forEachPreviousElementSibling { sibling in
                    if target.matches(sibling, context: &context) {
                        if firstMatch == nil {
                            firstMatch = sibling
                        } else {
                            if multiple == nil { multiple = [firstMatch!] }
                            multiple!.append(sibling)
                        }
                    }
                    return true
                }
                if let multiple {
                    return matchesMultiple(multiple, from: index - 1, context: &context)
                }
                guard let match = firstMatch else { return false }
                current = match
                index -= 1
            default:
                if index == 1 {
                    var ancestor: Node? = parent
                    while let candidate = ancestor {
                        if target.matches(candidate, context: &context) { return true }
                        ancestor = context.parent(of: candidate)
                    }
                    return false
                }
                var firstMatch: Node?
                var multiple: [Node]?
                var ancestor: Node? = parent
                while let candidate = ancestor {
                    if target.matches(candidate, context: &context) {
                        if firstMatch == nil {
                            firstMatch = candidate
                        } else {
                            if multiple == nil { multiple = [firstMatch!] }
                            multiple!.append(candidate)
                        }
                    }
                    ancestor = context.parent(of: candidate)
                }
                if let multiple {
                    return matchesMultiple(multiple, from: index - 1, context: &context)
                }
                guard let match = firstMatch else { return false }
                current = match
                index -= 1
            }
        }
        return false
    }

    // At each combinator a node's remaining predicates are independent of
    // the path used to reach it. Merge overlapping paths before the next
    // step, so descendant and general sibling chains do not backtrack.
    private func matchesMultiple(
        _ initialCandidates: [Node],
        from startIndex: Int,
        context: inout MatchContext
    )
        -> Bool
    {
        var candidates = initialCandidates
        for index in (1...startIndex).reversed() {
            let relation = components[index].relation
            let target = components[index - 1]
            var seen = Set<ObjectIdentifier>()
            var next = [Node]()
            func check(_ candidate: Node) -> Bool {
                guard target.matches(candidate, context: &context) else { return false }
                if index == 1 { return true }
                next.append(candidate)
                return false
            }
            for node in candidates {
                guard let parent = context.parent(of: node) else { continue }
                switch relation {
                case ">":
                    if seen.insert(ObjectIdentifier(parent)).inserted, check(parent) { return true }
                case "+":
                    if let sibling = node.fastPreviousElementSibling(),
                        seen.insert(ObjectIdentifier(sibling)).inserted, check(sibling)
                    {
                        return true
                    }
                case "~":
                    var found = false
                    node.forEachPreviousElementSibling { sibling in
                        guard seen.insert(ObjectIdentifier(sibling)).inserted else { return false }
                        if check(sibling) {
                            found = true
                            return false
                        }
                        return true
                    }
                    if found { return true }
                default:
                    var ancestor: Node? = parent
                    while let current = ancestor, seen.insert(ObjectIdentifier(current)).inserted {
                        if check(current) { return true }
                        ancestor = context.parent(of: current)
                    }
                }
            }
            guard !next.isEmpty else { return false }
            candidates = next
        }
        return false
    }

    /// Relative selectors start at the anchor and walk each combinator
    /// forward. Functional predicates on a candidate still match normally.
    fileprivate func matchesRelative(to anchor: Node, context: inout MatchContext) -> Bool {
        guard context.stack.hasSpace else { return false }
        var candidates = [anchor]
        for (index, component) in components.enumerated() {
            var seen = Set<ObjectIdentifier>()
            var next = [Node]()
            func check(_ candidate: Node) -> Bool {
                guard component.matches(candidate, context: &context) else { return false }
                if index + 1 == components.count { return true }
                next.append(candidate)
                return false
            }
            for candidate in candidates {
                let root = candidate === context.shadowHost ? candidate.shadowRoot ?? candidate : candidate
                switch component.relation {
                case "+":
                    guard root === candidate, let sibling = candidate.fastNextElementSibling() else {
                        continue
                    }
                    if seen.insert(ObjectIdentifier(sibling)).inserted, check(sibling) { return true }
                case "~":
                    guard root === candidate else { continue }
                    var found = false
                    candidate.forEachNextElementSibling { sibling in
                        guard seen.insert(ObjectIdentifier(sibling)).inserted else { return false }
                        if check(sibling) {
                            found = true
                            return false
                        }
                        return true
                    }
                    if found { return true }
                case ">":
                    for child in root.children where check(child) { return true }
                default:
                    var path: [(node: Node, next: Int)] = [(root, 0)]
                    while let frame = path.last {
                        guard frame.next < frame.node.children.count else {
                            path.removeLast()
                            continue
                        }
                        let child = frame.node.children[frame.next]
                        path[path.count - 1].next += 1
                        if candidates.count > 1 && !seen.insert(ObjectIdentifier(child)).inserted { continue }
                        if check(child) { return true }
                        if !child.children.isEmpty { path.append((child, 0)) }
                    }
                }
            }
            guard !next.isEmpty else { return false }
            candidates = next
        }
        return false
    }
}

private struct Compound: Sendable {
    let relation: Character
    var canMatchHost = false
    var type: String?
    var rawType: String?
    var namespace: NamespaceFilter = .any
    var id: String?
    var classes = [String]()
    var conditions = [Condition]()
    private(set) var specificity = 0

    mutating func addSpecificity(_ value: Int) {
        specificity = addingSpecificity(specificity, value)
    }

    var bucketKey: RuleBucketKey {
        if let id { return .id(id.asciiLowercased) }
        if let name = classes.first { return .class(name.asciiLowercased) }
        if let type { return .tag(type) }
        // A positive :is(), :where() or nesting selector requires its subject
        // to match one branch. Only a key shared by every branch is necessary.
        for case .alternatives(let selectors, negated: false) in conditions {
            guard let key = selectors.first?.bucketKey, key != .universal else { continue }
            if selectors.allSatisfy({ !$0.isSlotted && $0.bucketKey == key }) { return key }
        }
        return .universal
    }

    /// The selector of a nesting selector or an `:is()` with one branch, which the element must match.
    private var requiredSelectors: [Selector] {
        conditions.compactMap { condition in
            guard case .alternatives(let selectors, negated: false) = condition, selectors.count == 1 else {
                return nil
            }
            return selectors[0]
        }
    }

    /// Names that a matching element has. Other scripts can spell one name with different
    /// bytes, so only ASCII names have a key.
    var keys: [AncestorFilter.Key] {
        var keys: [AncestorFilter.Key] = []
        func add(_ kind: AncestorFilter.Key.Kind, _ name: String) {
            if name.utf8.allSatisfy({ $0 < 0x80 }) { keys.append(.init(kind, name)) }
        }
        if let rawType { add(.tag, rawType) }
        if let id { add(.id, id) }
        for name in classes { add(.class, name) }
        return requiredSelectors.reduce(into: keys) { $0 += $1.components.last?.keys ?? [] }
    }

    /// Names that ancestors of a matching element have.
    var ancestorKeys: [AncestorFilter.Key] { requiredSelectors.flatMap(\.ancestorKeys) }

    func mentionsAnyClass(in names: Set<String>) -> Bool {
        classes.contains { name in
            names.contains { matchesASCII(name, $0, caseInsensitive: true) }
        }
            || conditions.contains { $0.mentionsAnyClass(in: names) }
    }

    /// Conditions on the subject can still let a class change affect another
    /// element when they inspect a relative descendant or sibling filter.
    func classMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        conditions.contains { $0.classMutationCanAffectOtherElements(names) }
    }

    func mentionsAnyAttribute(in names: Set<String>) -> Bool {
        conditions.contains { $0.mentionsAnyAttribute(in: names) }
    }

    func attributeMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        conditions.contains { $0.attributeMutationCanAffectOtherElements(names) }
    }

    func matches(_ node: Node, context: inout MatchContext) -> Bool {
        guard node.isElement else { return false }
        if node === context.shadowHost && !canMatchHost { return false }
        switch namespace {
        case .any: break
        case .none:
            if node.namespace.uri != nil { return false }
        case .exact(let uri):
            if node.namespace.uri != uri { return false }
        }
        if let type {
            let expected = node.usesHTMLCasing ? type : (rawType ?? type)
            if expected != node.tag { return false }
        }
        if let id {
            guard let actual = node.attributeList["id"],
                matchesASCII(id, actual, caseInsensitive: context.isQuirksMode)
            else { return false }
        }
        if !classes.isEmpty {
            guard let list = node.attributeList["class"] else { return false }
            for name in classes
            where !context.containsClass(name, in: node, list: list) {
                return false
            }
        }
        for condition in conditions {
            if !condition.matches(node, context: &context) { return false }
        }
        return true
    }
}

/// The selector list of `:nth-child(An+B of S)`. The instance identifies the list, so that all
/// siblings share one count of the elements that match it.
private final class SiblingFilter: Sendable {
    let selectors: [Selector]
    let isContextual: Bool

    init(_ selectors: [Selector]) {
        self.selectors = selectors
        isContextual = selectors.contains(where: \.isContextual)
    }

    func position(of node: Node, reversed: Bool, context: inout MatchContext) -> Int64? {
        node.elementSiblingPosition(
            reversed: reversed,
            filter: self,
            caches: !isContextual,
            matches: { sibling in
                selectors.contains { $0.matches(sibling, context: &context) }
            }
        )
    }
}

private enum AttributeCase: Sendable {
    case `default`
    case insensitive
    case sensitive
}

/// HTML §4.16.2: attributes on HTML elements in HTML documents whose values are
/// matched ASCII case-insensitively unless an explicit `s` modifier is given.
private let htmlCaseInsensitiveAttributes: Set<String> = [
    "accept", "accept-charset", "align", "alink", "axis", "bgcolor", "charset", "checked",
    "clear", "codetype", "color", "compact", "declare", "defer", "dir", "direction",
    "disabled", "enctype", "face", "frame", "hreflang", "http-equiv", "lang", "language",
    "link", "media", "method", "multiple", "nohref", "noresize", "noshade", "nowrap",
    "readonly", "rel", "rev", "rules", "scope", "scrolling", "selected", "shape", "target",
    "text", "type", "valign", "valuetype", "vlink",
]

private enum Condition: Sendable {
    indirect case host(Compound?)
    indirect case hostContext(Compound)
    case action(UserActionState)
    case attribute(String, String, String, caseMode: AttributeCase)
    case alternatives([Selector], negated: Bool)
    case has([Selector])
    case nth(AnB, reversed: Bool, sameType: Bool)
    case nthOf(AnB, reversed: Bool, SiblingFilter)
    case heading([AnB])
    case dir(String)
    case lang([String])
    case pseudo(String)
    case state(String)
    case never

    // Selectors §3.2. Logical combinations can target a featureless host if
    // their argument list can. :has() alone does not grant that permission.
    var allowsHost: Bool {
        switch self {
        case .host, .hostContext: true
        case .alternatives(let list, _): list.contains(where: \.canMatchHost)
        default: false
        }
    }

    func mentionsAnyClass(in names: Set<String>) -> Bool {
        switch self {
        case .host(let compound): return compound?.mentionsAnyClass(in: names) ?? false
        case .hostContext(let compound): return compound.mentionsAnyClass(in: names)
        case .attribute(let name, let op, let value, let mode):
            guard name.asciiLowercased == "class" else { return false }
            // A case-sensitive token selector depends on the same token as
            // a class selector. Other comparisons can observe raw spelling.
            return op != "~=" || mode == .insensitive
                || names.contains { matchesASCII(value, $0, caseInsensitive: true) }
        case .alternatives(let selectors, _), .has(let selectors):
            return selectors.contains { $0.mentionsAnyClass(in: names) }
        case .nthOf(_, _, let filter):
            return filter.selectors.contains { $0.mentionsAnyClass(in: names) }
        case .action, .nth, .heading, .dir, .lang, .pseudo, .state, .never:
            return false
        }
    }

    func classMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        switch self {
        case .hostContext(let compound): return compound.mentionsAnyClass(in: names)
        case .has(let selectors): return selectors.contains { $0.mentionsAnyClass(in: names) }
        case .nthOf(_, _, let filter): return filter.selectors.contains { $0.mentionsAnyClass(in: names) }
        case .alternatives(let selectors, _):
            return selectors.contains { $0.classMutationCanAffectOtherElements(names) }
        case .host(let compound): return compound?.classMutationCanAffectOtherElements(names) ?? false
        case .action, .attribute, .nth, .heading, .dir, .lang, .pseudo, .state, .never:
            return false
        }
    }

    func mentionsAnyAttribute(in names: Set<String>) -> Bool {
        switch self {
        case .host(let compound): return compound?.mentionsAnyAttribute(in: names) ?? false
        case .hostContext(let compound): return compound.mentionsAnyAttribute(in: names)
        case .attribute(let name, _, _, _): return names.contains(name.asciiLowercased)
        case .alternatives(let selectors, _), .has(let selectors):
            return selectors.contains { $0.mentionsAnyAttribute(in: names) }
        case .nthOf(_, _, let filter):
            return filter.selectors.contains { $0.mentionsAnyAttribute(in: names) }
        case .dir: return names.contains("dir")
        case .lang: return names.contains("lang") || names.contains("xml:lang")
        case .action, .nth, .heading, .pseudo, .state, .never: return false
        }
    }

    func attributeMutationCanAffectOtherElements(_ names: Set<String>) -> Bool {
        switch self {
        case .hostContext(let compound): return compound.mentionsAnyAttribute(in: names)
        case .has(let selectors): return selectors.contains { $0.mentionsAnyAttribute(in: names) }
        case .nthOf(_, _, let filter):
            return filter.selectors.contains { $0.mentionsAnyAttribute(in: names) }
        case .alternatives(let selectors, _):
            return selectors.contains { $0.attributeMutationCanAffectOtherElements(names) }
        case .host(let compound):
            return compound?.attributeMutationCanAffectOtherElements(names) ?? false
        case .action, .attribute, .nth, .heading, .dir, .lang, .pseudo, .state, .never:
            return false
        }
    }

    func matches(_ node: Node, context: inout MatchContext) -> Bool {
        switch self {
        case .host(let argument):
            guard node === context.shadowHost else { return false }
            guard let argument else { return true }
            // Evaluate the argument against the host in its own tree.
            let shadowHost = context.shadowHost
            context.shadowHost = nil
            defer { context.shadowHost = shadowHost }
            return argument.matches(node, context: &context)
        case .hostContext(let argument):
            guard node === context.shadowHost else { return false }
            let shadowHost = context.shadowHost
            context.shadowHost = nil
            defer { context.shadowHost = shadowHost }
            var current: Node? = node
            while let candidate = current {
                if candidate.isElement, argument.matches(candidate, context: &context) {
                    return true
                }
                if let flatParent = candidate.flatTreeParent {
                    current = flatParent
                } else if let parent = candidate.parent {
                    current = parent.shadowOptions != nil ? parent.documentFragmentHost : parent
                } else {
                    current = nil
                }
            }
            return false
        case .action(let state):
            return node.userActionState.contains(state)
        case .attribute(let name, let operation, let expected, let caseMode):
            guard let raw = node[name] else { return false }
            let insensitive =
                switch caseMode {
                case .insensitive: true
                case .sensitive: false
                case .default:
                    node.usesHTMLCasing && htmlCaseInsensitiveAttributes.contains(name.asciiLowercased)
                }
            let actual = insensitive ? raw.asciiLowercased : raw
            let target = insensitive ? expected.asciiLowercased : expected
            switch operation {
            case "": return true
            case "=": return actual == target
            case "~=":
                return containsSelectorToken(actual, target)
            case "|=": return actual == target || actual.hasPrefix(target + "-")
            case "^=": return !target.isEmpty && actual.hasPrefix(target)
            case "$=": return !target.isEmpty && actual.hasSuffix(target)
            case "*=": return !target.isEmpty && actual.contains(target)
            default: return false
            }
        case .alternatives(let selectors, let negated):
            for selector in selectors
            where selector.matchesElementDirectly && selector.matches(node, context: &context) {
                return !negated
            }
            return negated
        case .has(let selectors):
            return selectors.contains { $0.matchesRelative(to: node, context: &context) }
        case .nth(let pattern, let reversed, let sameType):
            return node.elementSiblingPosition(
                reversed: reversed,
                sameType: sameType,
                limit: pattern.a <= 0 ? pattern.b : .max
            ).map(pattern.contains) ?? false
        case .nthOf(let pattern, let reversed, let filter):
            return filter.position(of: node, reversed: reversed, context: &context).map(pattern.contains)
                ?? false
        case .heading(let patterns):
            guard let level = htmlHeadingLevel(of: node) else { return false }
            return patterns.contains { $0.contains(level) }
        case .dir(let expected):
            guard expected == "ltr" || expected == "rtl" else { return false }
            return htmlDirectionality(of: node) == expected
        case .lang(let ranges):
            guard let language = contentLanguage(of: node) else { return false }
            return ranges.contains { languageRange($0, matches: language) }
        case .pseudo(let name):
            switch name {
            case "scope":
                if let scope = context.scope, scope.tag != "#document" { return node === scope }
                return node.parent?.tag == "#document"
            case "root": return node.parent?.tag == "#document"
            case "defined": return node.matchesDefinedPseudoClass
            case "link", "any-link", "visited":
                let isHyperlink: Bool =
                    switch node.namespace {
                    case .html: (node.tag == "a" || node.tag == "area") && node.attributeList["href"] != nil
                    case .svg: node.tag == "a" && node.svgReference != nil
                    default: false
                    }
                guard isHyperlink else { return false }
                return name == "any-link" || (name == "visited") == (node === context.visitedLink)
            case "empty":
                // Selectors §3.6.5.1: only elements and non-zero-length text affect emptiness.
                return !node.children.contains { !$0.isCharacterData || ($0.isText && !$0.data.isEmpty) }
            case "only-child": return node.isOnlyElementChild
            case "only-of-type": return node.isOnlyElementOfType
            case "checked":
                if node.tag == "option", node.namespace == .html { return node.optionSelected }
                return node.checkableType != nil && node.inputChecked
            case "indeterminate": return node.matchesIndeterminate
            case "modal": return node.isModalDialog || context.renderedModal === node
            case "popover-open": return node.isPopoverOpen
            case "fullscreen": return node.isFullscreenElement
            case "valid", "invalid": return node.constraintValidity == (name == "valid")
            case "user-valid", "user-invalid": return node.userValidity == (name == "user-valid")
            case "required", "optional": return node.isRequiredControl == (name == "required")
            case "read-write": return node.isReadWrite
            case "read-only": return node.namespace == .html && !node.isReadWrite
            case "placeholder-shown": return node.showsPlaceholder
            case "default": return node.isDefaultControl
            case "in-range", "out-of-range": return node.isInRange == (name == "in-range")
            case "open": return node.isOpen
            case "target": return node.nodeDocument?.targetElement === node
            case "target-within":
                guard let target = node.nodeDocument?.targetElement else { return false }
                var current: Node? = target
                while let ancestor = current {
                    if ancestor === node { return true }
                    current = ancestor.flatTreeParent ?? ancestor.parent
                }
                return false
            case "heading": return htmlHeadingLevel(of: node) != nil
            case "playing", "paused", "seeking", "buffering", "stalled", "muted", "volume-locked":
                guard node.namespace == .html, node.tag == "audio" || node.tag == "video" else {
                    return false
                }
                let state = node.effectiveMediaPlaybackState
                return switch name {
                case "playing": state.contains(.playing)
                case "paused": state.contains(.paused)
                case "seeking": state.contains(.seeking)
                case "buffering": state.contains(.buffering)
                case "stalled": state.contains(.stalled)
                case "muted": state.contains(.muted)
                default: state.contains(.volumeLocked)
                }
            case "disabled", "enabled":
                guard node.namespace == .html else { return false }
                switch node.tag {
                case "button", "input", "select", "textarea":
                    return node.isDisabledFormControl == (name == "disabled")
                case "option": return node.optionDisabled == (name == "disabled")
                case "optgroup", "fieldset":
                    return (node.attributeList["disabled"] != nil) == (name == "disabled")
                default:
                    return node.isFormAssociatedCustomElement
                        && node.isDisabledFormControl == (name == "disabled")
                }
            default: return false
            }
        case .state(let name): return node.customStates.contains(.unicode(name))
        case .never: return false
        }
    }
}

/// Consume one CSS identifier with the same escapes and name grammar as selectors.
func cssIdentifier(_ text: String) -> String? {
    let bytes = text.utf8
    guard let first = bytes.first else { return nil }
    var cursor = bytes.index(after: bytes.startIndex)
    if first == 0x2D {  // '-'
        guard cursor < bytes.endIndex else { return nil }
        let second = bytes[cursor]
        if second == 0x5C || second >= 0x80 {
            var parser = SelectorParser(input: Array(text), depth: 0, allowsHas: true)
            guard let name = parser.identifier(), parser.next == nil else { return nil }
            return name
        }
        guard second == 0x2D || SelectorParser.isASCIIIdentifierStart(second) else { return nil }
        cursor = bytes.index(after: cursor)
    } else if first == 0x5C || first >= 0x80 {
        var parser = SelectorParser(input: Array(text), depth: 0, allowsHas: true)
        guard let name = parser.identifier(), parser.next == nil else { return nil }
        return name
    } else if !SelectorParser.isASCIIIdentifierStart(first) {
        return nil
    }
    while cursor < bytes.endIndex {
        let byte = bytes[cursor]
        if byte == 0x5C || byte >= 0x80 {
            var parser = SelectorParser(input: Array(text), depth: 0, allowsHas: true)
            guard let name = parser.identifier(), parser.next == nil else { return nil }
            return name
        }
        guard SelectorParser.isASCIIIdentifierCodePoint(byte) else { return nil }
        cursor = bytes.index(after: cursor)
    }
    return text
}

/// Cursor over a single complex selector. Invalid predicates fail closed.
private struct SelectorParser {
    let input: [Character]
    let depth: Int
    let allowsHas: Bool
    let parents: [Selector]?
    let namespaces: NamespaceMap
    let strict: Bool
    var index = 0
    var pseudoElement: String?
    var slottedCompound: Compound?
    var partSelector: PartSelector?
    var userActions: UserActionState = []
    var attributeNames = Set<String>()
    var isContextual = false
    var isUnsupported = false
    var next: Character? { index < input.count ? input[index] : nil }
    var serialized: String?

    init(
        input: [Character],
        depth: Int,
        allowsHas: Bool,
        parents: [Selector]? = nil,
        namespaces: NamespaceMap = NamespaceMap(),
        serialized: String? = nil,
        strict: Bool = false
    ) {
        self.input = input
        self.depth = depth
        self.allowsHas = allowsHas
        self.parents = parents
        self.namespaces = namespaces
        self.serialized = serialized
        self.strict = strict
    }

    static func beginsCustomDeclaration(_ prelude: String) -> Bool {
        var parser = SelectorParser(input: Array(prelude), depth: 0, allowsHas: true)
        guard let name = parser.identifier(), name.hasPrefix("--") else { return false }
        parser.skipWhitespace()
        return parser.next == ":"
    }

    // Repeated nesting selectors share their parent list. Merge each compiled
    // selector's dependencies without walking all paths through its parents.
    private mutating func includeDependencies(of selectors: [Selector]) {
        for selector in selectors {
            userActions.formUnion(selector.userActions)
            attributeNames.formUnion(selector.attributeNames)
            if selector.isContextual { isContextual = true }
            if selector.isUnsupported { isUnsupported = true }
        }
    }

    /// Takes over what a parser of a nested compound selector recorded.
    private mutating func includeDependencies(of nested: SelectorParser) {
        userActions.formUnion(nested.userActions)
        attributeNames.formUnion(nested.attributeNames)
        if nested.isContextual { isContextual = true }
        if nested.isUnsupported { isUnsupported = true }
    }

    mutating func parse(relative: Bool) -> [Compound] {
        guard NativeStackLimit().hasSpace else { return [] }
        var parts = [Compound]()
        var relation: Character = " "
        skipWhitespace()
        if relative, let leading = next, ">+~".contains(leading) {
            relation = leading
            index += 1
            skipWhitespace()
            serialized?.append("\(leading) ")
        }
        while next != nil {
            let start = index
            var verbatim = start
            if !parts.isEmpty { serialized?.append(relation == " " ? " " : " \(relation) ") }
            var part = Compound(relation: relation)
            if !parseTypeSelector(into: &part) {
                return []
            }
            let hasType = index != start
            while let char = next, ".#[:&".contains(char) {
                if let origin = pseudoElement {
                    // CSS Pseudo §4.2. A generated list item may have its own marker.
                    guard origin == "before" || origin == "after",
                        take(":"), take(":"), identifier()?.lowercased() == "marker", next != "("
                    else { return [] }
                    pseudoElement = origin + "::marker"
                    part.addSpecificity(1)
                    continue
                }
                if slottedCompound != nil && char != ":" { return [] }
                if partSelector != nil && char != ":" { return [] }
                index += 1
                switch char {
                case ".":
                    guard let name = identifier() else { return [] }
                    part.classes.append(name)
                    part.addSpecificity(100)
                case "#":
                    guard let name = identifier(), part.id == nil || part.id == name else { return [] }
                    part.id = name
                    part.addSpecificity(10_000)
                case "[":
                    guard let attribute = attribute() else { return [] }
                    part.conditions.append(attribute)
                    part.addSpecificity(100)
                case "&":
                    if let parents, !parents.isEmpty {
                        let matchable = parents.filter(\.matchesElementDirectly)
                        includeDependencies(of: matchable)
                        part.conditions.append(
                            matchable.isEmpty ? .never : .alternatives(matchable, negated: false)
                        )
                        part.addSpecificity(parents.lazy.map(\.specificity).max() ?? 0)
                    } else {
                        // CSS Nesting §2.1: outside a style rule, `&` matches
                        // the scoping root (`:scope` / document root) with specificity 0.
                        part.conditions.append(.pseudo("scope"))
                    }
                case ":":
                    let colon = index - 1
                    let pseudoElement = take(":")
                    guard let written = identifier()?.lowercased() else { return [] }
                    let aliases = pseudoElement ? pseudoElementAliases : pseudoClassAliases
                    let name = aliases[written] ?? written
                    if pseudoElement && (name == "slotted" || name == "part") {
                        guard
                            parseShadowPseudoElement(name, from: colon, after: &verbatim, into: &part)
                        else { return [] }
                    } else if pseudoElement && name == "highlight" {
                        guard parseHighlightPseudoElement(from: colon, after: &verbatim, into: &part) else {
                            return []
                        }
                    } else if pseudoElement, name.hasPrefix("-webkit-"), !pseudoElements.contains(name) {
                        guard parseUnsupportedPseudoElement(name, from: colon, after: verbatim) else {
                            return []
                        }
                        verbatim = index
                        part.addSpecificity(1)
                    } else if pseudoElement || legacyPseudoElements.contains(name) {
                        guard depth == 0, pseudoElements.contains(name), next != "("
                        else { return [] }
                        guard !written.hasPrefix("-webkit-") || parsePseudoElementState(of: name) else {
                            return []
                        }
                        self.pseudoElement = name
                        part.addSpecificity(1)
                    } else if slottedCompound != nil {
                        // CSS Scoping §3.2: only tree-abiding pseudo-elements may follow ::slotted().
                        return []
                    } else if partSelector != nil {
                        guard let (condition, spec) = parsePartPseudoClass(name: name) else { return [] }
                        partSelector?.conditions.append(condition)
                        part.addSpecificity(spec)
                    } else if take("(") {
                        guard let argument = argument() else { return [] }
                        if ["not", "is", "where"].contains(name) {
                            let forgiving = !strict && name != "not"
                            let list = Selector.list(
                                argument,
                                forgiving: forgiving,
                                depth: depth + 1,
                                allowsHas: allowsHas,
                                parents: parents,
                                namespaces: namespaces,
                                strict: strict
                            )
                            guard forgiving || !list.isEmpty else { return [] }
                            includeDependencies(of: list)
                            part.conditions.append(.alternatives(list, negated: name == "not"))
                            if name != "where" {
                                part.addSpecificity(list.lazy.map(\.specificity).max() ?? 0)
                            }
                        } else if name == "-webkit-any" {
                            guard parseWebkitAny(argument, into: &part) else { return [] }
                        } else if name == "host" || name == "host-context" {
                            guard parseHost(name, argument, into: &part) else { return [] }
                        } else if name == "has" {
                            guard allowsHas else { return [] }
                            let list = Selector.list(
                                argument,
                                depth: depth + 1,
                                relative: true,
                                allowsHas: false,
                                parents: parents,
                                namespaces: namespaces,
                                strict: strict
                            )
                            guard !list.isEmpty else { return [] }
                            includeDependencies(of: list)
                            part.conditions.append(.has(list))
                            part.addSpecificity(list.lazy.map(\.specificity).max() ?? 0)
                        } else if name == "dir" {
                            guard let direction = parseDirArgument(argument) else { return [] }
                            attributeNames.formUnion(["dir", "type", "value"])
                            userActions.insert(.controlValue)
                            part.conditions.append(.dir(direction))
                            part.addSpecificity(100)
                        } else if name == "lang" {
                            guard let ranges = parseLangArgument(argument) else { return [] }
                            attributeNames.formUnion(["lang", "xml:lang"])
                            part.conditions.append(.lang(ranges))
                            part.addSpecificity(100)
                        } else if name == "heading" {
                            guard let value = parseHeading(argument, into: &part) else { return [] }
                            serialized?.append(contentsOf: input[verbatim..<colon])
                            serialized?.append(":heading(\(value))")
                            verbatim = index
                            part.addSpecificity(100)
                        } else if name == "state" {
                            guard let state = parseIdentifierArgument(argument) else { return [] }
                            part.conditions.append(.state(state))
                            part.addSpecificity(100)
                        } else if ["nth-col", "nth-last-col"].contains(name) {
                            guard !argument.trimmingASCIIWhitespaceSlice().isEmpty else {
                                return []
                            }
                            part.conditions.append(.never)
                            part.addSpecificity(100)
                        } else {
                            guard
                                ["nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type"]
                                    .contains(name), let value = parseNth(name, argument, into: &part)
                            else { return [] }
                            serialized?.append(contentsOf: input[verbatim..<colon])
                            serialized?.append(":\(name)(\(value))")
                            verbatim = index
                            part.addSpecificity(100)
                        }
                    } else {
                        switch name {
                        case "host": part.conditions.append(.host(nil))
                        case "first-child", "last-child", "first-of-type", "last-of-type":
                            part.conditions.append(
                                .nth(
                                    AnB(a: 0, b: 1),
                                    reversed: name.hasPrefix("last"),
                                    sameType: name.hasSuffix("type")
                                )
                            )
                        default:
                            if let action = userActionClasses[name] {
                                part.conditions.append(.action(action))
                                userActions.formUnion(action)
                            } else {
                                guard pseudoClasses.contains(name) else { return [] }
                                part.conditions.append(.pseudo(name))
                                includeState(of: name)
                                if name == "heading" {
                                    serialized?.append(contentsOf: input[verbatim..<colon])
                                    serialized?.append(":heading")
                                    verbatim = index
                                }
                            }
                        }
                        part.addSpecificity(100)
                    }
                default:
                    return []
                }
            }
            guard index > start else { return [] }
            if !hasType, part.id == nil, part.classes.isEmpty, part.conditions.contains(where: \.allowsHost) {
                part.canMatchHost = part.conditions.allSatisfy {
                    if case .has = $0 { return true }
                    return $0.allowsHost
                }
            }
            serialized?.append(contentsOf: input[verbatim..<index])
            parts.append(part)
            let end = index
            skipWhitespace()
            // A pseudo-element terminates a selector. It cannot be followed
            // by another compound selector or predicate.
            if pseudoElement != nil || slottedCompound != nil || partSelector != nil, next != nil {
                return []
            }
            if let combinator = next, ">+~".contains(combinator) {
                relation = combinator
                index += 1
                skipWhitespace()
                guard next != nil else { return [] }
            } else {
                if next != nil, end == index { return [] }
                relation = " "
            }
        }
        return parts
    }

    private mutating func take(_ char: Character) -> Bool {
        guard next == char else { return false }
        index += 1
        return true
    }

    private mutating func skipWhitespace() {
        while next.map(isCSSSelectorWhitespace) == true { index += 1 }
    }

    /// Parses the optional type or universal selector with its namespace prefix (Selectors 4 §3.3).
    private mutating func parseTypeSelector(into part: inout Compound) -> Bool {
        if take("|") {
            part.namespace = .none
            return parseTypeName(into: &part)
        }
        if take("*") {
            if take("|") {
                part.namespace = .any
                return parseTypeName(into: &part)
            }
            part.namespace = namespaces.defaultNamespace.map(NamespaceFilter.exact) ?? .any
            return true
        }
        guard let name = identifier() else { return true }
        if take("|") {
            guard let uri = namespaces.prefixes[name] else { return false }
            part.namespace = .exact(uri)
            return parseTypeName(into: &part)
        }
        part.namespace = namespaces.defaultNamespace.map(NamespaceFilter.exact) ?? .any
        part.type = name.lowercased()
        part.rawType = name
        part.addSpecificity(1)
        return true
    }

    private mutating func parseTypeName(into part: inout Compound) -> Bool {
        if take("*") { return true }
        guard let name = identifier() else { return false }
        part.type = name.lowercased()
        part.rawType = name
        part.addSpecificity(1)
        return true
    }

    mutating func identifier() -> String? {
        let start = index
        guard start < input.count else { return nil }
        if let first = input[start].asciiValue {
            var cursor = start
            if first == 0x2D {  // '-'
                guard start + 1 < input.count else { return nil }
                guard let second = input[start + 1].asciiValue else {
                    return identifierSlow()
                }
                if second == 0x5C {  // '\'
                    return identifierSlow()
                }
                guard second == 0x2D || Self.isASCIIIdentifierStart(second) else { return nil }
                cursor = start + 2
            } else if first == 0x5C {  // '\'
                return identifierSlow()
            } else if Self.isASCIIIdentifierStart(first) {
                cursor = start + 1
            } else {
                return nil
            }
            while cursor < input.count {
                guard let byte = input[cursor].asciiValue else {
                    return identifierSlow(asciiPrefixEnd: cursor)
                }
                if byte == 0x5C {  // '\'
                    return identifierSlow(asciiPrefixEnd: cursor)
                }
                guard Self.isASCIIIdentifierCodePoint(byte) else { break }
                cursor += 1
            }
            let count = cursor - start
            index = cursor
            return asciiString(from: start, count: count)
        }
        return identifierSlow()
    }

    private func asciiString(from start: Int, count: Int) -> String {
        String(unsafeUninitializedCapacity: count) { buffer in
            for offset in 0..<count {
                buffer[offset] = input[start + offset].asciiValue!
            }
            return count
        }
    }

    private mutating func identifierSlow(asciiPrefixEnd: Int? = nil) -> String? {
        var name = ""
        if let asciiPrefixEnd, asciiPrefixEnd > index {
            name = asciiString(from: index, count: asciiPrefixEnd - index)
            index = asciiPrefixEnd
        } else if !startsIdentifier() {
            return nil
        }
        while let c = next {
            if c == "\\" {
                if let escaped = cssEscape(in: input, at: index) {
                    name.append(escaped.character)
                    index = escaped.end
                } else if index + 1 == input.count {
                    // An escape at EOF represents the replacement character.
                    name.append("\u{FFFD}")
                    index += 1
                } else {
                    break
                }
            } else if Self.isIdentifierCodePoint(c) {
                name.append(c)
                index += 1
            } else {
                break
            }
        }
        return name.isEmpty ? nil : name
    }

    @inline(__always)
    static func isASCIIIdentifierStart(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || byte == 0x5F
    }

    @inline(__always)
    static func isASCIIIdentifierCodePoint(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D
            || byte == 0x5F
    }

    private func startsIdentifier() -> Bool {
        guard let first = next else { return false }
        if first == "\\" { return true }
        if first == "-" {
            guard index + 1 < input.count else { return false }
            let following = input[index + 1]
            return following == "-" || isIdentifierStart(following)
        }
        return isIdentifierStart(first)
    }

    private func isIdentifierStart(_ character: Character) -> Bool {
        character == "_" || character == "\\" || character.isLetter || !character.isASCII
    }

    private static func isIdentifierCodePoint(_ character: Character) -> Bool {
        guard character.isASCII else { return true }
        return character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    private mutating func attribute() -> Condition? {
        skipWhitespace()
        // Selectors 4 §3.3: unqualified attribute selectors never inherit the default @namespace.
        let name: String
        if take("|") {
            guard let local = identifier() else { return nil }
            name = local
        } else if take("*") {
            guard take("|"), let local = identifier() else { return nil }
            name = local
        } else {
            guard let first = identifier() else { return nil }
            if next == "|", index + 1 >= input.count || input[index + 1] != "=" {
                index += 1
                guard let uri = namespaces.prefixes[first], let local = identifier() else { return nil }
                switch uri {
                case "http://www.w3.org/XML/1998/namespace": name = "xml:\(local)"
                case "http://www.w3.org/1999/xlink": name = "xlink:\(local)"
                case "http://www.w3.org/2000/xmlns/": name = "xmlns:\(local)"
                default: name = "\(first):\(local)"
                }
            } else {
                name = first
            }
        }
        attributeNames.insert(name.asciiLowercased)
        skipWhitespace()
        if take("]") { return .attribute(name, "", "", caseMode: .default) }
        if next == nil { return .attribute(name, "", "", caseMode: .default) }
        var operation = ""
        if let op = next, "~|^$*".contains(op) {
            operation.append(op)
            index += 1
        }
        guard take("=") else { return nil }
        operation.append("=")
        skipWhitespace()
        var value = ""
        if let quote = next, quote == "'" || quote == "\"" {
            index += 1
            while let char = next, char != quote {
                guard char == "\\" else {
                    value.append(char)
                    index += 1
                    continue
                }
                guard index + 1 < input.count else { return nil }
                if isCSSNewline(input[index + 1]) {
                    // A backslash followed by a newline is a string continuation.
                    index += 2
                    continue
                }
                guard let escaped = cssEscape(in: input, at: index) else { return nil }
                value.append(escaped.character)
                index = escaped.end
            }
            guard take(quote) else { return nil }
        } else {
            guard let text = identifier() else { return nil }
            value = text
        }
        skipWhitespace()
        let caseMode: AttributeCase
        if take("i") || take("I") {
            caseMode = .insensitive
        } else if take("s") || take("S") {
            caseMode = .sensitive
        } else {
            caseMode = .default
        }
        skipWhitespace()
        // CSS Syntax represents an unclosed simple block as a block ending at
        // EOF. The selector grammar only consumes its contents, so this is a
        // valid attribute selector when every inner token was valid.
        guard take("]") || next == nil else { return nil }
        return .attribute(
            name,
            operation,
            caseMode == .insensitive ? value.asciiLowercased : value,
            caseMode: caseMode
        )
    }

    private mutating func argument() -> String? {
        let start = index
        var parens = 1
        var quote: Character?
        while let char = next {
            index += 1
            if char == "\\" {
                if next != nil { index += 1 }
                continue
            }
            if let active = quote {
                if active == char { quote = nil }
                continue
            }
            if char == "\"" || char == "'" { quote = char }
            if char == "(" { parens += 1 }
            if char == ")" { parens -= 1 }
            if parens == 0 { return String(input[start..<(index - 1)]) }
        }
        // As above, an open parenthesis reaches EOF as an unclosed block.
        // Do not accept an unterminated string because that is not a complete
        // component value within the block.
        return quote == nil ? String(input[start..<index]) : nil
    }

    /// Selectors §3.3.3: a comma-separated list of language ranges, each an
    /// identifier (possibly with a `*` wildcard subtag) or a string.
    private func parseLangArgument(_ argument: String) -> [String]? {
        var ranges = [String]()
        for item in CSSComponentScanner.splitTopLevel(argument, separator: ",", keepEmptyLast: true) {
            let text = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = text.first else { return nil }
            if first == "\"" || first == "'" {
                guard text.count >= 2, text.last == first else { return nil }
                let body = text.dropFirst().dropLast()
                guard !body.isEmpty, !body.contains(first), !body.contains("\\") else { return nil }
                ranges.append(body.lowercased())
                continue
            }
            let allowed = text.unicodeScalars.allSatisfy {
                $0.isASCII
                    && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)) || $0 == "-"
                        || $0 == "*")
            }
            guard allowed else { return nil }
            ranges.append(text.lowercased())
        }
        return ranges.isEmpty ? nil : ranges
    }

    private func parseDirArgument(_ argument: String) -> String? {
        parseIdentifierArgument(argument)?.asciiLowercased
    }

    private func parseIdentifierArgument(_ argument: String) -> String? {
        var parser = SelectorParser(input: Array(argument), depth: depth + 1, allowsHas: false)
        parser.skipWhitespace()
        guard let ident = parser.identifier() else { return nil }
        parser.skipWhitespace()
        guard parser.next == nil else { return nil }
        return ident
    }

    /// CSS Shadow Parts §2.1: state and user-action pseudo-classes may follow
    /// `::part(...)`, while tree-structural pseudo-classes are rejected.
    private mutating func parsePartPseudoClass(name: String) -> (Condition, Int)? {
        if take("(") {
            guard let argument = argument() else { return nil }
            switch name {
            case "dir":
                guard let direction = parseDirArgument(argument) else { return nil }
                attributeNames.formUnion(["dir", "type", "value"])
                userActions.insert(.controlValue)
                return (.dir(direction), 100)
            case "state":
                return parseIdentifierArgument(argument).map { (.state($0), 100) }
            case "lang":
                guard !argument.trimmingASCIIWhitespaceSlice().isEmpty else { return nil }
                return (.never, 100)
            case "not", "is", "where":
                let forgiving = !strict && name != "not"
                let list = Selector.list(
                    argument,
                    forgiving: forgiving,
                    depth: depth + 1,
                    allowsHas: false,
                    parents: parents,
                    strict: strict
                )
                guard forgiving || !list.isEmpty else { return nil }
                includeDependencies(of: list)
                let spec = name == "where" ? 0 : (list.lazy.map(\.specificity).max() ?? 0)
                return (.alternatives(list, negated: name == "not"), spec)
            default:
                return nil
            }
        }
        if let action = userActionClasses[name] {
            userActions.formUnion(action)
            return (.action(action), 100)
        }
        guard pseudoClasses.contains(name), !partDisallowedPseudoClasses.contains(name) else { return nil }
        includeState(of: name)
        return (.pseudo(name), 100)
    }

    // The methods below are apart from `parse`, whose stack frame repeats for each nested selector.

    static func parseHighlightName(_ argument: String, depth: Int = 0) -> String? {
        var parser = SelectorParser(input: Array(argument), depth: depth + 1, allowsHas: false)
        parser.skipWhitespace()
        guard let ident = parser.identifier(), PropertySyntax.isCustomIdent(ident) else { return nil }
        parser.skipWhitespace()
        guard parser.next == nil else { return nil }
        return ident
    }

    private mutating func parseHighlightPseudoElement(
        from colon: Int,
        after verbatim: inout Int,
        into part: inout Compound
    ) -> Bool {
        guard depth == 0, slottedCompound == nil, partSelector == nil, take("("),
            let argument = argument(),
            let ident = Self.parseHighlightName(argument, depth: depth)
        else { return false }
        pseudoElement = "highlight(\(ident))"
        part.addSpecificity(1)
        serialized?.append(contentsOf: input[verbatim..<colon])
        serialized?.append("::highlight(\(ident))")
        verbatim = index
        return true
    }

    private mutating func parseShadowPseudoElement(
        _ name: String,
        from colon: Int,
        after verbatim: inout Int,
        into part: inout Compound
    ) -> Bool {
        guard depth == 0, slottedCompound == nil, partSelector == nil, take("("),
            let argument = argument()
        else { return false }
        if name == "slotted" {
            var nested = SelectorParser(
                input: Array(argument),
                depth: depth + 1,
                allowsHas: allowsHas,
                parents: parents,
                serialized: serialized != nil ? "" : nil,
                strict: strict
            )
            let nestedParts = nested.parse(relative: false)
            guard nestedParts.count == 1, nested.pseudoElement == nil,
                nested.slottedCompound == nil, nested.partSelector == nil
            else { return false }
            slottedCompound = nestedParts[0]
            includeDependencies(of: nested)
            attributeNames.insert("slot")
            attributeNames.insert("name")
            part.addSpecificity(addingSpecificity(1, nestedParts[0].specificity))
            if let nestedText = nested.serialized {
                serialized?.append(contentsOf: input[verbatim..<colon])
                serialized?.append("::slotted(\(nestedText))")
                verbatim = index
            }
        } else {
            var argParser = SelectorParser(
                input: Array(argument),
                depth: depth + 1,
                allowsHas: false
            )
            var names: [String] = []
            argParser.skipWhitespace()
            while argParser.next != nil {
                guard let ident = argParser.identifier() else { return false }
                names.append(ident)
                argParser.skipWhitespace()
            }
            guard !names.isEmpty else { return false }
            partSelector = PartSelector(names: names)
            attributeNames.insert("part")
            attributeNames.insert("exportparts")
            part.addSpecificity(1)
        }
        return true
    }

    private mutating func parseHost(_ name: String, _ argument: String, into part: inout Compound) -> Bool {
        var nested = SelectorParser(
            input: Array(argument),
            depth: depth + 1,
            allowsHas: allowsHas,
            parents: parents,
            namespaces: namespaces,
            strict: strict
        )
        let parts = nested.parse(relative: false)
        guard parts.count == 1, nested.pseudoElement == nil,
            nested.slottedCompound == nil, nested.partSelector == nil
        else { return false }
        if name == "host" {
            part.conditions.append(.host(parts[0]))
        } else {
            part.conditions.append(.hostContext(parts[0]))
        }
        includeDependencies(of: nested)
        part.addSpecificity(addingSpecificity(100, parts[0].specificity))
        return true
    }

    /// Selectors 5 §12.4: `:heading(<An+B>#)` matches HTML headings `h1`–`h6` whose level satisfies any An+B item.
    private mutating func parseHeading(_ argument: String, into part: inout Compound) -> String? {
        let items = CSSComponentScanner.splitTopLevel(argument, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var patterns: [AnB] = []
        patterns.reserveCapacity(items.count)
        for item in items {
            guard let pattern = AnB(item) else { return nil }
            patterns.append(pattern)
        }
        part.conditions.append(.heading(patterns))
        return patterns.map(\.serialized).joined(separator: ", ")
    }

    /// Adds the condition and returns the serialized argument.
    private mutating func parseNth(_ name: String, _ argument: String, into part: inout Compound) -> String? {
        let sameType = name.hasSuffix("type")
        let reversed = name.contains("last")
        let split = sameType ? nil : Self.splitAtOf(argument)
        guard let pattern = AnB(split?.pattern ?? argument) else { return nil }
        guard let source = split?.selectors else {
            part.conditions.append(.nth(pattern, reversed: reversed, sameType: sameType))
            return pattern.serialized
        }
        let list = Selector.list(
            source,
            depth: depth + 1,
            allowsHas: allowsHas,
            parents: parents,
            strict: strict
        )
        guard !list.isEmpty else { return nil }
        includeDependencies(of: list)
        part.conditions.append(.nthOf(pattern, reversed: reversed, SiblingFilter(list)))
        part.addSpecificity(list.lazy.map(\.specificity).max() ?? 0)
        guard serialized != nil else { return "" }
        let text = ElementSelector.serializedList(
            source,
            parents: parents,
            depth: depth + 1,
            allowsHas: allowsHas
        )
        return text.map { "\(pattern.serialized) of \($0)" }
    }

    /// Compatibility §4.3. The class-like specificity does not depend on the argument.
    private mutating func parseWebkitAny(_ argument: String, into part: inout Compound) -> Bool {
        let list = Selector.list(
            argument,
            depth: depth + 1,
            allowsHas: allowsHas,
            parents: parents,
            strict: strict
        )
        guard !list.isEmpty, list.allSatisfy({ $0.components.count == 1 }) else { return false }
        includeDependencies(of: list)
        part.conditions.append(.alternatives(list, negated: false))
        part.addSpecificity(100)
        return true
    }

    /// Selectors §3.6.4: an unknown `::-webkit-` name is valid, except as a function or in a list
    /// that takes no pseudo-elements.
    private mutating func parseUnsupportedPseudoElement(
        _ name: String,
        from colon: Int,
        after verbatim: Int
    ) -> Bool {
        guard depth == 0, slottedCompound == nil, next != "(" else { return false }
        isUnsupported = true
        pseudoElement = name
        serialized?.append(contentsOf: input[verbatim..<colon])
        serialized?.append(contentsOf: String(input[colon..<index]).lowercased())
        let states = index
        guard parsePseudoElementState(of: name) else { return false }
        serialized?.append(contentsOf: input[states..<index])
        return true
    }

    private mutating func includeState(of pseudoClass: String) {
        userActions.formUnion(elementStates[pseudoClass] ?? [])
        if pseudoClass == "muted" { attributeNames.insert("muted") }
        if ["scope", "link", "visited"].contains(pseudoClass) { isContextual = true }
    }

    /// Splits `An+B of S`. The An+B part has no word `of`, so the first one starts the selectors.
    private static func splitAtOf(_ argument: String) -> (pattern: String, selectors: String)? {
        let text = Array(argument)
        for index in text.indices.dropFirst().dropLast() where isCSSSelectorWhitespace(text[index - 1]) {
            guard text[index].lowercased() == "o", text[index + 1].lowercased() == "f" else { continue }
            let rest = text[(index + 2)...]
            if let following = rest.first, following == "\\" || isIdentifierCodePoint(following) { continue }
            return (String(text[..<index]), String(rest))
        }
        return nil
    }

    /// The states that may follow a `::-webkit-` pseudo-element. None of its parts tracks them, so
    /// such a selector stays valid without a match.
    private mutating func parsePseudoElementState(of pseudoElement: String) -> Bool {
        guard NativeStackLimit().hasSpace else { return false }
        while take(":") {
            guard let name = identifier()?.asciiLowercased else { return false }
            if name == "not", take("(") {
                guard let argument = argument() else { return false }
                for state in Selector.components(of: argument) {
                    var nested = SelectorParser(input: Array(state), depth: depth + 1, allowsHas: false)
                    guard nested.next == ":", nested.parsePseudoElementState(of: pseudoElement),
                        nested.next == nil
                    else { return false }
                }
            } else if pseudoElement.hasPrefix("-webkit-scrollbar") {
                guard scrollbarStates.contains(name) else { return false }
            } else {
                guard userActionClasses[name] != nil else { return false }
            }
            isUnsupported = true
        }
        return true
    }
}

/// Compatibility §4.4 and the names that pages still use next to their standard forms.
private let pseudoElementAliases = [
    "-webkit-file-upload-button": "file-selector-button",
    "-webkit-input-placeholder": "placeholder",
]

private let pseudoClassAliases = [
    "-webkit-any-link": "any-link",
    "-webkit-autofill": "autofill",
    "-webkit-full-screen": "fullscreen",
]

private let scrollbarStates: Set<String> = [
    "active", "corner-present", "decrement", "disabled", "double-button", "enabled", "end",
    "horizontal", "hover", "increment", "no-button", "single-button", "start", "vertical",
    "window-inactive",
]

private let xmlLangAttribute = QualifiedName("lang", namespace: QualifiedName.xml, prefix: "xml")

/// HTML §3.2.6.2: the language is that of the nearest inclusive ancestor in the
/// flat tree with an XML-namespace `xml:lang` attribute or (on HTML elements) `lang`.
package func contentLanguage(of node: Node) -> String? {
    var current: Node? = node
    while let element = current, element.isElement {
        if let value = element.attributeList[xmlLangAttribute] {
            return value.lowercased()
        }
        if element.namespace == .html, let value = element.attributeList["lang"] {
            return value.lowercased()
        }
        current = element.flatTreeParent ?? element.parent
    }
    return nil
}

/// RFC 4647 §3.3.2 extended filtering; both arguments are lowercased.
private func languageRange(_ range: String, matches language: String) -> Bool {
    guard !range.isEmpty, !language.isEmpty else { return false }
    let wanted = range.split(separator: "-", omittingEmptySubsequences: false)
    let actual = language.split(separator: "-", omittingEmptySubsequences: false)
    guard wanted[0] == "*" || wanted[0] == actual[0] else { return false }
    var index = 1
    for subtag in wanted.dropFirst() {
        if subtag == "*" { continue }
        while true {
            guard index < actual.count else { return false }
            if actual[index] == subtag {
                index += 1
                break
            }
            if actual[index].count == 1 { return false }
            index += 1
        }
    }
    return true
}

/// HTML Living Standard §3.2.6.5: directionality is determined by the nearest
/// ancestor (crossing shadow boundaries via the flat tree) with an explicit
/// `dir="ltr"` / `"rtl"` / `"auto"`, defaulting to `"ltr"` at the document root.
private func htmlDirectionality(of node: Node) -> String {
    var current: Node? = node
    while let element = current, element.isElement {
        if let raw = element.attributeList["dir"]?.asciiLowercased {
            if raw == "ltr" || raw == "rtl" { return raw }
            if raw == "auto" { return autoDirectionality(of: element) }
        } else if element.namespace == .html {
            if element.tag == "bdi" { return autoDirectionality(of: element) }
            if element.tag == "input", element.attributeList["type"]?.asciiLowercased == "tel" {
                return "ltr"
            }
        }
        let next = element.flatTreeParent ?? element.parent
        guard let next, next.tag != "#document" else { break }
        current = next
    }
    return "ltr"
}

private func autoDirectionality(of root: Node) -> String {
    if isAutoDirectionalityControl(root) {
        return firstStrongBidiDirection(in: root.controlValue) ?? "ltr"
    }
    var stack = Array(root.children.reversed())
    while let node = stack.popLast() {
        if node.isText {
            for scalar in node.data.unicodeScalars {
                if let direction = strongBidiDirection(scalar) { return direction }
            }
        } else if node.isElement {
            if node.namespace == .html,
                ["bdi", "script", "style", "textarea"].contains(node.tag)
            {
                continue
            }
            if let dir = node.attributeList["dir"]?.asciiLowercased,
                dir == "ltr" || dir == "rtl" || dir == "auto"
            {
                continue
            }
            for child in node.children.reversed() { stack.append(child) }
        }
    }
    return "ltr"
}

private func isAutoDirectionalityControl(_ node: Node) -> Bool {
    guard node.namespace == .html else { return false }
    if node.tag == "textarea" { return true }
    guard node.tag == "input" else { return false }
    return ["text", "search", "tel", "url", "email"].contains(node.inputType)
}

private func firstStrongBidiDirection(in text: String) -> String? {
    var isolateDepth = 0
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x2066, 0x2067, 0x2068:  // LRI, RLI, FSI
            isolateDepth += 1
        case 0x2069:  // PDI
            if isolateDepth > 0 { isolateDepth -= 1 }
        default:
            if isolateDepth == 0, let direction = strongBidiDirection(scalar) {
                return direction
            }
        }
    }
    return nil
}

private func strongBidiDirection(_ scalar: Unicode.Scalar) -> String? {
    let v = scalar.value
    switch v {
    case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x200F, 0x061C, 0x10800...0x10FFF,
        0x1E800...0x1EFFF:
        return "rtl"
    case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x02B8, 0x0370...0x058F, 0x0900...0x1FFF,
        0x200E, 0x2C00...0x2DFF, 0x3040...0x30FF, 0x3400...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF:
        return "ltr"
    default:
        return nil
    }
}

private let partDisallowedPseudoClasses: Set<String> = [
    "empty", "first-child", "first-of-type", "last-child", "last-of-type",
    "only-child", "only-of-type", "root", "scope",
]

private let userActionClasses: [String: UserActionState] = [
    "hover": .hover, "active": .active, "focus": .focus,
    "focus-within": .focusWithin, "focus-visible": .focusVisible,
]

/// Selectors 5 §12.4: HTML heading levels 1–6 (`h1` through `h6` in the HTML namespace).
private func htmlHeadingLevel(of node: Node) -> Int64? {
    guard node.namespace == .html else { return nil }
    switch node.tag {
    case "h1": return 1
    case "h2": return 2
    case "h3": return 3
    case "h4": return 4
    case "h5": return 5
    case "h6": return 6
    default: return nil
    }
}

/// The states whose change can alter the match without a change to the tree.
private let elementStates: [String: UserActionState] = [
    "buffering": .mediaState, "invalid": .controlValue, "muted": .mediaState,
    "open": .pickerOpen, "paused": .mediaState, "placeholder-shown": .controlValue,
    "playing": .mediaState, "seeking": .mediaState, "stalled": .mediaState,
    "target": .target, "target-within": .target, "user-invalid": [.controlValue, .interacted],
    "user-valid": [.controlValue, .interacted], "valid": .controlValue,
    "volume-locked": .mediaState,
]

private let pseudoClasses: Set<String> = [
    "any-link", "autofill", "blank", "buffering", "checked", "default", "defined",
    "disabled", "empty", "enabled", "first-child", "first-of-type",
    "fullscreen", "heading", "in-range", "indeterminate", "invalid", "last-child",
    "last-of-type", "link", "local-link", "modal", "muted", "only-child", "only-of-type", "open",
    "optional", "out-of-range", "paused", "picture-in-picture", "placeholder-shown", "playing",
    "popover-open", "read-only", "read-write", "required", "root", "scope", "seeking", "stalled",
    "target", "target-within", "user-invalid", "user-valid", "valid", "visited", "volume-locked",
]

private let legacyPseudoElements: Set<String> = ["before", "after", "first-line", "first-letter"]

private let pseudoElements: Set<String> = [
    "-webkit-details-marker", "-webkit-meter-bar", "-webkit-meter-even-less-good-value",
    "-webkit-meter-optimum-value", "-webkit-meter-suboptimum-value",
    "-webkit-progress-bar", "-webkit-progress-value",
    "-webkit-scrollbar", "-webkit-scrollbar-thumb", "-webkit-scrollbar-track",
    "-webkit-slider-runnable-track", "-webkit-slider-thumb",
    "after", "backdrop", "before", "cue", "cue-region", "details-content", "file-selector-button",
    "first-letter", "first-line", "marker", "placeholder", "selection",
]
