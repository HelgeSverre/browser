import JavaScript
import Testing

@testable import Web

@Suite("Script timers")
struct ScriptTimersTests {
    private final class ManualClock: @unchecked Sendable {
        var current = ContinuousClock.now
    }

    @Test("Intervals advance from their scheduled deadline and discard stale deadlines")
    func intervalDeadlinesFollowTheirPriorSchedule() throws {
        let clock = ManualClock()
        let context = JSContext()
        let timers = ScriptTimers(now: { clock.current })
        defer { context.invalidate() }
        timers.install(in: context)
        context.setHostFunction("work") { _ in
            clock.current += .milliseconds(12)
            return .undefined
        }
        try context.evaluate("let count = 0; const intervalID = setInterval(() => { count++; work(); }, 16)")

        clock.current += .milliseconds(16)
        try timers.runNext(in: context)
        #expect(try context.evaluate("count").description == "1")
        #expect(timers.nextDeadline == clock.current + .milliseconds(4))

        clock.current += .milliseconds(4)
        try timers.runNext(in: context)
        #expect(try context.evaluate("count").description == "2")
        #expect(timers.nextDeadline == clock.current + .milliseconds(4))
        try context.evaluate("clearInterval(intervalID)")

        context.setHostFunction("overrun") { _ in
            clock.current += .milliseconds(35)
            return .undefined
        }
        try context.evaluate("const overrunID = setInterval(overrun, 10)")
        clock.current += .milliseconds(10)
        try timers.runNext(in: context)
        #expect(timers.nextDeadline == clock.current)
        try context.evaluate("clearInterval(overrunID)")

        try context.evaluate("const zeroID = setInterval(() => {}, 0)")
        for _ in 0..<5 {
            try timers.runNext(in: context)
            #expect(timers.nextDeadline == clock.current)
        }
        try timers.runNext(in: context)
        #expect(timers.nextDeadline == clock.current + .milliseconds(4))
        try context.evaluate("clearInterval(zeroID)")
    }
}
