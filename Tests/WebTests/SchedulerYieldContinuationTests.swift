import Foundation
import Networking
import Testing

@testable import Web

@Suite("Prioritized Task Scheduling scheduler.yield() continuations", .serialized)
struct SchedulerYieldContinuationTests {
    private static let origin = URL(string: "https://example.org/")!

    private static func drainImmediate(on page: Page, session: BrowserSession) async throws {
        while try await page.runDueTask(session: session) != nil {}
    }

    @Test(
        "continuations at priority P run ahead of normal postTask tasks at P, behind higher priorities, and FIFO among continuations"
    )
    func continuationPriorityOrdering() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  // Queue normal tasks at all 3 priorities before any yield() continuations.
                  scheduler.postTask(() => log.push("bg-normal"), { priority: "background" });
                  scheduler.postTask(() => log.push("uv-normal-1"), { priority: "user-visible" });
                  scheduler.postTask(() => log.push("uv-normal-2"), { priority: "user-visible" });
                  scheduler.postTask(() => log.push("ub-normal"), { priority: "user-blocking" });

                  // Two top-level user-visible continuations should run FIFO, ahead of uv-normal-*,
                  // but behind ub-normal.
                  scheduler.yield().then(() => log.push("uv-cont-1"));
                  scheduler.yield().then(() => log.push("uv-cont-2"));

