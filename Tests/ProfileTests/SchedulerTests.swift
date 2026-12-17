import Foundation
import Testing

@testable import Profile

@Suite struct SchedulerTests {
    @Test func theManualSchedulerRunsUncancelledWorkInOrder() {
        let scheduler = ManualWriteScheduler()
        let recorder = Recorder()
        _ = scheduler.schedule { recorder.record("first") }
        let cancelled = scheduler.schedule { recorder.record("cancelled") }
        _ = scheduler.schedule { recorder.record("last") }
        cancelled.cancel()
        #expect(scheduler.pendingCount == 2)
        #expect(scheduler.runPending() == 2)
        #expect(recorder.entries == ["first", "last"])
        #expect(scheduler.runPending() == 0)
    }

    @Test func takenWorkIgnoresALaterCancel() {
        let scheduler = ManualWriteScheduler()
        let recorder = Recorder()
        let token = scheduler.schedule { recorder.record("late") }
        let taken = scheduler.takePending()
        token.cancel()
        for work in taken {
            work()
        }
        #expect(recorder.entries == ["late"])
        #expect(scheduler.pendingCount == 0)
    }

    @Test func theDelayedSchedulerSkipsCancelledWork() async {
        let queue = DispatchQueue(label: "ProfileTests.delayed")
        queue.suspend()
        let scheduler = DelayedWriteScheduler(milliseconds: 0, queue: queue)
        let recorder = Recorder()
        scheduler.schedule { recorder.record("cancelled") }.cancel()
        await withCheckedContinuation { continuation in
            _ = scheduler.schedule {
                recorder.record("kept")
                continuation.resume()
            }
            queue.resume()
        }
        #expect(recorder.entries == ["kept"])
    }
}
