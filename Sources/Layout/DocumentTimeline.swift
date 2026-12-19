import CSS
import DOM
import Foundation
import Graphics

/// One timeline per document. Replacing a layout tree does not restart its animations.
/// A display list retains only the immutable effects and their start times.
package final class DocumentTimeline {
    private typealias Instant = ContinuousClock.Instant

    package struct Target: Hashable {
        let element: ObjectIdentifier
        let pseudo: String?

        package init(_ node: Node, pseudo: String?) {
            element = ObjectIdentifier(node)
            self.pseudo = pseudo
        }
    }

    private struct State {
        weak var node: Node?
        let opacity: Double
        let effects: Effects?
    }

    private struct Animation: Sendable {
        let rule: OpacityAnimation
        let start: Instant
        let hold: Duration?

        init(_ rule: OpacityAnimation, at now: Instant, matching previous: Animation?) {
            self.rule = rule
            let elapsed = previous.map { $0.hold ?? (now - $0.start) } ?? .zero
            start = now - elapsed
            hold = rule.paused ? elapsed : nil
        }

        func elapsed(at time: Instant) -> Double {
            (hold ?? (time - start)) / .seconds(1)
        }
    }

    private struct Transition: Sendable {
        let rule: RunningOpacityTransition
        let start: Instant

        func elapsed(at time: Instant) -> Double { (time - start) / .seconds(1) }
    }

    private final class Effects: Sendable {
        let underlying: Double
        let animations: [Animation]
        let suppressed: Bool
        let transition: Transition?

        init(underlying: Double, animations: [Animation], suppressed: Bool, transition: Transition?) {
            self.underlying = underlying
            self.animations = animations
            self.suppressed = suppressed
            self.transition = transition
        }

        // Infinite effects and times outside the clock's range have no wakeup.
        private func deadline(_ seconds: Double, from start: Instant) -> Instant? {
            guard Int64(exactly: seconds.rounded(.towardZero)) != nil else { return nil }
            return start + .seconds(seconds)
        }

        /// The group can be dropped when the last non-filling effect expires.
        /// A declaration can mask all animations without removing their clocks.
        var release: Instant? {
            var end = transition.flatMap { deadline($0.rule.releaseTime, from: $0.start) }
            guard !suppressed else { return end }
            for animation in animations {
                guard let seconds = animation.rule.releaseTime,
                    let time = deadline(seconds, from: animation.start)
                else { return nil }
                end = max(end ?? time, time)
            }
            return end
        }

        func animated(at time: Instant, base: Double, suppressed: Bool) -> OpacityFrame {
            guard !suppressed else { return OpacityFrame(opacity: base, needsFrame: false) }
            var opacity = base
            var needsFrame = false
            var wake: Instant?
            for animation in animations {
                let elapsed = animation.elapsed(at: time)
                let sample = animation.rule.sample(elapsed: elapsed, underlying: opacity)
                if let value = sample.opacity {
                    opacity = value
                    if !sample.usesUnderlying {
                        // A replacement masks earlier animations until this one changes.
                        needsFrame = false
                        wake = nil
                    }
                }
                guard sample.needsFrame else { continue }
                if elapsed < animation.rule.delay {
                    if let start = deadline(animation.rule.delay, from: animation.start) {
                        wake = min(wake ?? start, start)
                    }
                } else {
                    needsFrame = true
                }
            }
            return OpacityFrame(opacity: opacity, needsFrame: needsFrame, wake: wake)
        }

        func sample(at time: Instant) -> OpacityFrame {
            if let transition {
                let elapsed = transition.elapsed(at: time)
                if let opacity = transition.rule.sample(elapsed: elapsed).opacity {
                    let delay = transition.rule.delay
                    return OpacityFrame(
                        opacity: opacity,
                        needsFrame: elapsed >= delay,
                        wake: elapsed < delay ? deadline(delay, from: transition.start) : nil
                    )
                }
            }
            return animated(at: time, base: underlying, suppressed: suppressed)
        }
    }

    private let now: @Sendable () -> Instant
    private var states = [Target: State]()
    private var nextRelease: Instant?
    package private(set) var nextPaintDeadline: ContinuousClock.Instant?

    func didPaint(_ list: DisplayList) {
        nextPaintDeadline = nextRelease == nil ? nil : list.nextAnimationRelease
    }

    /// Consume the deadline once. The retained layout refreshes stacking order
    /// when it paints, even when the document has no JavaScript event loop.
    package func requestRepaint() { nextPaintDeadline = nil }

    package init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Resolve an entire style change at the same instant. Omitting the boxes of a
    /// hidden subtree cancels its effects, even if its descendants still have rules.
    @discardableResult
    func update(_ root: Box, sheet: StyleSheet) -> LayoutEngine.AttributeStyleUpdate {
        let time = now()
        var refresh = LayoutEngine.AttributeStyleUpdate.unchanged
        nextRelease = nil
        // A recascade that changes no drawing keeps the previous display
        // list and its deadline. A new paint replaces both together.
        var current = [Target: State](minimumCapacity: states.count)
        root.visitStyleTree { box in
            let node = box.isGenerated ? box.node.parent : box.node
            guard let node, node.isElement, box.display != "none" else { return }
            let key = Target(node, pseudo: box.pseudoElement)
            let next = resolve(key, node: node, style: box.style, sheet: sheet, at: time)
            current[key] = next
            let wasAttached = box.opacityEffect != nil
            attach(next.effects, to: box, at: time)
            // A change in cascade priority can suppress an effect even when
            // the underlying opacity string stays identical.
            if wasAttached != (box.opacityEffect != nil), refresh != .rebuild {
                refresh = box.isInlineContainer ? .rebuild : .paint
            }
        }
        states = current
        return refresh
    }

    private func attach(_ effects: Effects?, to box: Box, at time: Instant) {
        box.opacityEffect = nil
        guard let effects, !effects.suppressed || effects.transition != nil else { return }
        let release = effects.release
        if let end = release {
            guard time < end else { return }
            nextRelease = min(nextRelease ?? end, end)
        }
        box.opacityEffect = (effects.sample(at:), release)
    }

    func expireEffects(in root: Box) -> LayoutEngine.AttributeStyleUpdate {
        guard let nextRelease, now() >= nextRelease else { return .unchanged }
        let time = now()
        self.nextRelease = nil
        nextPaintDeadline = nil
        var refresh = LayoutEngine.AttributeStyleUpdate.paint
        root.visitStyleTree { box in
            guard box.opacityEffect != nil,
                let node = box.isGenerated ? box.node.parent : box.node
            else { return }
            let key = Target(node, pseudo: box.pseudoElement)
            attach(states[key]?.effects, to: box, at: time)
            if box.isInlineContainer, box.opacityEffect == nil { refresh = .rebuild }
        }
        return refresh
    }

    /// A style flush for any descendant observes the same hidden subtree.
    package func discardSubtree(_ root: Node) {
        func discard(_ node: Node) {
            guard node.isElement else { return }
            for pseudo in [nil, "before", "after"] {
                states.removeValue(forKey: Target(node, pseudo: pseudo))
            }
        }
        discard(root)
        root.flatTreeDescendants.forEach(discard)
    }

    /// A synchronous computed style read may start or interrupt an effect before
    /// the next layout. Keep unanimated values in the style cache.
    package func updateStyle(
        for node: Node,
        pseudo: String?,
        style: [String: String],
        sheet: StyleSheet
    ) {
        let key = Target(node, pseudo: pseudo)
        if pseudo != nil,
            style["display"] == "none" || ["none", "normal"].contains(style["content"] ?? "normal")
        {
            states.removeValue(forKey: key)
            return
        }
        states[key] = resolve(key, node: node, style: style, sheet: sheet, at: now())
    }

    package func computedStyle(for node: Node, pseudo: String?, base: [String: String]) -> [String: String] {
        let key = Target(node, pseudo: pseudo)
        guard let state = states[key], state.node === node, let effects = state.effects else { return base }
        var result = base
        result["opacity"] = String(format: "%.6g", effects.sample(at: now()).opacity)
        return result
    }

    private func resolve(
        _ key: Target,
        node: Node,
        style: [String: String],
        sheet: StyleSheet,
        at time: Instant
    ) -> State {
        let previous = states[key].flatMap { $0.node === node ? $0 : nil }
        let opacity = style["opacity"].flatMap(normalizedComponent) ?? 1
        let (rules, suppressed) = sheet.opacityAnimations(for: node, style: style, pseudoElement: key.pseudo)
        let transition = transition(
            from: previous,
            to: opacity,
            suppressed: suppressed,
            style: style,
            sheet: sheet,
            at: time
        )
        guard !rules.isEmpty || transition != nil else {
            return State(node: node, opacity: opacity, effects: nil)
        }
        // CSS Animations §2 matches repeated names from the end, once per animation.
        var remaining = previous?.effects?.animations ?? []
        let animations = rules.reversed().map { rule in
            let index = remaining.lastIndex { $0.rule.name == rule.name }
            return Animation(rule, at: time, matching: index.map { remaining.remove(at: $0) })
        }
        let effects = Effects(
            underlying: opacity,
            animations: animations.reversed(),
            suppressed: suppressed,
            transition: transition
        )
        return State(node: node, opacity: opacity, effects: effects)
    }

    private func transition(
        from previous: State?,
        to opacity: Double,
        suppressed: Bool,
        style: [String: String],
        sheet: StyleSheet,
        at time: Instant
    ) -> Transition? {
        guard let previous else { return nil }
        let changed = previous.opacity != opacity || (previous.effects?.suppressed ?? false) != suppressed
        let active = previous.effects?.transition.flatMap {
            $0.rule.sample(elapsed: $0.elapsed(at: time)).opacity == nil ? nil : $0
        }
        guard changed || active != nil, let rule = sheet.opacityTransition(style: style) else { return nil }
        // Merely advancing an animation is not a change in the transition's
        // target. A layout pass must leave the running transition alone.
        guard changed else { return active }
        // CSS Transitions §3 uses the previous animations at the same time
        // on both sides of a style change. A transition overrides that stack.
        let target =
            previous.effects?.animated(at: time, base: opacity, suppressed: suppressed).opacity ?? opacity
        if let active {
            let elapsed = active.elapsed(at: time)
            if active.rule.to == target { return active }
            return active.rule.retarget(to: target, elapsed: elapsed, transition: rule)
                .map { Transition(rule: $0, start: time) }
        }
        let from = previous.effects?.sample(at: time).opacity ?? previous.opacity
        return rule.start(from: from, to: target).map { Transition(rule: $0, start: time) }
    }
}
