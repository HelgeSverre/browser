package enum AnimationDirection: String, Sendable {
    case normal, reverse, alternate
    case alternateReverse = "alternate-reverse"

    package func isReversed(iteration: Double) -> Bool {
        switch self {
        case .normal: return false
        case .reverse: return true
        case .alternate:
            guard iteration.isFinite else { return false }
            return iteration.truncatingRemainder(dividingBy: 2) == 1
        case .alternateReverse:
            guard iteration.isFinite else { return true }
            return iteration.truncatingRemainder(dividingBy: 2) == 0
        }
    }
}

package enum AnimationFill: String, Sendable {
    case none, backwards, forwards, both
}

package enum AnimationPhase: Sendable, Equatable {
    case before
    case active
    case after
}

package struct CSSKeyframeStop: Equatable, Sendable {
    package let offset: Double
    package let value: String
    package var timing: TimingFunction?

    package init(offset: Double, value: String, timing: TimingFunction? = nil) {
        self.offset = offset
        self.value = value
        self.timing = timing
    }
}

package struct AnimationTimingSample: Sendable, Equatable {
    package let phase: AnimationPhase
    package let isFilling: Bool
    package let needsFrame: Bool
    package let currentIteration: Double
    package let iterationProgress: Double
    package let beforeFlag: Bool
    package let activeTime: Double
}

package struct CSSPropertySample: Sendable, Equatable {
    /// Nil leaves the underlying value in effect, including during an unfilled delay.
    package let value: String?
    package let needsFrame: Bool
    /// True when a missing 0% or 100% keyframe interpolated from the underlying effect.
    package var usesUnderlying: Bool = false

    package init(value: String?, needsFrame: Bool, usesUnderlying: Bool = false) {
        self.value = value
        self.needsFrame = needsFrame
        self.usesUnderlying = usesUnderlying
    }
}

struct OpacityKeyframe: Equatable, Sendable {
    let offset: Double
    let opacity: Double
    var timing: TimingFunction? = nil
}

package struct OpacitySample: Sendable, Equatable {
    /// Nil leaves the underlying value in effect, including during an unfilled delay.
    package let opacity: Double?
    package let needsFrame: Bool
    /// A missing endpoint interpolates from the earlier effect in the stack.
    package var usesUnderlying = false
}

private func interpolateOpacity(from: Double, to: Double, progress: Double) -> Double {
    if progress == 1 { return to }
    return min(1, max(0, from + (to - from) * progress))
}

/// Adding delay and duration can place the endpoint one Double above the
/// equivalent elapsed time (e.g. 0.1s + 0.2s vs 0.3s).
private func hasEnded(elapsed: Double, end: Double) -> Bool {
    elapsed >= end || (elapsed > 0 && end.isFinite && elapsed.nextUp == end)
}

