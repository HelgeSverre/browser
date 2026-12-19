import Foundation

/// Per CSS Animations 1 §3, combine declarations at equal offsets in source
/// order. Missing properties do not introduce interpolation stops.
struct KeyframesRule: Sendable {
    private struct StoredDeclaration: Sendable {
        let value: String
        let pendingShorthand: String?
    }

    private struct Frame: Sendable {
        var declarations: [String: StoredDeclaration] = [:]
        var timing: String?
    }

    let name: String
    var layer: Layer
    let media: MediaQuery?
    let origin: Origin
    private let frames: [(offset: Double, frame: Frame)]

    static func name(in prelude: String) -> String? {
        let keyword = prelude.prefix { $0.isLetter || $0 == "-" || $0 == "@" }
        guard ["@keyframes", "@-webkit-keyframes"].contains(keyword.lowercased()) else { return nil }
        let suffix = prelude.dropFirst(keyword.count)
        guard let first = suffix.first, isCSSWhitespace(first) || first == "\"" || first == "'" else {
            return nil
        }
        return keyframesName(suffix.trimmingCSSWhitespace())
    }

    init?(_ prelude: String, body: String, layer: Layer, media: MediaQuery?, origin: Origin) {
        guard let name = Self.name(in: prelude) else { return nil }
        self.name = name
        self.layer = layer
        self.media = media
        self.origin = origin
        var stops: [Double: Frame] = [:]
        for case .rule(let selector, let body) in CSSComponentScanner.styleBlock(body) {
            let selectors = CSSComponentScanner.splitTopLevel(selector, separator: ",", keepEmptyLast: true)
            let offsets = selectors.compactMap(Self.offset)
            guard offsets.count == selectors.count, !offsets.isEmpty else { continue }
            var frame = Frame()
            for rawDecl in CSSParser.declarations(String(body)) where !rawDecl.important {
                let expanded =
                    rawDecl.name == "flex"
                    ? Self.expandFlex(rawDecl.value)
                    : [rawDecl]
                for declaration in expanded {
                    let prop = declaration.name
                    if prop == "animation-timing-function" {
                        if Self.isValidKeyframeTiming(declaration.value) {
                            frame.timing = declaration.value
                        }
                        continue
                    }
                    // CSS Animations 1 §3: ignore animation-* except animation-timing-function
                    // (and animation-composition, which is not a keyframe-interpolated style).
                    if prop == "animation" || prop.hasPrefix("animation-") {
                        continue
                    }
                    // Skip synthetic intermediate border shorthands emitted alongside the 4-side longhands.
                    if prop == "border" || prop == "border-width" || prop == "border-style"
                        || prop == "border-color"
                    {
                        continue
                    }
                    frame.declarations[prop] = StoredDeclaration(
                        value: declaration.value,
                        pendingShorthand: declaration.pendingShorthand
                    )
                }
            }
            for offset in offsets {
                var target = stops[offset] ?? Frame()
                for (prop, decl) in frame.declarations {
                    target.declarations[prop] = decl
                }
                if let timing = frame.timing {
                    target.timing = timing
                }
                stops[offset] = target
            }
        }
        frames = stops.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    static func offset(_ token: String) -> Double? {
        let trimmed = token.trimmingCharacters(in: .cssWhitespace)
        switch trimmed.lowercased() {
        case "from": return 0
        case "to": return 1
        default:
            guard trimmed.last == "%", let value = cssNumber(String(trimmed.dropLast())),
                (0...100).contains(value)
            else { return nil }
            return value / 100
        }
    }

    /// CSS Cascade §6.4. The highest layer wins a name collision. A later
    /// definition in the same layer replaces the whole rule, even if empty.
    static func active(_ rules: [Self], at width: Double) -> [String: Self] {
        var active: [String: Self] = [:]
        for rule in rules where rule.media?.matches(width) != false {
            if let previous = active[rule.name], previous.origin == rule.origin,
                previous.layer > rule.layer
            {
                continue
            }
            active[rule.name] = rule
        }
        return active
    }

    func opacityFrames(resolver: inout CustomPropertyResolver) -> [OpacityKeyframe] {
        frames.compactMap { offset, frame in
            guard let decl = frame.declarations["opacity"],
                let value = resolver.substituting(decl.value)
            else { return nil }
            let component =
                ["initial", "unset"].contains(value.lowercased()) ? 1 : normalizedComponent(value)
            guard let component else { return nil }
            let timing = Self.resolveKeyframeTiming(frame.timing, resolver: &resolver)
            return OpacityKeyframe(offset: offset, opacity: component, timing: timing)
        }
    }

    func propertyStops(
        resolver: inout CustomPropertyResolver,
        parentStyle: [String: String]
    ) -> [String: [CSSKeyframeStop]] {
        var result: [String: [CSSKeyframeStop]] = [:]
        for (offset, frame) in frames {
            let timing = Self.resolveKeyframeTiming(frame.timing, resolver: &resolver)
            var pendingExpansions: [String: [Declaration]] = [:]
            for (prop, decl) in frame.declarations {
                let rawValue: String?
                if let shorthand = decl.pendingShorthand {
                    if pendingExpansions[shorthand] == nil {
                        if let substituted = resolver.substituting(decl.value) {
                            pendingExpansions[shorthand] =
                                shorthand == "flex"
                                ? Self.expandFlex(substituted)
                                : CSSParser.expand(name: shorthand, value: substituted, important: false)
                        } else {
                            pendingExpansions[shorthand] = []
                        }
                    }
                    rawValue = pendingExpansions[shorthand]?.first { $0.name == prop }?.value
                } else {
                    rawValue = resolver.substituting(decl.value)
                }
                guard let substituted = rawValue else { continue }
                let resolved = Self.resolveValue(substituted, for: prop, parentStyle: parentStyle)
                guard let resolved else { continue }
                result[prop, default: []].append(
                    CSSKeyframeStop(offset: offset, value: resolved, timing: timing)
                )
            }
        }
        return result
    }

    private static func isValidKeyframeTiming(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        let lower = trimmed.lowercased()
        if lower.contains("var(") || CSSPropertyValue.cssWideKeywords.contains(lower) {
            return true
        }
        guard CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true).count == 1
        else { return false }
        return TimingFunction.parse(trimmed) != nil
    }

