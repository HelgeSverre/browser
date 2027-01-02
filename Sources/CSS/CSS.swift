import CoreGraphics
import DOM
import Foundation
import Platform
import Synchronization

/// A deliberately small, deterministic CSS cascade for the browser's first rendering milestone.
/// Values are preserved as CSS text because parsing every CSS value belongs to the layout and paint layers.
public struct StyleSheet: Sendable {
    // Bounded cache for static user-agent sheets; prevents unbounded growth if callers pass dynamic UA text.
    private static let userAgentCache = Mutex<[String: ParsedStyleSheet]>([:])

    private struct KnownPseudoElements: OptionSet {
        let rawValue: UInt8
        static let firstLetter = KnownPseudoElements(rawValue: 1 << 0)
        static let firstLine = KnownPseudoElements(rawValue: 1 << 1)
        static let selection = KnownPseudoElements(rawValue: 1 << 2)
        static let before = KnownPseudoElements(rawValue: 1 << 3)
        static let after = KnownPseudoElements(rawValue: 1 << 4)
        static let marker = KnownPseudoElements(rawValue: 1 << 5)
        static let placeholder = KnownPseudoElements(rawValue: 1 << 6)
        static let backdrop = KnownPseudoElements(rawValue: 1 << 7)

        init(rawValue: UInt8) { self.rawValue = rawValue }

        static func bit(for name: String) -> KnownPseudoElements? {
            switch name {
            case "first-letter": return .firstLetter
            case "first-line": return .firstLine
            case "selection": return .selection
            case "before": return .before
            case "after": return .after
            case "marker": return .marker
            case "placeholder": return .placeholder
            case "backdrop": return .backdrop
            default: return nil
            }
        }

        static func mask(for names: Set<String>) -> KnownPseudoElements {
            var mask: KnownPseudoElements = []
            for name in names {
                if let bit = bit(for: name) { mask.insert(bit) }
            }
            return mask
        }
    }

    /// Reference-counted CoW storage so copying `StyleSheet` is a single retain/release.
    /// Every mutation must call `ensureUniqueStorage()` first to preserve value and `Sendable` safety.
    private final class Storage: @unchecked Sendable {
        var rules: RuleBuckets
        var pseudoElementRules: [String: RuleBuckets]
        var pseudoElementContentRules: [String: RuleBuckets]
        var slottedRules: RuleBuckets
        var slottedPseudoElementRules: [String: RuleBuckets]
        var slottedPseudoElementContentRules: [String: RuleBuckets]
        var partRulesByName: [String: [SelectorRule]]
        var partPseudoElementRules: [String: [String: [SelectorRule]]]
        var partPseudoElementContentRules: [String: [String: [SelectorRule]]]
        var startingStyleRules: RuleBuckets
        var startingStylePseudoElementRules: [String: RuleBuckets]
        var startingStyleSlottedRules: RuleBuckets
        var startingStyleSlottedPseudoElementRules: [String: RuleBuckets]
        var startingStylePartRulesByName: [String: [SelectorRule]]
        var startingStylePartPseudoElementRules: [String: [String: [SelectorRule]]]
        var pseudoElementsWithContent: Set<String>
        var ownPseudoElements: Set<String>
        var allPseudoElements: Set<String>
        var knownPseudoElements: KnownPseudoElements
        var nextSourceOrder: Int
        var nextStyleRule: Int
        var hasContainerQueries: Bool
        var hasStartingStyle: Bool
        var hasTreeCountingFunctions: Bool
        let fontFaces: [FontFaceRule]
        let fontFeatureValuesRules: [FontFeatureValuesRule]
        var fontFeatureValues: CSSFontFeatureValues
        let counterStyleRules: [CounterStyleRule]
        var counterStyles: [String: CounterStyle]
        let positionTryRuleList: [PositionTryRule]
        var positionTryRules: [String: PositionTryRule]
        var layerDeclarations: [LayerRegistry.Declaration]
        var layerCount: Int
        var layerRanks: [Int]
        let registrationRules: [RegisteredPropertyRule]
        var scriptRegistrations: [String: PropertyRegistration]
        let keyframeRules: [KeyframesRule]
        var keyframes: [String: KeyframesRule]
        var registeredProperties: [String: PropertyRegistration]
        var userActions: UserActionState
        var viewportWidth: Double
        var viewportHeight: Double?
        var prefersDark: Bool
        var shadowSheets: [ObjectIdentifier: StyleSheet]
        let userStyles: UserStyles?
        let substitutionCache: SubstitutionCache

        init(
            rules: RuleBuckets,
            pseudoElementRules: [String: RuleBuckets],
            pseudoElementContentRules: [String: RuleBuckets],
            slottedRules: RuleBuckets,
            slottedPseudoElementRules: [String: RuleBuckets],
            slottedPseudoElementContentRules: [String: RuleBuckets],
            partRulesByName: [String: [SelectorRule]],
            partPseudoElementRules: [String: [String: [SelectorRule]]],
            partPseudoElementContentRules: [String: [String: [SelectorRule]]],
            startingStyleRules: RuleBuckets,
            startingStylePseudoElementRules: [String: RuleBuckets],
            startingStyleSlottedRules: RuleBuckets,
            startingStyleSlottedPseudoElementRules: [String: RuleBuckets],
            startingStylePartRulesByName: [String: [SelectorRule]],
            startingStylePartPseudoElementRules: [String: [String: [SelectorRule]]],
            pseudoElementsWithContent: Set<String>,
            ownPseudoElements: Set<String>,
            allPseudoElements: Set<String>,
            knownPseudoElements: KnownPseudoElements,
            nextSourceOrder: Int,
            nextStyleRule: Int,
            hasContainerQueries: Bool,
            hasStartingStyle: Bool,
            hasTreeCountingFunctions: Bool,
            fontFaces: [FontFaceRule],
            fontFeatureValuesRules: [FontFeatureValuesRule],
            fontFeatureValues: CSSFontFeatureValues,
            counterStyleRules: [CounterStyleRule],
            counterStyles: [String: CounterStyle],
            positionTryRuleList: [PositionTryRule],
            positionTryRules: [String: PositionTryRule],
            layerDeclarations: [LayerRegistry.Declaration],
            layerCount: Int,
            layerRanks: [Int],
            registrationRules: [RegisteredPropertyRule],
            scriptRegistrations: [String: PropertyRegistration],
            keyframeRules: [KeyframesRule],
            keyframes: [String: KeyframesRule],
            registeredProperties: [String: PropertyRegistration],
            userActions: UserActionState,
            viewportWidth: Double,
            viewportHeight: Double?,
            prefersDark: Bool,
            shadowSheets: [ObjectIdentifier: StyleSheet],
            userStyles: UserStyles?,
            substitutionCache: SubstitutionCache = SubstitutionCache()
        ) {
            self.rules = rules
            self.pseudoElementRules = pseudoElementRules
            self.pseudoElementContentRules = pseudoElementContentRules
            self.slottedRules = slottedRules
            self.slottedPseudoElementRules = slottedPseudoElementRules
            self.slottedPseudoElementContentRules = slottedPseudoElementContentRules
            self.partRulesByName = partRulesByName
            self.partPseudoElementRules = partPseudoElementRules
            self.partPseudoElementContentRules = partPseudoElementContentRules
            self.startingStyleRules = startingStyleRules
            self.startingStylePseudoElementRules = startingStylePseudoElementRules
            self.startingStyleSlottedRules = startingStyleSlottedRules
            self.startingStyleSlottedPseudoElementRules = startingStyleSlottedPseudoElementRules
            self.startingStylePartRulesByName = startingStylePartRulesByName
            self.startingStylePartPseudoElementRules = startingStylePartPseudoElementRules
            self.pseudoElementsWithContent = pseudoElementsWithContent
            self.ownPseudoElements = ownPseudoElements
            self.allPseudoElements = allPseudoElements
            self.knownPseudoElements = knownPseudoElements
            self.nextSourceOrder = nextSourceOrder
            self.nextStyleRule = nextStyleRule
            self.hasContainerQueries = hasContainerQueries
            self.hasStartingStyle = hasStartingStyle
            self.hasTreeCountingFunctions = hasTreeCountingFunctions
            self.fontFaces = fontFaces
            self.fontFeatureValuesRules = fontFeatureValuesRules
            self.fontFeatureValues = fontFeatureValues
            self.counterStyleRules = counterStyleRules
            self.counterStyles = counterStyles
            self.positionTryRuleList = positionTryRuleList
            self.positionTryRules = positionTryRules
            self.layerDeclarations = layerDeclarations
            self.layerCount = layerCount
            self.layerRanks = layerRanks
            self.registrationRules = registrationRules
            self.scriptRegistrations = scriptRegistrations
            self.keyframeRules = keyframeRules
            self.keyframes = keyframes
            self.registeredProperties = registeredProperties
            self.userActions = userActions
            self.viewportWidth = viewportWidth
            self.viewportHeight = viewportHeight
            self.prefersDark = prefersDark
            self.shadowSheets = shadowSheets
            self.userStyles = userStyles
            self.substitutionCache = substitutionCache
        }

        func copy() -> Storage {
            Storage(
                rules: rules,
                pseudoElementRules: pseudoElementRules,
                pseudoElementContentRules: pseudoElementContentRules,
                slottedRules: slottedRules,
                slottedPseudoElementRules: slottedPseudoElementRules,
                slottedPseudoElementContentRules: slottedPseudoElementContentRules,
                partRulesByName: partRulesByName,
                partPseudoElementRules: partPseudoElementRules,
                partPseudoElementContentRules: partPseudoElementContentRules,
                startingStyleRules: startingStyleRules,
                startingStylePseudoElementRules: startingStylePseudoElementRules,
                startingStyleSlottedRules: startingStyleSlottedRules,
                startingStyleSlottedPseudoElementRules: startingStyleSlottedPseudoElementRules,
                startingStylePartRulesByName: startingStylePartRulesByName,
                startingStylePartPseudoElementRules: startingStylePartPseudoElementRules,
                pseudoElementsWithContent: pseudoElementsWithContent,
                ownPseudoElements: ownPseudoElements,
                allPseudoElements: allPseudoElements,
                knownPseudoElements: knownPseudoElements,
                nextSourceOrder: nextSourceOrder,
                nextStyleRule: nextStyleRule,
                hasContainerQueries: hasContainerQueries,
                hasStartingStyle: hasStartingStyle,
                hasTreeCountingFunctions: hasTreeCountingFunctions,
                fontFaces: fontFaces,
                fontFeatureValuesRules: fontFeatureValuesRules,
                fontFeatureValues: fontFeatureValues,
                counterStyleRules: counterStyleRules,
                counterStyles: counterStyles,
                positionTryRuleList: positionTryRuleList,
                positionTryRules: positionTryRules,
                layerDeclarations: layerDeclarations,
                layerCount: layerCount,
                layerRanks: layerRanks,
                registrationRules: registrationRules,
                scriptRegistrations: scriptRegistrations,
                keyframeRules: keyframeRules,
                keyframes: keyframes,
                registeredProperties: registeredProperties,
                userActions: userActions,
                viewportWidth: viewportWidth,
                viewportHeight: viewportHeight,
                prefersDark: prefersDark,
                shadowSheets: shadowSheets,
                userStyles: userStyles,
                substitutionCache: substitutionCache
            )
        }

        func rebuildPseudoElementCache() {
            var combined = ownPseudoElements
            var mask = KnownPseudoElements.mask(for: ownPseudoElements)
            for sheet in shadowSheets.values {
                combined.formUnion(sheet.storage.allPseudoElements)
                mask.formUnion(sheet.storage.knownPseudoElements)
            }
            allPseudoElements = combined
            knownPseudoElements = mask
        }
    }

    private var storage: Storage

    private mutating func ensureUniqueStorage() {
        if !isKnownUniquelyReferenced(&storage) {
            storage = storage.copy()
        }
    }

    private var rules: RuleBuckets { storage.rules }
    private var pseudoElementRules: [String: RuleBuckets] { storage.pseudoElementRules }
    private var pseudoElementContentRules: [String: RuleBuckets] { storage.pseudoElementContentRules }
    private var slottedRules: RuleBuckets { storage.slottedRules }
    private var slottedPseudoElementRules: [String: RuleBuckets] { storage.slottedPseudoElementRules }
    private var slottedPseudoElementContentRules: [String: RuleBuckets] {
        storage.slottedPseudoElementContentRules
    }
    private var partRulesByName: [String: [SelectorRule]] { storage.partRulesByName }
    private var partPseudoElementRules: [String: [String: [SelectorRule]]] {
        storage.partPseudoElementRules
    }
    private var partPseudoElementContentRules: [String: [String: [SelectorRule]]] {
        storage.partPseudoElementContentRules
    }
    private var startingStyleRules: RuleBuckets { storage.startingStyleRules }
    private var startingStylePseudoElementRules: [String: RuleBuckets] {
        storage.startingStylePseudoElementRules
    }
    private var startingStyleSlottedRules: RuleBuckets { storage.startingStyleSlottedRules }
    private var startingStyleSlottedPseudoElementRules: [String: RuleBuckets] {
        storage.startingStyleSlottedPseudoElementRules
    }
    private var startingStylePartRulesByName: [String: [SelectorRule]] {
        storage.startingStylePartRulesByName
    }
    private var startingStylePartPseudoElementRules: [String: [String: [SelectorRule]]] {
        storage.startingStylePartPseudoElementRules
    }
    private var substitutionCache: SubstitutionCache { storage.substitutionCache }
    /// Pseudo-element names that have at least one non-`@starting-style` rule declaring `content` or `all`.
    package var pseudoElementsWithContent: Set<String> { storage.pseudoElementsWithContent }
    package var hasContainerQueries: Bool { storage.hasContainerQueries }
    package var hasStartingStyle: Bool { storage.hasStartingStyle }
    private var hasTreeCountingFunctions: Bool { storage.hasTreeCountingFunctions }
    package var fontFaces: [FontFaceRule] { storage.fontFaces }
    private var fontFeatureValuesRules: [FontFeatureValuesRule] { storage.fontFeatureValuesRules }
    package var fontFeatureValues: CSSFontFeatureValues { storage.fontFeatureValues }
    private var counterStyleRules: [CounterStyleRule] { storage.counterStyleRules }
    package var counterStyles: [String: CounterStyle] { storage.counterStyles }
    private var positionTryRuleList: [PositionTryRule] { storage.positionTryRuleList }
    /// The `@position-try` rules in effect for the viewport, by dashed name.
    package var positionTryRules: [String: PositionTryRule] { storage.positionTryRules }
    private var layerDeclarations: [LayerRegistry.Declaration] { storage.layerDeclarations }
    private var layerCount: Int { storage.layerCount }
    private var layerRanks: [Int] { storage.layerRanks }
    private var registrationRules: [RegisteredPropertyRule] { storage.registrationRules }
    private var scriptRegistrations: [String: PropertyRegistration] { storage.scriptRegistrations }
    private var keyframeRules: [KeyframesRule] { storage.keyframeRules }
    private var keyframes: [String: KeyframesRule] { storage.keyframes }
    private var registeredProperties: [String: PropertyRegistration] { storage.registeredProperties }
    package var hasRegisteredProperties: Bool { !storage.registeredProperties.isEmpty }
    package var userActions: UserActionState { storage.userActions }
    var viewportWidth: Double { storage.viewportWidth }
    var viewportHeight: Double? { storage.viewportHeight }
    /// The preferred color scheme, for elements that support both schemes.
    package var prefersDark: Bool { storage.prefersDark }
    var shadowSheets: [ObjectIdentifier: StyleSheet] { storage.shadowSheets }
    var userStyles: UserStyles? { storage.userStyles }

    /// Include inactive media rules and relative selectors. A later viewport
    /// or interaction change may activate them without replacing the sheet.
    package var attributeSelectorNames: Set<String> {
        var names: Set<String> = []
        rules.forEachRule { names.formUnion($0.selector.attributeNames) }
        for buckets in pseudoElementRules.values {
            buckets.forEachRule { names.formUnion($0.selector.attributeNames) }
        }
        slottedRules.forEachRule { names.formUnion($0.selector.attributeNames) }
        for buckets in slottedPseudoElementRules.values {
            buckets.forEachRule { names.formUnion($0.selector.attributeNames) }
        }
        for list in partRulesByName.values {
            for rule in list { names.formUnion(rule.selector.attributeNames) }
        }
        for byName in partPseudoElementRules.values {
            for list in byName.values {
                for rule in list { names.formUnion(rule.selector.attributeNames) }
            }
        }
        for shadow in shadowSheets.values { names.formUnion(shadow.attributeSelectorNames) }
        if let index = userStyles?.index { names.formUnion(index.attributeNames) }
        return names
    }

    /// Determines whether an isolated class mutation can retain cached matches
    /// for all other boxes. Callers still check attribute selectors and
    /// recascade the affected subtree for inherited and generated styles.
    package func classMutationCanRetainOtherMatches(
        _ names: Set<String>,
        reflowingContainers: Bool = false
    ) -> Bool {
        selectorMutationCanRetainOtherMatches(
            names,
            reflowingContainers: reflowingContainers,
            affects: { $0.classMutationCanAffectOtherElements(names) },
            inShadow: {
                $0.classMutationCanRetainOtherMatches(names, reflowingContainers: reflowingContainers)
            }
        )
    }

