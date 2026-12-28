import CSS
import CoreGraphics
import Foundation
import Graphics
import simd

extension DocumentTimeline {
    // MARK: - Sendable Effect Snapshots (retained by DisplayList)

    struct TimedAnimation: Sendable {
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

    struct TimedTransition: Sendable {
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

    final class OpacityEffectSampler: Sendable {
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
            for anim in webAnimations where anim.isActiveForSampling {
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

            return OpacityFrame(opacity: min(1, max(0, opacity)), needsFrame: needsFrame, wake: wake)
        }
    }

    final class TransformEffectSampler: Sendable {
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
                if timing.isFilling, sample.result != nil || sample.text != nil {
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
            where anim.isActiveForSampling && anim.rule.properties["transform"] != nil {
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

}