    private static func resolveKeyframeTiming(
        _ raw: String?,
        resolver: inout CustomPropertyResolver
    ) -> TimingFunction? {
        guard let raw, let substituted = resolver.substituting(raw) else { return nil }
        let trimmed = substituted.trimmingCharacters(in: .cssWhitespace)
        switch trimmed.lowercased() {
        case "initial", "unset":
            return .ease
        default:
            return TimingFunction.parse(trimmed)
        }
    }

    private static func resolveValue(
        _ value: String,
        for property: String,
        parentStyle: [String: String]
    ) -> String? {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        let lower = trimmed.lowercased()
        switch lower {
        case "initial":
            return CSSInterpolation.initialValue(for: property)
        case "inherit":
            return parentStyle[property] ?? CSSInterpolation.initialValue(for: property)
        case "unset":
            if inheritedProperties.contains(property) {
                return parentStyle[property] ?? CSSInterpolation.initialValue(for: property)
            }
            return CSSInterpolation.initialValue(for: property)
        case "revert", "revert-layer":
            return nil
        default:
            return CSSPropertyValue.normalized(trimmed, for: property)
        }
    }

    private static func expandFlex(_ value: String) -> [Declaration] {
        let trimmed = value.trimmingCharacters(in: .cssWhitespace)
        let lower = trimmed.lowercased()
        let longhands = ["flex-grow", "flex-shrink", "flex-basis"]
        if lower.contains("var(") {
            return longhands.map {
                Declaration(name: $0, value: trimmed, important: false, pendingShorthand: "flex")
            }
        }
        if CSSPropertyValue.cssWideKeywords.contains(lower) {
            return longhands.map { Declaration(name: $0, value: lower, important: false) }
        }
        if lower == "none" {
            return [
                Declaration(name: "flex-grow", value: "0", important: false),
                Declaration(name: "flex-shrink", value: "1", important: false),
                Declaration(name: "flex-basis", value: "auto", important: false),
            ]
        }
        if lower == "auto" {
            return [
                Declaration(name: "flex-grow", value: "1", important: false),
                Declaration(name: "flex-shrink", value: "1", important: false),
                Declaration(name: "flex-basis", value: "auto", important: false),
            ]
        }
        let tokens = splitWhitespace(trimmed)
        guard (1...3).contains(tokens.count) else { return [] }
        var grow: String?
        var shrink: String?
        var basis: String?
        for token in tokens {
            if let num = cssNumber(token), num >= 0 {
                if grow == nil {
                    grow = token
                } else if shrink == nil {
                    shrink = token
                } else if basis == nil && num == 0 {
                    basis = "0px"
                } else {
                    return []
                }
            } else if basis == nil,
                token.lowercased() == "auto" || token.lowercased() == "content"
                    || isLengthOrPercentage(token, allowNegative: false)
            {
                basis = token
            } else {
                return []
            }
        }
        return [
            Declaration(name: "flex-grow", value: grow ?? "1", important: false),
            Declaration(name: "flex-shrink", value: shrink ?? "1", important: false),
            Declaration(name: "flex-basis", value: basis ?? "0%", important: false),
        ]
    }
}

