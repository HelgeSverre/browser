import DOM
import Foundation

struct RuleBuckets: Sendable {
    var universal: [SelectorRule] = []
    var byID: [String: [SelectorRule]] = [:]
    var byClass: [String: [SelectorRule]] = [:]
    var byTag: [String: [SelectorRule]] = [:]

    var isEmpty: Bool {
        universal.isEmpty && byID.isEmpty && byClass.isEmpty && byTag.isEmpty
    }

    mutating func append(_ rule: SelectorRule) {
        switch rule.selector.bucketKey {
        case .universal: universal.append(rule)
        case .id(let id): byID[id, default: []].append(rule)
        case .class(let name): byClass[name, default: []].append(rule)
        case .tag(let tag): byTag[tag, default: []].append(rule)
        }
    }

    func forEachRule(_ visit: (SelectorRule) -> Void) {
        for rule in universal { visit(rule) }
        for rules in byID.values { for rule in rules { visit(rule) } }
        for rules in byClass.values { for rule in rules { visit(rule) } }
        for rules in byTag.values { for rule in rules { visit(rule) } }
    }

    func containsRule(where predicate: (SelectorRule) -> Bool) -> Bool {
        if universal.contains(where: predicate) { return true }
        if byID.values.contains(where: { $0.contains(where: predicate) }) { return true }
        if byClass.values.contains(where: { $0.contains(where: predicate) }) { return true }
        if byTag.values.contains(where: { $0.contains(where: predicate) }) { return true }
        return false
    }

    func containsCandidate(for node: Node, where predicate: (SelectorRule) -> Bool) -> Bool {
        if universal.contains(where: predicate) { return true }
        if !byID.isEmpty, let id = node.attributeList["id"], !id.isEmpty,
            let rules = byID[id.asciiLowercased], rules.contains(where: predicate)
        {
            return true
        }
        if !byClass.isEmpty, let classAttr = node.attributeList["class"], !classAttr.isEmpty {
            var found = false
            forEachSelectorToken(classAttr) { token in
                guard !found, let rules = byClass[String(token).asciiLowercased] else { return }
                if rules.contains(where: predicate) { found = true }
            }
            if found { return true }
        }
        if !byTag.isEmpty, let rules = byTag[node.tag.asciiLowercased], rules.contains(where: predicate) {
            return true
        }
        return false
    }

    @discardableResult
    mutating func removeAll(styleRule: Int) -> Int {
        var removed = 0
        func prune(_ list: inout [SelectorRule]) {
            let before = list.count
            list.removeAll { $0.styleRule == styleRule }
            removed += before - list.count
        }
        prune(&universal)
        for key in Array(byID.keys) {
            var list = byID[key]!
            prune(&list)
            byID[key] = list.isEmpty ? nil : list
        }
        for key in Array(byClass.keys) {
            var list = byClass[key]!
            prune(&list)
            byClass[key] = list.isEmpty ? nil : list
        }
        for key in Array(byTag.keys) {
            var list = byTag[key]!
            prune(&list)
            byTag[key] = list.isEmpty ? nil : list
        }
        return removed
    }

    func forEachCandidate(for node: Node, _ visit: (SelectorRule) -> Void) {
        for rule in universal { visit(rule) }
        if !byID.isEmpty, let id = node.attributeList["id"], !id.isEmpty,
            let rules = byID[id.asciiLowercased]
        {
            for rule in rules { visit(rule) }
        }
        if !byClass.isEmpty, let classAttr = node.attributeList["class"], !classAttr.isEmpty {
            forEachSelectorToken(classAttr) { token in
                if let rules = byClass[String(token).asciiLowercased] {
                    for rule in rules { visit(rule) }
                }
            }
        }
        if !byTag.isEmpty, let rules = byTag[node.tag.asciiLowercased] {
            for rule in rules { visit(rule) }
        }
    }
}

enum CSSWideKeyword: UInt8, Sendable {
    case inherit
    case initial
    case unset
    case revert
    case revertLayer
    case revertRule

    /// Whether the value comes from a lower declaration in the cascade.
    var rollsBack: Bool {
        switch self {
        case .revert, .revertLayer, .revertRule: true
        case .inherit, .initial, .unset: false
        }
    }