    /// Determines whether an isolated attribute mutation can retain cached
    /// matches for all other boxes. The changed element itself is still
    /// recascaded by the layout caller.
    package func attributeMutationCanRetainOtherMatches(
        _ names: Set<String>,
        reflowingContainers: Bool = false
    ) -> Bool {
        selectorMutationCanRetainOtherMatches(
            names,
            reflowingContainers: reflowingContainers,
            affects: { $0.attributeMutationCanAffectOtherElements(names) },
            inShadow: {
                $0.attributeMutationCanRetainOtherMatches(names, reflowingContainers: reflowingContainers)
            }
        )
    }

    private func selectorMutationCanRetainOtherMatches(
        _ names: Set<String>,
        reflowingContainers: Bool,
        affects: (Selector) -> Bool,
        inShadow: (StyleSheet) -> Bool
    ) -> Bool {
        guard !names.isEmpty, !hasTreeCountingFunctions, reflowingContainers || !hasContainerQueries,
            slottedRules.isEmpty, slottedPseudoElementRules.isEmpty,
            slottedPseudoElementContentRules.isEmpty, partRulesByName.isEmpty,
            partPseudoElementRules.isEmpty, partPseudoElementContentRules.isEmpty,
            userStyles == nil,
            shadowSheets.values.allSatisfy(inShadow)
        else { return false }

        func affected(_ buckets: RuleBuckets) -> Bool {
            buckets.containsRule { !$0.scopes.isEmpty || affects($0.selector) }
        }
        return !affected(rules)
            && !pseudoElementRules.values.contains(where: affected)
            && !pseudoElementContentRules.values.contains(where: affected)
    }

    /// Whether the sheet (or any attached shadow sheet) declares rules for `pseudoElement`.
    package func hasPseudoElementRules(_ pseudoElement: String) -> Bool {
        if let bit = KnownPseudoElements.bit(for: pseudoElement) {
            return storage.knownPseudoElements.contains(bit)
        }
        return storage.allPseudoElements.contains(pseudoElement)
    }

    /// Highlight styles are resolved during paint, outside the box cascade.
    package var hasSelectionRules: Bool {
        storage.knownPseudoElements.contains(.selection)
    }

    private func rankedLayer(_ layer: Layer, origin: Origin) -> Layer {
        guard origin == .author, !layerRanks.isEmpty, !layer.path.isEmpty else { return layer }
        return Layer(path: layer.path.map { $0 < layerRanks.count ? layerRanks[$0] : $0 })
    }

    package func withShadowSheets(_ sheets: [ObjectIdentifier: StyleSheet]) -> StyleSheet {
        if sheets.isEmpty && storage.shadowSheets.isEmpty { return self }
        let dark = storage.prefersDark
        let preferred = sheets.mapValues { $0.preferring(dark: dark) }
        if preferred.count == storage.shadowSheets.count
            && preferred.allSatisfy({ key, sheet in storage.shadowSheets[key]?.storage === sheet.storage })
        {
            return self
        }
        var result = self
        result.ensureUniqueStorage()
        let s = result.storage
        s.shadowSheets = preferred
        var combinedPseudos = s.ownPseudoElements
        var combinedKnown = KnownPseudoElements.mask(for: combinedPseudos)
        for sheet in preferred.values {
            let ss = sheet.storage
            s.userActions.formUnion(ss.userActions)
            if ss.hasContainerQueries { s.hasContainerQueries = true }
            if ss.hasStartingStyle { s.hasStartingStyle = true }
            if ss.hasTreeCountingFunctions { s.hasTreeCountingFunctions = true }
            combinedPseudos.formUnion(ss.allPseudoElements)
            combinedKnown.formUnion(ss.knownPseudoElements)
        }
        s.allPseudoElements = combinedPseudos
        s.knownPseudoElements = combinedKnown
        return result
    }

    package func preferring(dark: Bool) -> StyleSheet {
        guard dark != storage.prefersDark else { return self }
        var result = self
        result.ensureUniqueStorage()
        result.storage.prefersDark = dark
        result.storage.shadowSheets = result.storage.shadowSheets.mapValues { $0.preferring(dark: dark) }
        return result
    }

    /// Media queries remain attached to the parsed rules and are evaluated when
    /// computing style, so changing the viewport never reparses the stylesheet.
    public func resized(to width: Double) -> StyleSheet {
        resized(width: width, height: viewportHeight)
    }

    public func resized(to size: CGSize) -> StyleSheet {
        resized(width: size.width, height: size.height)
    }

    private func resized(width: Double, height: Double?) -> StyleSheet {
        guard width != storage.viewportWidth || height != storage.viewportHeight else { return self }
        var updated = self
        updated.ensureUniqueStorage()
        let s = updated.storage
        s.viewportWidth = width
        s.viewportHeight = height
        s.shadowSheets = s.shadowSheets.mapValues { $0.resized(width: width, height: height) }
        s.registeredProperties = Self.activeRegistrations(
            s.registrationRules,
            at: width,
            height: height,
            overridingWith: s.scriptRegistrations
        )
        s.layerRanks = LayerRegistry.activeRanks(
            s.layerDeclarations,
            entryCount: s.layerCount,
            at: width,
            height: height
        )
        s.keyframes = KeyframesRule.active(
            s.keyframeRules,
            at: width,
            height: height,
            layerRanks: s.layerRanks
        )
        s.fontFeatureValues = CSSFontFeatureValues.active(
            s.fontFeatureValuesRules,
            at: width,
            height: height
        )
        s.counterStyles = CounterStyleRule.active(s.counterStyleRules, at: width, height: height)
        s.positionTryRules = PositionTryRule.active(s.positionTryRuleList, at: width, height: height)
        return updated
    }

    /// Merges script-registered properties from `CSS.registerProperty()`,
    /// which take precedence over `@property` rules for the same name.
    package func registering(_ registrations: [String: PropertyRegistration]) -> StyleSheet {
        guard !registrations.isEmpty else { return self }
        var updated = self
        updated.ensureUniqueStorage()
        let s = updated.storage
        s.scriptRegistrations = registrations
        s.shadowSheets = s.shadowSheets.mapValues { $0.registering(registrations) }
        s.registeredProperties = Self.activeRegistrations(
            s.registrationRules,
            at: s.viewportWidth,
            height: s.viewportHeight,
            overridingWith: registrations
        )
        return updated
    }

    /// Crossing a media boundary may add or remove boxes, including currently
    /// hidden elements. Between boundaries reflow can reuse the cascaded styles.
    public func mediaChanges(at width: Double) -> Bool {
        mediaChanges(width: width, height: viewportHeight)
    }

    public func mediaChanges(at size: CGSize) -> Bool {
        mediaChanges(width: size.width, height: size.height)
    }

    private func mediaChanges(width: Double, height: Double?) -> Bool {
        guard width != viewportWidth || height != viewportHeight else { return false }
        if shadowSheets.values.contains(where: { $0.mediaChanges(width: width, height: height) }) {
            return true
        }
        if !layerDeclarations.isEmpty,
            layerRanks
                != LayerRegistry.activeRanks(
                    layerDeclarations,
                    entryCount: layerCount,
                    at: width,
                    height: height
                )
        {
            return true
        }
        if registeredProperties
            != Self.activeRegistrations(
                registrationRules,
                at: width,
                height: height,
                overridingWith: scriptRegistrations
            )
        {
            return true
        }
        if keyframeRules.contains(where: {
            $0.media?.matches(viewportWidth, height: viewportHeight)
                != $0.media?.matches(width, height: height)
        }) {
            return true
        }
        let hasMediaChange: (SelectorRule) -> Bool = { rule in
            guard let media = rule.media else { return false }
            return media.matches(viewportWidth, height: viewportHeight)
                != media.matches(width, height: height)
        }
        if rules.containsRule(where: hasMediaChange) { return true }
        if pseudoElementRules.values.contains(where: { $0.containsRule(where: hasMediaChange) }) {
            return true
        }
        if slottedRules.containsRule(where: hasMediaChange) { return true }
        if slottedPseudoElementRules.values.contains(where: { $0.containsRule(where: hasMediaChange) }) {
            return true
        }
        if partRulesByName.values.contains(where: { $0.contains(where: hasMediaChange) }) { return true }
        return partPseudoElementRules.values.contains { byName in
            byName.values.contains { $0.contains(where: hasMediaChange) }
        }
    }

    public init(_ css: String, viewportWidth: Double) {
        self.init(css, viewportWidth: viewportWidth, viewportHeight: nil)
    }

    public init(_ css: String, viewport: CGSize) {
        self.init(css, viewportWidth: viewport.width, viewportHeight: viewport.height)
    }

