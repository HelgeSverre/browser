enum AnimationDirection: String, Sendable {
    case normal, reverse, alternate
    case alternateReverse = "alternate-reverse"

    func isReversed(iteration: Double) -> Bool {
        switch self {
        case .normal: false
        case .reverse: true
        case .alternate: iteration.truncatingRemainder(dividingBy: 2) == 1
        case .alternateReverse: iteration.truncatingRemainder(dividingBy: 2) == 0
        }
    }
}

enum AnimationFill: String, Sendable {
    case none, backwards, forwards, both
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