                  // Inside a background task, yield() continuation runs ahead of bg-normal-after,
                  // but behind user-visible tasks.
                  scheduler.postTask(async () => {
                    log.push("bg-start");
                    scheduler.postTask(() => {
                      log.push("bg-normal-after");
                      document.title = log.join(",");
                    }, { priority: "background" });
                    await scheduler.yield();
                    log.push("bg-cont");
                  }, { priority: "background" });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(
            page.title
                == "ub-normal,uv-cont-1,uv-cont-2,uv-normal-1,uv-normal-2,bg-normal,bg-start,bg-cont,bg-normal-after"
        )
    }

    @Test(
        "chained await scheduler.yield() preserves AbortSignal and TaskSignal inheritance and rejects on pre-abort or mid-yield abort"
    )
    func chainedYieldSignalInheritanceAndAbort() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];

                  // 1. Pre-aborted signal inside postTask rejects yield() immediately with signal.reason
                  const preCtrl = new AbortController();
                  const preReason = { why: "pre-aborted" };
                  const pPre = scheduler.postTask(async () => {
                    preCtrl.abort(preReason);
                    try {
                      await scheduler.yield();
                      log.push("pre-unexpected");
                    } catch (e) {
                      log.push("pre:" + (e === preReason));
                    }
                  }, { signal: preCtrl.signal });

                  // 2. Chained yields inherit abortSignal across multiple awaits; mid-yield abort on 2nd yield rejects
                  const chainCtrl = new AbortController();
                  const chainReason = { why: "mid-chain" };
                  const pChain = scheduler.postTask(async () => {
                    log.push("chain-1");
                    await scheduler.yield();
                    log.push("chain-2");
                    const secondYield = scheduler.yield();
                    chainCtrl.abort(chainReason);
                    try {
                      await secondYield;
                      log.push("chain-unexpected");
                    } catch (e) {
                      log.push("chain-abort:" + (e === chainReason));
                    }
                  }, { signal: chainCtrl.signal });

                  // 3. Chained yields across an extra microtask hop inherit priority (background)
                  const pMicro = scheduler.postTask(async () => {
                    log.push("bg-step-1");
                    await scheduler.yield();
                    await Promise.resolve();
                    log.push("bg-step-2");
                    scheduler.postTask(() => log.push("uv-interrupt"), { priority: "user-visible" });
                    await scheduler.yield();
                    log.push("bg-step-3");
                  }, { priority: "background" });

                  Promise.all([pPre, pChain, pMicro]).then(() => {
                    document.title = log.join(",");
                  });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(
            page.title
                == "pre:true,chain-1,chain-2,chain-abort:true,bg-step-1,bg-step-2,uv-interrupt,bg-step-3"
        )
    }

    @Test(
        "queued yield() continuations reprioritize dynamically on TaskController.setPriority() and across TaskSignal.any()"
    )
    func dynamicContinuationReprioritization() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const ctrl = new TaskController({ priority: "background" });
                  const derived = TaskSignal.any([], { priority: ctrl.signal });

                  // Start a task with dynamic TaskSignal; first yield queues at background,
                  // then another task promotes ctrl to user-blocking before the continuation runs.
                  const pDynamic = scheduler.postTask(async () => {
                    log.push("dyn-start");
                    await scheduler.yield();
                    log.push("dyn-after-1");
                    // Second yield inherits the dynamically updated priority (user-blocking)
                    scheduler.postTask(() => log.push("uv-between"), { priority: "user-visible" });
                    await scheduler.yield();
                    log.push("dyn-after-2");
                  }, { signal: derived });

                  // Run the dynamic task first by temporarily starting at user-blocking, then demote before yield
                  ctrl.setPriority("user-blocking");

                  const pDriver = scheduler.postTask(() => {
                    log.push("driver-promote");
                    ctrl.setPriority("user-blocking");
                  }, { priority: "user-visible" });

                  // Demote to background right after dyn-start queues its first yield
                  const pDemote = scheduler.postTask(() => {
                    log.push("uv-normal");
                  }, { priority: "user-visible" });

                  // Also verify a fixed-priority task with a TaskSignal does NOT dynamically reprioritize its yield
                  const fixedCtrl = new TaskController({ priority: "background" });
                  const pFixed = scheduler.postTask(async () => {
                    log.push("fixed-start");
                    const y = scheduler.yield();
                    fixedCtrl.setPriority("user-blocking");
                    await y;
                    log.push("fixed-after");
                  }, { signal: fixedCtrl.signal, priority: "background" });

                  Promise.all([pDynamic, pDriver, pDemote, pFixed]).then(() => {
                    document.title = log.join(",");
                  });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(
            page.title
                == "dyn-start,dyn-after-1,dyn-after-2,driver-promote,uv-normal,uv-between,fixed-start,fixed-after"
        )
    }

    @Test(
        "promoting a queued background continuation via TaskController.setPriority() moves it ahead of user-visible tasks"
    )
    func queuedBackgroundContinuationPromotedToUserBlocking() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const ctrl = new TaskController({ priority: "user-blocking" });

                  const pTask = scheduler.postTask(async () => {
                    log.push("start");
                    // Demote before yielding so continuation queues at background
                    ctrl.setPriority("background");
                    await scheduler.yield();
                    log.push("resumed");
                  }, { signal: ctrl.signal });

                  // User-visible task 1 promotes the queued background continuation to user-blocking
                  scheduler.postTask(() => {
                    log.push("uv1-promote");
                    ctrl.setPriority("user-blocking");
                  }, { priority: "user-visible" });

                  // User-visible task 2 must run AFTER the newly-promoted user-blocking continuation
                  scheduler.postTask(() => {
                    log.push("uv2");
                  }, { priority: "user-visible" });

                  scheduler.postTask(() => {
                    document.title = log.join(",");
                  }, { priority: "background" });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(page.title == "start,uv1-promote,resumed,uv2")
    }

    @Test("context does not leak from postTask into subsequent timer tasks")
    func contextDoesNotLeakToTimers() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const ctrl = new AbortController();
                  scheduler.postTask(() => {
                    log.push("ub-task");
                    ctrl.abort("done");
                  }, { priority: "user-blocking", signal: ctrl.signal });

                  setTimeout(async () => {
                    // Must NOT inherit user-blocking or ctrl.signal from previous postTask!
                    scheduler.postTask(() => log.push("ub-from-timer"), { priority: "user-blocking" });
                    await scheduler.yield();
                    log.push("timer-yield-ok");
                    document.title = log.join(",");
                  }, 0);
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(page.title == "ub-task,ub-from-timer,timer-yield-ok")
    }
}
