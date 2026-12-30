import Testing

@testable import CSS

@Suite("CSS opacity timing")
struct OpacityTimingTests {
    private let ramp = [
        CSSKeyframeStop(offset: 0, value: "0"),
        CSSKeyframeStop(offset: 1, value: "1"),
    ]

    @Test func keyframesEaseEachIntervalFromItsStartingKeyframe() throws {
        let animation = CSSAnimationEffect(
            name: "pulse",
            properties: ["opacity": [.init(offset: 0.25, value: "1", timing: .linear)]],
            duration: 4
        )
        // The first interval uses ease. Its cubic has x(0.5) = 0.3125 and y(0.5) = 0.5375.
        let eased = try #require(animation.sampleOpacity(elapsed: 0.3125, underlying: 0).opacity)
        #expect(abs(eased - 0.5375) < 1e-12)
        #expect(animation.sampleOpacity(elapsed: 2.5, underlying: 0.5).opacity == 0.75)
        #expect(animation.sampleOpacity(elapsed: 2.5, underlying: 0).opacity == 0.5)
    }

    @Test func delaysAndAlternatingIterationsRespectFillAndPause() {
        var animation = CSSAnimationEffect(
            name: "ramp",
            properties: ["opacity": ramp],
            duration: 2,
            delay: 1,
            timing: .linear,
            iterations: 2.25,
            direction: .alternateReverse
        )
        let waiting = animation.sampleOpacity(elapsed: 0, underlying: 0.5)
        #expect(waiting.opacity == nil && waiting.needsFrame)
        #expect(animation.sampleOpacity(elapsed: 1.5, underlying: 0.5).opacity == 0.75)
        #expect(animation.sampleOpacity(elapsed: 3, underlying: 0.5).opacity == 0)
        #expect(animation.sampleOpacity(elapsed: 5.5, underlying: 0.5).opacity == nil)
        animation.fill = .both
        #expect(animation.sampleOpacity(elapsed: 0, underlying: 0.5).opacity == 1)
        let final = animation.sampleOpacity(elapsed: 5.5, underlying: 0.5)
        #expect(final.opacity == 0.75 && !final.needsFrame)
        animation.iterations = .infinity
        animation.delay = -2.5
        animation.paused = true
        let paused = animation.sampleOpacity(elapsed: 0, underlying: 0.5)
        #expect(paused.opacity == 0.25 && !paused.needsFrame)
    }

    @Test func zeroDurationFillsLastIterationUnlessNoIterationsRan() {
        var animation = CSSAnimationEffect(
            name: "ramp",
            properties: ["opacity": ramp],
            duration: 0,
            iterations: 2,
            direction: .alternateReverse,
            fill: .forwards
        )
        let final = animation.sampleOpacity(elapsed: 0, underlying: 0.5)
        #expect(final.opacity == 1 && !final.needsFrame)
        animation.iterations = 0
        animation.direction = .normal
        #expect(animation.sampleOpacity(elapsed: 0, underlying: 0.5).opacity == 0)
    }

    @Test func decimalTimesResolveIterationAndCompletionBoundaries() throws {
        let animation = CSSAnimationEffect(
            name: "ramp",
            properties: ["opacity": ramp],
            duration: 0.1,
            timing: .linear,
            iterations: 6
        )
        #expect(animation.sampleOpacity(elapsed: 0.3, underlying: 0.5).opacity == 0)
        #expect(!animation.sampleOpacity(elapsed: 0.6, underlying: 0.5).needsFrame)
        let transition = CSSTransition(property: "opacity", duration: 0.2, delay: 0.1)
        let running = try #require(transition.start(from: "1", to: "0"))
        #expect(!running.sample(elapsed: 0.3).needsFrame)
    }