package struct OpacityAnimation: Equatable, Sendable {
    package let name: String
    let keyframes: [OpacityKeyframe]
    let duration: Double
    package var delay: Double = 0
    var timing: TimingFunction = .ease
    var iterations: Double = 1
    var direction: AnimationDirection = .normal
    var fill: AnimationFill = .none
    package var paused: Bool = false

    private var activeDuration: Double { duration == 0 ? 0 : duration * iterations }

    /// A filled or paused animation still establishes a stacking context.
    package var releaseTime: Double? {
        guard !paused, fill != .forwards, fill != .both else { return nil }
        return delay + activeDuration
    }

    /// Web Animations §4.7. Elapsed time is in seconds, excluding pauses.
    package func sample(elapsed: Double, underlying: Double) -> OpacitySample {
        let before = elapsed < delay
        let after = !before && hasEnded(elapsed: elapsed, end: delay + activeDuration)
        let needsFrame = !paused && !after
        if (before && fill != .backwards && fill != .both)
            || (after && fill != .forwards && fill != .both)
        {
            return OpacitySample(opacity: nil, needsFrame: needsFrame)
        }

        let overall = before ? 0 : after ? iterations : snapTimingBoundary((elapsed - delay) / duration)
        var iteration = overall.rounded(.down)
        var fraction = overall.isInfinite ? 0 : overall - iteration
        // A whole number of iterations ends at the *end* of the last one.
        if after && fraction == 0 && iterations != 0 {
            iteration -= 1
            fraction = 1
        }
        let reversed = direction.isReversed(iteration: iteration)
        let value = opacity(
            at: reversed ? 1 - fraction : fraction,
            before: reversed ? after : before,
            underlying: underlying
        )
        return OpacitySample(
            opacity: value.opacity,
            needsFrame: needsFrame,
            usesUnderlying: value.usesUnderlying
        )
    }

    /// CSS Animations §3. Missing endpoints use the current underlying value.
    /// The lower offset's easing applies even when traversing in reverse.
    private func opacity(at progress: Double, before: Bool, underlying: Double) -> (
        opacity: Double, usesUnderlying: Bool
    ) {
        let next = timingIntervalEnd(keyframes) { $0.offset > progress || $0.offset == 1 }
        let from = next == 0 ? OpacityKeyframe(offset: 0, opacity: underlying) : keyframes[next - 1]
        let to = next == keyframes.count ? OpacityKeyframe(offset: 1, opacity: underlying) : keyframes[next]
        let distance = (progress - from.offset) / (to.offset - from.offset)
        let eased = (from.timing ?? timing).value(at: distance, before: before)
        let implicitStart = next == 0 && eased != 1
        let implicitEnd = next == keyframes.count && eased != 0
        return (
            interpolateOpacity(from: from.opacity, to: to.opacity, progress: eased),
            implicitStart || implicitEnd
        )
    }
}

package struct OpacityTransition: Equatable, Sendable {
    let duration: Double
    var delay: Double = 0
    var timing: TimingFunction = .ease

    package func start(from: Double, to: Double) -> RunningOpacityTransition? {
        guard from != to, duration + delay > 0 else { return nil }
        return RunningOpacityTransition(
            from: from,
            to: to,
            transition: self,
            reversingStart: from,
            shorteningFactor: 1
        )
    }
}

package struct RunningOpacityTransition: Equatable, Sendable {
    let from: Double
    package let to: Double
    let transition: OpacityTransition
    let reversingStart: Double
    let shorteningFactor: Double

    package var delay: Double { transition.delay }
    package var releaseTime: Double { delay + transition.duration }

    private func progress(elapsed: Double) -> Double? {
        let delay = transition.delay
        if elapsed < delay { return 0 }
        if hasEnded(elapsed: elapsed, end: releaseTime) { return nil }
        return transition.timing.value(at: (elapsed - delay) / transition.duration)
    }

    package func sample(elapsed: Double) -> OpacitySample {
        let value = progress(elapsed: elapsed).map { interpolateOpacity(from: from, to: to, progress: $0) }
        return OpacitySample(opacity: value, needsFrame: value != nil)
    }

    /// CSS Transitions §3.1. On a change of target, start from the current
    /// value. Repeated reversals measure distance relative to the entire path.
    package func retarget(to target: Double, elapsed: Double, transition next: OpacityTransition)
        -> RunningOpacityTransition?
    {
        guard let eased = progress(elapsed: elapsed) else { return next.start(from: to, to: target) }
        let current = interpolateOpacity(from: from, to: to, progress: eased)
        guard target == reversingStart else { return next.start(from: current, to: target) }
        let factor = min(1, abs(eased * shorteningFactor + (1 - shorteningFactor)))
        let shortened = OpacityTransition(
            duration: next.duration * factor,
            delay: next.delay < 0 ? next.delay * factor : next.delay,
            timing: next.timing
        )
        guard current != target, shortened.duration + shortened.delay > 0 else { return nil }
        return RunningOpacityTransition(
            from: current,
            to: target,
            transition: shortened,
            reversingStart: to,
            shorteningFactor: factor
        )
    }
}

