import Testing

@testable import CSS

@Suite("CSS opacity timing")
struct OpacityTimingTests {
    private let ramp = [
        OpacityKeyframe(offset: 0, opacity: 0),
        OpacityKeyframe(offset: 1, opacity: 1),
    ]

    @Test func keyframesEaseEachIntervalFromItsStartingKeyframe() throws {
        let animation = OpacityAnimation(
            name: "pulse",
            keyframes: [.init(offset: 0.25, opacity: 1, timing: .linear)],
            duration: 4
        )
        // The first interval uses ease. Its cubic has x(0.5) = 0.3125 and y(0.5) = 0.5375.
        let eased = try #require(animation.sample(elapsed: 0.3125, underlying: 0).opacity)
        #expect(abs(eased - 0.5375) < 1e-12)
        #expect(animation.sample(elapsed: 2.5, underlying: 0.5).opacity == 0.75)
        #expect(animation.sample(elapsed: 2.5, underlying: 0).opacity == 0.5)
    }

    @Test func delaysAndAlternatingIterationsRespectFillAndPause() {
        var animation = OpacityAnimation(
            name: "ramp",
            keyframes: ramp,
            duration: 2,
            delay: 1,
            timing: .linear,
            iterations: 2.25,
            direction: .alternateReverse
        )
        let waiting = animation.sample(elapsed: 0, underlying: 0.5)
        #expect(waiting.opacity == nil && waiting.needsFrame)
        #expect(animation.sample(elapsed: 1.5, underlying: 0.5).opacity == 0.75)
        #expect(animation.sample(elapsed: 3, underlying: 0.5).opacity == 0)
        #expect(animation.sample(elapsed: 5.5, underlying: 0.5).opacity == nil)
        animation.fill = .both
        #expect(animation.sample(elapsed: 0, underlying: 0.5).opacity == 1)
        let final = animation.sample(elapsed: 5.5, underlying: 0.5)
        #expect(final.opacity == 0.75 && !final.needsFrame)
        animation.iterations = .infinity
        animation.delay = -2.5
        animation.paused = true
        let paused = animation.sample(elapsed: 0, underlying: 0.5)
        #expect(paused.opacity == 0.25 && !paused.needsFrame)
    }

    @Test func zeroDurationFillsLastIterationUnlessNoIterationsRan() {
        var animation = OpacityAnimation(
            name: "ramp",
            keyframes: ramp,
            duration: 0,
            iterations: 2,
            direction: .alternateReverse,
            fill: .forwards
        )
        let final = animation.sample(elapsed: 0, underlying: 0.5)
        #expect(final.opacity == 1 && !final.needsFrame)
        animation.iterations = 0
        animation.direction = .normal
        #expect(animation.sample(elapsed: 0, underlying: 0.5).opacity == 0)
    }

    @Test func decimalTimesResolveIterationAndCompletionBoundaries() throws {
        let animation = OpacityAnimation(
            name: "ramp",
            keyframes: ramp,
            duration: 0.1,
            timing: .linear,
            iterations: 6
        )
        #expect(animation.sample(elapsed: 0.3, underlying: 0.5).opacity == 0)
        #expect(!animation.sample(elapsed: 0.6, underlying: 0.5).needsFrame)
        let transition = OpacityTransition(duration: 0.2, delay: 0.1)
        let running = try #require(transition.start(from: 1, to: 0))
        #expect(!running.sample(elapsed: 0.3).needsFrame)
    }

    @Test func stepsSelectTheCorrectSideOfDiscontinuities() throws {
        let timing = try #require(TimingFunction.parse("steps(4, jump-both)"))
        var animation = OpacityAnimation(
            name: "ramp",
            keyframes: ramp,
            duration: 1,
            delay: 1,
            timing: timing,
            fill: .both
        )
        #expect(animation.sample(elapsed: 0, underlying: 1).opacity == 0)
        #expect(animation.sample(elapsed: 1, underlying: 1).opacity == 0.2)
        #expect(animation.sample(elapsed: 1.25, underlying: 1).opacity == 0.4)
        animation.direction = .reverse
        #expect(animation.sample(elapsed: 2, underlying: 1).opacity == 0)
        #expect(TimingFunction.parse("steps(3, jump-none)")?.value(at: 0.5) == 0.5)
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
        let transition = OpacityTransition(duration: 1, delay: 1, timing: curve)
        let active = try #require(transition.start(from: 0.25, to: 1))
        #expect(active.sample(elapsed: 0).opacity == 0.25)
        #expect(active.sample(elapsed: 1.5).opacity == 1)
        let end = active.sample(elapsed: 2)
        #expect(end.opacity == nil && !end.needsFrame)
        #expect(OpacityTransition(duration: 1, delay: -1).start(from: 0, to: 1) == nil)
        let delayed = try #require(OpacityTransition(duration: 0, delay: 1).start(from: 0, to: 1))
        #expect(delayed.sample(elapsed: 0.5).opacity == 0)
        #expect(delayed.sample(elapsed: 1).opacity == nil)
    }

    @Test func interruptionAndRepeatedReversalsUseTheEasedDistance() throws {
        let original = try #require(OpacityTransition(duration: 4).start(from: 0, to: 1))
        let linear = OpacityTransition(duration: 4, timing: .linear)
        let interrupted = try #require(original.retarget(to: 0.5, elapsed: 1.25, transition: linear))
        let halfway = try #require(interrupted.sample(elapsed: 2).opacity)
        #expect(abs(halfway - 0.51875) < 1e-12)
        let reverse = try #require(original.retarget(to: 0, elapsed: 1.25, transition: linear))
        // Eased progress is 0.5375, so the reversal takes 2.15 seconds.
        let returning = try #require(reverse.sample(elapsed: 1).opacity)
        #expect(abs(returning - 0.2875) < 1e-12)
        let again = try #require(reverse.retarget(to: 1, elapsed: 1, transition: linear))
        let forward = try #require(again.sample(elapsed: 1).opacity)
        #expect(abs(forward - 0.5375) < 1e-12)
        let early = OpacityTransition(duration: 4, delay: -2, timing: .linear)
        let advanced = try #require(original.retarget(to: 0, elapsed: 1.25, transition: early))
        let current = try #require(advanced.sample(elapsed: 0).opacity)
        #expect(abs(current - 0.26875) < 1e-12)
    }
}
