import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import simd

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

    package enum StyleTickImpact: Sendable, Equatable {
        case none
        case paint
        case layout
    }

    package enum AnimationEventKind: String, Sendable, Equatable {
        case start = "animationstart"
        case iteration = "animationiteration"
        case end = "animationend"
        case cancel = "animationcancel"
    }

    package struct AnimationLifecycleEvent {
        package let kind: AnimationEventKind
        package let target: Node
        package let animationName: String
        package let elapsedTime: Double
        package let pseudoElement: String

        package init(
            kind: AnimationEventKind,
            target: Node,
            animationName: String,
            elapsedTime: Double,
            pseudoElement: String
        ) {
            self.kind = kind
            self.target = target
            self.animationName = animationName
            self.elapsedTime = elapsedTime
            self.pseudoElement = pseudoElement
        }
    }

    package enum TransitionEventKind: String, Sendable, Equatable {
        case run = "transitionrun"
        case start = "transitionstart"
        case end = "transitionend"
        case cancel = "transitioncancel"
    }

    package struct TransitionLifecycleEvent {
        package let kind: TransitionEventKind
        package let target: Node
        package let propertyName: String
        package let elapsedTime: Double
        package let pseudoElement: String

        package init(
            kind: TransitionEventKind,
            target: Node,
            propertyName: String,
            elapsedTime: Double,
            pseudoElement: String
        ) {
            self.kind = kind
            self.target = target
            self.propertyName = propertyName
            self.elapsedTime = elapsedTime
            self.pseudoElement = pseudoElement
        }
    }

    package enum LifecycleEvent {
        case animation(AnimationLifecycleEvent)
        case transition(TransitionLifecycleEvent)
    }

    package struct AnimationHandle: Hashable, Sendable {
        fileprivate let rawValue: UInt64
    }

    package enum AnimationPlayState: String, Sendable, Equatable {
        case idle
        case running
        case paused
        case finished
    }

    package enum ManagedAnimationKind: Sendable, Equatable {
        case cssAnimation(name: String)
        case cssTransition(property: String)
        case webAnimation
    }

    package enum HandleTermination: Sendable, Equatable {
        case finished(currentTimeMs: Double)
        case canceled
    }

    package struct AnimationSnapshot {
        package let handle: AnimationHandle
        package let kind: ManagedAnimationKind
        package let target: Node
        package let pseudoElement: String
        package let id: String
        package let playState: AnimationPlayState
        package let currentTime: Double?
        package let startTime: Double?
        package let playbackRate: Double
        package let duration: Double
        package let delay: Double
        package let iterations: Double
        package let direction: String
        package let fill: String
        package let easing: String
    }

    package struct AnimationKeyframeSnapshot: Sendable {
        package let offset: Double
        package let easing: String
        package let properties: [(name: String, value: String)]
    }

    // MARK: - Internal Constants

    static let compositedTransformProperties: Set<String> = [
        "transform", "translate", "rotate", "scale",
    ]
    static let compositedProperties: Set<String> = [
        "opacity", "transform", "translate", "rotate", "scale",
    ]
    static let mainThreadPaintOnlyProperties: Set<String> = [
        "accent-color", "backdrop-filter", "background-attachment", "background-blend-mode",
        "background-clip",
        "background-color", "background-image", "background-origin", "background-position",
        "background-position-x", "background-position-y", "background-repeat", "background-size",
        "border-bottom-color", "border-left-color", "border-right-color", "border-top-color",
        "border-top-left-radius", "border-top-right-radius",
        "border-bottom-right-radius", "border-bottom-left-radius",
        "box-shadow", "caret-color", "clip-path", "cursor", "filter", "mix-blend-mode",
        "opacity", "outline-color", "outline-offset", "outline-style", "outline-width",
        "perspective", "perspective-origin", "pointer-events", "transform-origin",
        "visibility", "z-index",
    ]
    private static let styleTickCadence: Duration = .milliseconds(16)

    // MARK: - Timing Helpers

    package static func safeAdd(_ seconds: Double, to base: ContinuousClock.Instant)
        -> ContinuousClock.Instant?
    {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max / 2) else { return nil }
        return base + .seconds(seconds)
    }

    private static func formatPseudo(_ pseudo: String?) -> String {
        guard let pseudo, !pseudo.isEmpty else { return "" }
        return pseudo.hasPrefix("::") ? pseudo : "::\(pseudo)"
    }

    private static func snapBoundary(_ value: Double) -> Double {
        let nearest = value.rounded()
        if abs(value - nearest) < 1e-9 { return nearest }
        return value
    }

    private static func hasEnded(elapsed: Double, end: Double) -> Bool {
        elapsed >= end || (elapsed > 0 && end.isFinite && elapsed.nextUp == end)
    }

    private static func hasActiveTransitionDeclaration(_ style: ComputedStyle) -> Bool {
        if let prop = style["transition-property"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            prop == "none"
        {
            return false
        }
        func hasNonZeroTime(_ value: String?) -> Bool {
            guard let value, !value.isEmpty else { return false }
            for token in splitTopLevel(value, separator: ",") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if trimmed.isEmpty || trimmed == "0s" || trimmed == "0ms" || trimmed == "0" { continue }
                return true
            }
            return false
        }
        return hasNonZeroTime(style["transition-duration"]) || hasNonZeroTime(style["transition-delay"])
    }

    private func isActiveDisplayExit(_ state: State, at time: Instant) -> Bool {
        guard let display = state.transitions["display"], !display.isCanceled else { return false }
        return display.rule.phase(elapsed: display.elapsed(at: time)) != .after
            && display.rule.to.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none"
    }

    private func canTransitionToDisplayNone(
        _ old: State,
        afterStyle style: ComputedStyle,
        sheet: StyleSheet,
        at time: Instant
    ) -> Bool {
        guard old.hasResolvedBaseStyle,
            style["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none",
            Self.hasActiveTransitionDeclaration(style),
            let displayRule = sheet.cssTransitions(style: style, properties: ["display"])["display"],
            displayRule.allowDiscrete
        else { return false }
        let previousDisplay =
            (old.baseStyle["display"] ?? CSSInterpolation.initialValue(for: "display"))
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return previousDisplay != "none" || isActiveDisplayExit(old, at: time)
    }

    // MARK: - Sendable Effect Snapshots (retained by DisplayList)

    private struct TimedAnimation: Sendable {
        let rule: CSSAnimationEffect
        let isWebAnimation: Bool
        let startTime: Instant?
        let holdTime: Double?
        let playbackRate: Double
        let isPaused: Bool
        let isCanceled: Bool
        var scrollProgress: Double? = nil

        var isScrollDriven: Bool { rule.timeline != .auto }

        var isActiveForSampling: Bool {
            switch rule.timeline {
            case .auto: return !isCanceled
            case .none: return false
            case .scroll, .view, .named: return !isCanceled && scrollProgress != nil
            }
        }

        var samplingRule: CSSAnimationEffect {
            isScrollDriven ? rule.normalizedForScrollSampling() : rule
        }

        var rawEnd: Double { rule.delay + rule.activeDuration }

        func elapsed(at time: Instant) -> Double {
            if isScrollDriven {
                let p = scrollProgress ?? 0
                let iters = samplingRule.iterations
                return p * (iters.isFinite && iters > 0 ? iters : 1)
            }
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isScrollDriven, !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite
            else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func needsFrameAndWake(at time: Instant) -> (needsFrame: Bool, wake: Instant?) {
            guard !isScrollDriven, !isPaused, !isCanceled, playbackRate != 0 else { return (false, nil) }
            let t = elapsed(at: time)
            let delay = rule.delay
            let end = rawEnd
            if playbackRate > 0 {
                if DocumentTimeline.hasEnded(elapsed: t, end: end) { return (false, nil) }
                if t < delay {
                    return (false, instant(forElapsed: delay))
                }
                return (true, nil)
            } else {
                if t <= 0 { return (false, nil) }
                if end.isFinite && t > end {
                    return (false, instant(forElapsed: end))
                }
                return (true, nil)
            }
        }

        var releaseInstant: Instant? {
            guard !isScrollDriven, !isCanceled else { return nil }
            guard !isPaused, playbackRate != 0 else { return nil }
            if playbackRate > 0 {
                guard rule.fill != .forwards, rule.fill != .both else { return nil }
                return instant(forElapsed: rawEnd)
            } else {
                guard rule.fill != .backwards, rule.fill != .both else { return nil }
                return instant(forElapsed: 0)
            }
        }
    }

    private struct TimedTransition: Sendable {
        let rule: RunningCSSTransition
        let startTime: Instant?
        let holdTime: Double?
        let playbackRate: Double
        let isPaused: Bool
        let isCanceled: Bool

        func elapsed(at time: Instant) -> Double {
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func isActive(at time: Instant) -> Bool {
            guard !isCanceled else { return false }
            let t = elapsed(at: time)
            if playbackRate < 0, t <= 0 { return false }
            return rule.phase(elapsed: t) != .after
        }

        func needsFrameAndWake(at time: Instant) -> (needsFrame: Bool, wake: Instant?) {
            guard !isPaused, !isCanceled, playbackRate != 0 else { return (false, nil) }
            let t = elapsed(at: time)
            if playbackRate > 0 {
                if rule.phase(elapsed: t) == .after { return (false, nil) }
                if t < rule.delay {
                    return (false, instant(forElapsed: rule.delay))
                }
                return (true, nil)
            } else {
                if t <= 0 { return (false, nil) }
                return (true, nil)
            }
        }

        var releaseInstant: Instant? {
            guard !isCanceled, !isPaused, playbackRate != 0 else { return nil }
            return playbackRate > 0 ? instant(forElapsed: rule.releaseTime) : instant(forElapsed: 0)
        }
    }

    private final class OpacityEffectSampler: Sendable {
        let underlying: Double
        let cssAnimations: [TimedAnimation]
        let webAnimations: [TimedAnimation]
        let suppressed: Bool
        let transition: TimedTransition?

        init(
            underlying: Double,
            cssAnimations: [TimedAnimation],
            webAnimations: [TimedAnimation],
            suppressed: Bool,
            transition: TimedTransition?
        ) {
            self.underlying = underlying
            self.cssAnimations = cssAnimations
            self.webAnimations = webAnimations
            self.suppressed = suppressed
            self.transition = transition
        }

        var release: Instant? {
            var end: Instant?
            if let transition {
                guard let t = transition.releaseInstant else { return nil }
                end = max(end ?? t, t)
            }
            if !suppressed {
                for anim in cssAnimations {
                    guard let t = anim.releaseInstant else { return nil }
                    end = max(end ?? t, t)
                }
            }
            for anim in webAnimations {
                guard let t = anim.releaseInstant else { return nil }
                end = max(end ?? t, t)
            }
            return end
        }

        func sample(at time: Instant) -> OpacityFrame {
            var opacity = underlying
            var needsFrame = false
            var wake: Instant?

            // CSS Animations (suppressed if `!important` wins in cascade).
            if !suppressed {
                for anim in cssAnimations where anim.isActiveForSampling {
                    let t = anim.elapsed(at: time)
                    let sample = anim.samplingRule.sampleOpacity(elapsed: t, underlying: opacity)
                    if let value = sample.opacity {
                        opacity = value
                        if !sample.usesUnderlying {
                            needsFrame = false
                            wake = nil
                        }
                    }
                    let schedule = anim.needsFrameAndWake(at: time)
                    if schedule.needsFrame { needsFrame = true }
                    if let w = schedule.wake { wake = min(wake ?? w, w) }
                }
            }

            // CSS Transitions override CSS Animations (CSS Cascade 4).
            if let transition, !transition.isCanceled {
                let t = transition.elapsed(at: time)
                if let eased = transition.rule.progress(elapsed: t),
                    let from = normalizedComponent(transition.rule.from),
                    let to = normalizedComponent(transition.rule.to)
                {
                    opacity = eased == 1 ? to : min(1, max(0, from + (to - from) * eased))
                    let schedule = transition.needsFrameAndWake(at: time)
                    needsFrame = schedule.needsFrame
                    wake = schedule.wake
                }
            }

            // Web Animations (Element.animate) layer on top.
            for anim in webAnimations where !anim.isCanceled {
                let t = anim.elapsed(at: time)
                let sample = anim.rule.sampleOpacity(elapsed: t, underlying: opacity)
                if let value = sample.opacity {
                    opacity = value
                    if !sample.usesUnderlying {
                        needsFrame = false
                        wake = nil
                    }
                }
                let schedule = anim.needsFrameAndWake(at: time)
                if schedule.needsFrame { needsFrame = true }
                if let w = schedule.wake { wake = min(wake ?? w, w) }
            }

            return OpacityFrame(opacity: min(1, max(0, opacity)), needsFrame: needsFrame, wake: wake)
        }
    }

    private final class TransformEffectSampler: Sendable {
        let underlyingTranslate: String
        let underlyingRotate: String
        let underlyingScale: String
        let underlyingTransform: String
        let cssAnimations: [TimedAnimation]
        let webAnimations: [TimedAnimation]
        let suppressedProperties: Set<String>
        let transitions: [String: TimedTransition]
        let baseContext: CSSInterpolationContext
        let hasIndividualTransformActivity: Bool

        init(
            underlyingTranslate: String,
            underlyingRotate: String,
            underlyingScale: String,
            underlyingTransform: String,
            cssAnimations: [TimedAnimation],
            webAnimations: [TimedAnimation],
            suppressedProperties: Set<String>,
            transitions: [String: TimedTransition],
            baseContext: CSSInterpolationContext
        ) {
            self.underlyingTranslate = underlyingTranslate
            self.underlyingRotate = underlyingRotate
            self.underlyingScale = underlyingScale
            self.underlyingTransform = underlyingTransform
            self.cssAnimations = cssAnimations
            self.webAnimations = webAnimations
            self.suppressedProperties = suppressedProperties
            self.transitions = transitions
            self.baseContext = baseContext

            let individual: Set<String> = ["translate", "rotate", "scale"]
            let staticIndividual =
                underlyingTranslate != "none" || underlyingRotate != "none" || underlyingScale != "none"
            let animatedIndividual =
                !transitions.keys.filter { individual.contains($0) }.isEmpty
                || cssAnimations.contains { !$0.rule.animatedProperties.isDisjoint(with: individual) }
                || webAnimations.contains { !$0.rule.animatedProperties.isDisjoint(with: individual) }
            hasIndividualTransformActivity = staticIndividual || animatedIndividual
        }

        var release: Instant? {
            var end: Instant?
            for transition in transitions.values {
                guard let t = transition.releaseInstant else { return nil }
                end = max(end ?? t, t)
            }
            for anim in cssAnimations {
                let activeProps = anim.rule.animatedProperties
                    .intersection(DocumentTimeline.compositedTransformProperties)
                    .subtracting(suppressedProperties)
                guard !activeProps.isEmpty else { continue }
                guard let t = anim.releaseInstant else { return nil }
                end = max(end ?? t, t)
            }
            for anim in webAnimations {
                guard
                    !anim.rule.animatedProperties
                        .isDisjoint(with: DocumentTimeline.compositedTransformProperties)
                else { continue }
                guard let t = anim.releaseInstant else { return nil }
                end = max(end ?? t, t)
            }
            return end
        }

        private func sampleStringProperty(
            _ property: String,
            underlying: String,
            at time: Instant,
            context: CSSInterpolationContext
        ) -> (value: String, needsFrame: Bool, wake: Instant?) {
            var value = underlying
            var needsFrame = false
            var wake: Instant?

            if !suppressedProperties.contains(property) {
                for anim in cssAnimations
                where anim.isActiveForSampling && anim.rule.properties[property] != nil {
                    let t = anim.elapsed(at: time)
                    let sample = anim.samplingRule.sampleProperty(
                        property,
                        elapsed: t,
                        underlying: value,
                        context: context
                    )
                    if let v = sample.value {
                        value = v
                        if !sample.usesUnderlying {
                            needsFrame = false
                            wake = nil
                        }
                    }
                    let schedule = anim.needsFrameAndWake(at: time)
                    if schedule.needsFrame { needsFrame = true }
                    if let w = schedule.wake { wake = min(wake ?? w, w) }
                }
            }

            if let transition = transitions[property], !transition.isCanceled {
                let t = transition.elapsed(at: time)
                let sample = transition.rule.sample(elapsed: t, context: context)
                if let v = sample.value {
                    value = v
                    let schedule = transition.needsFrameAndWake(at: time)
                    needsFrame = schedule.needsFrame
                    wake = schedule.wake
                }
            }

            for anim in webAnimations
            where !anim.isCanceled && anim.rule.properties[property] != nil {
                let t = anim.elapsed(at: time)
                let sample = anim.rule.sampleProperty(
                    property,
                    elapsed: t,
                    underlying: value,
                    context: context
                )
                if let v = sample.value {
                    value = v
                    if !sample.usesUnderlying {
                        needsFrame = false
                        wake = nil
                    }
                }
                let schedule = anim.needsFrameAndWake(at: time)
                if schedule.needsFrame { needsFrame = true }
                if let w = schedule.wake { wake = min(wake ?? w, w) }
            }

            return (value, needsFrame, wake)
        }

        /// Fast typed matrix path for `transform` avoiding CSS string round-trips.
        private func sampleTransformMatrix(
            at time: Instant,
            context: CSSInterpolationContext
        ) -> (matrix: simd_double4x4, needsFrame: Bool, wake: Instant?) {
            var currentResult: TransformInterpolation.Result?
            var currentText = underlyingTransform
            var needsFrame = false
            var wake: Instant?

            func applyAnimation(_ anim: TimedAnimation) {
                let t = anim.elapsed(at: time)
                let rule = anim.samplingRule
                let timing = rule.timingSample(elapsed: t)
                let sample = rule.sampleTransform(
                    elapsed: t,
                    underlying: currentText,
                    context: context
                )
                if timing.isFilling {
                    if let result = sample.result {
                        currentResult = result
                        currentText = sample.text ?? result.cssText
                    } else {
                        currentResult = nil
                        currentText = sample.text ?? "none"
                    }
                    if !sample.usesUnderlying {
                        needsFrame = false
                        wake = nil
                    }
                }
                let schedule = anim.needsFrameAndWake(at: time)
                if schedule.needsFrame { needsFrame = true }
                if let w = schedule.wake { wake = min(wake ?? w, w) }
            }

            if !suppressedProperties.contains("transform") {
                for anim in cssAnimations
                where anim.isActiveForSampling && anim.rule.properties["transform"] != nil {
                    applyAnimation(anim)
                }
            }

            if let transition = transitions["transform"], !transition.isCanceled {
                let t = transition.elapsed(at: time)
                if let eased = transition.rule.progress(elapsed: t) {
                    if let result = TransformInterpolation.interpolate(
                        from: transition.rule.from,
                        to: transition.rule.to,
                        progress: eased,
                        context: context
                    ) {
                        currentResult = result
                        currentText =
                            TransformInterpolation.interpolateCSSText(
                                from: transition.rule.from,
                                to: transition.rule.to,
                                progress: eased,
                                context: context
                            ) ?? result.cssText
                    } else {
                        currentResult = nil
                        currentText = "none"
                    }
                    let schedule = transition.needsFrameAndWake(at: time)
                    needsFrame = schedule.needsFrame
                    wake = schedule.wake
                }
            }

            for anim in webAnimations
            where !anim.isCanceled && anim.rule.properties["transform"] != nil {
                applyAnimation(anim)
            }

            let matrix: simd_double4x4
            if let currentResult {
                matrix = currentResult.matrix
            } else if currentText != "none", !currentText.isEmpty {
                matrix =
                    TransformInterpolation.composeMatrix(
                        translate: nil,
                        rotate: nil,
                        scale: nil,
                        transform: currentText,
                        context: context
                    ).matrix
            } else {
                matrix = matrix_identity_double4x4
            }
            return (matrix, needsFrame, wake)
        }

        func sample(at time: Instant, boxSize: CGSize) -> TransformFrame {
            var context = baseContext
            context.referenceBox = boxSize

            let tSample = sampleTransformMatrix(at: time, context: context)
            if !hasIndividualTransformActivity {
                return TransformFrame(
                    transform: Transform3D(tSample.matrix),
                    needsFrame: tSample.needsFrame,
                    wake: tSample.wake
                )
            }

            let trSample = sampleStringProperty(
                "translate",
                underlying: underlyingTranslate,
                at: time,
                context: context
            )
            let roSample = sampleStringProperty(
                "rotate",
                underlying: underlyingRotate,
                at: time,
                context: context
            )
            let scSample = sampleStringProperty(
                "scale",
                underlying: underlyingScale,
                at: time,
                context: context
            )

            let individual = TransformInterpolation.composeMatrix(
                translate: trSample.value,
                rotate: roSample.value,
                scale: scSample.value,
                transform: nil,
                context: context
            ).matrix
            let combined = individual * tSample.matrix

            let needsFrame =
                trSample.needsFrame || roSample.needsFrame || scSample.needsFrame || tSample.needsFrame
            var wake = tSample.wake
            for candidate in [trSample.wake, roSample.wake, scSample.wake].compactMap({ $0 }) {
                wake = min(wake ?? candidate, candidate)
            }
            return TransformFrame(transform: Transform3D(combined), needsFrame: needsFrame, wake: wake)
        }
    }

    // MARK: - Live Timeline State (document executor only)

    private final class AnimationInstance {
        let handle: AnimationHandle
        let isWebAnimation: Bool
        let creationOrder: UInt64
        var rule: CSSAnimationEffect
        var id: String
        var startTime: Instant?
        var holdTime: Double?
        var playbackRate: Double = 1.0
        var isPaused: Bool
        var isCanceled: Bool = false
        var hasExplicitPlayState: Bool = false
        var lastCSSPaused: Bool

        // CSS AnimationEvent tracking
        var hasDispatchedStart: Bool = false
        var lastIteration: Double = 0
        var hasDispatchedEnd: Bool = false

        init(
            handle: AnimationHandle,
            creationOrder: UInt64,
            rule: CSSAnimationEffect,
            isWebAnimation: Bool,
            id: String = "",
            at time: Instant
        ) {
            self.handle = handle
            self.creationOrder = creationOrder
            self.rule = rule
            self.isWebAnimation = isWebAnimation
            self.id = id
            self.isPaused = rule.paused
            self.lastCSSPaused = rule.paused
            if rule.paused {
                self.startTime = nil
                self.holdTime = 0
            } else {
                self.startTime = time
                self.holdTime = nil
            }
        }

        var scrollProgress: Double? = nil

        var isScrollDriven: Bool { rule.timeline != .auto }

        var isActiveForSampling: Bool {
            switch rule.timeline {
            case .auto: return !isCanceled
            case .none: return false
            case .scroll, .view, .named: return !isCanceled && scrollProgress != nil
            }
        }

        var samplingRule: CSSAnimationEffect {
            isScrollDriven ? rule.normalizedForScrollSampling() : rule
        }

        var rawEnd: Double { rule.delay + rule.activeDuration }
        var effectEnd: Double { max(0, rawEnd) }

        func elapsed(at time: Instant) -> Double {
            if isScrollDriven {
                let p = scrollProgress ?? 0
                let iters = samplingRule.iterations
                return p * (iters.isFinite && iters > 0 ? iters : 1)
            }
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func playState(at time: Instant) -> AnimationPlayState {
            if isCanceled { return .idle }
            if isScrollDriven {
                return scrollProgress != nil ? (isPaused ? .paused : .running) : .idle
            }
            if isPaused { return .paused }
            let t = elapsed(at: time)
            if playbackRate > 0, effectEnd.isFinite, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) {
                return .finished
            }
            if playbackRate < 0, t <= 0 {
                return .finished
            }
            return .running
        }

        func isFinishedNonFilling(at time: Instant) -> Bool {
            guard !isCanceled, !isPaused else { return false }
            let t = elapsed(at: time)
            if playbackRate > 0 {
                guard effectEnd.isFinite, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) else {
                    return false
                }
                return rule.fill == .none || rule.fill == .backwards
            } else if playbackRate < 0 {
                guard t <= 0 else { return false }
                return rule.fill == .none || rule.fill == .forwards
            }
            return false
        }

        func clampedCurrentTimeSeconds(at time: Instant) -> Double? {
            guard !isCanceled else { return nil }
            let t = elapsed(at: time)
            if !isPaused {
                if playbackRate > 0, effectEnd.isFinite, t >= effectEnd { return effectEnd }
                if playbackRate < 0, t <= 0 { return 0 }
            }
            return t
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func timedSnapshot() -> TimedAnimation {
            TimedAnimation(
                rule: rule,
                isWebAnimation: isWebAnimation,
                startTime: startTime,
                holdTime: holdTime,
                playbackRate: playbackRate,
                isPaused: isPaused,
                isCanceled: isCanceled,
                scrollProgress: scrollProgress
            )
        }

        func needsFrameAndWake(at time: Instant) -> (needsFrame: Bool, wake: Instant?) {
            timedSnapshot().needsFrameAndWake(at: time)
        }

        func pause(at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            holdTime = current
            startTime = nil
            isPaused = true
            isCanceled = false
            hasExplicitPlayState = true
        }

        func play(at time: Instant) {
            let wasCanceled = isCanceled
            var current = wasCanceled ? 0 : (clampedCurrentTimeSeconds(at: time) ?? 0)
            var restarted = wasCanceled
            if playbackRate > 0 {
                if current < 0 || (effectEnd.isFinite && current >= effectEnd) {
                    current = 0
                    restarted = true
                }
            } else if playbackRate < 0 {
                if current <= 0 || (effectEnd.isFinite && current > effectEnd) {
                    current = effectEnd.isFinite ? effectEnd : 0
                    restarted = true
                }
            }
            if restarted {
                hasDispatchedStart = false
                hasDispatchedEnd = false
                lastIteration = 0
            }
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
            if playbackRate == 0 {
                holdTime = current
                startTime = nil
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-current / playbackRate, to: time) ?? time
            }
        }

        func finish(at time: Instant) -> Bool {
            guard playbackRate != 0 else { return false }
            if playbackRate > 0, !effectEnd.isFinite { return false }
            let target = playbackRate > 0 ? effectEnd : 0
            holdTime = target
            startTime = DocumentTimeline.safeAdd(-target / playbackRate, to: time)
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
            return true
        }

        func setCurrentTime(_ ms: Double?, at time: Instant) {
            guard let ms else {
                holdTime = nil
                startTime = nil
                isCanceled = true
                return
            }
            let sec = ms / 1000.0
            let wasIdle = isCanceled
            isCanceled = false
            hasExplicitPlayState = true
            if wasIdle || isPaused || playbackRate == 0 {
                holdTime = sec
                startTime = nil
                if wasIdle { isPaused = true }
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-sec / playbackRate, to: time) ?? time
            }
        }

        func setStartTime(_ ms: Double?, origin: Instant, at time: Instant) {
            guard let ms else {
                let current = clampedCurrentTimeSeconds(at: time) ?? 0
                holdTime = current
                startTime = nil
                isPaused = true
                hasExplicitPlayState = true
                return
            }
            startTime = DocumentTimeline.safeAdd(ms / 1000.0, to: origin) ?? origin
            holdTime = nil
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
        }

        func setPlaybackRate(_ rate: Double, at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            playbackRate = rate
            if !isPaused && !isCanceled {
                if rate == 0 {
                    holdTime = current
                    startTime = nil
                } else {
                    holdTime = nil
                    startTime = DocumentTimeline.safeAdd(-current / rate, to: time) ?? time
                }
            }
        }

        func snapshot(target: Node, pseudo: String, origin: Instant, at time: Instant) -> AnimationSnapshot {
            let state = playState(at: time)
            let curMs = clampedCurrentTimeSeconds(at: time).map { $0 * 1000.0 }
            let startMs: Double? =
                (isPaused || isCanceled)
                ? nil
                : startTime.map { (($0 - origin) / .seconds(1)) * 1000.0 }
            return AnimationSnapshot(
                handle: handle,
                kind: isWebAnimation ? .webAnimation : .cssAnimation(name: rule.name),
                target: target,
                pseudoElement: pseudo,
                id: id,
                playState: state,
                currentTime: curMs,
                startTime: startMs,
                playbackRate: playbackRate,
                duration: rule.duration * 1000.0,
                delay: rule.delay * 1000.0,
                iterations: rule.iterations,
                direction: rule.direction.rawValue,
                fill: rule.fill.rawValue,
                easing: rule.timing.cssText
            )
        }
    }

    private final class TransitionInstance {
        let handle: AnimationHandle
        let creationOrder: UInt64
        var rule: RunningCSSTransition
        var id: String = ""
        var startTime: Instant?
        var holdTime: Double?
        var playbackRate: Double = 1.0
        var isPaused: Bool = false
        var isCanceled: Bool = false

        // CSS TransitionEvent tracking
        var hasDispatchedRun: Bool = false
        var hasDispatchedStart: Bool = false
        var hasDispatchedEnd: Bool = false

        init(handle: AnimationHandle, creationOrder: UInt64, rule: RunningCSSTransition, at time: Instant) {
            self.handle = handle
            self.creationOrder = creationOrder
            self.rule = rule
            self.startTime = time
        }

        var effectEnd: Double { max(0, rule.releaseTime) }

        func elapsed(at time: Instant) -> Double {
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func playState(at time: Instant) -> AnimationPlayState {
            if isCanceled { return .idle }
            if isPaused { return .paused }
            let t = elapsed(at: time)
            if playbackRate > 0, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) {
                return .finished
            }
            if playbackRate < 0, t <= 0 { return .finished }
            return .running
        }

        func clampedCurrentTimeSeconds(at time: Instant) -> Double? {
            guard !isCanceled else { return nil }
            let t = elapsed(at: time)
            if !isPaused {
                if playbackRate > 0, t >= effectEnd { return effectEnd }
                if playbackRate < 0, t <= 0 { return 0 }
            }
            return t
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func timedSnapshot() -> TimedTransition {
            TimedTransition(
                rule: rule,
                startTime: startTime,
                holdTime: holdTime,
                playbackRate: playbackRate,
                isPaused: isPaused,
                isCanceled: isCanceled
            )
        }

        func pause(at time: Instant) {
            holdTime = clampedCurrentTimeSeconds(at: time) ?? 0
            startTime = nil
            isPaused = true
            isCanceled = false
        }

        func play(at time: Instant) {
            let wasCanceled = isCanceled
            var current = wasCanceled ? 0 : (clampedCurrentTimeSeconds(at: time) ?? 0)
            var restarted = wasCanceled
            if playbackRate > 0 && (current < 0 || current >= effectEnd) {
                current = 0
                restarted = true
            } else if playbackRate < 0 && (current <= 0 || current > effectEnd) {
                current = effectEnd
                restarted = true
            }
            if restarted {
                hasDispatchedStart = false
                hasDispatchedEnd = false
            }
            isPaused = false
            isCanceled = false
            if playbackRate == 0 {
                holdTime = current
                startTime = nil
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-current / playbackRate, to: time) ?? time
            }
        }

        func finish(at time: Instant) -> Bool {
            guard playbackRate != 0 else { return false }
            let target = playbackRate > 0 ? effectEnd : 0
            holdTime = target
            startTime = DocumentTimeline.safeAdd(-target / playbackRate, to: time)
            isPaused = false
            isCanceled = false
            return true
        }

        func setCurrentTime(_ ms: Double?, at time: Instant) {
            guard let ms else {
                holdTime = nil
                startTime = nil
                isCanceled = true
                return
            }
            let sec = ms / 1000.0
            let wasIdle = isCanceled
            isCanceled = false
            if wasIdle || isPaused || playbackRate == 0 {
                holdTime = sec
                startTime = nil
                if wasIdle { isPaused = true }
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-sec / playbackRate, to: time) ?? time
            }
        }

        func setStartTime(_ ms: Double?, origin: Instant, at time: Instant) {
            guard let ms else {
                holdTime = clampedCurrentTimeSeconds(at: time) ?? 0
                startTime = nil
                isPaused = true
                return
            }
            startTime = DocumentTimeline.safeAdd(ms / 1000.0, to: origin) ?? origin
            holdTime = nil
            isPaused = false
            isCanceled = false
        }

        func setPlaybackRate(_ rate: Double, at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            playbackRate = rate
            if !isPaused && !isCanceled {
                if rate == 0 {
                    holdTime = current
                    startTime = nil
                } else {
                    holdTime = nil
                    startTime = DocumentTimeline.safeAdd(-current / rate, to: time) ?? time
                }
            }
        }

        func snapshot(target: Node, pseudo: String, origin: Instant, at time: Instant) -> AnimationSnapshot {
            let state = playState(at: time)
            let curMs = clampedCurrentTimeSeconds(at: time).map { $0 * 1000.0 }
            let startMs: Double? =
                (isPaused || isCanceled)
                ? nil
                : startTime.map { (($0 - origin) / .seconds(1)) * 1000.0 }
            return AnimationSnapshot(
                handle: handle,
                kind: .cssTransition(property: rule.property),
                target: target,
                pseudoElement: pseudo,
                id: id,
                playState: state,
                currentTime: curMs,
                startTime: startMs,
                playbackRate: playbackRate,
                duration: rule.duration * 1000.0,
                delay: rule.delay * 1000.0,
                iterations: 1,
                direction: "normal",
                fill: "backwards",
                easing: rule.transition.timing.cssText
            )
        }
    }

    private final class State {
        weak var node: Node?
        let pseudo: String?
        var baseStyle: ComputedStyle
        var importantProperties: Set<String>
        var cssAnimations: [AnimationInstance]
        var webAnimations: [AnimationInstance]
        var transitions: [String: TransitionInstance]
        var context: CSSInterpolationContext
        var isInlineContainer: Bool = false
        var hasResolvedBaseStyle: Bool

        init(
            node: Node,
            pseudo: String?,
            baseStyle: ComputedStyle,
            importantProperties: Set<String> = [],
            cssAnimations: [AnimationInstance] = [],
            webAnimations: [AnimationInstance] = [],
            transitions: [String: TransitionInstance] = [:],
            context: CSSInterpolationContext = .init(),
            hasResolvedBaseStyle: Bool = true
        ) {
            self.node = node
            self.pseudo = pseudo
            self.baseStyle = baseStyle
            self.importantProperties = importantProperties
            self.cssAnimations = cssAnimations
            self.webAnimations = webAnimations
            self.transitions = transitions
            self.context = context
            self.hasResolvedBaseStyle = hasResolvedBaseStyle
        }

        var hasAnyEffects: Bool {
            !cssAnimations.isEmpty || !webAnimations.isEmpty || !transitions.isEmpty
        }

        /// All properties touched by any active animation or transition on this state at `time`.
        func activeAnimatedProperties(at time: Instant, includeSuppressed: Bool = false) -> Set<String> {
            var props = Set<String>()
            for anim in cssAnimations where !anim.isCanceled {
                if includeSuppressed {
                    props.formUnion(anim.rule.animatedProperties)
                } else {
                    props.formUnion(anim.rule.animatedProperties.subtracting(importantProperties))
                }
            }
            for (prop, tr) in transitions where !tr.isCanceled {
                props.insert(prop)
            }
            for anim in webAnimations where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) {
                props.formUnion(anim.rule.animatedProperties)
            }
            return props
        }

        func opacitySampler(at time: Instant) -> OpacityEffectSampler? {
            let cssOp = cssAnimations.filter { !$0.isCanceled && $0.rule.properties["opacity"] != nil }
                .map { $0.timedSnapshot() }
            let webOp = webAnimations.filter {
                !$0.isCanceled && !$0.isFinishedNonFilling(at: time)
                    && $0.rule.properties["opacity"] != nil
            }.map { $0.timedSnapshot() }
            let trOp = transitions["opacity"].flatMap { $0.isCanceled ? nil : $0.timedSnapshot() }
            let suppressed = importantProperties.contains("opacity")
            let hasActiveCSS = !suppressed && !cssOp.isEmpty
            guard hasActiveCSS || trOp != nil || !webOp.isEmpty else { return nil }
            let underlying = baseStyle["opacity"].flatMap(normalizedComponent) ?? 1
            return OpacityEffectSampler(
                underlying: underlying,
                cssAnimations: cssOp,
                webAnimations: webOp,
                suppressed: suppressed,
                transition: trOp
            )
        }

        func transformSampler(at time: Instant) -> TransformEffectSampler? {
            let tProps = DocumentTimeline.compositedTransformProperties
            let cssTr = cssAnimations.filter {
                !$0.isCanceled && !$0.rule.animatedProperties.isDisjoint(with: tProps)
            }.map { $0.timedSnapshot() }
            let webTr = webAnimations.filter {
                !$0.isCanceled && !$0.isFinishedNonFilling(at: time)
                    && !$0.rule.animatedProperties.isDisjoint(with: tProps)
            }.map { $0.timedSnapshot() }
            var trMap: [String: TimedTransition] = [:]
            for prop in tProps {
                if let tr = transitions[prop], !tr.isCanceled {
                    trMap[prop] = tr.timedSnapshot()
                }
            }
            let hasActiveCSS = cssTr.contains {
                !$0.rule.animatedProperties.intersection(tProps).subtracting(importantProperties).isEmpty
            }
            guard hasActiveCSS || !trMap.isEmpty || !webTr.isEmpty else { return nil }
            return TransformEffectSampler(
                underlyingTranslate: baseStyle["translate"] ?? "none",
                underlyingRotate: baseStyle["rotate"] ?? "none",
                underlyingScale: baseStyle["scale"] ?? "none",
                underlyingTransform: baseStyle["transform"] ?? "none",
                cssAnimations: cssTr,
                webAnimations: webTr,
                suppressedProperties: importantProperties.intersection(tProps),
                transitions: trMap,
                baseContext: context
            )
        }

        func samplePropertyValue(
            _ property: String,
            at time: Instant,
            base: String,
            suppressed: Bool,
            context: CSSInterpolationContext,
            includeTransitions: Bool = true
        ) -> (value: String?, needsFrame: Bool, wake: Instant?) {
            var current = base
            var produced: String?
            var needsFrame = false
            var wake: Instant?

            if !suppressed {
                for anim in cssAnimations
                where anim.isActiveForSampling && anim.rule.properties[property] != nil {
                    let t = anim.elapsed(at: time)
                    let sample = anim.samplingRule.sampleProperty(
                        property,
                        elapsed: t,
                        underlying: current,
                        context: context,
                        preserveTransformList: property == "transform"
                    )
                    if let v = sample.value {
                        current = v
                        produced = v
                        if !sample.usesUnderlying {
                            needsFrame = false
                            wake = nil
                        }
                    }
                    let schedule = anim.needsFrameAndWake(at: time)
                    if schedule.needsFrame { needsFrame = true }
                    if let w = schedule.wake { wake = min(wake ?? w, w) }
                }
            }

            if includeTransitions, let tr = transitions[property], !tr.isCanceled {
                let t = tr.elapsed(at: time)
                let sample = tr.rule.sample(elapsed: t, context: context)
                if let v = sample.value {
                    current = v
                    produced = v
                    let schedule = tr.timedSnapshot().needsFrameAndWake(at: time)
                    needsFrame = schedule.needsFrame
                    wake = schedule.wake
                }
            }

            for anim in webAnimations
            where !anim.isCanceled && !anim.isFinishedNonFilling(at: time)
                && anim.rule.properties[property] != nil
            {
                let t = anim.elapsed(at: time)
                let sample = anim.rule.sampleProperty(
                    property,
                    elapsed: t,
                    underlying: current,
                    context: context,
                    preserveTransformList: property == "transform"
                )
                if let v = sample.value {
                    current = v
                    produced = v
                    if !sample.usesUnderlying {
                        needsFrame = false
                        wake = nil
                    }
                }
                let schedule = anim.needsFrameAndWake(at: time)
                if schedule.needsFrame { needsFrame = true }
                if let w = schedule.wake { wake = min(wake ?? w, w) }
            }

            if property == "transform", let text = produced, text != "none",
                let matrix = TransformInterpolation.interpolate(
                    from: text,
                    to: text,
                    progress: 1,
                    context: context
                )
            {
                produced = matrix.cssText
            }

            return (produced, needsFrame, wake)
        }

        /// Sample main-thread animated overrides (all non-composited properties) at `time`.
        func sampleMainThreadOverrides(at time: Instant) -> (
            overrides: [String: String],
            needsFrame: Bool,
            wake: Instant?,
            earliestFiniteEnd: Instant?,
            affectsLayout: Bool
        ) {
            let props = activeAnimatedProperties(at: time).subtracting(DocumentTimeline.compositedProperties)
            guard !props.isEmpty else { return ([:], false, nil, nil, false) }

            var ctx = context
            var overrides: [String: String] = [:]
            var needsFrame = false
            var wake: Instant?
            var affectsLayout = false

            // Sample `color` first so `currentcolor` resolves against live animated `color`.
            var ordered: [String] = []
            if props.contains("color") { ordered.append("color") }
            for prop in props where prop != "color" { ordered.append(prop) }

            for prop in ordered {
                let base = baseStyle[prop] ?? CSSInterpolation.initialValue(for: prop)
                let sample = samplePropertyValue(
                    prop,
                    at: time,
                    base: base,
                    suppressed: importantProperties.contains(prop),
                    context: ctx
                )
                if let value = sample.value {
                    overrides[prop] = value
                    if prop == "color", let parsed = parseColor(value) {
                        ctx.currentColor = parsed
                    }
                }
                if sample.needsFrame {
                    needsFrame = true
                    if isInlineContainer || !DocumentTimeline.mainThreadPaintOnlyProperties.contains(prop) {
                        affectsLayout = true
                    }
                }
                if let w = sample.wake {
                    wake = min(wake ?? w, w)
                }
            }

            // Compute earliest finite active end among running main-thread animations/transitions
            // so the 60Hz tick lands precisely on the final frame.
            var earliestEnd: Instant?
            if needsFrame {
                for anim in cssAnimations
                where !anim.isScrollDriven && !anim.isCanceled && !anim.isPaused && anim.playbackRate != 0 {
                    let mtProps = anim.rule.animatedProperties
                        .subtracting(DocumentTimeline.compositedProperties)
                        .subtracting(importantProperties)
                    guard !mtProps.isEmpty else { continue }
                    let target = anim.playbackRate > 0 ? anim.rawEnd : 0
                    if let end = anim.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
                for anim in webAnimations
                where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) && !anim.isPaused
                    && anim.playbackRate != 0
                {
                    guard
                        !anim.rule.animatedProperties.subtracting(DocumentTimeline.compositedProperties)
                            .isEmpty
                    else { continue }
                    let target = anim.playbackRate > 0 ? anim.rawEnd : 0
                    if let end = anim.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
                for (prop, tr) in transitions
                where !DocumentTimeline.compositedProperties.contains(prop) && !tr.isCanceled && !tr.isPaused
                    && tr.playbackRate != 0
                {
                    let target = tr.playbackRate > 0 ? tr.rule.releaseTime : 0
                    if let end = tr.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
            }

            return (overrides, needsFrame, wake, earliestEnd, affectsLayout)
        }
    }

    // MARK: - Stored Properties

    private let now: @Sendable () -> Instant
    private let origin: Instant
    private var states = [Target: State]()
    private var animatedTargets: Set<Target> = []
    private var handleIndex: [AnimationHandle: Target] = [:]
    private var nextHandleID: UInt64 = 1
    private var nextCreationOrder: UInt64 = 1
    private var pendingEvents: [LifecycleEvent] = []
    private var terminatedHandles: [(AnimationHandle, HandleTermination)] = []
    private var nextRelease: Instant?
    /// When the box tree last received its animated values.
    private var sampledAt: Instant?
    private var pendingStyleTickImpact: StyleTickImpact = .none
    var needsBoxSync: Bool = false

    package private(set) var nextPaintDeadline: ContinuousClock.Instant?
    package private(set) var nextStyleTick: ContinuousClock.Instant?
    package private(set) var nextLifecycleEventDeadline: ContinuousClock.Instant?

    package var nextDeadline: ContinuousClock.Instant? {
        [nextPaintDeadline, nextStyleTick, nextLifecycleEventDeadline].compactMap { $0 }.min()
    }

    var currentInstant: ContinuousClock.Instant { now() }

    package var currentTime: Double {
        (now() - origin) / .milliseconds(1)
    }

    private static func isConnected(_ node: Node?) -> Bool {
        guard let node, let document = node.nodeDocument else { return false }
        return node.root(composed: true) === document
    }

    private func updateAnimatedIndex(for key: Target, state: State) {
        if state.hasAnyEffects {
            animatedTargets.insert(key)
        } else {
            animatedTargets.remove(key)
        }
    }

    private func recordTermination(_ handle: AnimationHandle, _ termination: HandleTermination) {
        terminatedHandles.append((handle, termination))
    }

    package func hasTerminatedHandle(where predicate: (AnimationHandle) -> Bool) -> Bool {
        terminatedHandles.contains { predicate($0.0) }
    }

    package func pruneTerminatedHandles(keeping predicate: (AnimationHandle) -> Bool) {
        guard !terminatedHandles.isEmpty else { return }
        terminatedHandles.removeAll { !predicate($0.0) }
    }

    package func pollTerminatedHandles() -> [(AnimationHandle, HandleTermination)] {
        let drained = terminatedHandles
        terminatedHandles.removeAll(keepingCapacity: true)
        return drained
    }

    package func close() {
        states.removeAll()
        animatedTargets.removeAll()
        handleIndex.removeAll()
        pendingEvents.removeAll()
        terminatedHandles.removeAll()
        nextRelease = nil
        pendingStyleTickImpact = .none
        needsBoxSync = false
        nextPaintDeadline = nil
        nextStyleTick = nil
        nextLifecycleEventDeadline = nil
    }

    private func unregisterHandles(of state: State) {
        for tr in state.transitions.values {
            if !tr.isCanceled { recordTermination(tr.handle, .canceled) }
            handleIndex.removeValue(forKey: tr.handle)
        }
        for anim in state.cssAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
        for anim in state.webAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
    }

    package init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        origin: ContinuousClock.Instant? = nil
    ) {
        self.now = now
        self.origin = origin ?? now()
    }

    private func allocateHandle() -> AnimationHandle {
        let id = nextHandleID
        nextHandleID &+= 1
        return AnimationHandle(rawValue: id)
    }

    private func allocateCreationOrder() -> UInt64 {
        let order = nextCreationOrder
        nextCreationOrder &+= 1
        return order
    }

    // MARK: - Paint & Tick Scheduling

    func didPaint(_ list: DisplayList) {
        nextPaintDeadline = nextRelease == nil ? nil : list.nextAnimationRelease
    }

    /// Consume the deadline once. The retained layout refreshes stacking order
    /// when it paints, even when the document has no JavaScript event loop.
    package func requestRepaint() { nextPaintDeadline = nil }

    /// Consume a due main-thread style tick, recomputing the next cadence or
    /// delay wake deadline, and report whether layout or paint-only refresh is needed.
    package func consumeStyleTick() -> StyleTickImpact {
        let time = now()
        if let tick = nextStyleTick, tick > time {
            return .none
        }
        var hasActive = false
        var affectsLayout = false
        var earliestWake: Instant?
        var earliestEnd: Instant?

        for key in animatedTargets {
            guard let state = states[key], Self.isConnected(state.node), state.hasAnyEffects else {
                continue
            }
            let sample = state.sampleMainThreadOverrides(at: time)
            if sample.needsFrame {
                hasActive = true
                if sample.affectsLayout { affectsLayout = true }
                if let end = sample.earliestFiniteEnd {
                    earliestEnd = min(earliestEnd ?? end, end)
                }
            }
            if let w = sample.wake {
                earliestWake = min(earliestWake ?? w, w)
            }
        }

        let impact: StyleTickImpact
        if hasActive {
            impact = affectsLayout ? .layout : .paint
            let cadence = time + Self.styleTickCadence
            nextStyleTick = earliestEnd.map { min(cadence, $0) } ?? cadence
            needsBoxSync = true
        } else if let wake = earliestWake {
            // Delay expired or waiting for a later delay. Apply any finished/filling values now.
            impact = pendingStyleTickImpact != .none ? pendingStyleTickImpact : .paint
            nextStyleTick = wake
            needsBoxSync = true
        } else if nextStyleTick != nil {
            // Main-thread animation just reached its end instant.
            impact = pendingStyleTickImpact != .none ? pendingStyleTickImpact : .layout
            nextStyleTick = nil
            needsBoxSync = true
        } else {
            impact = .none
        }
        pendingStyleTickImpact = hasActive ? impact : .none
        return impact
    }

    private func recomputeStyleTick(at time: Instant) {
        var hasActive = false
        var affectsLayout = false
        var earliestWake: Instant?
        var earliestEnd: Instant?

        for key in animatedTargets {
            guard let state = states[key], Self.isConnected(state.node), state.hasAnyEffects else {
                continue
            }
            let sample = state.sampleMainThreadOverrides(at: time)
            if sample.needsFrame {
                hasActive = true
                if sample.affectsLayout { affectsLayout = true }
                if let end = sample.earliestFiniteEnd {
                    earliestEnd = min(earliestEnd ?? end, end)
                }
            }
            if let w = sample.wake {
                earliestWake = min(earliestWake ?? w, w)
            }
        }

        if hasActive {
            let cadence = time + Self.styleTickCadence
            nextStyleTick = earliestEnd.map { min(cadence, $0) } ?? cadence
            pendingStyleTickImpact = affectsLayout ? .layout : .paint
        } else {
            nextStyleTick = earliestWake
            pendingStyleTickImpact = earliestWake != nil ? .layout : .none
        }
    }

    // MARK: - Lifecycle Events

    private func advanceEvents(for state: State, at time: Instant) {
        guard let node = state.node else { return }
        let pseudo = Self.formatPseudo(state.pseudo)

        for tr in state.transitions.values where !tr.isCanceled && !tr.hasDispatchedEnd {
            let elapsed = tr.elapsed(at: time)
            if elapsed >= tr.rule.delay {
                if !tr.hasDispatchedStart {
                    tr.hasDispatchedStart = true
                    pendingEvents.append(
                        .transition(
                            TransitionLifecycleEvent(
                                kind: .start,
                                target: node,
                                propertyName: tr.rule.property,
                                elapsedTime: tr.rule.startEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                if tr.rule.phase(elapsed: elapsed) == .after {
                    tr.hasDispatchedEnd = true
                    pendingEvents.append(
                        .transition(
                            TransitionLifecycleEvent(
                                kind: .end,
                                target: node,
                                propertyName: tr.rule.property,
                                elapsedTime: tr.rule.endEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
            }
        }

        for anim in state.cssAnimations
        where !anim.isScrollDriven && !anim.isCanceled && !anim.hasDispatchedEnd {
            let elapsed = anim.elapsed(at: time)
            let delay = anim.rule.delay
            let activeDur = anim.rule.activeDuration
            let end = delay + activeDur
            guard elapsed >= delay else { continue }

            if activeDur == 0 {
                if !anim.hasDispatchedStart {
                    anim.hasDispatchedStart = true
                    pendingEvents.append(
                        .animation(
                            AnimationLifecycleEvent(
                                kind: .start,
                                target: node,
                                animationName: anim.rule.name,
                                elapsedTime: anim.rule.startEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                if !anim.hasDispatchedEnd {
                    anim.hasDispatchedEnd = true
                    pendingEvents.append(
                        .animation(
                            AnimationLifecycleEvent(
                                kind: .end,
                                target: node,
                                animationName: anim.rule.name,
                                elapsedTime: anim.rule.endEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                continue
            }

            let endedNow = Self.hasEnded(elapsed: elapsed, end: end)
            if !anim.hasDispatchedStart {
                anim.hasDispatchedStart = true
                let startElapsed = anim.rule.startEventElapsedTime()
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .start,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: startElapsed,
                            pseudoElement: pseudo
                        )
                    )
                )
                if anim.rule.duration > 0 {
                    let ratio = startElapsed / anim.rule.duration
                    anim.lastIteration = ratio.isFinite ? floor(Self.snapBoundary(ratio)) : 0
                }
            }

            if endedNow {
                anim.hasDispatchedEnd = true
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .end,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.endEventElapsedTime(),
                            pseudoElement: pseudo
                        )
                    )
                )
            } else if anim.rule.duration > 0 {
                let activeElapsed = max(0, elapsed - delay)
                let ratio = activeElapsed / anim.rule.duration
                if ratio.isFinite {
                    let currentIter = floor(Self.snapBoundary(ratio))
                    if currentIter > anim.lastIteration {
                        anim.lastIteration = currentIter
                        pendingEvents.append(
                            .animation(
                                AnimationLifecycleEvent(
                                    kind: .iteration,
                                    target: node,
                                    animationName: anim.rule.name,
                                    elapsedTime: anim.rule.iterationEventElapsedTime(
                                        iteration: currentIter
                                    ),
                                    pseudoElement: pseudo
                                )
                            )
                        )
                    }
                }
            }
        }
    }

    private func cancelAnimation(_ anim: AnimationInstance, on node: Node?, pseudo: String?, at time: Instant)
    {
        guard !anim.isWebAnimation, !anim.isCanceled, !anim.hasDispatchedEnd else {
            anim.isCanceled = true
            return
        }
        let elapsed = anim.elapsed(at: time)
        if anim.playState(at: time) == .finished
            || (anim.playbackRate > 0 && Self.hasEnded(elapsed: elapsed, end: anim.rawEnd))
        {
            anim.isCanceled = true
            return
        }
        // If already in the active phase before cancellation, fire start first if not yet emitted.
        if let node {
            let formatted = Self.formatPseudo(pseudo)
            if !anim.hasDispatchedStart, elapsed >= anim.rule.delay {
                anim.hasDispatchedStart = true
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .start,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.startEventElapsedTime(),
                            pseudoElement: formatted
                        )
                    )
                )
            }
            if anim.hasDispatchedStart, !anim.hasDispatchedEnd {
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .cancel,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.cancelEventElapsedTime(elapsed: elapsed),
                            pseudoElement: formatted
                        )
                    )
                )
            }
        }
        anim.isCanceled = true
    }

    private func cancelTransition(_ tr: TransitionInstance, on node: Node?, pseudo: String?, at time: Instant)
    {
        guard !tr.isCanceled, !tr.hasDispatchedEnd else {
            tr.isCanceled = true
            return
        }
        let elapsed = tr.elapsed(at: time)
        if tr.playState(at: time) == .finished || tr.rule.phase(elapsed: elapsed) == .after {
            tr.isCanceled = true
            return
        }
        if let node {
            let formatted = Self.formatPseudo(pseudo)
            if !tr.hasDispatchedStart, elapsed >= tr.rule.delay {
                tr.hasDispatchedStart = true
                pendingEvents.append(
                    .transition(
                        TransitionLifecycleEvent(
                            kind: .start,
                            target: node,
                            propertyName: tr.rule.property,
                            elapsedTime: tr.rule.startEventElapsedTime(),
                            pseudoElement: formatted
                        )
                    )
                )
            }
            pendingEvents.append(
                .transition(
                    TransitionLifecycleEvent(
                        kind: .cancel,
                        target: node,
                        propertyName: tr.rule.property,
                        elapsedTime: tr.rule.cancelEventElapsedTime(elapsed: elapsed),
                        pseudoElement: formatted
                    )
                )
            )
        }
        tr.isCanceled = true
    }

    /// Cancels CSS animations and CSS transitions on an element that became `display: none`
    /// or disconnected. Preserves Web Animations (`Element.animate`) while the element is
    /// still alive so detached elements can be reconnected without breaking live JS handles.
    private func hideOrDiscardState(_ state: State, key: Target, at time: Instant) -> Bool {
        advanceEvents(for: state, at: time)
        for tr in state.transitions.values {
            let wasAlreadyCanceled = tr.isCanceled
            let wasFinished =
                !wasAlreadyCanceled
                && (tr.playState(at: time) == .finished
                    || tr.rule.phase(elapsed: tr.elapsed(at: time)) == .after)
            cancelTransition(tr, on: state.node, pseudo: state.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = tr.playbackRate < 0 ? 0.0 : tr.effectEnd * 1000.0
                    recordTermination(tr.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(tr.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: tr.handle)
        }
        state.transitions.removeAll()
        for anim in state.cssAnimations {
            let wasAlreadyCanceled = anim.isCanceled
            let wasFinished = !wasAlreadyCanceled && anim.playState(at: time) == .finished
            cancelAnimation(anim, on: state.node, pseudo: state.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = anim.playbackRate < 0 ? 0.0 : anim.effectEnd * 1000.0
                    recordTermination(anim.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(anim.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: anim.handle)
        }
        state.cssAnimations.removeAll()
        state.baseStyle = [:]
        state.importantProperties.removeAll()
        state.hasResolvedBaseStyle = false

        if state.node != nil, !state.webAnimations.isEmpty {
            updateAnimatedIndex(for: key, state: state)
            return true
        }
        for anim in state.webAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
        state.webAnimations.removeAll()
        animatedTargets.remove(key)
        return false
    }

    private func recomputeLifecycleEventDeadline(at time: Instant) {
        if !pendingEvents.isEmpty {
            nextLifecycleEventDeadline = time
            return
        }
        var earliest: Instant?
        for key in animatedTargets {
            guard let state = states[key], state.node != nil else { continue }
            for tr in state.transitions.values
            where !tr.isCanceled && !tr.isPaused && !tr.hasDispatchedEnd && tr.playbackRate > 0 {
                let targetElapsed: Double
                if !tr.hasDispatchedStart {
                    targetElapsed = max(0, tr.rule.delay)
                } else {
                    targetElapsed = tr.rule.releaseTime
                }
                if tr.elapsed(at: time) >= targetElapsed {
                    earliest = min(earliest ?? time, time)
                } else if let due = tr.instant(forElapsed: targetElapsed) {
                    earliest = min(earliest ?? due, due)
                }
            }
            for anim in state.cssAnimations
            where !anim.isScrollDriven && !anim.isCanceled && !anim.isPaused && !anim.hasDispatchedEnd
                && anim.playbackRate > 0
            {
                let delay = anim.rule.delay
                let activeDur = anim.rule.activeDuration
                let targetElapsed: Double
                if !anim.hasDispatchedStart {
                    targetElapsed = max(0, delay)
                } else if activeDur == 0 {
                    targetElapsed = max(0, delay)
                } else {
                    let end = delay + activeDur
                    let nextIterationIndex = max(anim.lastIteration + 1.0, anim.lastIteration.nextUp)
                    let nextIter =
                        anim.rule.duration > 0
                        ? delay + nextIterationIndex * anim.rule.duration
                        : end
                    targetElapsed = end.isFinite ? min(nextIter, end) : nextIter
                }
                if anim.elapsed(at: time) >= targetElapsed {
                    earliest = min(earliest ?? time, time)
                } else if let due = anim.instant(forElapsed: targetElapsed) {
                    earliest = min(earliest ?? due, due)
                }
            }
        }
        nextLifecycleEventDeadline = earliest
    }

    /// Advance phase/iteration tracking up to `now()`, drain and return all due
    /// CSS animation and transition lifecycle events, and refresh `nextLifecycleEventDeadline`.
    package func pollLifecycleEvents() -> [LifecycleEvent] {
        let time = now()
        for key in animatedTargets {
            guard let state = states[key] else { continue }
            advanceEvents(for: state, at: time)
        }
        let drained = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        recomputeLifecycleEventDeadline(at: time)
        return drained
    }

    // MARK: - Box Tree Integration

    private func updateBox(
        _ box: Box,
        parent: Box?,
        sheet: StyleSheet,
        viewport: CGSize,
        fonts: FontBook?,
        at time: Instant,
        refresh: inout LayoutEngine.AttributeStyleUpdate
    ) -> (key: Target, state: State)? {
        let node = box.isGenerated ? box.node.parent : box.node
        guard let node, node.isElement, box.display != "none" else { return nil }
        let key = Target(node, pseudo: box.pseudoElement)
        let previous = states[key].flatMap { $0.node === node ? $0 : nil }
        let parentStyle = parent?.cascadedStyle ?? [:]
        let referenceBox =
            box.frame.size == .zero ? (previous?.context.referenceBox ?? .zero) : box.frame.size
        let currentColor: Color?
        if box.animatedBaseStyle["color"] == nil && box.inheritedAnimatedBaseStyle["color"] == nil
            && box.style["color"] == box.cascadedStyle["color"]
        {
            currentColor = box.color
        } else {
            currentColor = parseColor(box.cascadedStyle["color"] ?? "") ?? parent?.color
        }
        let context = CSSInterpolationContext(
            fontSize: box.fontSize,
            rootFontSize: box.rootFontSize,
            viewport: viewport,
            referenceBox: referenceBox,
            currentColor: currentColor,
            zeroAdvance: box.zeroAdvance,
            parentFontSize: parent?.unanimatedFontSize ?? 16,
            fontFamily: box.cascadedStyle["font-family"]
        )
        let next = resolve(
            key,
            node: node,
            style: box.cascadedStyle,
            parentStyle: parentStyle,
            sheet: sheet,
            context: context,
            isInlineContainer: box.isInlineContainer,
            at: time
        )

        let hadOpacity = box.opacityEffect != nil
        let hadTransform = box.transformEffect != nil
        attachComposited(next, to: box, at: time)
        let opacityChanged = hadOpacity != (box.opacityEffect != nil)
        let transformChanged = hadTransform != (box.transformEffect != nil)
        if opacityChanged || transformChanged, refresh != .rebuild {
            if (box.isInlineContainer && opacityChanged)
                || (transformChanged && !box.styleChildren.isEmpty)
            {
                refresh = .rebuild
            } else {
                refresh = .paint
            }
        }

        let mt = next.sampleMainThreadOverrides(at: time)
        noteStacking(mt.overrides)
        let applied = box.applyAnimatedStyle(
            mt.overrides,
            parent: parent,
            fonts: fonts,
            sheet: sheet
        )
        if applied.changed {
            if applied.needsLayout || applied.needsRebuild {
                refresh = .rebuild
            } else if refresh == .unchanged {
                refresh = .paint
            }
        }
        return (key, next)
    }

    private func recomputeNextRelease(at time: Instant) {
        var earliest: Instant?
        for key in animatedTargets {
            guard let state = states[key], state.node != nil else { continue }
            if let sampler = state.opacitySampler(at: time), let end = sampler.release, time < end {
                earliest = min(earliest ?? end, end)
            }
            if !state.isInlineContainer, let sampler = state.transformSampler(at: time),
                let end = sampler.release, time < end
            {
                earliest = min(earliest ?? end, end)
            }
        }
        nextRelease = earliest
    }

    /// Incrementally update timeline state for boxes whose cascaded style changed
    /// during a paint-only recascade. No elements were added, removed, or hidden.
    @discardableResult
    func updateChanged(
        _ changedBoxes: [(box: Box, parent: Box?)],
        sheet: StyleSheet,
        viewport: CGSize = CGSize(width: 800, height: 600),
        fonts: FontBook? = nil,
        at instant: ContinuousClock.Instant? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        if changedBoxes.isEmpty && animatedTargets.isEmpty && nextRelease == nil {
            return .unchanged
        }
        guard !changedBoxes.isEmpty else { return .unchanged }
        let time = instant ?? now()
        var refresh = LayoutEngine.AttributeStyleUpdate.unchanged
        for (box, parent) in changedBoxes {
            if let (key, next) = updateBox(
                box,
                parent: parent,
                sheet: sheet,
                viewport: viewport,
                fonts: fonts,
                at: time,
                refresh: &refresh
            ) {
                states[key] = next
            }
        }
        recomputeNextRelease(at: time)
        if nextRelease == nil {
            nextPaintDeadline = nil
        }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return refresh
    }

    /// Resolve an entire style change at the same instant. Omitting the boxes of a
    /// hidden subtree cancels its effects, even if its descendants still have rules.
    @discardableResult
    func update(
        _ root: Box,
        sheet: StyleSheet,
        viewport: CGSize = CGSize(width: 800, height: 600),
        fonts: FontBook? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        let time = now()
        var refresh = LayoutEngine.AttributeStyleUpdate.unchanged
        nextRelease = nil
        needsBoxSync = false
        sampledAt = time

        var current = [Target: State](minimumCapacity: states.count)

        func visit(_ box: Box, parent: Box?) {
            if let (key, next) = updateBox(
                box,
                parent: parent,
                sheet: sheet,
                viewport: viewport,
                fonts: fonts,
                at: time,
                refresh: &refresh
            ) {
                current[key] = next
            }
            for child in box.styleChildren {
                visit(child, parent: box)
            }
        }

        visit(root, parent: nil)

        // Any previously tracked element absent from `current` became `display: none` or was detached.
        for (key, oldState) in states where current[key] == nil {
            if let node = oldState.node, node.isElement, Self.isConnected(node),
                oldState.hasResolvedBaseStyle
            {
                if isActiveDisplayExit(oldState, at: time) {
                    current[key] = oldState
                    continue
                }
                if key.pseudo == nil {
                    let afterStyle = sheet.style(
                        for: node,
                        inheriting: [:],
                        containers: [],
                        rootFontSize: oldState.context.rootFontSize
                    )
                    if canTransitionToDisplayNone(oldState, afterStyle: afterStyle, sheet: sheet, at: time) {
                        let next = resolve(
                            key,
                            node: node,
                            style: afterStyle,
                            parentStyle: [:],
                            sheet: sheet,
                            context: oldState.context,
                            isInlineContainer: oldState.isInlineContainer,
                            at: time
                        )
                        if isActiveDisplayExit(next, at: time) {
                            current[key] = next
                            continue
                        }
                    }
                }
            }
            if hideOrDiscardState(oldState, key: key, at: time) {
                current[key] = oldState
            }
        }

        states = current
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return refresh
    }

    /// Record laid-out border box sizes so subsequent `computedStyle` calls resolve
    /// percentage transforms against the element's current reference box.
    func updateReferenceBoxes(_ root: Box) {
        root.visitStyleTree { box in
            let node = box.isGenerated ? box.node.parent : box.node
            guard let node, node.isElement, box.display != "none" else { return }
            let key = Target(node, pseudo: box.pseudoElement)
            if let state = states[key], state.node === node {
                state.context.referenceBox = box.frame.size
            }
        }
    }

    /// Whether an effect may have given a box a stacking level that its own style does not have.
    private(set) var changesStacking = false

    private func noteStacking(_ overrides: [String: String]) {
        if !changesStacking, overrides.keys.contains(where: ComputedStyle.stackingProperties.contains) {
            changesStacking = true
        }
    }

    private func attachComposited(_ state: State, to box: Box, at time: Instant) {
        defer { if box.opacityEffect != nil || box.transformEffect != nil { changesStacking = true } }
        box.opacityEffect = nil
        box.transformEffect = nil

        if let sampler = state.opacitySampler(at: time) {
            let release = sampler.release
            if let end = release {
                if time < end {
                    nextRelease = min(nextRelease ?? end, end)
                    box.opacityEffect = (sampler.sample(at:), release)
                }
            } else {
                box.opacityEffect = (sampler.sample(at:), nil)
            }
        }

        if !box.isInlineContainer, let sampler = state.transformSampler(at: time) {
            let release = sampler.release
            if let end = release {
                if time < end {
                    nextRelease = min(nextRelease ?? end, end)
                    box.transformEffect = (sampler.sample(at:boxSize:), release)
                }
            } else {
                box.transformEffect = (sampler.sample(at:boxSize:), nil)
            }
        }
    }

    private struct RefreshOutcome {
        var update: LayoutEngine.AttributeStyleUpdate
        var structureChanged: Bool
    }

    private func syncBoxTree(
        in root: Box,
        fonts: FontBook?,
        sheet: StyleSheet?,
        at time: Instant,
        initialUpdate: LayoutEngine.AttributeStyleUpdate = .unchanged,
        releaseDue: Bool = false
    ) -> RefreshOutcome {
        nextRelease = nil
        needsBoxSync = false
        sampledAt = time

        var outcome = RefreshOutcome(update: initialUpdate, structureChanged: false)
        syncEffects(root, parent: nil, fonts: fonts, sheet: sheet, at: time, outcome: &outcome)
        if nextRelease == nil {
            nextPaintDeadline = nil
        } else if releaseDue || nextPaintDeadline == nil {
            nextPaintDeadline = nextRelease
        }
        recomputeStyleTick(at: time)
        return outcome
    }

    private func syncEffects(
        _ box: Box,
        parent: Box?,
        fonts: FontBook?,
        sheet: StyleSheet?,
        at time: Instant,
        outcome: inout RefreshOutcome
    ) {
        func recordEffectChange(opacityChanged: Bool, transformChanged: Bool, on box: Box) {
            guard opacityChanged || transformChanged else { return }
            if (box.isInlineContainer && opacityChanged)
                || (transformChanged && !box.styleChildren.isEmpty)
            {
                outcome.update = .rebuild
            } else if outcome.update == .unchanged {
                outcome.update = .paint
            }
        }

        func applyMainThread(_ overrides: [String: String], to box: Box, parent: Box?) {
            let applied = box.applyAnimatedStyle(
                overrides,
                parent: parent,
                fonts: fonts,
                sheet: sheet
            )
            guard applied.changed else { return }
            if applied.needsRebuild {
                outcome.structureChanged = true
                outcome.update = .rebuild
            } else if applied.needsLayout {
                outcome.update = .rebuild
            } else if outcome.update == .unchanged {
                outcome.update = .paint
            }
        }

        let node = box.isGenerated ? box.node.parent : box.node
        if let node, node.isElement, box.display != "none" {
            let key = Target(node, pseudo: box.pseudoElement)
            if let state = states[key], state.node === node {
                let hadOpacity = box.opacityEffect != nil
                let hadTransform = box.transformEffect != nil
                attachComposited(state, to: box, at: time)
                recordEffectChange(
                    opacityChanged: hadOpacity != (box.opacityEffect != nil),
                    transformChanged: hadTransform != (box.transformEffect != nil),
                    on: box
                )
                let mt = state.sampleMainThreadOverrides(at: time)
                noteStacking(mt.overrides)
                applyMainThread(mt.overrides, to: box, parent: parent)
            } else if box.opacityEffect != nil || box.transformEffect != nil
                || !box.animatedBaseStyle.isEmpty
            {
                let hadOpacity = box.opacityEffect != nil
                let hadTransform = box.transformEffect != nil
                box.opacityEffect = nil
                box.transformEffect = nil
                recordEffectChange(
                    opacityChanged: hadOpacity,
                    transformChanged: hadTransform,
                    on: box
                )
                applyMainThread([:], to: box, parent: parent)
            }
        }
        for child in box.styleChildren {
            syncEffects(child, parent: box, fonts: fonts, sheet: sheet, at: time, outcome: &outcome)
        }
    }

    /// Layout can build or reuse the contents of a query container after the box tree was sampled.
    /// Bring those boxes to the same point in time as the rest of the tree.
    func applyEffects(toContentsOf container: Box, fonts: FontBook, sheet: StyleSheet) {
        guard let sampledAt, !states.isEmpty else { return }
        container.propagateAnimatedStyleToContents(fonts: fonts, sheet: sheet)
        var outcome = RefreshOutcome(update: .unchanged, structureChanged: false)
        for child in container.styleChildren {
            syncEffects(
                child,
                parent: container,
                fonts: fonts,
                sheet: sheet,
                at: sampledAt,
                outcome: &outcome
            )
        }
    }

    func expireEffects(
        in root: Box,
        fonts: FontBook? = nil,
        sheet: StyleSheet? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        let time = now()
        let releaseDue = nextRelease.map { time >= $0 } ?? false
        guard releaseDue || needsBoxSync else { return .unchanged }
        let outcome = syncBoxTree(
            in: root,
            fonts: fonts,
            sheet: sheet,
            at: time,
            initialUpdate: releaseDue ? .paint : .unchanged,
            releaseDue: releaseDue
        )
        return outcome.update
    }

    /// Re-sample all active animated styles onto an existing box tree without
    /// mutating `cascadedStyle` or re-triggering transitions.
    func refreshAnimatedStyles(
        in root: Box,
        fonts: FontBook? = nil,
        sheet: StyleSheet? = nil
    ) -> (update: LayoutEngine.AttributeStyleUpdate, structureChanged: Bool) {
        let time = now()
        let outcome = syncBoxTree(in: root, fonts: fonts, sheet: sheet, at: time)
        recomputeLifecycleEventDeadline(at: time)
        return (outcome.update, outcome.structureChanged)
    }

    // MARK: - Style Flush & Computed Style

    /// A style flush for any descendant observes the same hidden subtree.
    package func discardSubtree(_ root: Node) {
        let time = now()
        func discard(_ node: Node) {
            guard node.isElement else { return }
            for pseudo in [nil, "before", "after"] {
                let key = Target(node, pseudo: pseudo)
                if let old = states[key], old.node === node {
                    if !hideOrDiscardState(old, key: key, at: time) {
                        states.removeValue(forKey: key)
                    }
                }
            }
        }
        discard(root)
        root.flatTreeDescendants.forEach(discard)
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    /// A synchronous computed style read may start or interrupt an effect before
    /// the next layout. Keep unanimated values in the style cache.
    package func updateStyle(
        for node: Node,
        pseudo: String?,
        style: ComputedStyle,
        sheet: StyleSheet,
        parentStyle: ComputedStyle? = nil,
        viewport: CGSize = .zero
    ) {
        let time = now()
        let key = Target(node, pseudo: pseudo)
        if style["display"]?.lowercased() == "none"
            || (pseudo != nil && ["none", "normal"].contains(style["content"] ?? "normal"))
        {
            if let old = states[key], old.node === node {
                let hidesByContent =
                    pseudo != nil && ["none", "normal"].contains(style["content"] ?? "normal")
                if !hidesByContent, Self.isConnected(node),
                    canTransitionToDisplayNone(old, afterStyle: style, sheet: sheet, at: time)
                {
                    let effectiveViewport = viewport == .zero ? old.context.viewport : viewport
                    let context = CSSInterpolationContext(
                        fontSize: old.context.fontSize,
                        rootFontSize: old.context.rootFontSize,
                        viewport: effectiveViewport,
                        referenceBox: old.context.referenceBox,
                        currentColor: parseColor(style["color"] ?? "") ?? old.context.currentColor,
                        zeroAdvance: old.context.zeroAdvance,
                        parentFontSize: old.context.parentFontSize,
                        fontFamily: style["font-family"] ?? old.context.fontFamily
                    )
                    let next = resolve(
                        key,
                        node: node,
                        style: style,
                        parentStyle: parentStyle ?? [:],
                        sheet: sheet,
                        context: context,
                        isInlineContainer: old.isInlineContainer,
                        at: time
                    )
                    if isActiveDisplayExit(next, at: time) {
                        states[key] = next
                        recomputeStyleTick(at: time)
                        recomputeLifecycleEventDeadline(at: time)
                        return
                    }
                }
                if !hideOrDiscardState(old, key: key, at: time) {
                    states.removeValue(forKey: key)
                }
            }
            recomputeStyleTick(at: time)
            recomputeLifecycleEventDeadline(at: time)
            return
        }

        let previous = states[key].flatMap { $0.node === node ? $0 : nil }
        let effectiveViewport =
            viewport == .zero
            ? (previous?.context.viewport ?? CGSize(width: 800, height: 600))
            : viewport
        func fontSize(of style: ComputedStyle?) -> Double? {
            style?["font-size"].flatMap {
                CSSLength(fontSize: 16, viewport: effectiveViewport, rootFontSize: 16).resolve($0, basis: 16)
            }
        }
        let context = CSSInterpolationContext(
            fontSize: fontSize(of: style) ?? previous?.context.fontSize ?? 16,
            rootFontSize: previous?.context.rootFontSize ?? 16,
            viewport: effectiveViewport,
            referenceBox: previous?.context.referenceBox ?? .zero,
            currentColor: parseColor(style["color"] ?? ""),
            zeroAdvance: previous?.context.zeroAdvance,
            parentFontSize: fontSize(of: parentStyle) ?? 16,
            fontFamily: style["font-family"]
        )
        states[key] = resolve(
            key,
            node: node,
            style: style,
            parentStyle: parentStyle ?? [:],
            sheet: sheet,
            context: context,
            isInlineContainer: previous?.isInlineContainer ?? false,
            at: time
        )
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    package func computedStyle(for node: Node, pseudo: String?, base: ComputedStyle) -> ComputedStyle {
        let key = Target(node, pseudo: pseudo)
        guard let state = states[key], state.node === node, state.hasAnyEffects else { return base }
        let time = now()
        var result = base
        var ctx = state.context

        // 1. Sample `color` first so `currentcolor` resolves against live animated `color`.
        let props = state.activeAnimatedProperties(at: time)
        if props.contains("color") {
            let baseColor = base["color"] ?? CSSInterpolation.initialValue(for: "color")
            let sample = state.samplePropertyValue(
                "color",
                at: time,
                base: baseColor,
                suppressed: state.importantProperties.contains("color"),
                context: ctx
            )
            if let value = sample.value {
                result["color"] = value
                if let parsed = parseColor(value) { ctx.currentColor = parsed }
            }
        } else if let baseColor = base["color"], let parsed = parseColor(baseColor) {
            ctx.currentColor = parsed
        }

        // 2. Opacity via numeric fast path (explicit en_US_POSIX formatting).
        if let sampler = state.opacitySampler(at: time) {
            let frame = sampler.sample(at: time)
            result["opacity"] = CSSInterpolation.formatNumber(min(1, max(0, frame.opacity)))
        }

        // 3. Transform via matrix formatting (`matrix(...)` / `matrix3d(...)`).
        if props.contains("transform") {
            let baseTransform = base["transform"] ?? "none"
            let sample = state.samplePropertyValue(
                "transform",
                at: time,
                base: baseTransform,
                suppressed: state.importantProperties.contains("transform"),
                context: ctx
            )
            if let value = sample.value {
                result["transform"] = value
            }
        }

        // 4. All other animated/transitioned properties (`translate`, `rotate`, `scale`,
        //    backgrounds, borders, lengths, shadows, filters, clip-path, visibility, discrete).
        for prop in props where prop != "color" && prop != "opacity" && prop != "transform" {
            let baseValue = base[prop] ?? CSSInterpolation.initialValue(for: prop)
            let sample = state.samplePropertyValue(
                prop,
                at: time,
                base: baseValue,
                suppressed: state.importantProperties.contains(prop),
                context: ctx
            )
            if let value = sample.value {
                result[prop] = value
            }
        }

        return result
    }

    // MARK: - Resolution & Transition Detection

    private func resolve(
        _ key: Target,
        node: Node,
        style: ComputedStyle,
        parentStyle: ComputedStyle,
        sheet: StyleSheet,
        context: CSSInterpolationContext,
        isInlineContainer: Bool,
        at time: Instant
    ) -> State {
        if let stale = states[key], stale.node !== node {
            unregisterHandles(of: stale)
            animatedTargets.remove(key)
        }
        let previous = states[key].flatMap { $0.node === node ? $0 : nil }
        let hasAnimationName =
            style["animation-name"].map { !$0.isEmpty && $0.lowercased() != "none" } ?? false
        let hasTransitionRule = Self.hasActiveTransitionDeclaration(style)
        let hadEffects = previous?.hasAnyEffects ?? false

        // Fast path: static element with no animations, no transitions, and no prior effects.
        guard hasAnimationName || hasTransitionRule || hadEffects else {
            let state = State(node: node, pseudo: key.pseudo, baseStyle: style, context: context)
            state.isInlineContainer = isInlineContainer
            return state
        }

        let (rules, importantProperties): ([CSSAnimationEffect], Set<String>) =
            hasAnimationName
            ? sheet.cssAnimations(
                for: node,
                style: style,
                pseudoElement: key.pseudo,
                parentStyle: parentStyle
            )
            : ([], [])

        // Advance existing event tracking before diffing/cancelling.
        if let previous {
            advanceEvents(for: previous, at: time)
        }

        // 1. Resolve transitions against `previous`, or seed entry transitions from `@starting-style`
        //    when an element is newly rendered or returning from `display: none` (CSS Transitions 2 §5).
        var transitions: [String: TransitionInstance] = [:]
        if let previous, previous.hasResolvedBaseStyle {
            var candidates = Set<String>()
            for prop in previous.transitions.keys { candidates.insert(prop) }
            if hasTransitionRule {
                candidates.formUnion(style.changedNames(from: previous.baseStyle))
                candidates.formUnion(previous.importantProperties.symmetricDifference(importantProperties))
                candidates = candidates.filter {
                    CSSInterpolation.kind(for: $0) != .notAnimatable
                }
            }

            let transitionRules: [String: CSSTransition]
            if hasTransitionRule && !candidates.isEmpty {
                let rawRules = sheet.cssTransitions(style: style, properties: candidates)
                // When exiting `display: <non-none> -> none` with `allow-discrete`, companion
                // properties (such as `opacity`) continue transitioning while the element remains
                // rendered. `StyleSheet.cssTransitions` suppresses non-`display` entries when
                // `display: none` directly, so evaluate companion rules against the pre-exit display.
                if let displayRule = rawRules["display"], displayRule.allowDiscrete,
                    style["display"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none"
                {
                    let prevDisplay =
                        (previous.baseStyle["display"] ?? CSSInterpolation.initialValue(for: "display"))
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if prevDisplay != "none" {
                        var companionStyle = style
                        companionStyle["display"] = prevDisplay
                        var merged = sheet.cssTransitions(style: companionStyle, properties: candidates)
                        merged["display"] = displayRule
                        transitionRules = merged
                    } else {
                        transitionRules = rawRules
                    }
                } else {
                    transitionRules = rawRules
                }
            } else {
                transitionRules = [:]
            }

            for prop in candidates {
                let prevInstance = previous.transitions[prop]
                let active: TransitionInstance? = prevInstance.flatMap { inst in
                    guard !inst.isCanceled, inst.rule.phase(elapsed: inst.elapsed(at: time)) != .after else {
                        return nil
                    }
                    return inst
                }

                guard let rule = transitionRules[prop] else {
                    if let active {
                        let wasFinished = active.playState(at: time) == .finished
                        cancelTransition(active, on: node, pseudo: key.pseudo, at: time)
                        if wasFinished {
                            let endMs = active.playbackRate < 0 ? 0.0 : active.effectEnd * 1000
                            recordTermination(active.handle, .finished(currentTimeMs: endMs))
                        } else {
                            recordTermination(active.handle, .canceled)
                        }
                    }
                    continue
                }

                let beforeBase = previous.baseStyle[prop] ?? CSSInterpolation.initialValue(for: prop)
                let afterBase = style[prop] ?? CSSInterpolation.initialValue(for: prop)
                let suppressionChanged =
                    previous.importantProperties.contains(prop) != importantProperties.contains(prop)
                let baseChanged =
                    !CSSInterpolation.valuesEqual(
                        property: prop,
                        beforeBase,
                        afterBase,
                        context: context
                    ) || suppressionChanged

                // Merely advancing an animation is not a change in the transition's
                // target. A layout pass must leave the running transition alone.
                guard baseChanged else {
                    if let active { transitions[prop] = active }
                    continue
                }

                // CSS Transitions §3 uses the previous animations at the same time
                // on both sides of a style change. A transition overrides that stack.
                let targetSample = previous.samplePropertyValue(
                    prop,
                    at: time,
                    base: afterBase,
                    suppressed: importantProperties.contains(prop),
                    context: context,
                    includeTransitions: false
                )
                let target = targetSample.value ?? afterBase

                if let active {
                    if CSSInterpolation.valuesEqual(
                        property: prop,
                        active.rule.to,
                        target,
                        context: context
                    ) {
                        transitions[prop] = active
                        continue
                    }
                    let elapsed = active.elapsed(at: time)
                    let wasFinished = active.playState(at: time) == .finished
                    cancelTransition(active, on: node, pseudo: key.pseudo, at: time)
                    if wasFinished {
                        let endMs = active.playbackRate < 0 ? 0.0 : active.effectEnd * 1000
                        recordTermination(active.handle, .finished(currentTimeMs: endMs))
                    } else {
                        recordTermination(active.handle, .canceled)
                    }
                    if let retargeted = active.rule.retarget(
                        to: target,
                        elapsed: elapsed,
                        transition: rule,
                        context: context
                    ) {
                        let inst = TransitionInstance(
                            handle: allocateHandle(),
                            creationOrder: allocateCreationOrder(),
                            rule: retargeted,
                            at: time
                        )
                        inst.hasDispatchedRun = true
                        pendingEvents.append(
                            .transition(
                                TransitionLifecycleEvent(
                                    kind: .run,
                                    target: node,
                                    propertyName: retargeted.property,
                                    elapsedTime: retargeted.startEventElapsedTime(),
                                    pseudoElement: Self.formatPseudo(key.pseudo)
                                )
                            )
                        )
                        transitions[prop] = inst
                    }
                } else {
                    let fromSample = previous.samplePropertyValue(
                        prop,
                        at: time,
                        base: beforeBase,
                        suppressed: previous.importantProperties.contains(prop),
                        context: previous.context,
                        includeTransitions: true
                    )
                    let from = fromSample.value ?? beforeBase
                    if let started = rule.start(from: from, to: target, context: context) {
                        let inst = TransitionInstance(
                            handle: allocateHandle(),
                            creationOrder: allocateCreationOrder(),
                            rule: started,
                            at: time
                        )
                        inst.hasDispatchedRun = true
                        pendingEvents.append(
                            .transition(
                                TransitionLifecycleEvent(
                                    kind: .run,
                                    target: node,
                                    propertyName: started.property,
                                    elapsedTime: started.startEventElapsedTime(),
                                    pseudoElement: Self.formatPseudo(key.pseudo)
                                )
                            )
                        )
                        transitions[prop] = inst
                    }
                }
            }
        } else if hasTransitionRule && sheet.hasStartingStyle {
            let starting = sheet.startingStyle(
                for: node,
                pseudoElement: key.pseudo,
                inheriting: parentStyle,
                rootFontSize: context.rootFontSize
            )
            let candidates = Set(
                style.changedNames(from: starting).filter {
                    CSSInterpolation.kind(for: $0) != .notAnimatable
                }
            )
            if !candidates.isEmpty {
                let transitionRules = sheet.cssTransitions(style: style, properties: candidates)
                for prop in candidates {
                    guard let rule = transitionRules[prop] else { continue }
                    let beforeBase = starting[prop] ?? CSSInterpolation.initialValue(for: prop)
                    let afterBase = style[prop] ?? CSSInterpolation.initialValue(for: prop)
                    guard
                        !CSSInterpolation.valuesEqual(
                            property: prop,
                            beforeBase,
                            afterBase,
                            context: context
                        )
                    else { continue }
                    if let started = rule.start(from: beforeBase, to: afterBase, context: context) {
                        let inst = TransitionInstance(
                            handle: allocateHandle(),
                            creationOrder: allocateCreationOrder(),
                            rule: started,
                            at: time
                        )
                        inst.hasDispatchedRun = true
                        pendingEvents.append(
                            .transition(
                                TransitionLifecycleEvent(
                                    kind: .run,
                                    target: node,
                                    propertyName: started.property,
                                    elapsedTime: started.startEventElapsedTime(),
                                    pseudoElement: Self.formatPseudo(key.pseudo)
                                )
                            )
                        )
                        transitions[prop] = inst
                    }
                }
            }
        }

        // Sync transition handles in `handleIndex`.
        if let previous {
            for (prop, prevTr) in previous.transitions where transitions[prop] !== prevTr {
                if !prevTr.isCanceled {
                    let elapsed = prevTr.elapsed(at: time)
                    if prevTr.rule.phase(elapsed: elapsed) == .after
                        || prevTr.playState(at: time) == .finished
                    {
                        let finishMs = prevTr.playbackRate < 0 ? 0.0 : prevTr.effectEnd * 1000.0
                        recordTermination(prevTr.handle, .finished(currentTimeMs: finishMs))
                    } else {
                        recordTermination(prevTr.handle, .canceled)
                    }
                }
                handleIndex.removeValue(forKey: prevTr.handle)
            }
        }
        for tr in transitions.values {
            handleIndex[tr.handle] = key
        }

        // 2. Match CSS animations by name from the end, once per animation (CSS Animations §2).
        var remaining = previous?.cssAnimations ?? []
        var matchedReversed: [AnimationInstance] = []
        matchedReversed.reserveCapacity(rules.count)
        for rule in rules.reversed() {
            if let index = remaining.lastIndex(where: { $0.rule.name == rule.name }) {
                let existing = remaining.remove(at: index)
                existing.rule = rule
                if rule.paused != existing.lastCSSPaused {
                    existing.lastCSSPaused = rule.paused
                    if !existing.isCanceled && !existing.hasExplicitPlayState {
                        if rule.paused {
                            existing.pause(at: time)
                            existing.hasExplicitPlayState = false
                        } else if existing.isPaused {
                            let current = existing.holdTime ?? 0
                            existing.isPaused = false
                            if existing.playbackRate == 0 {
                                existing.holdTime = current
                                existing.startTime = nil
                            } else {
                                existing.holdTime = nil
                                existing.startTime =
                                    Self.safeAdd(-current / existing.playbackRate, to: time) ?? time
                            }
                        }
                    }
                }
                matchedReversed.append(existing)
            } else {
                let created = AnimationInstance(
                    handle: allocateHandle(),
                    creationOrder: allocateCreationOrder(),
                    rule: rule,
                    isWebAnimation: false,
                    at: time
                )
                matchedReversed.append(created)
            }
        }
        // Any unmatched previous CSS animation was removed from `animation-name`.
        for removed in remaining {
            let wasAlreadyCanceled = removed.isCanceled
            let wasFinished = !wasAlreadyCanceled && removed.playState(at: time) == .finished
            cancelAnimation(removed, on: node, pseudo: key.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = removed.playbackRate < 0 ? 0.0 : removed.effectEnd * 1000.0
                    recordTermination(removed.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(removed.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: removed.handle)
        }
        for anim in matchedReversed {
            handleIndex[anim.handle] = key
        }

        let webAnimations = previous?.webAnimations ?? []
        let state = State(
            node: node,
            pseudo: key.pseudo,
            baseStyle: style,
            importantProperties: importantProperties,
            cssAnimations: matchedReversed.reversed(),
            webAnimations: webAnimations,
            transitions: transitions,
            context: context,
            hasResolvedBaseStyle: true
        )
        state.isInlineContainer = isInlineContainer
        updateAnimatedIndex(for: key, state: state)
        return state
    }

    // MARK: - Web Animations / `getAnimations()` Query & Control

    /// Returns active animations in Web Animations composite order:
    /// CSS transitions -> CSS animations -> Web animations (`Element.animate`).
    package func activeAnimations(for node: Node? = nil, subtree: Bool = false) -> [AnimationSnapshot] {
        let time = now()
        var targetNodes: Set<ObjectIdentifier>?
        if let node, subtree {
            var set: Set<ObjectIdentifier> = [ObjectIdentifier(node)]
            for desc in node.flatTreeDescendants where desc.isElement {
                set.insert(ObjectIdentifier(desc))
            }
            targetNodes = set
        }

        var transitionItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []
        var cssAnimItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []
        var webAnimItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []

        func collect(from state: State) {
            guard let target = state.node else { return }
            if node == nil, !Self.isConnected(target) { return }
            if let targetNodes, !targetNodes.contains(ObjectIdentifier(target)) { return }
            let pseudo = Self.formatPseudo(state.pseudo)

            for tr in state.transitions.values where !tr.isCanceled {
                guard tr.playState(at: time) != .finished else { continue }
                transitionItems.append(
                    (tr.creationOrder, tr.snapshot(target: target, pseudo: pseudo, origin: origin, at: time))
                )
            }
            for anim in state.cssAnimations where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) {
                cssAnimItems.append(
                    (
                        anim.creationOrder,
                        anim.snapshot(target: target, pseudo: pseudo, origin: origin, at: time)
                    )
                )
            }
            for anim in state.webAnimations where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) {
                webAnimItems.append(
                    (
                        anim.creationOrder,
                        anim.snapshot(target: target, pseudo: pseudo, origin: origin, at: time)
                    )
                )
            }
        }

        if let node, !subtree {
            for pseudo in [nil, "before", "after"] {
                let key = Target(node, pseudo: pseudo)
                if let state = states[key], state.node === node {
                    collect(from: state)
                }
            }
        } else {
            for key in animatedTargets {
                guard let state = states[key] else { continue }
                collect(from: state)
            }
        }

        transitionItems.sort { $0.order < $1.order }
        cssAnimItems.sort { $0.order < $1.order }
        webAnimItems.sort { $0.order < $1.order }

        return transitionItems.map(\.snapshot) + cssAnimItems.map(\.snapshot) + webAnimItems.map(\.snapshot)
    }

    private enum LocatedAnimation {
        case animation(AnimationInstance, State)
        case transition(TransitionInstance, State)
    }

    private func locate(_ handle: AnimationHandle) -> LocatedAnimation? {
        guard let target = handleIndex[handle], let state = states[target] else { return nil }
        if let anim = state.cssAnimations.first(where: { $0.handle == handle }) {
            return .animation(anim, state)
        }
        if let anim = state.webAnimations.first(where: { $0.handle == handle }) {
            return .animation(anim, state)
        }
        if let tr = state.transitions.values.first(where: { $0.handle == handle }) {
            return .transition(tr, state)
        }
        return nil
    }

    package func animation(for handle: AnimationHandle) -> AnimationSnapshot? {
        guard let found = locate(handle) else { return nil }
        let time = now()
        switch found {
        case .animation(let anim, let state):
            guard let target = state.node else { return nil }
            return anim.snapshot(
                target: target,
                pseudo: Self.formatPseudo(state.pseudo),
                origin: origin,
                at: time
            )
        case .transition(let tr, let state):
            guard let target = state.node else { return nil }
            return tr.snapshot(
                target: target,
                pseudo: Self.formatPseudo(state.pseudo),
                origin: origin,
                at: time
            )
        }
    }

    package func setAnimationID(_ id: String, for handle: AnimationHandle) {
        guard let found = locate(handle) else { return }
        switch found {
        case .animation(let anim, _): anim.id = id
        case .transition(let tr, _): tr.id = id
        }
    }

    package func setStartTime(_ ms: Double?, for handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setStartTime(ms, origin: origin, at: time)
        case .transition(let tr, _): tr.setStartTime(ms, origin: origin, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func setCurrentTime(_ ms: Double?, for handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setCurrentTime(ms, at: time)
        case .transition(let tr, _): tr.setCurrentTime(ms, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func setPlaybackRate(_ rate: Double, for handle: AnimationHandle) -> Bool {
        guard rate.isFinite, let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setPlaybackRate(rate, at: time)
        case .transition(let tr, _): tr.setPlaybackRate(rate, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func play(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.play(at: time)
        case .transition(let tr, _): tr.play(at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func pause(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.pause(at: time)
        case .transition(let tr, _): tr.pause(at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func cancel(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, let state):
            advanceEvents(for: state, at: time)
            cancelAnimation(anim, on: state.node, pseudo: state.pseudo, at: time)
            anim.holdTime = nil
            anim.startTime = nil
            anim.isPaused = false
            anim.hasExplicitPlayState = true
            anim.hasDispatchedStart = false
            anim.hasDispatchedEnd = false
            anim.lastIteration = 0
        case .transition(let tr, let state):
            advanceEvents(for: state, at: time)
            cancelTransition(tr, on: state.node, pseudo: state.pseudo, at: time)
            tr.holdTime = nil
            tr.startTime = nil
            tr.isPaused = false
            tr.hasDispatchedRun = false
            tr.hasDispatchedStart = false
            tr.hasDispatchedEnd = false
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func finish(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        let ok: Bool
        switch found {
        case .animation(let anim, let state):
            ok = anim.finish(at: time)
            if ok { advanceEvents(for: state, at: time) }
        case .transition(let tr, let state):
            ok = tr.finish(at: time)
            if ok { advanceEvents(for: state, at: time) }
        }
        if ok {
            needsBoxSync = true
            recomputeStyleTick(at: time)
            recomputeLifecycleEventDeadline(at: time)
        }
        return ok
    }

    package func addWebAnimation(
        on node: Node,
        effect: CSSAnimationEffect,
        id: String = ""
    ) -> AnimationSnapshot {
        let time = now()
        let key = Target(node, pseudo: nil)
        let state: State
        if let existing = states[key], existing.node === node {
            state = existing
        } else {
            if let stale = states[key] {
                unregisterHandles(of: stale)
                animatedTargets.remove(key)
            }
            state = State(node: node, pseudo: nil, baseStyle: [:], hasResolvedBaseStyle: false)
            states[key] = state
        }
        let instance = AnimationInstance(
            handle: allocateHandle(),
            creationOrder: allocateCreationOrder(),
            rule: effect,
            isWebAnimation: true,
            id: id,
            at: time
        )
        state.webAnimations.append(instance)
        handleIndex[instance.handle] = key
        animatedTargets.insert(key)
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return instance.snapshot(target: node, pseudo: "", origin: origin, at: time)
    }

    package func keyframes(for handle: AnimationHandle) -> [AnimationKeyframeSnapshot] {
        guard let found = locate(handle) else { return [] }
        switch found {
        case .animation(let anim, _):
            var buckets: [(offset: Double, easing: String, properties: [(name: String, value: String)])] = []
            for prop in anim.rule.properties.keys.sorted() {
                guard let stops = anim.rule.properties[prop] else { continue }
                for stop in stops {
                    let easing = stop.timing?.cssText ?? "linear"
                    if let index = buckets.firstIndex(where: { abs($0.offset - stop.offset) < 1e-12 }) {
                        buckets[index].properties.append((prop, stop.value))
                    } else {
                        buckets.append((stop.offset, easing, [(prop, stop.value)]))
                    }
                }
            }
            buckets.sort { $0.offset < $1.offset }
            return buckets.map {
                AnimationKeyframeSnapshot(
                    offset: $0.offset,
                    easing: $0.easing,
                    properties: $0.properties
                )
            }
        case .transition(let tr, _):
            return [
                AnimationKeyframeSnapshot(
                    offset: 0,
                    easing: tr.rule.transition.timing.cssText,
                    properties: [(tr.rule.property, tr.rule.from)]
                ),
                AnimationKeyframeSnapshot(
                    offset: 1,
                    easing: "linear",
                    properties: [(tr.rule.property, tr.rule.to)]
                ),
            ]
        }
    }

    package func updateWebAnimationEffect(_ handle: AnimationHandle, effect: CSSAnimationEffect) -> Bool {
        guard let target = handleIndex[handle], let state = states[target] else { return false }
        guard let anim = state.webAnimations.first(where: { $0.handle == handle }) else { return false }
        let time = now()
        anim.rule = effect
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func retargetWebAnimation(_ handle: AnimationHandle, to node: Node) -> Bool {
        guard let oldTarget = handleIndex[handle], let oldState = states[oldTarget] else { return false }
        guard let index = oldState.webAnimations.firstIndex(where: { $0.handle == handle }) else {
            return false
        }
        let anim = oldState.webAnimations.remove(at: index)
        updateAnimatedIndex(for: oldTarget, state: oldState)
        if !oldState.hasAnyEffects && (!oldState.hasResolvedBaseStyle || oldState.node == nil) {
            states.removeValue(forKey: oldTarget)
        }
        let newTarget = Target(node, pseudo: nil)
        let newState: State
        if let existing = states[newTarget], existing.node === node {
            newState = existing
        } else {
            if let stale = states[newTarget] {
                unregisterHandles(of: stale)
                animatedTargets.remove(newTarget)
            }
            newState = State(node: node, pseudo: nil, baseStyle: [:], hasResolvedBaseStyle: false)
            states[newTarget] = newState
        }
        newState.webAnimations.append(anim)
        handleIndex[handle] = newTarget
        animatedTargets.insert(newTarget)
        let time = now()
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func removeWebAnimation(_ handle: AnimationHandle) -> Bool {
        guard let target = handleIndex[handle], let state = states[target] else { return false }
        guard let index = state.webAnimations.firstIndex(where: { $0.handle == handle }) else {
            return false
        }
        state.webAnimations.remove(at: index)
        handleIndex.removeValue(forKey: handle)
        updateAnimatedIndex(for: target, state: state)
        if !state.hasAnyEffects && (!state.hasResolvedBaseStyle || state.node == nil) {
            states.removeValue(forKey: target)
        }
        let time = now()
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func removeWebAnimationIfInactive(_ handle: AnimationHandle) {
        guard let target = handleIndex[handle], let state = states[target] else { return }
        guard let index = state.webAnimations.firstIndex(where: { $0.handle == handle }) else { return }
        let anim = state.webAnimations[index]
        let time = now()
        guard state.node == nil || anim.isCanceled || anim.isFinishedNonFilling(at: time) else { return }
        state.webAnimations.remove(at: index)
        handleIndex.removeValue(forKey: handle)
        updateAnimatedIndex(for: target, state: state)
        if !state.hasAnyEffects && (!state.hasResolvedBaseStyle || state.node == nil) {
            states.removeValue(forKey: target)
        }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    // MARK: - CSS Scroll-driven Animations Phase 1 & 2

    package struct ScrollTimelineSample: Sendable, Equatable {
        package let offset: Double
        package let maxScroll: Double

        package init(offset: Double, maxScroll: Double) {
            self.offset = offset.isFinite ? max(0, offset) : 0
            self.maxScroll = maxScroll.isFinite ? max(0, maxScroll) : 0
        }
    }

    fileprivate struct ScrollTimelineSource {
        let x: ScrollTimelineSample
        let y: ScrollTimelineSample
        let writingMode: String
        let scrollportSize: CGSize
        let contentOrigin: CGPoint

        func sample(for axis: ScrollTimelineAxis) -> ScrollTimelineSample {
            axis.isHorizontal(writingMode: writingMode) ? x : y
        }

        func viewMetrics(
            for subjectFrame: CGRect,
            axis: ScrollTimelineAxis,
            inset: ViewTimelineInset,
            lengths: CSSLength
        ) -> ViewTimelineMetrics {
            let horizontal = axis.isHorizontal(writingMode: writingMode)
            let subjectStart =
                horizontal
                ? Double(subjectFrame.minX - contentOrigin.x)
                : Double(subjectFrame.minY - contentOrigin.y)
            let subjectSize = horizontal ? Double(subjectFrame.width) : Double(subjectFrame.height)
            let portSize = horizontal ? Double(scrollportSize.width) : Double(scrollportSize.height)
            let insetStart = inset.start.resolve(scrollportSize: portSize, lengths: lengths)
            let insetEnd = inset.end.resolve(scrollportSize: portSize, lengths: lengths)
            return ViewTimelineMetrics(
                subjectStart: subjectStart,
                subjectSize: subjectSize,
                scrollportSize: portSize,
                insetStart: insetStart,
                insetEnd: insetEnd,
                scrollOffset: sample(for: axis).offset
            )
        }
    }

    fileprivate enum NamedTimelineEntry {
        case scroll(sample: ScrollTimelineSample, writingMode: String)
        case view(metrics: ViewTimelineMetrics, lengths: CSSLength)
    }

    fileprivate func applyScrollTimelines(
        in root: Box,
        rootSource: ScrollTimelineSource,
        fonts: FontBook?,
        sheet: StyleSheet?
    ) {
        var changed = false
        func visit(
            _ box: Box,
            parentOrigin: CGPoint,
            nearest: ScrollTimelineSource,
            named: [String: NamedTimelineEntry]
        ) {
            let origin = box.isViewportFixed ? .zero : parentOrigin
            let boxFrame = CGRect(
                x: origin.x + box.frame.minX,
                y: origin.y + box.frame.minY,
                width: box.frame.width,
                height: box.frame.height
            )
            let paddingOrigin = CGPoint(
                x: boxFrame.minX + box.border.left,
                y: boxFrame.minY + box.border.top
            )
            let contentOrigin = CGPoint(
                x: paddingOrigin.x + box.padding.left,
                y: paddingOrigin.y + box.padding.top
            )
            let writingMode = box["writing-mode"]
            let ownScroll: ScrollTimelineSource? =
                if box.isScrollContainer && !box.propagatesOverflowToViewport {
                    ScrollTimelineSource(
                        x: ScrollTimelineSample(
                            offset: abs(Double(box.scrollOffset.x)),
                            maxScroll: Double(box.scrollableExtent.width)
                        ),
                        y: ScrollTimelineSample(
                            offset: abs(Double(box.scrollOffset.y)),
                            maxScroll: Double(box.scrollableExtent.height)
                        ),
                        writingMode: writingMode,
                        scrollportSize: box.frame.inset(by: box.border).size,
                        contentOrigin: paddingOrigin
                    )
                } else if box.propagatesOverflowToViewport {
                    rootSource
                } else {
                    nil
                }

            var currentNamed = named
            let declared = ScrollTimeline.definitions(in: box.style)
            if !declared.isEmpty {
                let source = ownScroll ?? rootSource
                for def in declared {
                    currentNamed[def.name] = .scroll(
                        sample: source.sample(for: def.axis),
                        writingMode: writingMode
                    )
                }
            }
            let declaredViews = ScrollTimeline.viewDefinitions(in: box.style)
            if !declaredViews.isEmpty {
                for def in declaredViews {
                    let metrics = nearest.viewMetrics(
                        for: boxFrame,
                        axis: def.axis,
                        inset: def.inset,
                        lengths: box.lengths
                    )
                    currentNamed[def.name] = .view(metrics: metrics, lengths: box.lengths)
                }
            }

            let targetNode = box.isGenerated ? box.node.parent : box.node
            if let targetNode, targetNode.isElement {
                let key = Target(targetNode, pseudo: box.pseudoElement)
                if let state = states[key], state.node === targetNode {
                    for anim in state.cssAnimations where anim.isScrollDriven {
                        let nextProgress: Double?
                        switch anim.rule.timeline {
                        case .auto, .none:
                            nextProgress = nil
                        case .scroll(let scroller, let axis):
                            let source: ScrollTimelineSource
                            switch scroller {
                            case .root: source = rootSource
                            case .selfElement: source = ownScroll ?? rootSource
                            case .nearest: source = nearest
                            }
                            let sample = source.sample(for: axis)
                            nextProgress = anim.rule.range.progress(
                                scrollOffset: sample.offset,
                                maxScroll: sample.maxScroll,
                                lengths: box.lengths
                            )
                        case .view(let axis, let inset):
                            let metrics = nearest.viewMetrics(
                                for: boxFrame,
                                axis: axis,
                                inset: inset,
                                lengths: box.lengths
                            )
                            nextProgress = anim.rule.range.viewProgress(
                                metrics: metrics,
                                lengths: box.lengths
                            )
                        case .named(let name):
                            switch currentNamed[name] {
                            case .scroll(let sample, _):
                                nextProgress = anim.rule.range.progress(
                                    scrollOffset: sample.offset,
                                    maxScroll: sample.maxScroll,
                                    lengths: box.lengths
                                )
                            case .view(let metrics, let subjectLengths):
                                nextProgress = anim.rule.range.viewProgress(
                                    metrics: metrics,
                                    lengths: subjectLengths
                                )
                            case nil:
                                nextProgress = nil
                            }
                        }
                        if anim.scrollProgress != nextProgress {
                            anim.scrollProgress = nextProgress
                            changed = true
                        }
                    }
                }
            }

            let childNearest = ownScroll ?? nearest
            for child in box.children {
                visit(child, parentOrigin: contentOrigin, nearest: childNearest, named: currentNamed)
            }
        }
        visit(root, parentOrigin: .zero, nearest: rootSource, named: [:])
        let time = now()
        if changed || needsBoxSync {
            _ = syncBoxTree(in: root, fonts: fonts, sheet: sheet, at: time)
        }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }
}

extension LayoutEngine {
    /// Sample all CSS Scroll-driven Animations (`scroll()`, `view()`, named timelines,
    /// `animation-range`) against the current document and element scroll offsets without
    /// scheduling wall-clock timers.
    package func refreshScrollTimelines(scroll: Double) {
        guard let timeline = engine.timeline else { return }
        let maxRootY = max(0, contentHeight - engine.viewport.height)
        let rootWritingMode = root.children.first { $0.node.tag == "html" }?["writing-mode"] ?? ""
        let rootSource = DocumentTimeline.ScrollTimelineSource(
            x: DocumentTimeline.ScrollTimelineSample(offset: 0, maxScroll: 0),
            y: DocumentTimeline.ScrollTimelineSample(offset: scroll, maxScroll: maxRootY),
            writingMode: rootWritingMode,
            scrollportSize: engine.viewport,
            contentOrigin: .zero
        )
        timeline.applyScrollTimelines(
            in: root,
            rootSource: rootSource,
            fonts: engine.fonts,
            sheet: engine.sheet
        )
    }
}