/// General CSS Animations 1 / Web Animations 1 effect supporting all animatable
/// properties, lifecycle phases, and `AnimationEvent` elapsed times.
package struct CSSAnimationEffect: Equatable, Sendable {
    package let name: String
    package let properties: [String: [CSSKeyframeStop]]
    package let duration: Double
    package var delay: Double
    package var timing: TimingFunction
    package var iterations: Double
    package var direction: AnimationDirection
    package var fill: AnimationFill
    package var paused: Bool

    package init(
        name: String,
        properties: [String: [CSSKeyframeStop]],
        duration: Double,
        delay: Double = 0,
        timing: TimingFunction = .ease,
        iterations: Double = 1,
        direction: AnimationDirection = .normal,
        fill: AnimationFill = .none,
        paused: Bool = false
    ) {
        self.name = name
        self.properties = properties
        self.duration = duration
        self.delay = delay
        self.timing = timing
        self.iterations = iterations
        self.direction = direction
        self.fill = fill
        self.paused = paused
    }

    package var activeDuration: Double {
        iterations == 0 || duration == 0 ? 0 : duration * iterations
    }

    package var animatedProperties: Set<String> {
        Set(properties.keys)
    }

    /// A filled or paused animation remains in effect indefinitely.
    package var releaseTime: Double? {
        guard !paused, fill != .forwards, fill != .both else { return nil }
        return delay + activeDuration
    }

    /// Web Animations 1 §4.7 timing evaluation. Elapsed time is in seconds, excluding pauses.
    package func timingSample(elapsed: Double) -> AnimationTimingSample {
        let activeDur = activeDuration
        let before = elapsed < delay
        let after = !before && hasEnded(elapsed: elapsed, end: delay + activeDur)
        let phase: AnimationPhase = before ? .before : (after ? .after : .active)
        let needsFrame = !paused && !after
        let isFilling: Bool =
            switch phase {
            case .before: fill == .backwards || fill == .both
            case .active: true
            case .after: fill == .forwards || fill == .both
            }

        let overall: Double
        if before {
            overall = 0
        } else if after {
            overall = iterations
        } else {
            overall = snapTimingBoundary((elapsed - delay) / duration)
        }

        var iteration = overall.rounded(.down)
        var fraction = overall.isInfinite ? 0 : overall - iteration
        if after && fraction == 0 && iterations != 0 {
            iteration -= 1
            fraction = 1
        }
        let reversed = direction.isReversed(iteration: iteration)
        let iterationProgress = reversed ? 1 - fraction : fraction
        let beforeFlag = reversed ? after : before

        let activeTime: Double
        if before {
            activeTime = 0
        } else if after {
            activeTime = activeDur
        } else {
            activeTime = max(0, elapsed - delay)
        }

        return AnimationTimingSample(
            phase: phase,
            isFilling: isFilling,
            needsFrame: needsFrame,
            currentIteration: iteration,
            iterationProgress: iterationProgress,
            beforeFlag: beforeFlag,
            activeTime: activeTime
        )
    }

    // MARK: - CSS Animations 1 §4.2 Event Elapsed Times

    package func startEventElapsedTime() -> Double {
        min(max(-delay, 0), activeDuration)
    }

    package func iterationEventElapsedTime(iteration: Double) -> Double {
        guard duration != 0, iteration.isFinite else { return 0 }
        let t = iteration * duration
        guard t.isFinite else { return activeDuration.isFinite ? activeDuration : 0 }
        return activeDuration.isFinite ? min(t, activeDuration) : t
    }

    package func endEventElapsedTime() -> Double {
        activeDuration
    }

    package func cancelEventElapsedTime(elapsed: Double) -> Double {
        let active = max(0, elapsed - delay)
        return activeDuration.isFinite ? min(active, activeDuration) : active
    }

    // MARK: - Property Sampling

    package func sampleProperty(
        _ property: String,
        elapsed: Double,
        underlying: String,
        context: CSSInterpolationContext = .init()
    ) -> CSSPropertySample {
        let timingSample = self.timingSample(elapsed: elapsed)
        let canonical = canonicalCSSProperty(property)
        guard let stops = properties[canonical], !stops.isEmpty, timingSample.isFilling else {
            return CSSPropertySample(value: nil, needsFrame: timingSample.needsFrame)
        }
        let interval = resolveInterval(
            stops: stops,
            progress: timingSample.iterationProgress,
            before: timingSample.beforeFlag,
            underlying: underlying
        )
        let value = CSSInterpolation.interpolate(
            property: canonical,
            from: interval.from,
            to: interval.to,
            progress: interval.eased,
            context: context
        )
        return CSSPropertySample(
            value: value,
            needsFrame: timingSample.needsFrame,
            usesUnderlying: interval.usesUnderlying
        )
    }

    /// Fast numeric opacity path for composited rendering.
    package func sampleOpacity(elapsed: Double, underlying: Double) -> OpacitySample {
        let timingSample = self.timingSample(elapsed: elapsed)
        guard let stops = properties["opacity"], !stops.isEmpty, timingSample.isFilling else {
            return OpacitySample(opacity: nil, needsFrame: timingSample.needsFrame)
        }
        let underlyingText = CSSPropertyValue.serialize(underlying)
        let interval = resolveInterval(
            stops: stops,
            progress: timingSample.iterationProgress,
            before: timingSample.beforeFlag,
            underlying: underlyingText
        )
        guard let from = normalizedComponent(interval.from),
            let to = normalizedComponent(interval.to)
        else {
            return OpacitySample(opacity: nil, needsFrame: timingSample.needsFrame)
        }
        return OpacitySample(
            opacity: interpolateOpacity(from: from, to: to, progress: interval.eased),
            needsFrame: timingSample.needsFrame,
            usesUnderlying: interval.usesUnderlying
        )
    }

    /// Fast typed transform matrix path for composited rendering without CSS string formatting.
    package func sampleTransform(
        elapsed: Double,
        underlying: String,
        context: CSSInterpolationContext = .init()
    ) -> (result: TransformInterpolation.Result?, needsFrame: Bool, usesUnderlying: Bool) {
        let timingSample = self.timingSample(elapsed: elapsed)
        guard let stops = properties["transform"], !stops.isEmpty, timingSample.isFilling else {
            return (nil, timingSample.needsFrame, false)
        }
        let interval = resolveInterval(
            stops: stops,
            progress: timingSample.iterationProgress,
            before: timingSample.beforeFlag,
            underlying: underlying
        )
        let result = TransformInterpolation.interpolate(
            from: interval.from,
            to: interval.to,
            progress: interval.eased,
            context: context
        )
        return (result, timingSample.needsFrame, interval.usesUnderlying)
    }

    private func resolveInterval(
        stops: [CSSKeyframeStop],
        progress: Double,
        before: Bool,
        underlying: String
    ) -> (from: String, to: String, eased: Double, usesUnderlying: Bool) {
        let next = timingIntervalEnd(stops) { $0.offset > progress || $0.offset == 1 }
        let from = next == 0 ? CSSKeyframeStop(offset: 0, value: underlying) : stops[next - 1]
        let to = next == stops.count ? CSSKeyframeStop(offset: 1, value: underlying) : stops[next]
        let span = to.offset - from.offset
        let distance = span > 0 ? (progress - from.offset) / span : 1
        let eased = (from.timing ?? timing).value(at: distance, before: before)
        let implicitStart = next == 0 && eased != 1
        let implicitEnd = next == stops.count && eased != 0
        return (from.value, to.value, eased, implicitStart || implicitEnd)
    }
}