    public init(_ css: String, viewportWidth: Double, viewportHeight: Double?) {
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewportWidth).parse(layers: &layers)
        let layerDeclarations = layers.declarations
        let layerCount = layers.entries.count
        let layerRanks = LayerRegistry.activeRanks(
            layerDeclarations,
            entryCount: layerCount,
            at: viewportWidth,
            height: viewportHeight
        )
        var userActions: UserActionState = []
        let indexed = Self.index(parsed.rules, actions: &userActions)
        let ownPseudos = Self.collectOwnPseudoElements(from: indexed)
        storage = Storage(
            rules: indexed.ordinary,
            pseudoElementRules: indexed.pseudo,
            pseudoElementContentRules: indexed.pseudoContent,
            slottedRules: indexed.slotted,
            slottedPseudoElementRules: indexed.slottedPseudo,
            slottedPseudoElementContentRules: indexed.slottedPseudoContent,
            partRulesByName: indexed.part,
            partPseudoElementRules: indexed.partPseudo,
            partPseudoElementContentRules: indexed.partPseudoContent,
            startingStyleRules: indexed.startingStyle,
            startingStylePseudoElementRules: indexed.startingStylePseudo,
            startingStyleSlottedRules: indexed.startingStyleSlotted,
            startingStyleSlottedPseudoElementRules: indexed.startingStyleSlottedPseudo,
            startingStylePartRulesByName: indexed.startingStylePart,
            startingStylePartPseudoElementRules: indexed.startingStylePartPseudo,
            pseudoElementsWithContent: indexed.pseudoElementsWithContent,
            ownPseudoElements: ownPseudos,
            allPseudoElements: ownPseudos,
            knownPseudoElements: KnownPseudoElements.mask(for: ownPseudos),
            nextSourceOrder: indexed.nextSourceOrder,
            nextStyleRule: indexed.nextStyleRule,
            hasContainerQueries: indexed.hasContainerQueries,
            hasStartingStyle: indexed.hasStartingStyle,
            hasTreeCountingFunctions: indexed.hasTreeCountingFunctions,
            fontFaces: parsed.fontFaces,
            fontFeatureValuesRules: parsed.fontFeatureValues,
            fontFeatureValues: CSSFontFeatureValues.active(
                parsed.fontFeatureValues,
                at: viewportWidth,
                height: viewportHeight
            ),
            counterStyleRules: parsed.counterStyles,
            counterStyles: CounterStyleRule.active(
                parsed.counterStyles,
                at: viewportWidth,
                height: viewportHeight
            ),
            positionTryRuleList: parsed.positionTries,
            positionTryRules: PositionTryRule.active(
                parsed.positionTries,
                at: viewportWidth,
                height: viewportHeight
            ),
            layerDeclarations: layerDeclarations,
            layerCount: layerCount,
            layerRanks: layerRanks,
            registrationRules: parsed.registrations,
            scriptRegistrations: [:],
            keyframeRules: parsed.keyframes,
            keyframes: KeyframesRule.active(
                parsed.keyframes,
                at: viewportWidth,
                height: viewportHeight,
                layerRanks: layerRanks
            ),
            registeredProperties: Self.activeRegistrations(
                parsed.registrations,
                at: viewportWidth,
                height: viewportHeight
            ),
            userActions: userActions,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            prefersDark: false,
            shadowSheets: [:],
            userStyles: nil
        )
    }

    /// Builds a sheet with an explicit user-agent origin. User-agent normal rules
    /// have lower cascade priority than author rules, so author `color: inherit`
    /// correctly replaces a default link color.
    public init(author css: String, userAgent userAgentCSS: String, viewportWidth: Double) {
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewportWidth).parse(layers: &layers)
        self.init(
            author: parsed,
            layers: layers,
            userAgent: userAgentCSS,
            viewportWidth: viewportWidth,
            viewportHeight: nil
        )
    }

    public init(author css: String, userAgent userAgentCSS: String, viewport: CGSize) {
        var layers = LayerRegistry()
        let parsed = CSSParser(css, viewportWidth: viewport.width).parse(layers: &layers)
        self.init(
            author: parsed,
            layers: layers,
            userAgent: userAgentCSS,
            viewportWidth: viewport.width,
            viewportHeight: viewport.height
        )
    }

    package init(
        authorSheets: [ParsedAuthorStyleSheet],
        userAgent userAgentCSS: String,
        user: UserStyles? = nil,
        viewportWidth: Double,
        viewportHeight: Double? = nil
    ) {
        var author = ParsedStyleSheet()
        var layers = LayerRegistry()
        for sheet in authorSheets { author += sheet.resolved(in: &layers) }
        self.init(
            author: author,
            layers: layers,
            userAgent: userAgentCSS,
            user: user,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight
        )
    }

    private static func parsedUserAgent(_ css: String) -> ParsedStyleSheet {
        guard !css.isEmpty else { return ParsedStyleSheet() }
        if let cached = userAgentCache.withLock({ $0[css] }) { return cached }
        let parsed = CSSParser(css, viewportWidth: 0).parse(origin: .userAgent)
        userAgentCache.withLock { cache in
            if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
            cache[css] = parsed
        }
        return parsed
    }

    private init(
        author: ParsedStyleSheet,
        layers: LayerRegistry,
        userAgent userAgentCSS: String,
        user: UserStyles? = nil,
        viewportWidth: Double,
        viewportHeight: Double?
    ) {
        let ua = Self.parsedUserAgent(userAgentCSS)
        let fontFeatureValuesRules = ua.fontFeatureValues + author.fontFeatureValues
        let counterStyleRules = ua.counterStyles + author.counterStyles
        let positionTryRuleList = ua.positionTries + author.positionTries
        let layerDeclarations = layers.declarations
        let layerCount = layers.entries.count
        let layerRanks = LayerRegistry.activeRanks(
            layerDeclarations,
            entryCount: layerCount,
            at: viewportWidth,
            height: viewportHeight
        )
        let registrationRules = ua.registrations + author.registrations
        let keyframeRules = ua.keyframes + author.keyframes
        var userActions: UserActionState = []
        let indexed = Self.index(ua.rules + (user?.rules ?? []) + author.rules, actions: &userActions)
        if let index = user?.index { userActions.formUnion(index.userActions) }
        let ownPseudos = Self.collectOwnPseudoElements(from: indexed)
        storage = Storage(
            rules: indexed.ordinary,
            pseudoElementRules: indexed.pseudo,
            pseudoElementContentRules: indexed.pseudoContent,
            slottedRules: indexed.slotted,
            slottedPseudoElementRules: indexed.slottedPseudo,
            slottedPseudoElementContentRules: indexed.slottedPseudoContent,
            partRulesByName: indexed.part,
            partPseudoElementRules: indexed.partPseudo,
            partPseudoElementContentRules: indexed.partPseudoContent,
            startingStyleRules: indexed.startingStyle,
            startingStylePseudoElementRules: indexed.startingStylePseudo,
            startingStyleSlottedRules: indexed.startingStyleSlotted,
            startingStyleSlottedPseudoElementRules: indexed.startingStyleSlottedPseudo,
            startingStylePartRulesByName: indexed.startingStylePart,
            startingStylePartPseudoElementRules: indexed.startingStylePartPseudo,
            pseudoElementsWithContent: indexed.pseudoElementsWithContent,
            ownPseudoElements: ownPseudos,
            allPseudoElements: ownPseudos,
            knownPseudoElements: KnownPseudoElements.mask(for: ownPseudos),
            nextSourceOrder: indexed.nextSourceOrder,
            nextStyleRule: indexed.nextStyleRule,
            hasContainerQueries: indexed.hasContainerQueries,
            hasStartingStyle: indexed.hasStartingStyle,
            hasTreeCountingFunctions: indexed.hasTreeCountingFunctions,
            fontFaces: ua.fontFaces + author.fontFaces,
            fontFeatureValuesRules: fontFeatureValuesRules,
            fontFeatureValues: CSSFontFeatureValues.active(
                fontFeatureValuesRules,
                at: viewportWidth,
                height: viewportHeight
            ),
            counterStyleRules: counterStyleRules,
            counterStyles: CounterStyleRule.active(
                counterStyleRules,
                at: viewportWidth,
                height: viewportHeight
            ),
            positionTryRuleList: positionTryRuleList,
            positionTryRules: PositionTryRule.active(
                positionTryRuleList,
                at: viewportWidth,
                height: viewportHeight
            ),
            layerDeclarations: layerDeclarations,
            layerCount: layerCount,
            layerRanks: layerRanks,
            registrationRules: registrationRules,
            scriptRegistrations: [:],
            keyframeRules: keyframeRules,
            keyframes: KeyframesRule.active(
                keyframeRules,
                at: viewportWidth,
                height: viewportHeight,
                layerRanks: layerRanks
            ),
            registeredProperties: Self.activeRegistrations(
                registrationRules,
                at: viewportWidth,
                height: viewportHeight
            ),
            userActions: userActions,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            prefersDark: false,
            shadowSheets: [:],
            userStyles: user
        )
    }

    /// `imports` supplies the sheets that `ImportGraph` numbers for the owner.
    /// Without them, as in a constructed sheet, imports are ignored.
    package static func parseAuthorSheet(
        _ css: String,
        media: String = "",
        imports: (sequence: ImportSequence, sheets: [ParsedAuthorStyleSheet])? = nil,
        viewportWidth: Double,
        preferences: MediaPreferences = .init(),
        implicitScopeRoot: ObjectIdentifier? = nil,
        unsupported: ((String, Int, Int) -> Void)? = nil
    ) -> ParsedAuthorStyleSheet {
        let parser = CSSParser(css, viewportWidth: viewportWidth)
        parser.preferences = preferences
        if let unsupported {
            // Walk the normalized input once, up to the last reported property.
            let source = parser.input
            var cursor = source.startIndex
            var line = 1
            var column = 1
            parser.unsupported = { name, offset in
                let end = source.utf8.index(source.startIndex, offsetBy: offset)
                for scalar in source.unicodeScalars[cursor..<end] {
                    if scalar == "\n" {
                        line += 1
                        column = 1
                    } else {
                        column += scalar.utf16.count
                    }
                }
                cursor = end
                unsupported(name, line, column)
            }
        }
        var layers = LayerRegistry()
        let parsed = parser.parse(
            origin: .author,
            layers: &layers,
            media: media,
            imports: imports,
            implicitScopeRoot: implicitScopeRoot
        )
        return ParsedAuthorStyleSheet(
            parsed: parsed,
            layers: layers.entries,
            layerDeclarations: layers.declarations,
            usesDisplayMode: parser.usesDisplayMode
        )
    }

    /// SVG `image` elements and every image a declaration can show.
    /// Include images in media and interaction rules which can become active
    /// without another document load. Font requests depend on shaped text.
    package func referencedImages(in nodes: [Node]) -> Set<String> {
        var imageValues: [String: Set<String>] = [:]
        var svgImages = Set<String>()
        var pending: [RuleBucketKey: [(selector: Selector, declaration: Declaration)]] = [:]
        var rootCustomRefs = Set<String>()
        var urlCustomNames = Set<String>()
        var inlineCustomValues: [String: [(value: String, hasSubstitution: Bool)]] = [:]

        @inline(__always)
        func isImageProperty(_ name: String) -> Bool {
            switch name {
            case "background-image", "border-image-source", "mask-image", "list-style-image", "content":
                true
            default:
                false
            }
        }

        @inline(__always)
        func hasImageURLSyntax(_ value: String) -> Bool {
            let slice = value[...].utf8
            return containsASCIICaseInsensitive(slice, "url(")
                || containsASCIICaseInsensitive(slice, "image-set(")
        }

        // Collect SVG <image> elements and inline styles first so inline URL-bearing
        // custom properties or inline image properties referencing var(--*) are visible
        // before deciding whether stylesheet custom properties can contribute URLs.
        for node in nodes where node.isElement {
            if let source = node.svgImageSource { svgImages.insert(source) }
            guard let style = node.attributeList["style"], style.utf8.contains(0x28) else { continue }
            for declaration in CSSParser.declarations(style) {
                let value = declaration.value
                guard value.utf8.contains(0x28) else { continue }
                if declaration.styleSlot == .custom {
                    let hasURL = hasImageURLSyntax(value)
                    if hasURL {
                        urlCustomNames.insert(declaration.name)
                        inlineCustomValues[declaration.name, default: []].append(
                            (value, declaration.hasSubstitution)
                        )
                    } else if declaration.hasSubstitution {
                        inlineCustomValues[declaration.name, default: []].append((value, true))
                    }
                } else if isImageProperty(declaration.name) {
                    if declaration.hasSubstitution {
                        imageValues[declaration.name, default: []].insert(value)
                        rootCustomRefs.formUnion(value.referencedCustomProperties)
                    } else if hasImageURLSyntax(value) {
                        imageValues[declaration.name, default: []].insert(value)
                    }
                }
            }
        }

        func collectAuthorRule(_ rule: SelectorRule) {
            guard rule.origin == .author else { return }
            for declaration in rule.declarations {
                let value = declaration.value
                guard value.utf8.contains(0x28) else { continue }
                if declaration.styleSlot == .custom {
                    if hasImageURLSyntax(value) {
                        urlCustomNames.insert(declaration.name)
                    }
                } else if isImageProperty(declaration.name) {
                    if declaration.hasSubstitution {
                        pending[rule.selector.bucketKey, default: []].append((rule.selector, declaration))
                        rootCustomRefs.formUnion(value.referencedCustomProperties)
                    } else if hasImageURLSyntax(value) {
                        pending[rule.selector.bucketKey, default: []].append((rule.selector, declaration))
                    }
                }
            }
        }

        rules.forEachRule(collectAuthorRule)
        for (pseudo, buckets) in pseudoElementRules
        where pseudo != "selection" && !pseudo.hasPrefix("highlight(") {
            buckets.forEachRule(collectAuthorRule)
        }

        // Only queue `--*` custom properties into per-element selector matching when:
        // 1) at least one image property references a custom property, AND
        // 2) at least one custom property in the sheet or inline styles contains `url(` / `image-set(`.
        // Traverse only the custom-property closure reachable from `rootCustomRefs` so unrelated
        // custom properties (colors, spacing, shadows, etc.) never enter `pending`.
        if !rootCustomRefs.isEmpty && !urlCustomNames.isEmpty {
            var customRuleCandidates: [String: [(selector: Selector, declaration: Declaration)]] = [:]

            func collectCustomCandidates(_ rule: SelectorRule) {
                guard rule.origin == .author else { return }
                for declaration in rule.declarations where declaration.styleSlot == .custom {
                    let value = declaration.value
                    guard value.utf8.contains(0x28) else { continue }
                    guard declaration.hasSubstitution || hasImageURLSyntax(value) else { continue }
                    customRuleCandidates[declaration.name, default: []].append((rule.selector, declaration))
                }
            }

            rules.forEachRule(collectCustomCandidates)
            for (pseudo, buckets) in pseudoElementRules
            where pseudo != "selection" && !pseudo.hasPrefix("highlight(") {
                buckets.forEachRule(collectCustomCandidates)
            }

            var reachable = rootCustomRefs
            var frontier = Array(rootCustomRefs)
            while let name = frontier.popLast() {
                if let entries = inlineCustomValues[name] {
                    for entry in entries {
                        imageValues[name, default: []].insert(entry.value)
                        if entry.hasSubstitution {
                            for dep in entry.value.referencedCustomProperties
                            where reachable.insert(dep).inserted {
                                frontier.append(dep)
                            }
                        }
                    }
                }
                if let candidates = customRuleCandidates[name] {
                    for candidate in candidates {
                        pending[candidate.selector.bucketKey, default: []].append(candidate)
                        if candidate.declaration.hasSubstitution {
                            for dep in candidate.declaration.value.referencedCustomProperties
                            where reachable.insert(dep).inserted {
                                frontier.append(dep)
                            }
                        }
                    }
                }
            }
        }

        if !pending.isEmpty {
            for node in nodes where node.isElement {
                func drain(_ key: RuleBucketKey) {
                    guard pending[key] != nil else { return }
                    pending[key]?.removeAll { candidate in
                        let selector = candidate.selector
                        guard !selector.userActions.isEmpty || selector.matchesOriginating(node) else {
                            return false
                        }
                        let declaration = candidate.declaration
                        imageValues[declaration.name, default: []].insert(declaration.value)
                        return true
                    }
                    if pending[key]?.isEmpty == true { pending[key] = nil }
                }
                drain(.universal)
                if let id = node.attributeList["id"], !id.isEmpty { drain(.id(id.asciiLowercased)) }
                if let classAttr = node.attributeList["class"], !classAttr.isEmpty {
                    forEachSelectorToken(classAttr) { token in
                        drain(.class(String(token).asciiLowercased))
                    }
                }
                drain(.tag(node.tag.asciiLowercased))
                if pending.isEmpty { break }
            }
        }

        // A URL in a custom property only becomes a potential image through
        // substitution. Consume each property once, even for cyclic definitions.
        var images = svgImages
        var needed = imageProperties
        while let name = needed.popLast() {
            guard let values = imageValues.removeValue(forKey: name) else { continue }
            for value in values {
                images.formUnion(cssImageResourceURLs(in: value).map(\.value))
                needed.append(contentsOf: value.referencedCustomProperties)
            }
        }

        return images
    }

    /// The specified declarations in ordinary style rules. This is separate
    /// from cascade output because CSSOM exposes author input before matching,
    /// inheritance, shorthand expansion, and value resolution.
    package static func cssRules(in source: String, viewportWidth: Double) -> [CSSRule] {
        var rules = CSSParser(source, viewportWidth: viewportWidth, purpose: .cssOM).parse().styleRules
        let prelude = ImportPrelude(css: source)
        if !prelude.imports.isEmpty {
            rules.insert(contentsOf: prelude.imports.map(CSSRule.init), at: prelude.leadingLayerCount)
        }
        return rules
    }

    /// Unlike parsing a sheet, insertRule requires exactly one complete rule.
    package static func cssRule(
        _ text: String,
        viewportWidth: Double,
        nestingDepth: Int = 0,
        namespaces: NamespaceMap = NamespaceMap(),
        inScope: Bool = false,
        inPage: Bool = false
    ) -> CSSRule? {
        let source = CSSComponentScanner.strippingComments(text).trimmingASCIIWhitespace()
        if inPage {
            let items = CSSComponentScanner.styleBlock(source)
            guard items.count == 1, case .rule(let prelude, let body) = items.first else { return nil }
            return CSSParser.pageMarginRule(prelude, body: body)
        }
        let boundary = CSSComponentScanner.ruleBoundary(in: source, from: source.startIndex)
        let statement = source[..<(boundary ?? source.endIndex)]
        if statement.prefix(7).lowercased() == "@import" {
            // The end of the text also completes the statement.
            if let boundary, source[boundary...] != ";" { return nil }
            return StyleSheetImport(String(statement.dropFirst(7))).map(CSSRule.init)
        }
        if statement.prefix(10).lowercased() == "@namespace" {
            if let boundary, source[boundary...] != ";" { return nil }
            return CSSNamespaceRuleValue.parse(String(statement)).map(CSSRule.init)
        }
        guard let open = boundary else { return nil }
        let end = source[open] == "{" ? matchingBrace(in: source, from: open) : open
        if let end, source.index(after: end) != source.endIndex { return nil }
        if nestingDepth > 0 || inScope || !namespaces.prefixes.isEmpty || namespaces.defaultNamespace != nil {
            if source[open] == "{" {
                let prelude = source[..<open].trimmingCSSWhitespace()
                let body = String(source[source.index(after: open)..<(end ?? source.endIndex)])
                if var rule = CSSParser.declarationRule(
                    prelude: prelude,
                    body: body,
                    depth: nestingDepth,
                    namespaces: namespaces,
                    inScope: inScope
                ) {
                    if nestingDepth == 0, rule.kind.isGroup {
                        var layers = LayerRegistry()
                        let parsed = CSSParser(body, viewportWidth: viewportWidth, purpose: .cssOM).parse(
                            layers: &layers,
                            namespaces: namespaces
                        )
                        rule.children = parsed.styleRules
                    }
                    return rule
                }
                return nil
            }
            guard nestingDepth == 0 else { return nil }
        }
        let rules = cssRules(in: text, viewportWidth: viewportWidth)
        return rules.count == 1 ? rules.first : nil
    }

    /// CSSOM property setters consume a single value with priority supplied separately.
    package static func propertyValue(
        _ text: String,
        for property: String,
        in kind: CSSRule.Kind = .style
    ) -> String? {
        let custom = property.hasPrefix("--")
        let name = canonicalCSSProperty(property)
        let descriptor = kind == .fontFace
        if kind == .positionTry {
            guard !custom, CSSRule.isPositionTryDescriptor(name) else { return nil }
        } else {
            guard descriptor || isSupportedProperty(name) else { return nil }
        }
        let trimmed = (custom || descriptor ? text[...] : CSSComponentScanner.strippingComments(text[...]))
            .trimmingASCIIWhitespaceSlice()
        guard let value = CSSComponentScanner.declarationValue(trimmed, custom: custom), !value.important,
            !rejectsNonzeroUnitlessLength(property: name, value: value.text)
        else { return nil }
        if descriptor { return FontFaceRule.descriptor(value.text, named: name) }
        return custom ? value.text : CSSParser.normalizedValue(value.text, for: name)
    }

    /// A specified value with its calculations as plain numbers and angles, for keyframes from script.
    package static func cascadedValue(_ value: String, for property: String) -> String {
        guard !containsSubstitutionFunction(value) else { return value }
        return CSSCascadedValue(value, for: property)?.text ?? value
    }

    /// Parses the declarations represented by an element's `style` attribute.
    /// It retains specified values for script access while the cascade separately
    /// expands properties suitable for layout.
    package static func inlineStyle(_ source: String, in kind: CSSRule.Kind = .style) -> CSSStyleDeclaration {
        if kind == .fontFace {
            return CSSStyleDeclaration(
                cssDescriptors(in: source).compactMap { name, text in
                    guard let value = propertyValue(text, for: name, in: kind) else { return nil }
                    return CSSSpecifiedDeclaration(name: name, value: value, important: false)
                }
            )
        }
        let declarations = CSSParser.specifiedDeclarations(source)
        if kind == .keyframe {
            return CSSStyleDeclaration(declarations.filter { !$0.important })
        }
        if kind == .positionTry {
            return CSSStyleDeclaration(
                declarations.filter { !$0.important && CSSRule.isPositionTryDescriptor($0.name) }
            )
        }
        return CSSStyleDeclaration(declarations)
    }

    /// Returns computed textual values. Custom properties are included so a caller can inherit them.
    public func style(for node: Node, inheriting parent: ComputedStyle = [:]) -> ComputedStyle {
        style(for: match(node), inheriting: parent, containers: [])
    }

    package func style(
        for node: Node,
        inheriting parent: ComputedStyle = [:],
        containers: [ContainerSnapshot],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        style(for: match(node), inheriting: parent, containers: containers, rootFontSize: rootFontSize)
    }

    /// Retain the UA's modal geometry while overlay keeps a closed dialog
    /// rendered. Author selectors see the real (non-modal) state throughout.
    package func modalExitDefaults(for node: Node, inheriting parent: ComputedStyle) -> [String: String] {
        var matched = match(node)
        let sheet = matched.scope.flatMap { shadowSheets[$0] } ?? self
        var context = MatchContext(scope: nil, shadowHost: nil)
        context.renderedModal = node
        let closed = style(for: matched, inheriting: parent)
        sheet.rules.forEachCandidate(for: node) { rule in
            guard rule.origin == .userAgent,
                rule.selector.matchesOriginating(node, context: &context),
                !rule.selector.matchesOriginating(node)
            else { return }
            matched.rules.append(rule)
        }
        matched.rules.sort { $0.sourceOrder < $1.sourceOrder }
        let rendered = style(for: matched, inheriting: parent)
        var values = [String: String]()
        for name in rendered.changedNames(from: closed) where name != "overlay" {
            values[name] = rendered[name]
        }
        return values
    }

    /// CSS Transitions 2 §5: resolves the before-change style of an element by
    /// merging matching `@starting-style` rules with regular rules in cascade order.
    package func startingStyle(
        for node: Node,
        pseudoElement: String? = nil,
        inheriting parent: ComputedStyle = [:],
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        style(
            for: match(node, pseudoElement: pseudoElement, visited: false, includeStartingStyle: true),
            inheriting: parent,
            containers: containers,
            rootFontSize: rootFontSize
        )
    }

    /// CSS Transitions 2 §5: resolves the before-change style only when at least one
    /// active `@starting-style` rule matches `node`. Returns `nil` immediately when
    /// no `@starting-style` rule applies, avoiding a full redundant cascade.
    package func startingStyleIfMatched(
        for node: Node,
        pseudoElement: String? = nil,
        inheriting parent: ComputedStyle = [:],
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16
    ) -> ComputedStyle? {
        guard hasStartingStyle,
            hasMatchingStartingStyle(
                for: node,
                pseudoElement: pseudoElement,
                containers: containers,
                rootFontSize: rootFontSize
            )
        else { return nil }
        return startingStyle(
            for: node,
            pseudoElement: pseudoElement,
            inheriting: parent,
            containers: containers,
            rootFontSize: rootFontSize
        )
    }

    /// Share the active registration map with all effects on this timeline.
    /// CSS keyframes, script effects and transitions use the same property types.
    package func interpolationContext(_ base: CSSInterpolationContext) -> CSSInterpolationContext {
        var context = base
        context.registrations = registeredProperties
        return context
    }

    /// Returns all matched multi-property CSS Animations 1 effects on `node`
    /// along with the subset of animated properties overridden by an `!important`
    /// cascade declaration (which suppresses only those properties' animations).
    package func cssAnimations(
        for node: Node,
        style: ComputedStyle,
        pseudoElement: String? = nil,
        parentStyle: ComputedStyle = [:]
    ) -> (rules: [CSSAnimationEffect], importantProperties: Set<String>) {
        guard let names = style["animation-name"], names.asciiLowercased != "none",
            style["display"]?.asciiLowercased != "none"
        else { return ([], []) }

        let matched = match(node, pseudoElement: pseudoElement)
        var nameCandidates = cascadeCandidates(for: matched) {
            $0.name == "animation-name" || $0.name == "all"
        }
        if let resets = nameCandidates.removeValue(forKey: "all") {
            nameCandidates["animation-name", default: []] += resets
        }
        var scope = matched.scope
        if Candidate.winner(nameCandidates["animation-name"] ?? [])?.fromHost == true {
            scope = node.shadowRoot.map(ObjectIdentifier.init)
        }
        let sheet = scope.flatMap { shadowSheets[$0] } ?? self
        let rules = Self.cssAnimationEffects(
            style: style,
            parentStyle: parentStyle,
            rules: sheet.keyframes,
            registrations: sheet.registeredProperties,
            element: sheet.elementContext(
                for: style,
                inheriting: parentStyle,
                treeCount: matched.treeCount
            )
        )
        guard !rules.isEmpty else { return ([], []) }

        var animatedProps = Set<String>()
        for rule in rules {
            animatedProps.formUnion(rule.animatedProperties)
        }
        guard !animatedProps.isEmpty else { return (rules, []) }

        let flexLonghands = ["flex-grow", "flex-shrink", "flex-basis"]
        let animatesFlex = flexLonghands.contains { animatedProps.contains($0) }
        var propCandidates = cascadeCandidates(for: matched) {
            animatedProps.contains($0.name) || $0.name == "all" || (animatesFlex && $0.name == "flex")
        }
        if let flexDecls = propCandidates.removeValue(forKey: "flex") {
            for prop in flexLonghands where animatedProps.contains(prop) {
                propCandidates[prop, default: []] += flexDecls
            }
        }
        if let resets = propCandidates.removeValue(forKey: "all") {
            for prop in animatedProps {
                propCandidates[prop, default: []] += resets
            }
        }
        var importantProperties = Set<String>()
        for prop in animatedProps {
            if Candidate.winner(propCandidates[prop] ?? [])?.important == true {
                importantProperties.insert(prop)
            }
        }
        return (rules, importantProperties)
    }

    /// Selector matches depend on the DOM. Keep them separate from media
    /// conditions, which change as the same document is resized.
    public struct MatchedRules: Sendable {
        fileprivate struct ScopedRules: Sendable {
            var rules: [SelectorRule]
            let contextOrder: Int
            let fromHost: Bool
        }

        fileprivate let scope: ObjectIdentifier?
        fileprivate var rules: [SelectorRule]
        fileprivate var scopedRules: [ScopedRules] = []
        fileprivate var inline: [Declaration]
        package fileprivate(set) var valueAttributes: Set<String> = []
        fileprivate let presentation: [Declaration]
        fileprivate let documentPrefersDark: Bool
        fileprivate let isHTMLTable: Bool
        fileprivate let quirksMode: Bool
        fileprivate let treeCount: CSSTreeCount
        fileprivate let hasTreeCounting: Bool
        /// The element is collapsed, or the shared index hides it. Rules of the index have no number
        /// among those of the sheet.
        fileprivate var isHidden = false
        package var isEmpty: Bool {
            !isHidden && !documentPrefersDark && rules.isEmpty && scopedRules.isEmpty && inline.isEmpty
                && presentation.isEmpty
        }

        /// Even an inactive container rule can become active on resize. Lengths
        /// in calculations or custom properties can also need a size during the cascade.
        package var dependsOnContainers: Bool {
            func relative(_ declarations: [Declaration]) -> Bool {
                declarations.contains { isContainerRelative($0.value) }
            }
            func dependent(_ rule: SelectorRule) -> Bool {
                !rule.containers.isEmpty || relative(rule.declarations)
            }
            return rules.contains(where: dependent)
                || scopedRules.contains { $0.rules.contains(where: dependent) }
                || relative(inline) || relative(presentation)
        }

        /// Snapshot the originating element's attributes alongside its matched
        /// rules. Keep invalid values in cascade order as unset, so a missing
        /// attribute cannot expose an earlier declaration.
        fileprivate mutating func bindAttributes(of node: Node) {
            var dependencies = Set<String>()
            func bind(_ reference: GeneratedContent.AttributeValue, to declaration: inout Declaration) {
                let name = node.namespace == .html ? reference.name.asciiLowercased : reference.name
                dependencies.insert(name)
                let property = declaration.name
                let value = reference.substituting(node.attributeList[name])
                if let value, let normalized = CSSPropertyValue.normalized(value, for: property),
                    let resolved = CSSParser.expand(
                        name: property,
                        value: normalized,
                        important: declaration.important
                    ).first
                {
                    declaration = resolved
                } else {
                    declaration = Declaration(
                        name: property,
                        value: "unset",
                        important: declaration.important
                    )
                }
            }
            func bindRules(_ rules: inout [SelectorRule]) {
                for index in rules.indices where !rules[index].attributeValues.isEmpty {
                    for (offset, reference) in rules[index].attributeValues {
                        bind(reference, to: &rules[index].declarations[offset])
                    }
                }
            }
            bindRules(&rules)
            for i in scopedRules.indices { bindRules(&scopedRules[i].rules) }
            for index in inline.indices {
                let declaration = inline[index]
                if let reference = GeneratedContent.AttributeValue.parse(
                    declaration.value,
                    for: declaration.name
                ) {
                    bind(reference, to: &inline[index])
                }
            }
            valueAttributes = dependencies
        }

        /// Source order uniquely identifies a selector within one indexed sheet.
        /// Element-specific declarations and additional scopes need their own cascade.
        package func matchesSameRules(as other: MatchedRules) -> Bool {
            scope == other.scope && isHidden == other.isHidden && isHTMLTable == other.isHTMLTable
                && documentPrefersDark == other.documentPrefersDark
                && quirksMode == other.quirksMode
                && (!hasTreeCounting || treeCount == other.treeCount)
                && valueAttributes.isEmpty && other.valueAttributes.isEmpty
                && scopedRules.isEmpty
                && other.scopedRules.isEmpty
                && inline.isEmpty && other.inline.isEmpty
                && presentation.isEmpty && other.presentation.isEmpty
                && rules.count == other.rules.count
                && rules.elementsEqual(other.rules) {
                    $0.sourceOrder == $1.sourceOrder && $0.scopeProximity == $1.scopeProximity
                }
        }
    }

    /// HTML §4.2.5.1. Use the first valid color-scheme in document order.
    private func prefersDarkCanvas(_ root: Node) -> Bool {
        var scheme: String?
        _ = root.firstElementDescendant { node in
            guard node.tag == "meta", node.namespace == .html,
                node["name"]?.asciiLowercased == "color-scheme", let content = node["content"]
            else { return false }
            scheme = CSSPropertyValue.normalizedColorScheme(content)
            return scheme != nil
        }
        return CSSElementContext.usesDarkScheme(scheme, prefersDark: prefersDark)
    }

    /// Matches ordinary element rules or the generated pseudo-element attached
    /// to this element. Generated boxes are layout artifacts, so selectors
    /// continue to match the originating DOM node.
    public func match(_ node: Node, pseudoElement: String? = nil) -> MatchedRules {
        match(node, pseudoElement: pseudoElement, visited: false)
    }

    /// Incrementally parses and indexes one unlayered, unconditional author style rule
    /// without re-indexing existing buckets. Returns its assigned rule ID, or `nil` when
    /// the input requires a full sheet rebuild (at-rules, layers, media, container, scope, etc.).
    package mutating func appendAuthorRule(_ text: String) -> Int? {
        var layers = LayerRegistry()
        let parsed = CSSParser(text, viewportWidth: viewportWidth).parse(origin: .author, layers: &layers)
        guard layers.entries.isEmpty, layers.declarations.isEmpty,
            parsed.registrations.isEmpty, parsed.keyframes.isEmpty, parsed.fontFaces.isEmpty,
            parsed.fontFeatureValues.isEmpty, parsed.counterStyles.isEmpty, parsed.positionTries.isEmpty,
            parsed.rules.count == 1
        else { return nil }
        let rule = parsed.rules[0]
        guard rule.layer == .unlayered, rule.media == nil, rule.containers.isEmpty,
            rule.scopes.isEmpty, !rule.isStartingStyle
        else { return nil }
        ensureUniqueStorage()
        let s = storage
        let ruleID = s.nextStyleRule
        s.nextStyleRule += 1
        var indexed = IndexedRules(
            ordinary: s.rules,
            pseudo: s.pseudoElementRules,
            pseudoContent: s.pseudoElementContentRules,
            slotted: s.slottedRules,
            slottedPseudo: s.slottedPseudoElementRules,
            slottedPseudoContent: s.slottedPseudoElementContentRules,
            part: s.partRulesByName,
            partPseudo: s.partPseudoElementRules,
            partPseudoContent: s.partPseudoElementContentRules,
            startingStyle: s.startingStyleRules,
            startingStylePseudo: s.startingStylePseudoElementRules,
            startingStyleSlotted: s.startingStyleSlottedRules,
            startingStyleSlottedPseudo: s.startingStyleSlottedPseudoElementRules,
            startingStylePart: s.startingStylePartRulesByName,
            startingStylePartPseudo: s.startingStylePartPseudoElementRules,
            pseudoElementsWithContent: s.pseudoElementsWithContent,
            nextSourceOrder: s.nextSourceOrder,
            nextStyleRule: s.nextStyleRule,
            hasContainerQueries: s.hasContainerQueries,
            hasStartingStyle: s.hasStartingStyle,
            hasTreeCountingFunctions: s.hasTreeCountingFunctions
        )
        // Release extra references on `s` so mutations inside `indexRule` stay in place.
        s.rules = RuleBuckets()
        s.pseudoElementRules = [:]
        s.pseudoElementContentRules = [:]
        s.slottedRules = RuleBuckets()
        s.slottedPseudoElementRules = [:]
        s.slottedPseudoElementContentRules = [:]
        s.partRulesByName = [:]
        s.partPseudoElementRules = [:]
        s.partPseudoElementContentRules = [:]
        s.startingStyleRules = RuleBuckets()
        s.startingStylePseudoElementRules = [:]
        s.startingStyleSlottedRules = RuleBuckets()
        s.startingStyleSlottedPseudoElementRules = [:]
        s.startingStylePartRulesByName = [:]
        s.startingStylePartPseudoElementRules = [:]
        s.pseudoElementsWithContent = []
        Self.indexRule(rule, styleRule: ruleID, into: &indexed, actions: &s.userActions)
        s.rules = indexed.ordinary
        s.pseudoElementRules = indexed.pseudo
        s.pseudoElementContentRules = indexed.pseudoContent
        s.slottedRules = indexed.slotted
        s.slottedPseudoElementRules = indexed.slottedPseudo
        s.slottedPseudoElementContentRules = indexed.slottedPseudoContent
        s.partRulesByName = indexed.part
        s.partPseudoElementRules = indexed.partPseudo
        s.partPseudoElementContentRules = indexed.partPseudoContent
        s.startingStyleRules = indexed.startingStyle
        s.startingStylePseudoElementRules = indexed.startingStylePseudo
        s.startingStyleSlottedRules = indexed.startingStyleSlotted
        s.startingStyleSlottedPseudoElementRules = indexed.startingStyleSlottedPseudo
        s.startingStylePartRulesByName = indexed.startingStylePart
        s.startingStylePartPseudoElementRules = indexed.startingStylePartPseudo
        s.pseudoElementsWithContent = indexed.pseudoElementsWithContent
        s.nextSourceOrder = indexed.nextSourceOrder
        s.hasContainerQueries = indexed.hasContainerQueries
        s.hasStartingStyle = indexed.hasStartingStyle
        s.hasTreeCountingFunctions = indexed.hasTreeCountingFunctions
        for selector in rule.selectors where !selector.isUnsupported {
            if let pseudo = selector.pseudoElement, s.ownPseudoElements.insert(pseudo).inserted {
                s.allPseudoElements.insert(pseudo)
                if let bit = KnownPseudoElements.bit(for: pseudo) { s.knownPseudoElements.insert(bit) }
            }
        }
        return ruleID
    }

    /// Incrementally removes all indexed selectors belonging to `styleRule` ID without
    /// altering relative source order or re-indexing remaining rules.
    @discardableResult
    package mutating func deleteAuthorRule(id styleRule: Int) -> Bool {
        ensureUniqueStorage()
        let s = storage
        var removed = s.rules.removeAll(styleRule: styleRule)
        removed += s.slottedRules.removeAll(styleRule: styleRule)
        var touchedPseudos = Set<String>()
        var touchedRulePseudos = Set<String>()
        for pseudo in Array(s.pseudoElementRules.keys) {
            var buckets = s.pseudoElementRules[pseudo]!
            let count = buckets.removeAll(styleRule: styleRule)
            if count > 0 {
                removed += count
                touchedRulePseudos.insert(pseudo)
                s.pseudoElementRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
        }
        for pseudo in Array(s.pseudoElementContentRules.keys) {
            var buckets = s.pseudoElementContentRules[pseudo]!
            let count = buckets.removeAll(styleRule: styleRule)
            if count > 0 {
                touchedPseudos.insert(pseudo)
                s.pseudoElementContentRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
        }
        for pseudo in Array(s.slottedPseudoElementRules.keys) {
            var buckets = s.slottedPseudoElementRules[pseudo]!
            let count = buckets.removeAll(styleRule: styleRule)
            if count > 0 {
                removed += count
                touchedRulePseudos.insert(pseudo)
                s.slottedPseudoElementRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
        }
        for pseudo in Array(s.slottedPseudoElementContentRules.keys) {
            var buckets = s.slottedPseudoElementContentRules[pseudo]!
            let count = buckets.removeAll(styleRule: styleRule)
            if count > 0 {
                touchedPseudos.insert(pseudo)
                s.slottedPseudoElementContentRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
        }
        for name in Array(s.partRulesByName.keys) {
            var list = s.partRulesByName[name]!
            let before = list.count
            list.removeAll { $0.styleRule == styleRule }
            removed += before - list.count
            s.partRulesByName[name] = list.isEmpty ? nil : list
        }
        func prunePartPseudo(
            _ map: inout [String: [String: [SelectorRule]]],
            trackContent: Bool
        ) {
            for pseudo in Array(map.keys) {
                var byName = map[pseudo]!
                var pseudoRemoved = 0
                for name in Array(byName.keys) {
                    var list = byName[name]!
                    let before = list.count
                    list.removeAll { $0.styleRule == styleRule }
                    pseudoRemoved += before - list.count
                    byName[name] = list.isEmpty ? nil : list
                }
                if pseudoRemoved > 0 {
                    if trackContent {
                        touchedPseudos.insert(pseudo)
                    } else {
                        removed += pseudoRemoved
                        touchedRulePseudos.insert(pseudo)
                    }
                    map[pseudo] = byName.isEmpty ? nil : byName
                }
            }
        }
        prunePartPseudo(&s.partPseudoElementRules, trackContent: false)
        prunePartPseudo(&s.partPseudoElementContentRules, trackContent: true)
        if s.hasStartingStyle {
            s.startingStyleRules.removeAll(styleRule: styleRule)
            s.startingStyleSlottedRules.removeAll(styleRule: styleRule)
            for pseudo in Array(s.startingStylePseudoElementRules.keys) {
                var buckets = s.startingStylePseudoElementRules[pseudo]!
                buckets.removeAll(styleRule: styleRule)
                s.startingStylePseudoElementRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
            for pseudo in Array(s.startingStyleSlottedPseudoElementRules.keys) {
                var buckets = s.startingStyleSlottedPseudoElementRules[pseudo]!
                buckets.removeAll(styleRule: styleRule)
                s.startingStyleSlottedPseudoElementRules[pseudo] = buckets.isEmpty ? nil : buckets
            }
            for name in Array(s.startingStylePartRulesByName.keys) {
                var list = s.startingStylePartRulesByName[name]!
                list.removeAll { $0.styleRule == styleRule }
                s.startingStylePartRulesByName[name] = list.isEmpty ? nil : list
            }
            for pseudo in Array(s.startingStylePartPseudoElementRules.keys) {
                var byName = s.startingStylePartPseudoElementRules[pseudo]!
                for name in Array(byName.keys) {
                    var list = byName[name]!
                    list.removeAll { $0.styleRule == styleRule }
                    byName[name] = list.isEmpty ? nil : list
                }
                s.startingStylePartPseudoElementRules[pseudo] = byName.isEmpty ? nil : byName
            }
            s.hasStartingStyle =
                !s.startingStyleRules.isEmpty
                || !s.startingStylePseudoElementRules.isEmpty
                || !s.startingStyleSlottedRules.isEmpty
                || !s.startingStyleSlottedPseudoElementRules.isEmpty
                || !s.startingStylePartRulesByName.isEmpty
                || !s.startingStylePartPseudoElementRules.isEmpty
                || s.shadowSheets.values.contains(where: \.hasStartingStyle)
        }
        for pseudo in touchedPseudos {
            if s.pseudoElementContentRules[pseudo] == nil,
                s.slottedPseudoElementContentRules[pseudo] == nil,
                s.partPseudoElementContentRules[pseudo] == nil
            {
                s.pseudoElementsWithContent.remove(pseudo)
            }
        }
        var pseudoPresenceChanged = false
        for pseudo in touchedRulePseudos {
            if s.pseudoElementRules[pseudo] == nil,
                s.slottedPseudoElementRules[pseudo] == nil,
                s.partPseudoElementRules[pseudo] == nil
            {
                s.ownPseudoElements.remove(pseudo)
                pseudoPresenceChanged = true
            }
        }
        if pseudoPresenceChanged {
            s.rebuildPseudoElementCache()
        }
        return removed > 0
    }

    /// Only box construction can skip a matched pseudo-element's style. CSSOM
    /// still needs its other properties even when no box is generated.
    package func matchGeneratedContent(_ node: Node, pseudoElement: String) -> MatchedRules? {
        guard canMatchGeneratedContent(node, pseudoElement: pseudoElement) else { return nil }
        let matched = match(node, pseudoElement: pseudoElement)
        // Content is not inherited by default, but 'all: inherit' can set it.
        // Inline and presentation declarations only apply to the element itself.
        guard
            matched.rules.contains(where: \.setsContent)
                || matched.scopedRules.contains(where: { $0.rules.contains(where: \.setsContent) })
        else { return nil }
        return matched
    }

    private func canMatchGeneratedContent(_ node: Node, pseudoElement: String) -> Bool {
        guard node.isElement else { return false }
        if shadowSheets.isEmpty {
            guard let buckets = pseudoElementContentRules[pseudoElement] else { return false }
            return hasMatchingContentRule(in: buckets, for: node, host: nil)
        }
        let root = node.root(composed: false)
        let inShadow = root.shadowOptions != nil
        let local = inShadow ? shadowSheets[ObjectIdentifier(root)] : nil
        if inShadow {
            if let local {
                if let buckets = local.pseudoElementContentRules[pseudoElement],
                    local.hasMatchingContentRule(
                        in: buckets,
                        for: node,
                        host: root.documentFragmentHost
                    )
                {
                    return true
                }
            } else if let buckets = pseudoElementContentRules[pseudoElement],
                hasMatchingContentRule(
                    in: buckets,
                    for: node,
                    host: root.documentFragmentHost,
                    userAgentOnly: true
                )
            {
                return true
            }
        } else if let buckets = pseudoElementContentRules[pseudoElement],
            hasMatchingContentRule(in: buckets, for: node, host: nil)
        {
            return true
        }
        if let shadow = node.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)],
            let buckets = inner.pseudoElementContentRules[pseudoElement],
            inner.hasMatchingContentRule(in: buckets, for: node, host: node)
        {
            return true
        }
        var slot = node.assignedSlot
        while let currentSlot = slot {
            let slotRoot = currentSlot.root(composed: false)
            if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)],
                let buckets = slotSheet.slottedPseudoElementContentRules[pseudoElement],
                buckets.containsCandidate(
                    for: node,
                    where: { rule in
                        !rule.isStartingStyle
                            && rule.mediaMatches(slotSheet.viewportWidth, height: slotSheet.viewportHeight)
                            && rule.selector.matchesSlotted(
                                node,
                                slot: currentSlot,
                                shadowHost: slotRoot.documentFragmentHost
                            )
                    }
                )
            {
                return true
            }
            slot = currentSlot.assignedSlot
        }
        if inShadow, let partAttr = node.attributeList["part"], !partAttr.isEmpty {
            var exposed = Set<String>()
            forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
            var currentShadowRoot: Node? = root
            while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                let host = shadowRoot.documentFragmentHost
            {
                let outerRoot = host.root(composed: false)
                let outerInShadow = outerRoot.shadowOptions != nil
                let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                if let outerSheet, let byName = outerSheet.partPseudoElementContentRules[pseudoElement] {
                    let outerHost = outerInShadow ? outerRoot.documentFragmentHost : nil
                    for token in exposed {
                        guard let candidates = byName[token] else { continue }
                        if candidates.contains(where: { rule in
                            !rule.isStartingStyle
                                && rule.mediaMatches(
                                    outerSheet.viewportWidth,
                                    height: outerSheet.viewportHeight
                                )
                                && rule.selector.matchesPart(
                                    node,
                                    host: host,
                                    exposedParts: exposed,
                                    outerShadowHost: outerHost
                                )
                        }) {
                            return true
                        }
                    }
                }
                if outerInShadow, let exportAttr = host.attributeList["exportparts"], !exportAttr.isEmpty {
                    exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                    currentShadowRoot = outerRoot
                } else {
                    break
                }
            }
        }
        return false
    }

    private func hasMatchingContentRule(
        in buckets: RuleBuckets,
        for node: Node,
        host: Node?,
        userAgentOnly: Bool = false
    ) -> Bool {
        var ancestors = AncestorCheck(node, shadowHost: host)
        return buckets.containsCandidate(for: node) { rule in
            if rule.isStartingStyle { return false }
            if userAgentOnly, rule.origin != .userAgent, rule.origin != .user { return false }
            if !rule.mediaMatches(viewportWidth, height: viewportHeight) { return false }
            guard ancestors.mayMatch(rule.selector) else { return false }
            if rule.scopes.isEmpty {
                return rule.selector.matchesOriginating(node, shadowHost: host, visited: false)
            }
            return Self.matchScopes(
                rule.scopes,
                for: node,
                selector: rule.selector,
                shadowHost: host,
                visited: false
            ) != nil
        }
    }

    private func hasMatchingStartingStyle(
        for node: Node,
        pseudoElement: String?,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> Bool {
        if pseudoElement != nil, !node.isElement { return false }
        if shadowSheets.isEmpty {
            let buckets =
                pseudoElement.flatMap { startingStylePseudoElementRules[$0] }
                ?? (pseudoElement == nil ? startingStyleRules : nil)
            guard let buckets, !buckets.isEmpty else { return false }
            return hasMatchingStartingStyleRule(
                in: buckets,
                for: node,
                host: nil,
                containers: containers,
                rootFontSize: rootFontSize
            )
        }
        let root = node.root(composed: false)
        let inShadow = root.shadowOptions != nil
        let local = inShadow ? shadowSheets[ObjectIdentifier(root)] : nil
        if inShadow {
            if let local {
                let buckets =
                    pseudoElement.flatMap { local.startingStylePseudoElementRules[$0] }
                    ?? (pseudoElement == nil ? local.startingStyleRules : nil)
                if let buckets, !buckets.isEmpty,
                    local.hasMatchingStartingStyleRule(
                        in: buckets,
                        for: node,
                        host: root.documentFragmentHost,
                        containers: containers,
                        rootFontSize: rootFontSize
                    )
                {
                    return true
                }
            } else {
                let buckets =
                    pseudoElement.flatMap { startingStylePseudoElementRules[$0] }
                    ?? (pseudoElement == nil ? startingStyleRules : nil)
                if let buckets, !buckets.isEmpty,
                    hasMatchingStartingStyleRule(
                        in: buckets,
                        for: node,
                        host: root.documentFragmentHost,
                        userAgentOnly: true,
                        containers: containers,
                        rootFontSize: rootFontSize
                    )
                {
                    return true
                }
            }
        } else {
            let buckets =
                pseudoElement.flatMap { startingStylePseudoElementRules[$0] }
                ?? (pseudoElement == nil ? startingStyleRules : nil)
            if let buckets, !buckets.isEmpty,
                hasMatchingStartingStyleRule(
                    in: buckets,
                    for: node,
                    host: nil,
                    containers: containers,
                    rootFontSize: rootFontSize
                )
            {
                return true
            }
        }
        if let shadow = node.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
            let buckets =
                pseudoElement.flatMap { inner.startingStylePseudoElementRules[$0] }
                ?? (pseudoElement == nil ? inner.startingStyleRules : nil)
            if let buckets, !buckets.isEmpty,
                inner.hasMatchingStartingStyleRule(
                    in: buckets,
                    for: node,
                    host: node,
                    containers: containers,
                    rootFontSize: rootFontSize
                )
            {
                return true
            }
        }
        if node.isElement {
            var slot = node.assignedSlot
            while let currentSlot = slot {
                let slotRoot = currentSlot.root(composed: false)
                if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)] {
                    let buckets =
                        pseudoElement.flatMap { slotSheet.startingStyleSlottedPseudoElementRules[$0] }
                        ?? (pseudoElement == nil ? slotSheet.startingStyleSlottedRules : nil)
                    if let buckets, !buckets.isEmpty {
                        let viewport = CGSize(
                            width: slotSheet.viewportWidth,
                            height: slotSheet.viewportHeight ?? .nan
                        )
                        if buckets.containsCandidate(
                            for: node,
                            where: { rule in
                                rule.mediaMatches(slotSheet.viewportWidth, height: slotSheet.viewportHeight)
                                    && rule.containerMatches(
                                        containers,
                                        rootFontSize: rootFontSize,
                                        viewport: viewport
                                    )
                                    && rule.selector.matchesSlotted(
                                        node,
                                        slot: currentSlot,
                                        shadowHost: slotRoot.documentFragmentHost
                                    )
                            }
                        ) {
                            return true
                        }
                    }
                }
                slot = currentSlot.assignedSlot
            }
        }
        if inShadow, node.isElement, let partAttr = node.attributeList["part"], !partAttr.isEmpty {
            var exposed = Set<String>()
            forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
            var currentShadowRoot: Node? = root
            while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                let host = shadowRoot.documentFragmentHost
            {
                let outerRoot = host.root(composed: false)
                let outerInShadow = outerRoot.shadowOptions != nil
                let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                if let outerSheet {
                    let byName =
                        pseudoElement.flatMap { outerSheet.startingStylePartPseudoElementRules[$0] }
                        ?? (pseudoElement == nil ? outerSheet.startingStylePartRulesByName : nil)
                    if let byName, !byName.isEmpty {
                        let outerHost = outerInShadow ? outerRoot.documentFragmentHost : nil
                        let viewport = CGSize(
                            width: outerSheet.viewportWidth,
                            height: outerSheet.viewportHeight ?? .nan
                        )
                        for token in exposed {
                            guard let candidates = byName[token] else { continue }
                            if candidates.contains(where: { rule in
                                rule.mediaMatches(
                                    outerSheet.viewportWidth,
                                    height: outerSheet.viewportHeight
                                )
                                    && rule.containerMatches(
                                        containers,
                                        rootFontSize: rootFontSize,
                                        viewport: viewport
                                    )
                                    && rule.selector.matchesPart(
                                        node,
                                        host: host,
                                        exposedParts: exposed,
                                        outerShadowHost: outerHost
                                    )
                            }) {
                                return true
                            }
                        }
                    }
                }
                if outerInShadow, let exportAttr = host.attributeList["exportparts"], !exportAttr.isEmpty {
                    exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                    currentShadowRoot = outerRoot
                } else {
                    break
                }
            }
        }
        return false
    }

    private func hasMatchingStartingStyleRule(
        in buckets: RuleBuckets,
        for node: Node,
        host: Node?,
        userAgentOnly: Bool = false,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> Bool {
        let viewport = CGSize(width: viewportWidth, height: viewportHeight ?? .nan)
        var ancestors = AncestorCheck(node, shadowHost: host)
        var context = MatchContext(
            scope: nil,
            shadowHost: host,
            visitedLink: nil,
            isQuirksMode: node.nodeDocument?.quirksMode == true,
            cacheClassesFor: node
        )
        return buckets.containsCandidate(for: node) { rule in
            if userAgentOnly, rule.origin != .userAgent, rule.origin != .user { return false }
            if !rule.mediaMatches(viewportWidth, height: viewportHeight) { return false }
            if !rule.containerMatches(containers, rootFontSize: rootFontSize, viewport: viewport) {
                return false
            }
            guard ancestors.mayMatch(rule.selector) else { return false }
            if rule.scopes.isEmpty {
                return rule.selector.matchesOriginating(node, context: &context)
            }
            return Self.matchScopes(
                rule.scopes,
                for: node,
                selector: rule.selector,
                shadowHost: host,
                visited: false
            ) != nil
        }
    }

    /// Keep history-dependent selector matches out of style queries, layout,
    /// resource discovery and the ordinary matched-rule cache.
    package func visitedTextColor(
        for node: Node,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot]
    ) -> String? {
        let rules = match(node, pseudoElement: nil, visited: true)
        return style(for: rules, inheriting: parent, containers: containers)["color"]
    }

    private func match(
        _ node: Node,
        pseudoElement: String?,
        visited: Bool,
        includeStartingStyle: Bool = false
    ) -> MatchedRules {
        let root = node.root(composed: false)
        let inShadow = root.shadowOptions != nil
        let scope = inShadow ? ObjectIdentifier(root) : nil
        let local = scope.flatMap { shadowSheets[$0] }
        let ownRules: [SelectorRule]
        if inShadow {
            if let local {
                ownRules = local.matchedRules(
                    for: node,
                    pseudoElement: pseudoElement,
                    host: root.documentFragmentHost,
                    visited: visited,
                    includeStartingStyle: includeStartingStyle
                )
            } else {
                // CSS Scoping §3: user-agent and user rules still apply inside
                // shadow trees even when no shadow-scoped author sheet exists.
                ownRules = matchedRules(
                    for: node,
                    pseudoElement: pseudoElement,
                    host: root.documentFragmentHost,
                    visited: visited,
                    userAgentOnly: true,
                    includeStartingStyle: includeStartingStyle
                )
            }
        } else {
            ownRules = matchedRules(
                for: node,
                pseudoElement: pseudoElement,
                host: nil,
                visited: visited,
                includeStartingStyle: includeStartingStyle
            )
        }
        var result = MatchedRules(
            scope: local == nil ? nil : scope,
            rules: ownRules,
            inline: pseudoElement == nil ? node.attributeList["style"].map(CSSParser.declarations) ?? [] : [],
            presentation: pseudoElement == nil ? presentationDeclarations(node) : [],
            documentPrefersDark: pseudoElement == nil && node.tag == "html" && node.namespace == .html
                && prefersDarkCanvas(node),
            isHTMLTable: pseudoElement == nil && node.namespace == .html && node.tag == "table",
            quirksMode: node.nodeDocument?.quirksMode == true,
            treeCount: Self.treeCount(for: node),
            hasTreeCounting: hasTreeCountingFunctions || (local?.hasTreeCountingFunctions ?? false)
        )
        if !node.hidingReasons.isEmpty {
            result.isHidden = pseudoElement == nil
        } else if !inShadow, let userStyles {
            result.isHidden = userStyles.hides(node, pseudoElement: pseudoElement)
        }
        // A nested component is both an element in its parent's tree and
        // the host in its own. Each tree contributes rules independently.
        if let shadow = node.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
            let hostMatched = inner.matchedRules(
                for: node,
                pseudoElement: pseudoElement,
                host: node,
                includeStartingStyle: includeStartingStyle
            )
            if !hostMatched.isEmpty {
                result.scopedRules.append(.init(rules: hostMatched, contextOrder: 1, fromHost: true))
            }
        }
        // CSS Scoping §3.2: match `::slotted()` rules from shadow trees the element is slotted into.
        if !shadowSheets.isEmpty, node.isElement {
            var slot = node.assignedSlot
            var depth = 1
            while let currentSlot = slot {
                let slotRoot = currentSlot.root(composed: false)
                if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)] {
                    let matched = slotSheet.matchedSlottedRules(
                        for: node,
                        slot: currentSlot,
                        pseudoElement: pseudoElement,
                        host: slotRoot.documentFragmentHost,
                        includeStartingStyle: includeStartingStyle
                    )
                    if !matched.isEmpty {
                        result.scopedRules.append(
                            .init(rules: matched, contextOrder: depth, fromHost: false)
                        )
                    }
                }
                slot = currentSlot.assignedSlot
                depth += 1
            }
        }
        // CSS Shadow Parts §2: match `::part()` rules from outer trees (including `exportparts`).
        if inShadow, node.isElement, let partAttr = node.attributeList["part"], !partAttr.isEmpty {
            var exposed = Set<String>()
            forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
            var currentShadowRoot: Node? = root
            var depth = -1
            while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                let host = shadowRoot.documentFragmentHost
            {
                let outerRoot = host.root(composed: false)
                let outerInShadow = outerRoot.shadowOptions != nil
                let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                if let outerSheet {
                    let matched = outerSheet.matchedPartRules(
                        for: node,
                        host: host,
                        exposedParts: exposed,
                        pseudoElement: pseudoElement,
                        outerShadowHost: outerInShadow ? outerRoot.documentFragmentHost : nil,
                        includeStartingStyle: includeStartingStyle
                    )
                    if !matched.isEmpty {
                        result.scopedRules.append(
                            .init(rules: matched, contextOrder: depth, fromHost: false)
                        )
                    }
                }
                if outerInShadow, let exportAttr = host.attributeList["exportparts"], !exportAttr.isEmpty {
                    exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                    currentShadowRoot = outerRoot
                    depth -= 1
                } else {
                    break
                }
            }
        }
        result.bindAttributes(of: node)
        return result
    }

    private func matchedRules(
        for node: Node,
        pseudoElement: String?,
        host: Node?,
        visited: Bool = false,
        userAgentOnly: Bool = false,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let buckets: RuleBuckets
        if let pseudoElement {
            guard node.isElement, let pseudoBuckets = pseudoElementRules[pseudoElement] else { return [] }
            buckets = pseudoBuckets
        } else {
            buckets = rules
        }
        guard !buckets.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        var ancestors = AncestorCheck(node, shadowHost: host)
        var context = MatchContext(
            scope: nil,
            shadowHost: host,
            visitedLink: visited ? node : nil,
            isQuirksMode: node.nodeDocument?.quirksMode == true,
            cacheClassesFor: node
        )
        buckets.forEachCandidate(for: node) { rule in
            if rule.isStartingStyle, !includeStartingStyle { return }
            if userAgentOnly, rule.origin != .userAgent, rule.origin != .user { return }
            guard ancestors.mayMatch(rule.selector) else { return }
            if rule.scopes.isEmpty {
                if rule.selector.matchesOriginating(node, context: &context) {
                    matches.append(rule)
                }
            } else if let proximity = Self.matchScopes(
                rule.scopes,
                for: node,
                selector: rule.selector,
                shadowHost: host,
                visited: visited
            ) {
                var matchedRule = rule
                matchedRule.scopeProximity = proximity
                matches.append(matchedRule)
            }
        }
        // Each index bucket is ordered, but matches can come from several buckets.
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    /// CSS Scoping 1 §2.5: evaluates `@scope` boundaries and returns the hop distance from `node`
    /// to its nearest matching innermost scope root, or `nil` if `node` is outside scope.
    private static func matchScopes(
        _ scopes: [ScopeCondition],
        for node: Node,
        selector: Selector,
        shadowHost: Node?,
        visited: Bool
    ) -> Int? {
        var chain: [Node] = []
        var current: Node? = node
        while let element = current {
            if element.isElement { chain.append(element) }
            if let shadowHost {
                if element === shadowHost { break }
                current = element.parent === shadowHost.shadowRoot ? shadowHost : element.parent
            } else {
                current = element.parent
            }
        }
        guard !chain.isEmpty else { return nil }

        func isScopeRoot(_ condition: ScopeCondition, at rootIndex: Int) -> Bool {
            let root = chain[rootIndex]
            if let start = condition.start {
                guard
                    start.contains(where: {
                        $0.matchesOriginating(root, shadowHost: shadowHost, visited: visited)
                    })
                else { return false }
            } else if let implicitRoot = condition.implicitRoot {
                guard ObjectIdentifier(root) == implicitRoot else { return false }
            } else {
                guard rootIndex == chain.count - 1 else { return false }
            }
            if let end = condition.end {
                for index in 0...rootIndex {
                    if end.contains(where: {
                        $0.matchesOriginating(
                            chain[index],
                            scope: root,
                            shadowHost: shadowHost,
                            visited: visited
                        )
                    }) {
                        return false
                    }
                }
            }
            return true
        }

        func outerScopesHold(from scopeIndex: Int, minRootIndex: Int) -> Bool {
            guard scopeIndex >= 0 else { return true }
            let condition = scopes[scopeIndex]
            for index in minRootIndex..<chain.count where isScopeRoot(condition, at: index) {
                if outerScopesHold(from: scopeIndex - 1, minRootIndex: index) { return true }
            }
            return false
        }

        let innermost = scopes[scopes.count - 1]
        for rootIndex in chain.indices where isScopeRoot(innermost, at: rootIndex) {
            guard
                selector.matchesOriginating(
                    node,
                    scope: chain[rootIndex],
                    shadowHost: shadowHost,
                    visited: visited
                )
            else { continue }
            if scopes.count == 1 || outerScopesHold(from: scopes.count - 2, minRootIndex: rootIndex) {
                return rootIndex
            }
        }
        return nil
    }

    private func matchedSlottedRules(
        for node: Node,
        slot: Node,
        pseudoElement: String?,
        host: Node?,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let buckets: RuleBuckets
        if let pseudoElement {
            guard let pseudoBuckets = slottedPseudoElementRules[pseudoElement] else { return [] }
            buckets = pseudoBuckets
        } else {
            buckets = slottedRules
        }
        guard !buckets.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        buckets.forEachCandidate(for: node) { rule in
            if rule.isStartingStyle, !includeStartingStyle { return }
            if rule.selector.matchesSlotted(node, slot: slot, shadowHost: host) {
                matches.append(rule)
            }
        }
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    private func matchedPartRules(
        for partElement: Node,
        host: Node,
        exposedParts: Set<String>,
        pseudoElement: String?,
        outerShadowHost: Node?,
        includeStartingStyle: Bool = false
    ) -> [SelectorRule] {
        let byName: [String: [SelectorRule]]
        if let pseudoElement {
            guard let pseudoMap = partPseudoElementRules[pseudoElement] else { return [] }
            byName = pseudoMap
        } else {
            byName = partRulesByName
        }
        guard !byName.isEmpty else { return [] }
        var matches: [SelectorRule] = []
        for token in exposedParts {
            guard let candidates = byName[token] else { continue }
            for rule in candidates
            where (includeStartingStyle || !rule.isStartingStyle)
                && rule.selector.matchesPart(
                    partElement,
                    host: host,
                    exposedParts: exposedParts,
                    outerShadowHost: outerShadowHost
                )
            {
                matches.append(rule)
            }
        }
        if matches.count > 1 {
            matches.sort { $0.sourceOrder < $1.sourceOrder }
        }
        return matches
    }

    /// CSS Shadow Parts §3: maps exposed part names through a host's `exportparts`
    /// comma-separated `ident` / `inner : outer` list.
    static func mappedExportParts(_ exposed: Set<String>, exportAttr: String) -> Set<String> {
        var result = Set<String>()
        for entry in exportAttr.split(separator: ",") {
            let trimmed = entry.trimmingASCIIWhitespaceSlice()
            guard !trimmed.isEmpty else { continue }
            if let colon = trimmed.firstIndex(of: ":") {
                let inner = String(trimmed[..<colon].trimmingASCIIWhitespaceSlice())
                let outer = String(trimmed[trimmed.index(after: colon)...].trimmingASCIIWhitespaceSlice())
                if !inner.isEmpty, !outer.isEmpty, exposed.contains(inner) {
                    result.insert(outer)
                }
            } else {
                let name = String(trimmed)
                if exposed.contains(name) {
                    result.insert(name)
                }
            }
        }
        return result
    }

    package func hasHighlightStyle(named name: String) -> Bool {
        pseudoElementRules["highlight(\(name))"] != nil
    }

    /// Resolve highlight colors for a DOM element after its ordinary style.
    package func selectionStyle(
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle = SelectionStyle()
    ) -> SelectionStyle {
        highlightStyle(
            pseudoElement: "selection",
            for: node,
            originatingStyle: originatingStyle,
            inheriting: parent
        )
    }

    /// Resolve `::highlight(<name>)` colors for a DOM element after its ordinary style.
    package func highlightStyle(
        named name: String,
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle = SelectionStyle()
    ) -> SelectionStyle {
        highlightStyle(
            pseudoElement: "highlight(\(name))",
            for: node,
            originatingStyle: originatingStyle,
            inheriting: parent
        )
    }

    private func highlightStyle(
        pseudoElement: String,
        for node: Node,
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle
    ) -> SelectionStyle {
        let matched = match(node, pseudoElement: pseudoElement)
        guard !matched.isEmpty else { return parent }
        var candidates = cascadeCandidates(for: matched) { declaration in
            let name = declaration.name
            return name == "all" || name == "color" || name == "background-color" || name.hasPrefix("--")
        }
        if let resets = candidates.removeValue(forKey: "all") {
            applyAll(resets, to: &candidates, inheriting: originatingStyle, highlight: true)
        }
        let rollback = SubstitutedRollback { candidates[$0] ?? [] }
        return SelectionStyle(
            declarations: candidates.compactMapValues { Candidate.winner($0)?.declaration },
            originatingStyle: originatingStyle,
            inheriting: parent,
            registrations: registeredProperties,
            isDark: originatingStyle.usesDarkColorScheme,
            rollBack: rollback.next
        )
    }

    private func cascadeCandidates(
        for matched: MatchedRules,
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16,
        including includes: (Declaration) -> Bool = { _ in true }
    ) -> [String: [Candidate]] {
        var candidates: [String: [Candidate]] = [:]
        if matched.isHidden, includes(Candidate.hiding.declaration) {
            candidates["display"] = [.hiding]
        }
        // HTML §15.3.10: quirks-mode tables reset inherited typography and alignment.
        if matched.isHTMLTable && matched.quirksMode {
            for declaration in tableQuirksResetDeclarations where includes(declaration) {
                candidates[declaration.name, default: []].append(
                    Candidate(
                        declaration: declaration,
                        layer: .unlayered,
                        inline: false,
                        origin: .userAgent,
                        specificity: 0,
                        order: 0
                    )
                )
            }
        }
        // SVG 2 §6.6. Presentation attributes precede every author rule, including layered rules.
        for declaration in matched.presentation where includes(declaration) {
            candidates[declaration.name, default: []].append(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: false,
                    origin: .presentation,
                    specificity: 0,
                    order: 0
                )
            )
        }
        var sourceOrder = 0
        func appendRules(_ rules: [SelectorRule], contextOrder: Int, fromHost: Bool) {
            for rule in rules
            where rule.mediaMatches(viewportWidth, height: viewportHeight)
                && rule.containerMatches(
                    containers,
                    rootFontSize: rootFontSize,
                    viewport: CGSize(width: viewportWidth, height: viewportHeight ?? .nan)
                )
            {
                let specificity = rule.selector.specificity
                for declaration in rule.declarations where includes(declaration) {
                    sourceOrder += 1
                    candidates[declaration.name, default: []].append(
                        Candidate(
                            declaration: declaration,
                            layer: rankedLayer(rule.layer, origin: rule.origin),
                            inline: false,
                            origin: rule.origin,
                            specificity: specificity,
                            scopeProximity: rule.scopeProximity,
                            order: sourceOrder,
                            rule: rule.styleRule,
                            contextOrder: contextOrder,
                            fromHost: fromHost
                        )
                    )
                }
            }
        }
        appendRules(matched.rules, contextOrder: 0, fromHost: false)
        for scoped in matched.scopedRules {
            appendRules(scoped.rules, contextOrder: scoped.contextOrder, fromHost: scoped.fromHost)
        }
        for declaration in matched.inline where includes(declaration) {
            sourceOrder += 1
            candidates[declaration.name, default: []].append(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: true,
                    origin: .author,
                    specificity: 1_000_000,
                    order: sourceOrder
                )
            )
        }
        return candidates
    }

    /// CSS Cascade §3.2. A reset can affect only properties declared here
    /// or supplied by the parent. Keep its original rank and source order.
    private func applyAll(
        _ declarations: [Candidate],
        to candidates: inout [String: [Candidate]],
        inheriting parent: ComputedStyle,
        highlight: Bool = false
    ) {
        var resets = declarations
        // Custom properties are independent of the reset. Resolve a pending
        // substitution once before deciding which layer or origin it affects.
        if resets.contains(where: { $0.declaration.value.contains("(") }) {
            let custom = candidates.filter { $0.key.hasPrefix("--") }
            // Custom properties keep their tokens.
            var needingElement: [String] = []
            let values = cascadedValues(custom, inheriting: parent, needingElement: &needingElement)
            for index in resets.indices where resets[index].declaration.value.contains("(") {
                var resolver = CustomPropertyResolver(
                    values: values.customProperties,
                    registrations: registeredProperties
                )
                let value = resolver.substituting(resets[index].declaration.value)?.lowercased() ?? ""
                resets[index].declaration = Declaration(
                    name: "all",
                    value: CSSPropertyValue.cssWideKeywords.contains(value) ? value : "unset",
                    important: resets[index].important
                )
            }
        }
        var properties: Set<String> =
            highlight
            ? ["color", "background-color"] : Set(candidates.keys).union(parent.names)
        if !highlight { properties.insert("color") }
        for name in properties
        where name != "direction" && name != "unicode-bidi" && !name.hasPrefix("--") {
            candidates[name, default: []] += resets
        }
    }

    /// Flat single-pass cascade that tracks only the winning candidate per property.
    /// Falls back to per-property history only when a keyword that rolls back or an `all` declaration appears.
    private func cascadeWinners(
        for matched: MatchedRules,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> (winners: [String: Candidate], hasAll: Bool) {
        var winners: [String: Candidate] = [:]
        var needsHistory = Set<String>()
        var hasAll = false

        @inline(__always)
        func record(_ candidate: Candidate) {
            let name = candidate.declaration.name
            if name == "all" {
                hasAll = true
                return
            }
            if candidate.declaration.wideKeyword?.rollsBack == true { needsHistory.insert(name) }
            if let existing = winners[name] {
                if existing.precedes(candidate) { winners[name] = candidate }
            } else {
                winners[name] = candidate
            }
        }

        if matched.isHidden { record(.hiding) }
        // HTML §15.3.10: quirks-mode tables reset inherited typography and alignment.
        if matched.isHTMLTable && matched.quirksMode {
            for declaration in tableQuirksResetDeclarations {
                record(
                    Candidate(
                        declaration: declaration,
                        layer: .unlayered,
                        inline: false,
                        origin: .userAgent,
                        specificity: 0,
                        order: 0
                    )
                )
            }
        }
        // SVG 2 §6.6. Presentation attributes precede every author rule, including layered rules.
        for declaration in matched.presentation {
            record(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: false,
                    origin: .presentation,
                    specificity: 0,
                    order: 0
                )
            )
        }
        var sourceOrder = 0
        func appendRules(_ rules: [SelectorRule], contextOrder: Int, fromHost: Bool) {
            for rule in rules
            where rule.mediaMatches(viewportWidth, height: viewportHeight)
                && rule.containerMatches(
                    containers,
                    rootFontSize: rootFontSize,
                    viewport: CGSize(width: viewportWidth, height: viewportHeight ?? .nan)
                )
            {
                let specificity = rule.selector.specificity
                for declaration in rule.declarations {
                    sourceOrder += 1
                    record(
                        Candidate(
                            declaration: declaration,
                            layer: rankedLayer(rule.layer, origin: rule.origin),
                            inline: false,
                            origin: rule.origin,
                            specificity: specificity,
                            scopeProximity: rule.scopeProximity,
                            order: sourceOrder,
                            rule: rule.styleRule,
                            contextOrder: contextOrder,
                            fromHost: fromHost
                        )
                    )
                }
            }
        }
        appendRules(matched.rules, contextOrder: 0, fromHost: false)
        for scoped in matched.scopedRules {
            appendRules(scoped.rules, contextOrder: scoped.contextOrder, fromHost: scoped.fromHost)
        }
        for declaration in matched.inline {
            sourceOrder += 1
            record(
                Candidate(
                    declaration: declaration,
                    layer: .unlayered,
                    inline: true,
                    origin: .author,
                    specificity: 1_000_000,
                    order: sourceOrder
                )
            )
        }
        if !hasAll && !needsHistory.isEmpty {
            let history = cascadeCandidates(
                for: matched,
                containers: containers,
                rootFontSize: rootFontSize
            ) { needsHistory.contains($0.name) }
            for name in needsHistory {
                if let resolved = Candidate.winner(history[name] ?? []) {
                    winners[name] = resolved
                } else {
                    winners.removeValue(forKey: name)
                }
            }
        }
        return (winners, hasAll)
    }

    private func cascadedValues(
        _ candidates: [String: [Candidate]],
        inheriting parent: ComputedStyle,
        needingElement: inout [String]
    ) -> ComputedStyle {
        var winners: [String: Candidate] = [:]
        winners.reserveCapacity(candidates.count)
        for (name, choices) in candidates {
            winners[name] = Candidate.winner(choices)
        }
        return cascadedValues(winners: winners, inheriting: parent, needingElement: &needingElement) {
            candidates[$0] ?? []
        }
    }

    /// `history` supplies every candidate of a property, for a substitution that rolls back.
    /// `needingElement` receives the properties whose values `CSSElementContext` has to compute.
    private func cascadedValues(
        winners: [String: Candidate],
        inheriting parent: ComputedStyle,
        needingElement: inout [String],
        history: (String) -> [Candidate]
    ) -> ComputedStyle {
        let hasRegistrations = !registeredProperties.isEmpty
        // Inherited values and custom properties share parent storage in O(1) with zero allocation.
        var result = parent.inherited
        if hasRegistrations {
            for (name, registration) in registeredProperties {
                if !registration.inherits || result[name] == nil {
                    result[name] = registration.initialValue
                    if registration.needsElement(result[name]) { needingElement.append(name) }
                }
            }
        }
        var deferred: [Declaration] = []
        for (name, winner) in winners {
            // CSS Positioned Layout 4 §3.4. Model the UA's universal overlay: none !important
            // as the implicit initial value so ordinary elements need no extra rule or storage.
            if name == "overlay" && winner.origin != .userAgent { continue }
            let declaration = winner.declaration
            let slot = declaration.name == name ? declaration.styleSlot : StylePropertySlot.classify(name)
            switch declaration.wideKeyword {
            case .inherit:
                let inheritedValue =
                    parent.get(name, slot: slot)
                    ?? (hasRegistrations ? registeredProperties[name]?.initialValue : nil)
                result.set(name, slot: slot, to: inheritedValue)
                if hasRegistrations, let registration = registeredProperties[name],
                    registration.needsElement(inheritedValue)
                {
                    needingElement.append(name)
                }
            case .initial:
                let initialValue =
                    slot == .color
                    ? "black"
                    : (hasRegistrations ? registeredProperties[name]?.initialValue : nil)
                result.set(name, slot: slot, to: initialValue)
                if hasRegistrations, let registration = registeredProperties[name],
                    registration.needsElement(initialValue)
                {
                    needingElement.append(name)
                }
            case .unset:
                let registration = hasRegistrations ? registeredProperties[name] : nil
                let inherits = registration?.inherits ?? slot.isInherited
                let unsetValue =
                    (inherits ? parent.get(name, slot: slot) : nil) ?? registration?.initialValue
                result.set(name, slot: slot, to: unsetValue)
                if let registration, registration.needsElement(unsetValue) {
                    needingElement.append(name)
                }
            case .revert, .revertLayer, .revertRule:
                break
            case nil:
                if declaration.hasSubstitution {
                    // Only custom properties must be visible in `result.customProperties` before
                    // `resolveVariables`; writing raw `var(...)` strings into non-custom slots
                    // forces CoW copies and extra-map pollution that `resolveVariables` immediately overwrites.
                    if slot == .custom {
                        result.set(name, slot: .custom, to: declaration.value)
                    }
                    deferred.append(declaration)
                } else if hasRegistrations, let registration = registeredProperties[name] {
                    let resolvedValue =
                        registration.normalizedValue(declaration.value)
                        ?? (registration.inherits ? parent.get(name, slot: slot) : nil)
                        ?? registration.initialValue
                    result.set(name, slot: slot, to: resolvedValue)
                    if registration.needsElement(resolvedValue) { needingElement.append(name) }
                } else {
                    result.setParsed(
                        name,
                        slot: slot,
                        value: declaration.value,
                        parsed: declaration.name == name ? declaration.parsedValue : nil
                    )
                    if declaration.needsElement { needingElement.append(name) }
                }
            }
        }
        if !deferred.isEmpty {
            withoutActuallyEscaping(history) {
                resolveVariables(
                    deferred,
                    in: &result,
                    inheriting: parent,
                    needingElement: &needingElement,
                    rollback: SubstitutedRollback(history: $0)
                )
            }
        }
        return result
    }

    public func style(for matched: MatchedRules, inheriting parent: ComputedStyle) -> ComputedStyle {
        style(for: matched, inheriting: parent, containers: [])
    }

    package func style(
        for matched: MatchedRules,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot],
        rootFontSize: Double = 16
    ) -> ComputedStyle {
        if let scope = matched.scope, let sheet = shadowSheets[scope] {
            return sheet.style(
                for: matched,
                inheriting: parent,
                containers: containers,
                rootFontSize: rootFontSize
            )
        }
        if matched.isEmpty && !matched.isHTMLTable && registeredProperties.isEmpty
            && !parent.hasUnnormalizedFontWidth && !parent.hasUnnormalizedFontWeight
            && parent.textAlignValue != .matchParent
        {
            return parent.inherited
        }
        var result: ComputedStyle
        var needingElement: [String] = []
        let cascade = cascadeWinners(
            for: matched,
            containers: containers,
            rootFontSize: rootFontSize
        )
        var winners = cascade.winners
        if cascade.hasAll {
            var candidates = cascadeCandidates(
                for: matched,
                containers: containers,
                rootFontSize: rootFontSize
            )
            if let resets = candidates.removeValue(forKey: "all") {
                applyAll(resets, to: &candidates, inheriting: parent)
            }
            result = cascadedValues(candidates, inheriting: parent, needingElement: &needingElement)
            for name in ["font-family", "font-size", "padding-left", "padding-right", "text-align"] {
                winners[name] = Candidate.winner(candidates[name] ?? [])
            }
        } else {
            result = cascadedValues(
                winners: winners,
                inheriting: parent,
                needingElement: &needingElement
            ) { name in
                cascadeCandidates(for: matched, containers: containers, rootFontSize: rootFontSize) {
                    $0.name == name
                }[name] ?? []
            }
        }
        result.prefersDark.user = prefersDark
        if matched.documentPrefersDark { result.prefersDark.document = true }
        let fontSize = winners["font-size"]?.declaration
        if fontSize != nil || winners["font-family"] != nil {
            CSSFontSize.compute(in: &result, inheriting: parent, declaration: fontSize)
        } else {
            result.fontSizeBasis = parent.fontSizeBasis
        }
        if !needingElement.isEmpty {
            let element = elementContext(
                for: result,
                inheriting: parent,
                containers: containers,
                rootFontSize: rootFontSize,
                treeCount: matched.treeCount
            )
            // Compute `color` before registered custom properties so `<color>` values using `currentColor`
            // observe the element's final computed color (e.g. after `light-dark()`).
            var computedColor = false
            for name in needingElement where name == "color" && !computedColor {
                element.compute(name, in: &result)
                computedColor = true
            }
            for name in needingElement where name != "color" && !name.hasPrefix("--") {
                element.compute(name, in: &result)
            }
            var computedCustom = Set<String>()
            for name in needingElement where name.hasPrefix("--") && computedCustom.insert(name).inserted {
                if let registration = registeredProperties[name], let value = result[name] {
                    result[name] = registration.computedValue(
                        value,
                        using: element,
                        elementColor: result["color"]
                    )
                }
            }
        }
        if winners["font-width"] != nil || cascade.hasAll || result.hasUnnormalizedFontWidth {
            result["font-width"] = CSSFontWidth.computed(
                result["font-width"],
                inheriting: parent["font-width"]
            )
        }
        if winners["font-weight"] != nil || cascade.hasAll || result.hasUnnormalizedFontWeight {
            result["font-weight"] = CSSFontWeight.computed(
                result["font-weight"],
                inheriting: parent["font-weight"]
            )
        }
        if matched.isHTMLTable, winners["text-align"] == nil {
            let inherited = result.textAlignValue
            if inherited == .webkitLeft || inherited == .webkitRight || inherited == .webkitCenter {
                result["text-align"] = "start"
            }
        }
        if result.textAlignValue == .matchParent {
            // CSS Text 3 §6.1. The direction of the parent decides the side.
            let inherited = parent["text-align"] ?? "start"
            let rtl = parent.directionValue.isRTL
            result["text-align"] =
                switch inherited {
                // HTML §15.3.10. Only the default style of header cells declares this value. They are
                // centered unless the parent sets another alignment.
                case _ where winners["text-align"]?.origin == .userAgent:
                    inherited == "start" ? "center" : inherited
                case "start": rtl ? "right" : "left"
                case "end": rtl ? "left" : "right"
                default: inherited
                }
        }
        if result.hasExplicitOverflow {
            // CSS Overflow §3. A scrollable axis prevents visible or clip on its opposite axis.
            let x = result["overflow-x"] ?? "visible"
            let y = result["overflow-y"] ?? "visible"
            func computed(_ value: String, opposite: String) -> String {
                guard opposite != "visible", opposite != "clip" else { return value }
                switch value {
                case "visible": return "auto"
                case "clip": return "hidden"
                default: return value
                }
            }
            result["overflow-x"] = computed(x, opposite: y)
            result["overflow-y"] = computed(y, opposite: x)
        }
        // HTML §15.3.8 pads a list at its inline start. The cascade stores that side as the left one, so
        // the default moves when the list is right to left, unless the page sets the right side.
        if result.directionValue.isRTL, let start = winners["padding-left"],
            start.origin == .userAgent, start.declaration.isInlineStart
        {
            result["padding-left"] = nil
            if winners["padding-right"] == nil { result["padding-right"] = start.declaration.value }
        }
        return resolvingFloat(in: result)
    }

    private static func treeCount(for node: Node) -> CSSTreeCount {
        guard node.isElement,
            let forward = node.elementSiblingPosition(reversed: false, sameType: false, limit: .max),
            let reversed = node.elementSiblingPosition(reversed: true, sameType: false, limit: .max)
        else { return .root }
        return CSSTreeCount(siblingIndex: Int(forward), siblingCount: Int(forward + reversed - 1))
    }

    private func elementContext(
        for style: ComputedStyle,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot] = [],
        rootFontSize: Double = 16,
        treeCount: CSSTreeCount = .root
    ) -> CSSElementContext {
        func lengths(fontSize: Double) -> CSSLength {
            CSSLength(
                fontSize: fontSize,
                viewport: CGSize(width: viewportWidth, height: viewportHeight ?? 0),
                rootFontSize: rootFontSize,
                containerWidth: containers.first { $0.width != nil }?.width,
                containerHeight: containers.first { $0.height != nil }?.height
            )
        }
        let initial = lengths(fontSize: 16)
        let parentSize = parent["font-size"].flatMap { initial.resolve($0, basis: 16) } ?? 16
        let rawFontSize = style["font-size"].map {
            CSSMathReduction.replacingTreeCounting(in: $0, with: treeCount)
        }
        let size = rawFontSize.flatMap { lengths(fontSize: parentSize).resolve($0, basis: parentSize) }
        let elementSize = size ?? parentSize
        let effectiveRoot = parent.isEmpty ? elementSize : rootFontSize
        let elementLengths = CSSLength(
            fontSize: elementSize,
            viewport: CGSize(width: viewportWidth, height: viewportHeight ?? 0),
            rootFontSize: effectiveRoot,
            containerWidth: containers.first { $0.width != nil }?.width,
            containerHeight: containers.first { $0.height != nil }?.height
        )
        return CSSElementContext(
            lengths: elementLengths,
            isDark: style.usesDarkColorScheme,
            inheritedColor: parent["color"],
            treeCount: treeCount
        )
    }

    /// Local declarations stop an inherited sample even if their value happens
    /// to equal the parent's base value. Explicit inherit works for properties
    /// registered with inherits: false, too.
    package func inheritedAnimatedVariables(
        _ samples: [String: String],
        for node: Node,
        pseudoElement: String?,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> [String: String] {
        let matched = match(node, pseudoElement: pseudoElement)
        let sheet = matched.scope.flatMap { shadowSheets[$0] } ?? self
        let candidates = sheet.cascadeCandidates(
            for: matched,
            containers: containers,
            rootFontSize: rootFontSize
        )
        return samples.filter { name, _ in
            let inherits = sheet.registeredProperties[name]?.inherits ?? true
            guard let winner = candidates[name].flatMap(Candidate.winner) else { return inherits }
            switch winner.declaration.wideKeyword {
            case .inherit: return true
            case .unset: return inherits
            default: return false
            }
        }
    }

    /// A custom property can change after the base cascade was cached. Recompute its
    /// direct consumers from winning declarations, preserving any effects on those
    /// longhands themselves. Never write the samples back into the base cascade.
    package func animatedVariableOverrides(
        for node: Node,
        pseudoElement: String?,
        sampled style: ComputedStyle,
        animated: Set<String>,
        inheriting parent: ComputedStyle,
        containers: [ContainerSnapshot],
        rootFontSize: Double
    ) -> [String: String] {
        let matched = match(node, pseudoElement: pseudoElement)
        let sheet = matched.scope.flatMap { shadowSheets[$0] } ?? self
        var candidates = sheet.cascadeCandidates(
            for: matched,
            containers: containers,
            rootFontSize: rootFontSize
        )
        if let resets = candidates.removeValue(forKey: "all") {
            sheet.applyAll(resets, to: &candidates, inheriting: parent)
        }
        let deferred = candidates.compactMap { name, choices -> Declaration? in
            guard !name.hasPrefix("--"), !animated.contains(name),
                let winner = Candidate.winner(choices), winner.declaration.hasSubstitution,
                !winner.declaration.value.referencedCustomProperties.isDisjoint(with: animated),
                name != "overlay" || winner.origin == .userAgent
            else { return nil }
            return winner.declaration
        }
        guard !deferred.isEmpty else { return [:] }
        var result = style
        var needingElement: [String] = []
        sheet.resolveVariables(
            deferred,
            in: &result,
            inheriting: parent,
            needingElement: &needingElement,
            rollback: SubstitutedRollback { candidates[$0] ?? [] }
        )
        if !needingElement.isEmpty {
            let element = sheet.elementContext(
                for: result,
                inheriting: parent,
                containers: containers,
                rootFontSize: rootFontSize,
                treeCount: matched.treeCount
            )
            for name in needingElement { element.compute(name, in: &result) }
        }
        var overrides: [String: String] = [:]
        for declaration in deferred {
            let name = declaration.name
            if result[name] != style[name] {
                overrides[name] = result[name] ?? CSSInterpolation.initialValue(for: name)
            }
        }
        return overrides
    }

    private func resolveVariables(
        _ deferred: [Declaration],
        in result: inout ComputedStyle,
        inheriting parent: ComputedStyle,
        needingElement: inout [String],
        rollback: SubstitutedRollback
    ) {
        var resolver = CustomPropertyResolver(
            values: result.customProperties,
            inherited: parent.customProperties,
            registrations: registeredProperties,
            rollBack: rollback.next
        )
        for declaration in deferred where declaration.styleSlot == .custom {
            let name = declaration.name
            let registration = registeredProperties[name]
            let resolved =
                resolver.resolve(name) ?? (registration?.inherits == true ? parent[name] : nil)
                ?? registration?.initialValue
            result.set(name, slot: .custom, to: resolved)
            if registration?.needsElement(resolved) == true { needingElement.append(name) }
        }
        // A shorthand with a pending substitution participates in the cascade as individual
        // longhands, but its token stream can only be parsed after substitution.
        var expansions: [PendingShorthand: [SubstitutionCache.ExpandedLonghand]] = [:]
        let cache = substitutionCache
        for var declaration in deferred where declaration.styleSlot != .custom {
            let name = declaration.name
            let slot = declaration.styleSlot
            let inherited = slot.isInherited ? parent.get(name, slot: slot) : nil
            // A substitution can roll back to a declaration that needs its own substitution.
            while true {
                let value: String?
                let parsedValue: ParsedStyleValue?
                let wideKeyword: CSSWideKeyword?
                var needsElement = false
                if let shorthand = declaration.pendingShorthand {
                    let pending = PendingShorthand(name: shorthand, value: declaration.value)
                    let expanded: [SubstitutionCache.ExpandedLonghand]
                    if let cached = expansions[pending] {
                        expanded = cached
                    } else {
                        let resolved =
                            resolver.substituting(declaration.value).map {
                                cache.expandedShorthand(name: shorthand, substituted: $0)
                            } ?? []
                        expansions[pending] = resolved
                        expanded = resolved
                    }
                    if let longhand = expanded.first(where: { $0.name == name }) {
                        value = longhand.value
                        needsElement = longhand.needsElement
                        wideKeyword = longhand.wideKeyword
                        parsedValue = longhand.parsedValue
                    } else {
                        value = nil
                        wideKeyword = nil
                        parsedValue = nil
                    }
                } else if declaration.hasSubstitution {
                    // A substituted value must still match the property's grammar.
                    // If it doesn't, the cascade has already selected the winner.
                    if let substituted = resolver.substituting(declaration.value),
                        let resolved = cache.resolvedValue(for: name, slot: slot, substituted: substituted)
                    {
                        value = resolved.text
                        needsElement = resolved.needsElement
                        wideKeyword = resolved.wideKeyword
                        parsedValue = resolved.parsedValue
                    } else {
                        value = nil
                        wideKeyword = nil
                        parsedValue = nil
                    }
                } else {
                    value = declaration.value
                    needsElement = declaration.needsElement
                    wideKeyword = declaration.wideKeyword ?? CSSWideKeyword(substituted: declaration.value)
                    parsedValue = wideKeyword == nil ? declaration.parsedValue : nil
                }
                switch wideKeyword {
                case .inherit: result.set(name, slot: slot, to: parent.get(name, slot: slot))
                case .initial:
                    result.set(name, slot: slot, to: slot == .color ? "black" : nil)
                    if slot == .fontSize { result.declaredFontSize = CSSFontSize.initial }
                case .unset: result.set(name, slot: slot, to: inherited)
                case let keyword?:
                    if let next = rollback.next(name, keyword) {
                        declaration = next
                        continue
                    }
                    result.set(name, slot: slot, to: inherited)
                case nil:
                    if let value {
                        result.setParsed(name, slot: slot, value: value, parsed: parsedValue)
                    } else {
                        result.set(name, slot: slot, to: inherited)
                    }
                    if slot == .fontSize { result.declaredFontSize = value }
                    if needsElement { needingElement.append(name) }
                }
                break
            }
        }
    }

    fileprivate static func storesNormalizedSubstitution(_ name: String) -> Bool {
        name == "display" || name == "image-rendering" || name == "overflow-x" || name == "overflow-y"
            || name == "text-overflow"
            || name == "position"
            || name.hasPrefix("animation-") || name.hasPrefix("transition-")
            || CSSFontProperties.validates(name)
            || CSSPropertyValue.lineProperties.contains(name)
            || name.hasPrefix("counter-") || name.hasPrefix("list-style-")
    }

    private func resolvingFloat(in style: ComputedStyle) -> ComputedStyle {
        guard style.hasExplicitFloat else { return style }
        let pos = style.positionValue
        if pos == .absolute || pos == .fixed {
            if style.floatSideValue == .none && style["float"] == "none" { return style }
            var result = style
            result["float"] = "none"
            return result
        }
        guard let value = style["float"] else { return style }
        let normalized = CSSPropertyValue.normalized(value, for: "float")
        if normalized == value { return style }
        var result = style
        result["float"] = normalized
        return result
    }

    private struct IndexedRules {
        var ordinary = RuleBuckets()
        var pseudo: [String: RuleBuckets] = [:]
        var pseudoContent: [String: RuleBuckets] = [:]
        var slotted = RuleBuckets()
        var slottedPseudo: [String: RuleBuckets] = [:]
        var slottedPseudoContent: [String: RuleBuckets] = [:]
        var part: [String: [SelectorRule]] = [:]
        var partPseudo: [String: [String: [SelectorRule]]] = [:]
        var partPseudoContent: [String: [String: [SelectorRule]]] = [:]
        var startingStyle = RuleBuckets()
        var startingStylePseudo: [String: RuleBuckets] = [:]
        var startingStyleSlotted = RuleBuckets()
        var startingStyleSlottedPseudo: [String: RuleBuckets] = [:]
        var startingStylePart: [String: [SelectorRule]] = [:]
        var startingStylePartPseudo: [String: [String: [SelectorRule]]] = [:]
        var pseudoElementsWithContent: Set<String> = []
        var nextSourceOrder = 0
        var nextStyleRule = 0
        var hasContainerQueries = false
        var hasStartingStyle = false
        var hasTreeCountingFunctions = false
    }

    private static func collectOwnPseudoElements(from indexed: IndexedRules) -> Set<String> {
        var names = Set<String>()
        names.reserveCapacity(
            indexed.pseudo.count + indexed.slottedPseudo.count + indexed.partPseudo.count
        )
        names.formUnion(indexed.pseudo.keys)
        names.formUnion(indexed.slottedPseudo.keys)
        names.formUnion(indexed.partPseudo.keys)
        return names
    }

    private static func index(
        _ parsed: [Rule],
        actions: inout UserActionState
    ) -> IndexedRules {
        var result = IndexedRules()
        for (styleRule, rule) in parsed.enumerated() {
            indexRule(rule, styleRule: styleRule, into: &result, actions: &actions)
        }
        result.nextStyleRule = parsed.count
        return result
    }

    private static func indexRule(
        _ rule: Rule,
        styleRule: Int,
        into result: inout IndexedRules,
        actions: inout UserActionState
    ) {
        if !rule.containers.isEmpty { result.hasContainerQueries = true }
        if rule.isStartingStyle { result.hasStartingStyle = true }
        if !result.hasTreeCountingFunctions,
            rule.declarations.contains(where: {
                CSSMathReduction.containsTreeCountingFunction($0.value)
            })
        {
            result.hasTreeCountingFunctions = true
        }
        let setsContent = rule.declarations.contains { $0.name == "content" || $0.name == "all" }
        var attributeValues: [Int: GeneratedContent.AttributeValue] = [:]
        for (index, declaration) in rule.declarations.enumerated() {
            if let value = GeneratedContent.AttributeValue.parse(declaration.value, for: declaration.name) {
                attributeValues[index] = value
            }
        }
        let indexContent = setsContent && !rule.isStartingStyle
        for selector in rule.selectors where !selector.isUnsupported {
            actions.formUnion(selector.userActions)
            result.nextSourceOrder += 1
            let selectorRule = SelectorRule(
                selector: selector,
                declarations: rule.declarations,
                attributeValues: attributeValues,
                layer: rule.layer,
                media: rule.media,
                containers: rule.containers,
                scopes: rule.scopes,
                origin: rule.origin,
                sourceOrder: result.nextSourceOrder,
                styleRule: styleRule,
                isStartingStyle: rule.isStartingStyle,
                setsContent: setsContent
            )
            if selector.isSlotted {
                if let pseudoElement = selector.pseudoElement {
                    result.slottedPseudo[pseudoElement, default: RuleBuckets()].append(selectorRule)
                    if rule.isStartingStyle {
                        result.startingStyleSlottedPseudo[pseudoElement, default: RuleBuckets()].append(
                            selectorRule
                        )
                    }
                    if indexContent {
                        result.slottedPseudoContent[pseudoElement, default: RuleBuckets()].append(
                            selectorRule
                        )
                        result.pseudoElementsWithContent.insert(pseudoElement)
                    }
                } else {
                    result.slotted.append(selectorRule)
                    if rule.isStartingStyle {
                        result.startingStyleSlotted.append(selectorRule)
                    }
                }
            } else if let partSelector = selector.partSelector, let firstName = partSelector.names.first {
                if let pseudoElement = selector.pseudoElement {
                    result.partPseudo[pseudoElement, default: [:]][firstName, default: []].append(
                        selectorRule
                    )
                    if rule.isStartingStyle {
                        result.startingStylePartPseudo[pseudoElement, default: [:]][firstName, default: []]
                            .append(selectorRule)
                    }
                    if indexContent {
                        result.partPseudoContent[pseudoElement, default: [:]][firstName, default: []]
                            .append(selectorRule)
                        result.pseudoElementsWithContent.insert(pseudoElement)
                    }
                } else {
                    result.part[firstName, default: []].append(selectorRule)
                    if rule.isStartingStyle {
                        result.startingStylePart[firstName, default: []].append(selectorRule)
                    }
                }
            } else if let pseudoElement = selector.pseudoElement {
                result.pseudo[pseudoElement, default: RuleBuckets()].append(selectorRule)
                if rule.isStartingStyle {
                    result.startingStylePseudo[pseudoElement, default: RuleBuckets()].append(selectorRule)
                }
                if indexContent {
                    result.pseudoContent[pseudoElement, default: RuleBuckets()].append(selectorRule)
                    result.pseudoElementsWithContent.insert(pseudoElement)
                }
            } else {
                result.ordinary.append(selectorRule)
                if rule.isStartingStyle {
                    result.startingStyle.append(selectorRule)
                }
            }
        }
    }

    private static func activeRegistrations(
        _ rules: [RegisteredPropertyRule],
        at width: Double,
        height: Double? = nil,
        overridingWith scriptRegistrations: [String: PropertyRegistration] = [:]
    ) -> [String: PropertyRegistration] {
        var registrations = rules.reduce(into: [String: PropertyRegistration]()) { result, rule in
            if rule.mediaMatches(width, height: height) { result[rule.name] = rule.registration }
        }
        // CSS Properties and Values API 1 §4.1: CSS.registerProperty() takes
        // precedence over @property rules for the same custom property name.
        for (name, registration) in scriptRegistrations {
            registrations[name] = registration
        }
        return registrations
    }

    /// A user-action snapshot visits every element. Index just the dynamic
    /// selectors once, including pseudo-elements, before walking the tree.
    func userActionRules(width: Double, height: Double?) -> RuleBuckets {
        var actions = RuleBuckets()
        func collect(_ rule: SelectorRule) {
            guard !rule.selector.userActions.isEmpty, rule.mediaMatches(width, height: height) else { return }
            actions.append(rule)
        }
        rules.forEachRule(collect)
        for buckets in pseudoElementRules.values { buckets.forEachRule(collect) }
        return actions
    }

    func forEachSlottedCandidateIncludingPseudoElements(
        for node: Node,
        _ visit: (SelectorRule) -> Void
    ) {
        slottedRules.forEachCandidate(for: node, visit)
        for buckets in slottedPseudoElementRules.values {
            buckets.forEachCandidate(for: node, visit)
        }
    }

    func forEachPartCandidateIncludingPseudoElements(
        for exposed: Set<String>,
        _ visit: (SelectorRule) -> Void
    ) {
        for token in exposed {
            if let list = partRulesByName[token] {
                for rule in list { visit(rule) }
            }
            for byName in partPseudoElementRules.values {
                if let list = byName[token] {
                    for rule in list { visit(rule) }
                }
            }
        }
    }
}