    init?(_ value: Substring) {
        let bytes = value.utf8
        let count = bytes.count
        guard count >= 5 && count <= 12 else { return nil }
        switch count {
        case 5:
            if isASCIIEqualIgnoringCase(bytes, "unset") {
                self = .unset
                return
            }
        case 6:
            if isASCIIEqualIgnoringCase(bytes, "revert") {
                self = .revert
                return
            }
        case 7:
            if isASCIIEqualIgnoringCase(bytes, "inherit") {
                self = .inherit
                return
            }
            if isASCIIEqualIgnoringCase(bytes, "initial") {
                self = .initial
                return
            }
        case 11:
            if isASCIIEqualIgnoringCase(bytes, "revert-rule") {
                self = .revertRule
                return
            }
        case 12:
            if isASCIIEqualIgnoringCase(bytes, "revert-layer") {
                self = .revertLayer
                return
            }
        default:
            break
        }
        return nil
    }

    init?(_ value: String) {
        self.init(value[...])
    }

    /// CSS Values 5, Appendix A. A keyword that is all a substitution leaves acts as if it were declared.
    init?(substituted value: String) {
        let text: Substring
        if value.utf8.contains(0x2F /* / */) {
            text = CSSComponentScanner.strippingComments(value[...]).trimmingASCIIWhitespaceSlice()
        } else {
            text = value.trimmingASCIIWhitespaceSlice()
        }
        self.init(text)
    }
}

struct Declaration: Sendable {
    let name: String
    let value: String
    let important: Bool
    let styleSlot: StylePropertySlot
    let parsedValue: ParsedStyleValue?
    var pendingShorthand: String?
    /// Whether a declaration of the left side names the inline start.
    var isInlineStart = false
    let hasSubstitution: Bool
    private(set) var wideKeyword: CSSWideKeyword?
    /// Whether `CSSElementContext` has to compute the value.
    var needsElement = false

    /// The same declaration for a value that is the initial one. Computed styles do not store it.
    var resettingToInitial: Declaration {
        var result = self
        result.wideKeyword = .initial
        return result
    }

    init(name: String, value: String, important: Bool, pendingShorthand: String? = nil) {
        self.name = name
        self.value = value
        self.important = important
        let slot = StylePropertySlot.classify(name)
        self.styleSlot = slot
        self.pendingShorthand = pendingShorthand
        let wide = CSSWideKeyword(value)
        self.wideKeyword = wide
        let hasSub = wide == nil && containsSubstitutionFunction(value)
        self.hasSubstitution = hasSub
        self.parsedValue =
            (wide == nil && !hasSub) ? ParsedStyleValue.parse(slot: slot, value: value) : nil
    }
}

/// In normal order the unlayered declarations in each scope follow its
/// children. Reversing this comparison also reverses nested important layers.
struct Layer: Comparable, Sendable {
    static let unlayered = Layer(path: [])
    let path: [Int]

    static func < (lhs: Layer, rhs: Layer) -> Bool {
        for (left, right) in zip(lhs.path, rhs.path) where left != right {
            return left < right
        }
        return lhs.path.count > rhs.path.count
    }
}

struct LayerRegistry {
    struct Entry: Hashable, Sendable {
        let parent: Int?
        let name: String
    }

    struct Declaration: Sendable {
        let id: Int
        let media: MediaQuery?
    }

    private var named: [Entry: Int] = [:]
    private(set) var entries: [Entry] = []
    private(set) var declarations: [Declaration] = []
    private var unconditional: Set<Int> = []

    mutating func register(
        _ name: String,
        parent: Int?,
        media: MediaQuery? = nil,
        record shouldRecord: Bool = true
    ) -> Int {
        let entry = Entry(parent: parent, name: name)
        let id: Int
        if let existing = named[entry] {
            id = existing
        } else {
            id = entries.count
            entries.append(entry)
            if !name.isEmpty { named[entry] = id }
        }
        if shouldRecord { record(id, media: media) }
        return id
    }

