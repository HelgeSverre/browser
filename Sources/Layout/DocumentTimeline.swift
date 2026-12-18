import CSS
import DOM
import Foundation
import Graphics

/// One timeline per document. Replacing a layout tree does not restart its animations.
/// A display list retains only the immutable effects and their start times.
package final class DocumentTimeline {
    private typealias Instant = ContinuousClock.Instant

    private struct Target: Hashable {
        let element: ObjectIdentifier
        let pseudo: String?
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

        func sample(at time: Instant, underlying: Double) -> OpacitySample {
            let elapsed = (hold ?? (time - start)) / .seconds(1)
            return rule.sample(elapsed: elapsed, underlying: underlying)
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
        let transition: Transition?

        init(underlying: Double, animations: [Animation], transition: Transition?) {
            self.underlying = underlying
            self.animations = animations
            self.transition = transition
        }

        func sample(at time: Instant) -> (opacity: Double, needsFrame: Bool) {
            var opacity = underlying
            var needsFrame = false
            for animation in animations {
                let sample = animation.sample(at: time, underlying: opacity)
                opacity = sample.opacity ?? opacity
                needsFrame = needsFrame || sample.needsFrame
            }
            if let transition {
                let sample = transition.rule.sample(elapsed: transition.elapsed(at: time))
                opacity = sample.opacity ?? opacity
                needsFrame = needsFrame || sample.needsFrame
            }
            return (opacity, needsFrame)
        }
    }

    private let now: @Sendable () -> Instant
    private var states = [Target: State]()

    package init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Resolve an entire style change at the same instant. Omitting the boxes of a
    /// hidden subtree cancels its effects, even if its descendants still have rules.
    func update(_ root: Box, sheet: StyleSheet) {
        let time = now()
        var current = [Target: State](minimumCapacity: states.count)
        root.visitStyleTree { box in
            let node = box.isGenerated ? box.node.parent : box.node
            guard let node, node.isElement, box.display != "none" else { return }
            let key = Target(element: ObjectIdentifier(node), pseudo: box.pseudoElement)
            let next = resolve(key, node: node, style: box.style, sheet: sheet, at: time)
            current[key] = next
            box.opacityEffect = next.effects?.sample(at:)
        }
        states = current
    }

    /// A synchronous computed style read may start or interrupt an effect before
    /// the next layout. Keep unanimated values in the style cache.
    package func updateStyle(
        for node: Node,
        style: [String: String],
        sheet: StyleSheet,
        displayed: Bool
    ) {
        let key = Target(element: ObjectIdentifier(node), pseudo: nil)
        states[key] = displayed ? resolve(key, node: node, style: style, sheet: sheet, at: now()) : nil
    }

    package func computedStyle(for node: Node, base: [String: String]) -> [String: String] {
        let key = Target(element: ObjectIdentifier(node), pseudo: nil)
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
        let rules = sheet.opacityAnimations(for: node, style: style, pseudoElement: key.pseudo)
        let transition = transition(from: previous, to: opacity, style: style, sheet: sheet, at: time)
        guard !rules.isEmpty || transition != nil else {
            return State(node: node, opacity: opacity, effects: nil)
        }
        // CSS Animations §2 matches repeated names from the end, once per animation.
        var remaining = previous?.effects?.animations ?? []
        let animations = rules.reversed().map { rule in
            let index = remaining.lastIndex { $0.rule.name == rule.name }
            return Animation(rule, at: time, matching: index.map { remaining.remove(at: $0) })
        }
        let effects = Effects(underlying: opacity, animations: animations.reversed(), transition: transition)
        return State(node: node, opacity: opacity, effects: effects)
    }

    private func transition(
        from previous: State?,
        to opacity: Double,
        style: [String: String],
        sheet: StyleSheet,
        at time: Instant
    ) -> Transition? {
        guard let previous, previous.opacity != opacity || previous.effects?.transition != nil,
            let rule = sheet.opacityTransition(style: style)
        else { return nil }
        if let active = previous.effects?.transition {
            let elapsed = active.elapsed(at: time)
            if active.rule.to == opacity {
                return active.rule.sample(elapsed: elapsed).needsFrame ? active : nil
            }
            return active.rule.retarget(to: opacity, elapsed: elapsed, transition: rule)
                .map { Transition(rule: $0, start: time) }
        }
        return rule.start(from: previous.opacity, to: opacity).map { Transition(rule: $0, start: time) }
    }
}