/// Multi-property CSS Transitions 1 rule with optional `allow-discrete` behavior.
package struct CSSTransition: Equatable, Sendable {
    package let property: String
    package let duration: Double
    package var delay: Double
    package var timing: TimingFunction
    package var allowDiscrete: Bool

    package init(
        property: String,
        duration: Double,
        delay: Double = 0,
        timing: TimingFunction = .ease,
        allowDiscrete: Bool = false
    ) {
        self.property = canonicalCSSProperty(property)
        self.duration = duration
        self.delay = delay
        self.timing = timing
        self.allowDiscrete = allowDiscrete
    }

    package var combinedDuration: Double { duration + delay }

    package func start(
        from: String,
        to: String,
        context: CSSInterpolationContext = .init()
    ) -> RunningCSSTransition? {
        guard combinedDuration > 0 else { return nil }
        guard !CSSInterpolation.valuesEqual(property: property, from, to, context: context) else {
            return nil
        }
        guard CSSInterpolation.kind(for: property) != .notAnimatable else { return nil }
        if !allowDiscrete,
            !CSSInterpolation.canSmoothlyInterpolate(property: property, from: from, to: to, context: context)
        {
            return nil
        }
        return RunningCSSTransition(
            property: property,
            from: from,
            to: to,
            transition: self,
            reversingStart: from,
            shorteningFactor: 1
        )
    }
}