private let tableQuirksResetDeclarations: [Declaration] =
    ([
        "font-weight", "font-style", "font-size", "line-height",
        "white-space-collapse", "text-wrap-mode", "text-wrap-style", "text-align",
    ] + CSSFontVariant.longhands).map { Declaration(name: $0, value: "initial", important: false) }

private let imageProperties = [
    "background-image", "border-image-source", "mask-image", "list-style-image", "content",
]

private func presentationDeclarations(_ node: Node) -> [Declaration] {
    switch node.namespace {
    case .html: htmlPresentation(node)
    case .svg: svgPresentation(node)
    default: []
    }
}

let inheritedProperties = svgPaintProperties.union([
    "-webkit-text-fill-color", "-webkit-text-stroke-width", "-webkit-text-stroke-color",
    "-webkit-font-smoothing", "-webkit-tap-highlight-color",
    "accent-color", "border-spacing", "caption-side", "color", "color-scheme", "cursor", "pointer-events",
    "direction",
    "empty-cells",
    "font-family",
    "font-size", "font-style",
    "font-weight", "font-width", "letter-spacing", "line-height", "text-align", "text-indent", "text-shadow",
    "text-align-last", "text-justify", "text-transform", "visibility", "white-space-collapse",
    "text-wrap-mode", "text-wrap-style",
    "text-underline-offset", "text-underline-position", "text-decoration-skip-ink",
    "text-box-edge",
    "text-emphasis", "text-emphasis-style", "text-emphasis-color", "text-emphasis-position",
    "text-emphasis-skip",
    "word-spacing", "word-break", "overflow-wrap", "line-break", "hyphens", "hyphenate-character",
    "hyphenate-limit-chars",
    "list-style", "list-style-image", "list-style-position", "list-style-type", "quotes", "tab-size",
    "ruby-align", "ruby-position",
    "scrollbar-color",
    "image-rendering", "image-orientation", "text-anchor", "dominant-baseline",
    "writing-mode", "text-orientation", "glyph-orientation-vertical",
]).union(CSSFontProperties.details)