    @Test func stepsSelectTheCorrectSideOfDiscontinuities() throws {
        let timing = try #require(TimingFunction.parse("steps(4, jump-both)"))
        var animation = CSSAnimationEffect(
            name: "ramp",
            properties: ["opacity": ramp],
            duration: 1,
            delay: 1,
            timing: timing,
            fill: .both
        )
        #expect(animation.sampleOpacity(elapsed: 0, underlying: 1).opacity == 0)
        #expect(animation.sampleOpacity(elapsed: 1, underlying: 1).opacity == 0.2)
        #expect(animation.sampleOpacity(elapsed: 1.25, underlying: 1).opacity == 0.4)
        animation.direction = .reverse
        #expect(animation.sampleOpacity(elapsed: 2, underlying: 1).opacity == 0)
        #expect(TimingFunction.parse("steps(3, jump-none)")?.value(at: 0.5) == 0.5)
        let steps = try #require(TimingFunction.parse("steps(4, end)"))
        #expect(steps.value(at: -0.25) == -0.25)
        #expect(steps.value(at: 1.25) == 1.25)
        #expect(TimingFunction.parse("steps(1, jump-none)") == nil)
        #expect(TimingFunction.parse("steps(2.0)") == nil)
    }

    @Test func linearStopsAreDistributedClampedAndExpanded() throws {
        let timing = try #require(TimingFunction.parse("linear(0, .25, 1 50% 75%, .5 60%, 1)"))
        #expect(timing.value(at: 0.25) == 0.25)
        #expect(timing.value(at: 0.625) == 1)
        #expect(timing.value(at: 0.75) == 0.5)
        #expect(timing.value(at: 0.875) == 0.75)
        #expect(TimingFunction.parse("linear(0, 1,)") == nil)
    }

