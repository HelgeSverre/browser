import Testing

@testable import Web

@Suite("Dedicated worker runtime")
struct DedicatedWorkerRuntimeTests {
    @Test func workerGlobalsAndMicrotasksStayIsolated() async {
        let first = DedicatedWorkerRuntime()
        let second = DedicatedWorkerRuntime()

        let initial = await first.run(
            "self.label = 'first'; Promise.resolve().then(() => self.label += '-job');"
        )
        guard case .value = initial else {
            Issue.record("expected the initial worker task to complete")
            return
        }
        #expect(await first.run("label") == .value("first-job"))
        #expect(await second.run("typeof label") == .value("undefined"))
    }

    @Test func loopingTaskStopsAtTheExecutionBudget() async {
        let worker = DedicatedWorkerRuntime(limits: .init(maximumSteps: 128))

        guard case .failure(.budgetExceeded) = await worker.run("while (true) {}") else {
            Issue.record("expected a bounded loop failure")
            return
        }
    }

    @Test func closeAndTerminateDiscardFutureWork() async {
        let worker = DedicatedWorkerRuntime()
        #expect(await worker.run("close(); self.state = 'finished'") == .value("finished"))
        #expect(await worker.run("state") == .terminated)

        worker.terminate()
        worker.terminate()
        #expect(await worker.run("1") == .terminated)
    }

    @Test func terminateDiscardsWorkQueuedBehindTheCurrentTask() async {
        let worker = DedicatedWorkerRuntime(limits: .init(maximumSteps: 1_000_000))
        let active = Task { await worker.run("while (true) {}") }
        for _ in 0..<100 where !worker.isExecuting { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(worker.isExecuting)

        let queued = Task { await worker.run("self.shouldNotRun = true") }
        for _ in 0..<100 where worker.pendingTaskCount == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(worker.pendingTaskCount == 1)
        worker.terminate()

        guard case .failure(.budgetExceeded) = await active.value else {
            Issue.record("expected the active bounded loop to fail")
            return
        }
        #expect(await queued.value == .terminated)
    }
}