    mutating func record(_ id: Int, media: MediaQuery?) {
        if unconditional.contains(id) { return }
        if media == nil { unconditional.insert(id) }
        declarations.append(Declaration(id: id, media: media))
    }

    static func validName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && !$0.contains(where: { $0.isWhitespace || $0 == "," }) }
    }

    mutating func resolve(_ name: String, in parent: Layer, media: MediaQuery? = nil) -> Layer? {
        var path = parent.path
        if name.isEmpty {
            path.append(register(name, parent: path.last, media: media))
        } else {
            guard Self.validName(name) else { return nil }
            for part in name.split(separator: ".") {
                path.append(register(String(part), parent: path.last, media: media))
            }
        }
        return Layer(path: path)
    }

    /// Computes active layer ranks for the given viewport per CSS Cascade 5 §6.4.3.
    /// Layer declarations inside non-matching `@media` do not establish order.
    /// Returns `[]` when no conditional layer declarations exist.
    static func activeRanks(
        _ declarations: [Declaration],
        entryCount: Int,
        at width: Double,
        height: Double?
    ) -> [Int] {
        guard declarations.contains(where: { $0.media != nil }), entryCount > 0 else { return [] }
        var ranks = [Int](repeating: -1, count: entryCount)
        var nextRank = 0
        for decl in declarations where decl.id < entryCount && ranks[decl.id] < 0 {
            if decl.media?.matches(width, height: height) != false {
                ranks[decl.id] = nextRank
                nextRank += 1
            }
        }
        for id in 0..<entryCount where ranks[id] < 0 {
            ranks[id] = nextRank
            nextRank += 1
        }
        return ranks
    }
}

struct ScopeCondition: Sendable {
    /// `nil` represents a prelude-less `@scope` whose root is `<style>`'s parent element (or document root).
    let start: [Selector]?
    let end: [Selector]?
    let implicitRoot: ObjectIdentifier?
}

struct Rule: Sendable {
    let selectors: [Selector]
    let declarations: [Declaration]
    var layer: Layer
    var media: MediaQuery?
    let containers: [ContainerQuery]
    var scopes: [ScopeCondition] = []
    let origin: Origin
    var isStartingStyle: Bool = false
    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
}

struct RegisteredPropertyRule: Sendable {
    let name: String
    let registration: PropertyRegistration
    var media: MediaQuery?

    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
}

struct ParsedStyleSheet: Sendable {
    var styleRules: [CSSRule] = []
    var rules: [Rule] = []
    var registrations: [RegisteredPropertyRule] = []
    var keyframes: [KeyframesRule] = []
    var fontFaces: [FontFaceRule] = []
    var fontFeatureValues: [FontFeatureValuesRule] = []
    var counterStyles: [CounterStyleRule] = []
    var positionTries: [PositionTryRule] = []

    static func += (lhs: inout ParsedStyleSheet, rhs: ParsedStyleSheet) {
        lhs.rules += rhs.rules
        lhs.registrations += rhs.registrations
        lhs.keyframes += rhs.keyframes
        lhs.fontFaces += rhs.fontFaces
        lhs.fontFeatureValues += rhs.fontFeatureValues
        lhs.counterStyles += rhs.counterStyles
        lhs.positionTries += rhs.positionTries
    }
}