    @Test func transitionsClampOvershootAndKeepOldValueDuringDelay() throws {
        #expect(TimingFunction.parse("cubic-bezier(0, 1, 2, 1)") == nil)
        let curve = try #require(TimingFunction.parse("cubic-bezier(0, 2, 1, 2)"))
        // An overshooting effect can feed out-of-range progress to its keyframe easing.
        let symmetric = try #require(TimingFunction.parse("cubic-bezier(.25,.5,.75,.5)"))
        #expect(symmetric.value(at: -0.25) == -0.5)
        #expect(symmetric.value(at: 1.25) == 1.5)
        let diagonal = try #require(TimingFunction.parse("cubic-bezier(0,0,1,1)"))
        #expect(diagonal.value(at: -0.25) == -0.25)
        #expect(diagonal.value(at: 1.25) == 1.25)
        let transition = CSSTransition(property: "opacity", duration: 1, delay: 1, timing: curve)
        let active = try #require(transition.start(from: "0.25", to: "1"))
        #expect(active.sample(elapsed: 0).value.flatMap(normalizedComponent) == 0.25)
        #expect(active.sample(elapsed: 1.5).value.flatMap(normalizedComponent) == 1)
        let end = active.sample(elapsed: 2)
        #expect(end.value == nil && !end.needsFrame)
        #expect(CSSTransition(property: "opacity", duration: 1, delay: -1).start(from: "0", to: "1") == nil)
        let delayed = try #require(
            CSSTransition(property: "opacity", duration: 0, delay: 1).start(from: "0", to: "1")
        )
        #expect(delayed.sample(elapsed: 0.5).value.flatMap(normalizedComponent) == 0)
        #expect(delayed.sample(elapsed: 1).value == nil)
    }

    @Test func interruptionAndRepeatedReversalsUseTheEasedDistance() throws {
        let original = try #require(
            CSSTransition(property: "opacity", duration: 4).start(from: "0", to: "1")
        )
        let linear = CSSTransition(property: "opacity", duration: 4, timing: .linear)
        let interrupted = try #require(original.retarget(to: "0.5", elapsed: 1.25, transition: linear))
        let halfway = try #require(interrupted.sample(elapsed: 2).value.flatMap(normalizedComponent))
        #expect(abs(halfway - 0.51875) < 1e-12)
        let reverse = try #require(original.retarget(to: "0", elapsed: 1.25, transition: linear))
        // Eased progress is 0.5375, so the reversal takes 2.15 seconds.
        let returning = try #require(reverse.sample(elapsed: 1).value.flatMap(normalizedComponent))
        #expect(abs(returning - 0.2875) < 1e-12)
        let again = try #require(reverse.retarget(to: "1", elapsed: 1, transition: linear))
        let forward = try #require(again.sample(elapsed: 1).value.flatMap(normalizedComponent))
        #expect(abs(forward - 0.5375) < 1e-12)
        let early = CSSTransition(property: "opacity", duration: 4, delay: -2, timing: .linear)
        let advanced = try #require(original.retarget(to: "0", elapsed: 1.25, transition: early))
        let current = try #require(advanced.sample(elapsed: 0).value.flatMap(normalizedComponent))
        #expect(abs(current - 0.26875) < 1e-12)
    }

    @Test func perKeyframeCompositeOverridesEffectCompositeAndInterpolatesEndpoints() throws {
        // Effect-level `add` inherited by `auto` (nil) stops.
        let inherited = CSSAnimationEffect(
            name: "inherit",
            properties: [
                "width": [
                    CSSKeyframeStop(offset: 0, value: "10px"),
                    CSSKeyframeStop(offset: 1, value: "30px"),
                ]
            ],
            duration: 1,
            timing: .linear,
            composition: .add
        )
        #expect(inherited.sampleProperty("width", elapsed: 0.5, underlying: "20px").value == "40px")

        // Mixed per-keyframe ops: stop 0 is `replace` (10px), stop 1 is `add` (30px + 20px = 50px).
        let mixedWidth = CSSAnimationEffect(
            name: "mixed-width",
            properties: [
                "width": [
                    CSSKeyframeStop(offset: 0, value: "10px", composite: .replace),
                    CSSKeyframeStop(offset: 1, value: "30px", composite: .add),
                ]
            ],
            duration: 1,
            timing: .linear,
            composition: .replace
        )
        #expect(mixedWidth.sampleProperty("width", elapsed: 0.5, underlying: "20px").value == "30px")

        // Mixed opacity endpoints: stop 0 is `add` (0.3 + 0.2 = 0.5), stop 1 is `replace` (0.6).
        let mixedOpacity = CSSAnimationEffect(
            name: "mixed-opacity",
            properties: [
                "opacity": [
                    CSSKeyframeStop(offset: 0, value: "0.2", composite: .add),
                    CSSKeyframeStop(offset: 1, value: "0.6", composite: .replace),
                ]
            ],
            duration: 1,
            timing: .linear,
            composition: .replace
        )
        let sampledOpacity = try #require(mixedOpacity.sampleOpacity(elapsed: 0.5, underlying: 0.3).opacity)
        #expect(abs(sampledOpacity - 0.55) < 1e-12)
        #expect(mixedOpacity.sampleOpacity(elapsed: 0.5, underlying: 0.3).usesUnderlying)

        // Implicit endpoint synthesized from underlying uses `replace` even when effect is `add`.
        let implicitStart = CSSAnimationEffect(
            name: "implicit",
            properties: ["opacity": [CSSKeyframeStop(offset: 1, value: "0.4")]],
            duration: 1,
            timing: .linear,
            composition: .add
        )
        // Start = underlying (0.2), end = underlying + 0.4 = 0.6 -> midpoint = 0.4.
        let implicitMid = try #require(implicitStart.sampleOpacity(elapsed: 0.5, underlying: 0.2).opacity)
        #expect(abs(implicitMid - 0.4) < 1e-12)

        // Mixed transform endpoints: stop 0 is `replace` (0px), stop 1 is `add` (20px + 40px = 60px).
        let mixedTransform = CSSAnimationEffect(
            name: "mixed-transform",
            properties: [
                "transform": [
                    CSSKeyframeStop(offset: 0, value: "translateX(0px)", composite: .replace),
                    CSSKeyframeStop(offset: 1, value: "translateX(40px)", composite: .add),
                ]
            ],
            duration: 1,
            timing: .linear,
            composition: .replace
        )
        let transformSample = mixedTransform.sampleTransform(elapsed: 0.5, underlying: "translateX(20px)")
        let matrix = try #require(transformSample.result?.matrix)
        #expect(abs(matrix[3][0] - 30) < 1e-6)
        #expect(transformSample.usesUnderlying)
    }
}