private struct Candidate {
    var declaration: Declaration
    var important: Bool { declaration.important }
    let layer: Layer
    let inline: Bool
    let origin: Origin
    let specificity: Int
    var scopeProximity: Int = .max
    /// Unique among the candidates of one property.
    let order: Int
    /// Unique within a context. Inline and presentation declarations have no rule.
    var rule: Int?
    var contextOrder = 0
    var fromHost = false

    /// What a match in the shared index of user styles declares.
    static let hiding = Candidate(
        declaration: UserStyles.hiding,
        layer: .unlayered,
        inline: false,
        origin: .user,
        specificity: 0,
        order: -1
    )

    static func winner(_ candidates: [Candidate]) -> Candidate? {
        guard let first = candidates.max(by: { $0.precedes($1) }) else { return nil }
        guard first.declaration.wideKeyword?.rollsBack == true else { return first }
        return CascadeRollback(candidates).current
    }

    /// Whether a rollback of this declaration can reach the other one. Importance matters only
    /// to revert-rule: an origin or a layer includes its normal and its important declarations.
    func rollsBack(to other: Candidate, by keyword: CSSWideKeyword) -> Bool {
        switch keyword {
        case .revert:
            // CSS Cascade 5 §6.5. Only for this keyword, presentational hints belong to the author origin.
            return other.origin.rawValue < min(origin.rawValue, Origin.presentation.rawValue)
        case .revertLayer:
            if other.origin != origin { return other.origin.rawValue < origin.rawValue }
            // The outer context falls between the inner context's
            // normal and important layers, never the reverse.
            if other.contextOrder != contextOrder { return other.contextOrder > contextOrder }
            if inline { return !other.inline }
            return other.layer < layer
        case .revertRule:
            return other.precedes(self) && !isInSameRule(as: other)
        case .inherit, .initial, .unset:
            return false
        }
    }

