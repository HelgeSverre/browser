/// Per CSS Animations §3, combine declarations at equal offsets in source
/// order. Missing properties do not introduce interpolation stops.
struct KeyframesRule: Sendable {
    private struct Frame: Sendable {
        var opacity: String?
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
            guard offsets.count == selectors.count else { continue }
            var frame = Frame()
            for declaration in CSSParser.declarations(String(body)) where !declaration.important {
                switch declaration.name {
                case "opacity": frame.opacity = declaration.value
                case "animation-timing-function": frame.timing = declaration.value
                default: continue
                }
            }
            for offset in offsets {
                if let opacity = frame.opacity { stops[offset, default: Frame()].opacity = opacity }
                if let timing = frame.timing { stops[offset, default: Frame()].timing = timing }
            }
        }
        frames = stops.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private static func offset(_ token: String) -> Double? {
        switch token.lowercased() {
        case "from": return 0
        case "to": return 1
        default:
            guard token.last == "%", let value = cssNumber(String(token.dropLast())),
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
            guard let opacity = frame.opacity, let value = resolver.substituting(opacity) else { return nil }
            let component =
                ["initial", "unset"].contains(value.lowercased()) ? 1 : normalizedComponent(value)
            guard let component else { return nil }
            let timing = frame.timing.flatMap { resolver.substituting($0) }.flatMap(TimingFunction.parse)
            return OpacityKeyframe(offset: offset, opacity: component, timing: timing)
        }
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

    package func opacityTransition(style: [String: String]) -> OpacityTransition? {
        guard style["display"]?.lowercased() != "none" else { return nil }
        // CSS Transitions §3. A matching property keeps an existing transition
        // alive even if the new duration would prevent starting another one.
        let lists = MotionLists(style, shorthand: .transition)
        let properties = lists.values["transition-property"] ?? ["all"]
        guard
            let index = properties.lastIndex(where: {
                guard let property = cssIdentifier($0)?.lowercased() else { return false }
                return property == "opacity" || property == "all"
            })
        else { return nil }
        return OpacityTransition(
            duration: lists["transition-duration", index].flatMap(seconds) ?? 0,
            delay: lists["transition-delay", index].flatMap(seconds) ?? 0,
            timing: lists["transition-timing-function", index].flatMap(TimingFunction.parse) ?? .ease
        )
    }
}