/// The animation-name and transition-property lists determine the number
/// of items. Shorter lists repeat from the start, including skipped names.
private struct MotionLists {
    let values: [String: [String]]

    init(_ style: [String: String], shorthand: MotionShorthand) {
        var lists: [String: [String]] = [:]
        for name in shorthand.longhands {
            if let value = style[name] {
                lists[name] = splitTopLevel(value, separator: ",")
            }
        }
        values = lists
    }

    subscript(_ name: String, index: Int) -> String? {
        guard let list = values[name], !list.isEmpty else { return nil }
        return list[index % list.count]
    }
}

private let transitionShorthandMap: [String: [String]] = [
    "margin": ["margin-top", "margin-right", "margin-bottom", "margin-left"],
    "margin-inline": ["margin-left", "margin-right"],
    "margin-block": ["margin-top", "margin-bottom"],
    "padding": ["padding-top", "padding-right", "padding-bottom", "padding-left"],
    "padding-inline": ["padding-left", "padding-right"],
    "padding-block": ["padding-top", "padding-bottom"],
    "inset": ["top", "right", "bottom", "left"],
    "inset-inline": ["left", "right"],
    "inset-block": ["top", "bottom"],
    "gap": ["row-gap", "column-gap"],
    "grid-gap": ["row-gap", "column-gap"],
    "flex": ["flex-grow", "flex-shrink", "flex-basis"],
    "overflow": ["overflow-x", "overflow-y"],
    "outline": ["outline-width", "outline-style", "outline-color"],
    "border-radius": [
        "border-top-left-radius", "border-top-right-radius",
        "border-bottom-right-radius", "border-bottom-left-radius",
    ],
    "border-width": [
        "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    ],
    "border-style": [
        "border-top-style", "border-right-style", "border-bottom-style", "border-left-style",
    ],
    "border-color": [
        "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
    ],
    "border-top": ["border-top-width", "border-top-style", "border-top-color"],
    "border-right": ["border-right-width", "border-right-style", "border-right-color"],
    "border-bottom": ["border-bottom-width", "border-bottom-style", "border-bottom-color"],
    "border-left": ["border-left-width", "border-left-style", "border-left-color"],
    "border": [
        "border-top-width", "border-top-style", "border-top-color",
        "border-right-width", "border-right-style", "border-right-color",
        "border-bottom-width", "border-bottom-style", "border-bottom-color",
        "border-left-width", "border-left-style", "border-left-color",
    ],
    "border-inline": [
        "border-left-width", "border-left-style", "border-left-color",
        "border-right-width", "border-right-style", "border-right-color",
    ],
    "border-block": [
        "border-top-width", "border-top-style", "border-top-color",
        "border-bottom-width", "border-bottom-style", "border-bottom-color",
    ],
    "background": backgroundLonghands,
    "mask": maskLonghands,
    "font": [
        "font-style", "font-variant", "font-weight", "font-width",
        "font-size", "line-height", "font-family",
    ],
    "text-decoration": [
        "text-decoration-line", "text-decoration-style",
        "text-decoration-color", "text-decoration-thickness",
    ],
    "scroll-margin": [
        "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
    ],
    "scroll-padding": [
        "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left",
    ],
    "inline-size": ["width"],
    "block-size": ["height"],
    "min-inline-size": ["min-width"],
    "max-inline-size": ["max-width"],
    "min-block-size": ["min-height"],
    "max-block-size": ["max-height"],
    "margin-inline-start": ["margin-left"],
    "margin-inline-end": ["margin-right"],
    "margin-block-start": ["margin-top"],
    "margin-block-end": ["margin-bottom"],
    "padding-inline-start": ["padding-left"],
    "padding-inline-end": ["padding-right"],
    "padding-block-start": ["padding-top"],
    "padding-block-end": ["padding-bottom"],
    "inset-inline-start": ["left"],
    "inset-inline-end": ["right"],
    "inset-block-start": ["top"],
    "inset-block-end": ["bottom"],
    "grid-row-gap": ["row-gap"],
    "grid-column-gap": ["column-gap"],
]

extension StyleSheet {
    static func animations(
        style: [String: String],
        rules: [String: KeyframesRule],
        registrations: [String: PropertyRegistration]
    ) -> [OpacityAnimation] {
        let lists = MotionLists(style, shorthand: .animation)
        var resolver = CustomPropertyResolver(values: style, registrations: registrations)
        let names = lists.values["animation-name"] ?? []
        return names.enumerated().compactMap { index, token in
            guard let name = keyframesName(token), let rule = rules[name] else { return nil }
            let frames = rule.opacityFrames(resolver: &resolver)
            guard !frames.isEmpty else { return nil }
            return OpacityAnimation(
                name: name,
                keyframes: frames,
                duration: lists["animation-duration", index].flatMap(seconds) ?? 0,
                delay: lists["animation-delay", index].flatMap(seconds) ?? 0,
                timing: lists["animation-timing-function", index].flatMap(TimingFunction.parse) ?? .ease,
                iterations: lists["animation-iteration-count", index].flatMap(iterationCount) ?? 1,
                direction: lists["animation-direction", index].flatMap {
                    AnimationDirection(rawValue: $0.lowercased())
                } ?? .normal,
                fill: lists["animation-fill-mode", index].flatMap {
                    AnimationFill(rawValue: $0.lowercased())
                } ?? .none,
                paused: lists["animation-play-state", index]?.lowercased() == "paused"
            )
        }
    }

    static func cssAnimationEffects(
        style: [String: String],
        parentStyle: [String: String],
        rules: [String: KeyframesRule],
        registrations: [String: PropertyRegistration]
    ) -> [CSSAnimationEffect] {
        let lists = MotionLists(style, shorthand: .animation)
        var resolver = CustomPropertyResolver(values: style, registrations: registrations)
        let names = lists.values["animation-name"] ?? []
        return names.enumerated().compactMap { index, token in
            guard let name = keyframesName(token), let rule = rules[name] else { return nil }
            let stops = rule.propertyStops(resolver: &resolver, parentStyle: parentStyle)
            return CSSAnimationEffect(
                name: name,
                properties: stops,
                duration: lists["animation-duration", index].flatMap(seconds) ?? 0,
                delay: lists["animation-delay", index].flatMap(seconds) ?? 0,
                timing: lists["animation-timing-function", index].flatMap(TimingFunction.parse) ?? .ease,
                iterations: lists["animation-iteration-count", index].flatMap(iterationCount) ?? 1,
                direction: lists["animation-direction", index].flatMap {
                    AnimationDirection(rawValue: $0.lowercased())
                } ?? .normal,
                fill: lists["animation-fill-mode", index].flatMap {
                    AnimationFill(rawValue: $0.lowercased())
                } ?? .none,
                paused: lists["animation-play-state", index]?.lowercased() == "paused"
            )
        }
    }

    package func opacityTransition(style: [String: String]) -> OpacityTransition? {
        guard let rule = cssTransition(for: "opacity", style: style) else { return nil }
        return OpacityTransition(duration: rule.duration, delay: rule.delay, timing: rule.timing)
    }

    package static func expandTransitionShorthand(_ property: String) -> [String]? {
        transitionShorthandMap[canonicalCSSProperty(property)]
    }

    package func cssTransition(for property: String, style: [String: String]) -> CSSTransition? {
        let isDisplayNone = style["display"]?.lowercased() == "none"
        let target = canonicalCSSProperty(property)
        if isDisplayNone && target != "display" { return nil }
        let lists = MotionLists(style, shorthand: .transition)
        let properties = lists.values["transition-property"] ?? ["all"]
        guard
            let index = properties.lastIndex(where: { Self.transitionEntry($0, matches: target) })
        else { return nil }
        let allowDiscrete = lists["transition-behavior", index]?.lowercased() == "allow-discrete"
        if isDisplayNone && !allowDiscrete { return nil }
        return CSSTransition(
            property: target,
            duration: lists["transition-duration", index].flatMap(seconds) ?? 0,
            delay: lists["transition-delay", index].flatMap(seconds) ?? 0,
            timing: lists["transition-timing-function", index].flatMap(TimingFunction.parse) ?? .ease,
            allowDiscrete: allowDiscrete
        )
    }

    /// Evaluates `transition-property` once across a set of candidate longhand properties.
    package func cssTransitions(
        style: [String: String],
        properties candidates: Set<String>
    ) -> [String: CSSTransition] {
        guard !candidates.isEmpty else { return [:] }
        let isDisplayNone = style["display"]?.lowercased() == "none"
        if isDisplayNone && !candidates.contains(where: { canonicalCSSProperty($0) == "display" }) {
            return [:]
        }
        let lists = MotionLists(style, shorthand: .transition)
        let declared = lists.values["transition-property"] ?? ["all"]
        var result: [String: CSSTransition] = [:]
        for candidate in candidates {
            let target = canonicalCSSProperty(candidate)
            if isDisplayNone && target != "display" { continue }
            guard
                let index = declared.lastIndex(where: { Self.transitionEntry($0, matches: target) })
            else { continue }
            let allowDiscrete = lists["transition-behavior", index]?.lowercased() == "allow-discrete"
            if isDisplayNone && !allowDiscrete { continue }
            result[target] = CSSTransition(
                property: target,
                duration: lists["transition-duration", index].flatMap(seconds) ?? 0,
                delay: lists["transition-delay", index].flatMap(seconds) ?? 0,
                timing: lists["transition-timing-function", index].flatMap(TimingFunction.parse) ?? .ease,
                allowDiscrete: allowDiscrete
            )
        }
        return result
    }

    private static func transitionEntry(_ token: String, matches target: String) -> Bool {
        guard let raw = cssIdentifier(token) else { return false }
        let entry = canonicalCSSProperty(raw)
        if entry == "none" { return false }
        if entry == "all" || entry == target { return true }
        if let expanded = transitionShorthandMap[entry] {
            return expanded.contains(target)
        }
        return false
    }
}