    private func isInSameRule(as other: Candidate) -> Bool {
        origin == other.origin && inline == other.inline && rule == other.rule
            && contextOrder == other.contextOrder && fromHost == other.fromHost
    }

    func precedes(_ other: Candidate) -> Bool {
        if important != other.important { return !important && other.important }
        if origin != other.origin {
            return important
                ? origin.rawValue > other.origin.rawValue : origin.rawValue < other.origin.rawValue
        }
        // CSS Cascade §6.1. Encapsulation context precedes inline style,
        // layers and specificity. Inner declarations win only when important.
        if contextOrder != other.contextOrder {
            return important ? contextOrder < other.contextOrder : contextOrder > other.contextOrder
        }
        if inline != other.inline { return !inline && other.inline }
        // Important declarations reverse layer precedence. Unlayered normal declarations come last.
        if layer != other.layer { return important ? layer > other.layer : layer < other.layer }
        if specificity != other.specificity { return specificity < other.specificity }
        // CSS Cascade 6 §6.1: smaller scope proximity wins; unscoped rules have infinite proximity.
        if scopeProximity != other.scopeProximity { return scopeProximity > other.scopeProximity }
        return order < other.order
    }
}

/// CSS Cascade 5 §7.3.4 to §7.3.6. Walks one property down from its winner
/// for as long as the reached declaration rolls back.
private struct CascadeRollback {
    private let candidates: [Candidate]
    /// nil when nothing is left, which leaves the property unset.
    private(set) var current: Candidate?
    private var visited: Set<Int> = []

