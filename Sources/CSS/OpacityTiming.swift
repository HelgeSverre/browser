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

package enum AnimationComposition: String, Equatable, Sendable {
    case replace, add, accumulate
}

package enum AnimationPhase: Sendable, Equatable {
    case before
    case active
    case after
}

package struct CSSKeyframeStop: Equatable, Sendable {
    package let offset: Double
    package let rangeName: ViewTimelineRangeName?
    package let value: String
    package var timing: TimingFunction?
    /// Nil represents `composite: "auto"`, inheriting the effect's composition mode.
    package var composite: AnimationComposition?

    package init(
        offset: Double,
        rangeName: ViewTimelineRangeName? = nil,
        value: String,
        timing: TimingFunction? = nil,
        composite: AnimationComposition? = nil
    ) {
        self.offset = offset
        self.rangeName = rangeName
        self.value = value
        self.timing = timing
        self.composite = composite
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
    package var composition: AnimationComposition
    package var timeline: AnimationTimeline
    package var range: AnimationRange
    package var viewKeyframeMapping: ViewTimelineKeyframeMapping?

    package init(
        name: String,
        properties: [String: [CSSKeyframeStop]],
        duration: Double,
        delay: Double = 0,
        timing: TimingFunction = .ease,
        iterations: Double = 1,
        direction: AnimationDirection = .normal,
        fill: AnimationFill = .none,
        paused: Bool = false,
        composition: AnimationComposition = .replace,
        timeline: AnimationTimeline = .auto,
        range: AnimationRange = .normal,
        viewKeyframeMapping: ViewTimelineKeyframeMapping? = nil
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
        self.composition = composition
        self.timeline = timeline
        self.range = range
        self.viewKeyframeMapping = viewKeyframeMapping
    }

    /// Resolves `<timeline-range-name> <percentage>` stops against the active view timeline
    /// mapping, ignoring range-named stops on non-view timelines or when out of `[0, 1]`.
    package func resolvedStops(for property: String) -> [CSSKeyframeStop] {
        let canonical = canonicalCSSProperty(property)
        guard let rawStops = properties[canonical], !rawStops.isEmpty else { return [] }
        guard rawStops.contains(where: { $0.rangeName != nil }) else { return rawStops }
        var resolved: [(order: Int, stop: CSSKeyframeStop)] = []
        resolved.reserveCapacity(rawStops.count)
        for (index, stop) in rawStops.enumerated() {
            if let rangeName = stop.rangeName {
                guard let mapping = viewKeyframeMapping,
                    let offset = mapping.resolveOffset(rangeName: rangeName, ratio: stop.offset)
                else { continue }
                resolved.append(
                    (
                        index,
                        CSSKeyframeStop(
                            offset: offset,
                            rangeName: nil,
                            value: stop.value,
                            timing: stop.timing,
                            composite: stop.composite
                        )
                    )
                )
            } else {
                resolved.append((index, stop))
            }
        }
        resolved.sort { lhs, rhs in
            if lhs.stop.offset != rhs.stop.offset {
                return lhs.stop.offset < rhs.stop.offset
            }
            return lhs.order < rhs.order
        }
        return resolved.map(\.stop)
    }

    /// A normalized copy used when sampling a scroll-driven animation directly at progress `0...1`.
    /// Preserves `timing`, `direction`, `composition`, and resolves named timeline-range keyframes.
    package func normalizedForScrollSampling() -> CSSAnimationEffect {
        let needsResolution = properties.values.contains { stops in
            stops.contains { $0.rangeName != nil }
        }
        let resolvedProperties: [String: [CSSKeyframeStop]]
        if needsResolution {
            var mapped: [String: [CSSKeyframeStop]] = [:]
            mapped.reserveCapacity(properties.count)
            for key in properties.keys {
                let stops = resolvedStops(for: key)
                if !stops.isEmpty {
                    mapped[key] = stops
                }
            }
            resolvedProperties = mapped
        } else {
            resolvedProperties = properties
        }
        return CSSAnimationEffect(
            name: name,
            properties: resolvedProperties,
            duration: 1,
            delay: 0,
            timing: timing,
            iterations: iterations.isFinite && iterations > 0 ? iterations : 1,
            direction: direction,
            fill: .both,
            paused: false,
            composition: composition,
            timeline: timeline,
            range: range,
            viewKeyframeMapping: viewKeyframeMapping
        )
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

    /// Adding delay and duration can place the endpoint one Double above the
    /// equivalent elapsed time (e.g. 0.1s + 0.2s vs 0.3s).
    package static func hasEnded(elapsed: Double, end: Double) -> Bool {
        elapsed >= end || (elapsed > 0 && end.isFinite && elapsed.nextUp == end)
    }

    /// Web Animations 1 §4.7 timing evaluation. Elapsed time is in seconds, excluding pauses.
    package func timingSample(elapsed: Double) -> AnimationTimingSample {
        let activeDur = activeDuration
        let before = elapsed < delay
        let after = !before && Self.hasEnded(elapsed: elapsed, end: delay + activeDur)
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
        context: CSSInterpolationContext = .init(),
        preserveTransformList: Bool = false
    ) -> CSSPropertySample {
        let timingSample = self.timingSample(elapsed: elapsed)
        let canonical = canonicalCSSProperty(property)
        let stops = resolvedStops(for: canonical)
        guard !stops.isEmpty, timingSample.isFilling else {
            return CSSPropertySample(value: nil, needsFrame: timingSample.needsFrame)
        }
        let interval = resolveInterval(
            stops: stops,
            progress: timingSample.iterationProgress,
            before: timingSample.beforeFlag,
            underlying: underlying
        )
        let isFontSize = canonical == "font-size"
        let usesUnderlying =
            interval.usesUnderlying || interval.fromComposite != .replace
            || interval.toComposite != .replace
        let value: String
        if interval.fromComposite == interval.toComposite {
            let operation = interval.fromComposite
            let effect: String
            if operation != .replace || preserveTransformList, canonical == "transform",
                let preserved = TransformInterpolation.interpolateCSSText(
                    from: interval.from,
                    to: interval.to,
                    progress: interval.eased,
                    context: context
                )
            {
                effect = preserved
            } else {
                effect = CSSInterpolation.interpolate(
                    property: canonical,
                    from: isFontSize ? context.computedFontSize(interval.from) : interval.from,
                    to: isFontSize ? context.computedFontSize(interval.to) : interval.to,
                    progress: interval.eased,
                    context: context
                )
            }
            value =
                operation == .replace
                ? effect
                : CSSInterpolation.composite(
                    property: canonical,
                    underlying: underlying,
                    effect: effect,
                    operation: operation,
                    context: context
                )
        } else {
            // Web Animations 1 §5.3.4: when endpoints differ in composite mode,
            // composite each endpoint against the underlying value before interpolating.
            let fromRaw = isFontSize ? context.computedFontSize(interval.from) : interval.from
            let toRaw = isFontSize ? context.computedFontSize(interval.to) : interval.to
            let resolvedFrom =
                interval.fromComposite == .replace
                ? fromRaw
                : CSSInterpolation.composite(
                    property: canonical,
                    underlying: underlying,
                    effect: fromRaw,
                    operation: interval.fromComposite,
                    context: context
                )
            let resolvedTo =
                interval.toComposite == .replace
                ? toRaw
                : CSSInterpolation.composite(
                    property: canonical,
                    underlying: underlying,
                    effect: toRaw,
                    operation: interval.toComposite,
                    context: context
                )
            if preserveTransformList, canonical == "transform",
                let preserved = TransformInterpolation.interpolateCSSText(
                    from: resolvedFrom,
                    to: resolvedTo,
                    progress: interval.eased,
                    context: context
                )
            {
                value = preserved
            } else {
                value = CSSInterpolation.interpolate(
                    property: canonical,
                    from: resolvedFrom,
                    to: resolvedTo,
                    progress: interval.eased,
                    context: context
                )
            }
        }
        return CSSPropertySample(
            value: value,
            needsFrame: timingSample.needsFrame,
            usesUnderlying: usesUnderlying
        )
    }

    /// Fast numeric opacity path for composited rendering.
    package func sampleOpacity(elapsed: Double, underlying: Double) -> OpacitySample {
        let timingSample = self.timingSample(elapsed: elapsed)
        let stops = resolvedStops(for: "opacity")
        guard !stops.isEmpty, timingSample.isFilling else {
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
        let usesUnderlying =
            interval.usesUnderlying || interval.fromComposite != .replace
            || interval.toComposite != .replace
        let opacity: Double
        if interval.fromComposite == interval.toComposite {
            let effect = interpolateOpacity(from: from, to: to, progress: interval.eased)
            opacity = interval.fromComposite == .replace ? effect : underlying + effect
        } else {
            let resolvedFrom = interval.fromComposite == .replace ? from : underlying + from
            let resolvedTo = interval.toComposite == .replace ? to : underlying + to
            opacity =
                interval.eased == 1
                ? resolvedTo
                : resolvedFrom + (resolvedTo - resolvedFrom) * interval.eased
        }
        return OpacitySample(
            opacity: opacity,
            needsFrame: timingSample.needsFrame,
            usesUnderlying: usesUnderlying
        )
    }

    /// Fast typed transform matrix path for composited rendering without CSS string formatting.
    package func sampleTransform(
        elapsed: Double,
        underlying: String,
        context: CSSInterpolationContext = .init()
    ) -> (result: TransformInterpolation.Result?, text: String?, needsFrame: Bool, usesUnderlying: Bool) {
        let timingSample = self.timingSample(elapsed: elapsed)
        let stops = resolvedStops(for: "transform")
        guard !stops.isEmpty, timingSample.isFilling else {
            return (nil, nil, timingSample.needsFrame, false)
        }
        let interval = resolveInterval(
            stops: stops,
            progress: timingSample.iterationProgress,
            before: timingSample.beforeFlag,
            underlying: underlying
        )
        if interval.fromComposite == interval.toComposite {
            let operation = interval.fromComposite
            if operation == .replace {
                let result = TransformInterpolation.interpolate(
                    from: interval.from,
                    to: interval.to,
                    progress: interval.eased,
                    context: context
                )
                let text =
                    TransformInterpolation.interpolateCSSText(
                        from: interval.from,
                        to: interval.to,
                        progress: interval.eased,
                        context: context
                    ) ?? result?.cssText ?? "none"
                return (result, text, timingSample.needsFrame, interval.usesUnderlying)
            }
            let effectText =
                TransformInterpolation.interpolateCSSText(
                    from: interval.from,
                    to: interval.to,
                    progress: interval.eased,
                    context: context
                ) ?? "none"
            let composedText =
                TransformInterpolation.compositeCSSText(
                    underlying: underlying,
                    effect: effectText,
                    operation: operation,
                    context: context
                ) ?? effectText
            let result = TransformInterpolation.composite(
                underlying: underlying,
                effect: effectText,
                operation: operation,
                context: context
            )
            return (result, composedText, timingSample.needsFrame, true)
        }
        let resolvedFrom =
            interval.fromComposite == .replace
            ? interval.from
            : (TransformInterpolation.compositeCSSText(
                underlying: underlying,
                effect: interval.from,
                operation: interval.fromComposite,
                context: context
            ) ?? interval.from)
        let resolvedTo =
            interval.toComposite == .replace
            ? interval.to
            : (TransformInterpolation.compositeCSSText(
                underlying: underlying,
                effect: interval.to,
                operation: interval.toComposite,
                context: context
            ) ?? interval.to)
        let result = TransformInterpolation.interpolate(
            from: resolvedFrom,
            to: resolvedTo,
            progress: interval.eased,
            context: context
        )
        let text =
            TransformInterpolation.interpolateCSSText(
                from: resolvedFrom,
                to: resolvedTo,
                progress: interval.eased,
                context: context
            ) ?? result?.cssText ?? "none"
        return (result, text, timingSample.needsFrame, true)
    }

    private func resolveInterval(
        stops: [CSSKeyframeStop],
        progress: Double,
        before: Bool,
        underlying: String
    ) -> (
        from: String,
        to: String,
        fromComposite: AnimationComposition,
        toComposite: AnimationComposition,
        eased: Double,
        usesUnderlying: Bool
    ) {
        if progress >= 1, !before, let last = stops.last, last.offset == 1,
            stops.count >= 2, stops[stops.count - 2].offset == 1
        {
            let composite = last.composite ?? composition
            return (last.value, last.value, composite, composite, 1, false)
        }
        let next = timingIntervalEnd(stops) { $0.offset > progress || $0.offset == 1 }
        let from = next == 0 ? CSSKeyframeStop(offset: 0, value: underlying) : stops[next - 1]
        let to = next == stops.count ? CSSKeyframeStop(offset: 1, value: underlying) : stops[next]
        // Implicit endpoints synthesized from the underlying value already equal it,
        // so they must use `replace` rather than compositing underlying onto itself.
        let fromComposite = next == 0 ? .replace : (from.composite ?? composition)
        let toComposite = next == stops.count ? .replace : (to.composite ?? composition)
        let span = to.offset - from.offset
        let distance = span > 0 ? (progress - from.offset) / span : 1
        let eased = (from.timing ?? timing).value(at: distance, before: before)
        let implicitStart = next == 0 && eased != 1
        let implicitEnd = next == stops.count && eased != 0
        return (from.value, to.value, fromComposite, toComposite, eased, implicitStart || implicitEnd)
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
        if CSSAnimationEffect.hasEnded(elapsed: elapsed, end: releaseTime) { return .after }
        return .active
    }

    package func progress(elapsed: Double) -> Double? {
        if elapsed < delay { return 0 }
        if CSSAnimationEffect.hasEnded(elapsed: elapsed, end: releaseTime) { return nil }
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