package struct ParsedAuthorStyleSheet: Sendable {
    let parsed: ParsedStyleSheet
    let layers: [LayerRegistry.Entry]
    let layerDeclarations: [LayerRegistry.Declaration]
    package let usesDisplayMode: Bool

    /// Bind resource references when attaching a sheet, without changing CSSOM text.
    /// The index identifies the imported sheet that declares the font.
    package func resolvingFontSources(_ resolve: (_ source: String, _ importedSheet: Int?) -> String) -> Self
    {
        guard !parsed.fontFaces.isEmpty else { return self }
        var result = parsed
        for index in result.fontFaces.indices {
            let face = parsed.fontFaces[index]
            result.fontFaces[index].sources = face.sources.map { source in
                guard case .url(let url) = source else { return source }
                return .url(resolve(url, face.importedSheet))
            }
        }
        return Self(
            parsed: result,
            layers: layers,
            layerDeclarations: layerDeclarations,
            usesDisplayMode: usesDisplayMode
        )
    }

    /// Layer IDs are local to this parse. Replay declarations in source order, including
    /// empty statements, so named layers reopen and anonymous layers get distinct IDs.
    /// An import nests all of them, and its unlayered rules, in the layer it names.
    func resolved(
        in registry: inout LayerRegistry,
        under parent: Layer = .unlayered,
        media: MediaQuery? = nil
    ) -> ParsedStyleSheet {
        guard !layers.isEmpty || !layerDeclarations.isEmpty || parent != .unlayered else { return parsed }
        var ids: [Int] = []
        ids.reserveCapacity(layers.count)
        for layer in layers {
            let outer = layer.parent.map { ids[$0] } ?? parent.path.last
            ids.append(registry.register(layer.name, parent: outer, record: false))
        }
        for decl in layerDeclarations {
            registry.record(ids[decl.id], media: MediaQuery.combining(media, decl.media))
        }
        guard parent != .unlayered || !ids.elementsEqual(layers.indices) else { return parsed }

        func nested(_ layer: Layer) -> Layer { Layer(path: parent.path + layer.path.map { ids[$0] }) }
        var result = parsed
        for i in result.rules.indices { result.rules[i].layer = nested(result.rules[i].layer) }
        for i in result.keyframes.indices { result.keyframes[i].layer = nested(result.keyframes[i].layer) }
        return result
    }

    /// Applies the layer and media conditions of an import. The index identifies the sheet.
    func imported(
        as index: Int,
        into layer: Layer,
        media: MediaQuery?,
        layers registry: inout LayerRegistry
    ) -> ParsedStyleSheet {
        var result = resolved(in: &registry, under: layer, media: media)
        for i in result.fontFaces.indices { result.fontFaces[i].importedSheet = index }
        guard let media else { return result }
        func condition(_ inner: MediaQuery?) -> MediaQuery? { MediaQuery.combining(media, inner) }
        for i in result.rules.indices { result.rules[i].media = condition(result.rules[i].media) }
        for i in result.registrations.indices {
            result.registrations[i].media = condition(result.registrations[i].media)
        }
        for i in result.keyframes.indices { result.keyframes[i].media = condition(result.keyframes[i].media) }
        for i in result.fontFaces.indices { result.fontFaces[i].media = condition(result.fontFaces[i].media) }
        for i in result.fontFeatureValues.indices {
            result.fontFeatureValues[i].media = condition(result.fontFeatureValues[i].media)
        }
        for i in result.counterStyles.indices {
            result.counterStyles[i].media = condition(result.counterStyles[i].media)
        }
        for i in result.positionTries.indices {
            result.positionTries[i].media = condition(result.positionTries[i].media)
        }
        return result
    }
}

struct SelectorRule: Sendable {
    let selector: Selector
    var declarations: [Declaration]
    var attributeValues: [Int: GeneratedContent.AttributeValue] = [:]
    let layer: Layer
    let media: MediaQuery?
    let containers: [ContainerQuery]
    var scopes: [ScopeCondition] = []
    let origin: Origin
    let sourceOrder: Int
    /// The rule in the indexed sheet that this selector belongs to.
    let styleRule: Int
    /// Hop distance from matched element to innermost `@scope` root; `Int.max` when unscoped.
    var scopeProximity: Int = .max
    var isStartingStyle: Bool = false
    /// Whether the rule declares `content` or `all` (which can generate a pseudo-element box).
    let setsContent: Bool
    func mediaMatches(_ width: Double, height: Double? = nil) -> Bool {
        media?.matches(width, height: height) ?? true
    }
    func containerMatches(_ snapshots: [ContainerSnapshot], rootFontSize: Double, viewport: CGSize) -> Bool {
        if containers.isEmpty { return true }
        guard !snapshots.isEmpty else { return false }
        return containers.allSatisfy {
            $0.matches(in: snapshots, rootFontSize: rootFontSize, viewport: viewport)
        }
    }
}

enum Origin: Int, Sendable { case userAgent, user, presentation, author }