    init(_ candidates: [Candidate]) {
        self.candidates = candidates
        current = candidates.max { $0.precedes($1) }
        followDeclaredKeywords()
    }

    /// Continues from the current declaration as if the keyword were its value.
    mutating func rollBack(by keyword: CSSWideKeyword) {
        step(keyword)
        followDeclaredKeywords()
    }

    private mutating func followDeclaredKeywords() {
        while let keyword = current?.declaration.wideKeyword, keyword.rollsBack { step(keyword) }
    }

    private mutating func step(_ keyword: CSSWideKeyword) {
        guard let from = current else { return }
        // revert-layer can reach an important declaration of a lower layer, which
        // can roll back to it in turn. Such a cycle has no value.
        guard visited.insert(from.order).inserted else {
            current = nil
            return
        }
        current = candidates.filter { from.rollsBack(to: $0, by: keyword) }.max { $0.precedes($1) }
    }
}

/// Rolls back declarations whose keyword is only known after substitution. Most styles never need it.
private final class SubstitutedRollback {
    private let history: (String) -> [Candidate]
    private var positions: [String: CascadeRollback] = [:]

    init(history: @escaping (String) -> [Candidate]) {
        self.history = history
    }

    func next(_ name: String, _ keyword: CSSWideKeyword) -> Declaration? {
        var position = positions[name] ?? CascadeRollback(history(name))
        position.rollBack(by: keyword)
        positions[name] = position
        return position.current?.declaration
    }
}