package struct RunningCSSTransition: Equatable, Sendable {
    package let property: String
    package let from: String
    package let to: String
    package let transition: CSSTransition
    package let reversingStart: String
    package let shorteningFactor: Double

    package var delay: Double { transition.delay }
    package var duration: Double { transition.duration }
    package var releaseTime: Double { delay + transition.duration }

    package func phase(elapsed: Double) -> AnimationPhase {
        if elapsed < delay { return .before }
        if hasEnded(elapsed: elapsed, end: releaseTime) { return .after }
        return .active
    }

    package func progress(elapsed: Double) -> Double? {
        if elapsed < delay { return 0 }
        if hasEnded(elapsed: elapsed, end: releaseTime) { return nil }
        guard transition.duration > 0 else { return nil }
        return transition.timing.value(at: (elapsed - delay) / transition.duration)
    }

    // MARK: - CSS Transitions 1 §5 Event Elapsed Times

    package func startEventElapsedTime() -> Double {
        min(max(-delay, 0), duration)
    }

    package func endEventElapsedTime() -> Double {
        duration
    }

    package func cancelEventElapsedTime(elapsed: Double) -> Double {
        min(max(0, elapsed - delay), duration)
    }

    package func sample(
        elapsed: Double,
        context: CSSInterpolationContext = .init()
    ) -> CSSPropertySample {
        guard let eased = progress(elapsed: elapsed) else {
            return CSSPropertySample(value: nil, needsFrame: false)
        }
        let value = CSSInterpolation.interpolate(
            property: property,
            from: from,
            to: to,
            progress: eased,
            context: context
        )
        return CSSPropertySample(value: value, needsFrame: true)
    }

    /// CSS Transitions 1 §3.1 interruption and reversing shortening factor.
    package func retarget(
        to target: String,
        elapsed: Double,
        transition next: CSSTransition,
        context: CSSInterpolationContext = .init()
    ) -> RunningCSSTransition? {
        guard let eased = progress(elapsed: elapsed) else {
            return next.start(from: to, to: target, context: context)
        }
        let current = CSSInterpolation.interpolate(
            property: property,
            from: from,
            to: to,
            progress: eased,
            context: context
        )
        guard CSSInterpolation.valuesEqual(property: property, target, reversingStart, context: context)
        else {
            return next.start(from: current, to: target, context: context)
        }
        let factor = min(1, abs(eased * shorteningFactor + (1 - shorteningFactor)))
        let shortened = CSSTransition(
            property: next.property,
            duration: next.duration * factor,
            delay: next.delay < 0 ? next.delay * factor : next.delay,
            timing: next.timing,
            allowDiscrete: next.allowDiscrete
        )
        guard shortened.combinedDuration > 0,
            !CSSInterpolation.valuesEqual(property: property, current, target, context: context)
        else { return nil }
        if !shortened.allowDiscrete,
            !CSSInterpolation.canSmoothlyInterpolate(
                property: property,
                from: current,
                to: target,
                context: context
            )
        {
            return nil
        }
        return RunningCSSTransition(
            property: shortened.property,
            from: current,
            to: target,
            transition: shortened,
            reversingStart: to,
            shorteningFactor: factor
        )
    }
}