private struct PendingShorthand: Hashable {
    let name: String
    let value: String
}

/// Bounded thread-safe memoization table for pure substituted property normalization,
/// cascading, typed parsing, and pending shorthand expansion on a `StyleSheet`.
private final class SubstitutionCache: Sendable {
    private static let maxValues = 4096
    private static let maxShorthands = 1024

    struct PropertyKey: Hashable, Sendable {
        let name: String
        let value: String
    }

    struct ResolvedValue: Sendable {
        let text: String
        let needsElement: Bool
        let wideKeyword: CSSWideKeyword?
        let parsedValue: ParsedStyleValue?
    }

    struct ExpandedLonghand: Sendable {
        let name: String
        let styleSlot: StylePropertySlot
        let value: String
        let needsElement: Bool
        let wideKeyword: CSSWideKeyword?
        let parsedValue: ParsedStyleValue?
    }

    private struct State: Sendable {
        var values: [PropertyKey: ResolvedValue?] = [:]
        var shorthands: [PropertyKey: [ExpandedLonghand]] = [:]
    }

    private let state = Mutex<State>(State())

    func resolvedValue(for name: String, slot: StylePropertySlot, substituted: String) -> ResolvedValue? {
        let key = PropertyKey(name: name, value: substituted)
        if let hit = state.withLock({ $0.values[key] }) {
            return hit
        }
        let computed: ResolvedValue? =
            CSSPropertyValue.normalized(substituted, for: name).flatMap { normalized in
                let source = StyleSheet.storesNormalizedSubstitution(name) ? normalized : substituted
                guard let cascaded = CSSCascadedValue(source, for: name) else { return nil }
                let wide = CSSWideKeyword(substituted: cascaded.text)
                let parsed = wide == nil ? ParsedStyleValue.parse(slot: slot, value: cascaded.text) : nil
                return ResolvedValue(
                    text: cascaded.text,
                    needsElement: cascaded.needsElement,
                    wideKeyword: wide,
                    parsedValue: parsed
                )
            }
        state.withLock { s in
            if s.values.count >= Self.maxValues {
                s.values.removeAll(keepingCapacity: true)
            }
            s.values[key] = .some(computed)
        }
        return computed
    }

    func expandedShorthand(name shorthand: String, substituted: String) -> [ExpandedLonghand] {
        let key = PropertyKey(name: shorthand, value: substituted)
        if let hit = state.withLock({ $0.shorthands[key] }) {
            return hit
        }
        let expanded = CSSParser.expand(name: shorthand, value: substituted, important: false)
        let result: [ExpandedLonghand]
        if expanded.allSatisfy({ CSSPropertyValue.normalized($0.value, for: $0.name) != nil }) {
            result = expanded.map { decl in
                let wide = decl.wideKeyword ?? CSSWideKeyword(substituted: decl.value)
                return ExpandedLonghand(
                    name: decl.name,
                    styleSlot: decl.styleSlot,
                    value: decl.value,
                    needsElement: decl.needsElement,
                    wideKeyword: wide,
                    parsedValue: wide == nil ? decl.parsedValue : nil
                )
            }
        } else {
            result = []
        }
        state.withLock { s in
            if s.shorthands.count >= Self.maxShorthands {
                s.shorthands.removeAll(keepingCapacity: true)
            }
            s.shorthands[key] = result
        }
        return result
    }
}
