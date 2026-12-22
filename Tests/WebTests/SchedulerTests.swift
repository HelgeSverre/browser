import Foundation
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Prioritized Task Scheduling API", .serialized)
struct SchedulerTests {
    private static let origin = URL(string: "https://example.org/")!

    private static func drainImmediate(on page: Page, session: BrowserSession) async throws {
        while try await page.runDueTask(session: session) != nil {}
    }

    private static func drainUntilTitleChanges(
        on page: Page,
        session: BrowserSession
    ) async throws {
        try await waitForResult(on: page, session: session) { $0.title != origin.absoluteString }
    }

    @Test func windowAndWorkerExposeInterfacesAndPrototypeChains() async throws {
        let probe = """
            (() => {
              function errName(fn) {
                try { fn(); return "ok"; } catch (e) { return e.name; }
              }
              const tc = new TaskController();
              const ac = new AbortController();
              const ev = new TaskPriorityChangeEvent("prioritychange", { previousPriority: "background" });
              return [
                typeof scheduler,
                scheduler === self.scheduler,
                Object.prototype.toString.call(scheduler),
                Object.prototype.toString.call(tc),
                Object.prototype.toString.call(tc.signal),
                Object.prototype.toString.call(ev),
                tc instanceof TaskController,
                tc instanceof AbortController,
                Object.getPrototypeOf(TaskController) === AbortController,
                Object.getPrototypeOf(TaskController.prototype) === AbortController.prototype,
                tc.signal instanceof TaskSignal,
                tc.signal instanceof AbortSignal,
                tc.signal instanceof EventTarget,
                Object.getPrototypeOf(TaskSignal) === AbortSignal,
                Object.getPrototypeOf(TaskSignal.prototype) === AbortSignal.prototype,
                ev instanceof TaskPriorityChangeEvent,
                ev instanceof Event,
                Object.getPrototypeOf(TaskPriorityChangeEvent) === Event,
                Object.getPrototypeOf(TaskPriorityChangeEvent.prototype) === Event.prototype,
                TaskPriorityChangeEvent.length,
                TaskSignal.any.length,
                TaskController.prototype.setPriority.length,
                Scheduler.prototype.postTask.length,
                Scheduler.prototype.yield.length,
                tc.signal.priority,
                errName(() => new Scheduler()),
                errName(() => new TaskSignal()),
                errName(() => TaskController()),
                errName(() => TaskPriorityChangeEvent("x", { previousPriority: "background" })),
                errName(() => TaskController.prototype.setPriority.call(ac, "background")),
                errName(() => TaskController.prototype.setPriority.call({}, "background")),
                errName(() => Object.getOwnPropertyDescriptor(TaskSignal.prototype, "priority").get.call(ac.signal)),
                errName(() => Object.getOwnPropertyDescriptor(TaskSignal.prototype, "onprioritychange").get.call(ac.signal)),
                errName(() => Object.getOwnPropertyDescriptor(TaskSignal.prototype, "onprioritychange").set.call(ac.signal, null)),
                errName(() => Object.getOwnPropertyDescriptor(TaskPriorityChangeEvent.prototype, "previousPriority").get.call(new Event("x"))),
                errName(() => new TaskPriorityChangeEvent("x")),
                errName(() => new TaskPriorityChangeEvent("x", null)),
                errName(() => new TaskPriorityChangeEvent("x", {})),
                errName(() => new TaskPriorityChangeEvent("x", { previousPriority: "invalid" })),
                errName(() => new TaskController("background")),
                errName(() => new TaskController({ priority: "invalid" }))
              ].join("|");
            })()
            """
        let expected = [
            "object", "true", "[object Scheduler]", "[object TaskController]",
            "[object TaskSignal]", "[object TaskPriorityChangeEvent]",
            "true", "true", "true", "true",
            "true", "true", "true", "true", "true",
            "true", "true", "true", "true",
            "2", "1", "1", "1", "0",
            "user-visible",
            "TypeError", "TypeError", "TypeError", "TypeError",
            "TypeError", "TypeError",
            "TypeError", "TypeError", "TypeError",
            "TypeError",
            "TypeError", "TypeError", "TypeError", "TypeError",
            "TypeError", "TypeError",
        ].joined(separator: "|")

        let page = Page(html: "<script>document.title = \(probe);</script>", url: Self.origin)
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == expected)

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let workerResult = await worker.run(probe)
        #expect(workerResult == .value(expected))
    }

    @Test func postTaskRunsInPriorityOrderAndFIFOWithinSamePriority() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  scheduler.postTask(() => log.push("bg1"), { priority: "background" });
                  scheduler.postTask(() => log.push("uv1"));
                  scheduler.postTask(() => log.push("bg2"), { priority: "background" });
                  scheduler.postTask(() => log.push("ub1"), { priority: "user-blocking" });
                  scheduler.postTask(() => log.push("uv2"), { priority: "user-visible" });
                  scheduler.postTask(() => log.push("ub2"), { priority: "user-blocking" });
                  scheduler.postTask(() => { document.title = log.join(","); }, { priority: "background" });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await Self.drainImmediate(on: page, session: session)
        #expect(page.title == "ub1,ub2,uv1,uv2,bg1,bg2")
    }

    @Test func setPriorityReprioritizesQueuedTasksAndDispatchesEvent() async throws {
        let page = Page(
            html: """
                <script>
                  const log = [];
                  const events = [];
                  const c = new TaskController({ priority: "background" });
                  c.signal.addEventListener("prioritychange", (e) => {
                    events.push([
                      e instanceof TaskPriorityChangeEvent,
                      e instanceof Event,
                      e.type,
                      e.previousPriority,
                      c.signal.priority,
                      e.bubbles,
                      e.cancelable,
                      e.isTrusted
                    ].join(":"));
                  });
                  c.signal.onprioritychange = (e) => {
                    events.push("on:" + e.previousPriority + "->" + c.signal.priority);
                  };

                  scheduler.postTask(() => log.push("ub-first"), { priority: "user-blocking" });
                  scheduler.postTask(() => log.push("promoted"), { signal: c.signal });
                  scheduler.postTask(() => log.push("uv"), { priority: "user-visible" });
                  // Explicit priority overrides dynamic signal priority.
                  scheduler.postTask(() => log.push("fixed-bg"), { signal: c.signal, priority: "background" });

                  // Same priority is a no-op (no event).
                  c.setPriority("background");
                  // Promote from background to user-blocking (appends after ub-first).
                  c.setPriority("user-blocking");

                  // Recursive setPriority throws NotAllowedError.
                  let recursiveError = "none";
                  const c2 = new TaskController({ priority: "user-blocking" });
                  c2.signal.addEventListener("prioritychange", () => {
                    try { c2.setPriority("background"); } catch (e) { recursiveError = e.name; }
                  });
                  c2.setPriority("user-visible");

                  let invalidError = "none";
                  try { c2.setPriority("urgent"); } catch (e) { invalidError = e.name; }
                  let missingError = "none";
                  try { c2.setPriority(); } catch (e) { missingError = e.name; }

                  scheduler.postTask(() => {
                    document.title = [
                      log.join(","),
                      events.join(";"),
                      recursiveError,
                      invalidError,
                      missingError
                    ].join("|");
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
                == "ub-first,promoted,uv,fixed-bg|true:true:prioritychange:background:user-blocking:false:false:true;on:background->user-blocking|NotAllowedError|TypeError|TypeError"
        )
    }

    @Test func abortControllerAndTaskControllerAbortBeforeAndAfterQueueing() async throws {
        let page = Page(
            html: """
                <script>
                  const results = [];
                  const reasonObj = { code: 42 };
                  const pre = new TaskController();
                  pre.abort(reasonObj);

                  const preNull = new AbortController();
                  preNull.abort(null);

                  const queued = new TaskController();
                  const delayed = new AbortController();
                  const running = new TaskController();

                  let preCalled = false;
                  const p1 = scheduler.postTask(() => { preCalled = true; }, { signal: pre.signal })
                    .catch(e => results.push("pre:" + (e === reasonObj) + ":" + preCalled));

                  const p2 = scheduler.postTask(() => {}, { signal: preNull.signal })
                    .catch(e => results.push("null:" + (e === null)));

                  let queuedCalled = false;
                  const p3 = scheduler.postTask(() => { queuedCalled = true; }, { signal: queued.signal })
                    .catch(e => results.push("queued:" + e.name + ":" + queuedCalled));
                  queued.abort();

                  let delayedCalled = false;
                  const p4 = scheduler.postTask(() => { delayedCalled = true; }, { signal: delayed.signal, delay: 5000 })
                    .catch(e => results.push("delayed:" + e + ":" + delayedCalled));
                  delayed.abort("cancelled-delay");

                  const p5 = scheduler.postTask(() => {
                    running.abort("too-late");
                    return "finished";
                  }, { signal: running.signal }).then(v => results.push("running:" + v + ":" + running.signal.aborted));

                  Promise.all([p1, p2, p3, p4, p5]).then(() => {
                    document.title = results.sort().join("|");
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
                == "delayed:cancelled-delay:false|null:true|pre:true:false|queued:AbortError:false|running:finished:true"
        )
    }

    @Test func taskSignalAnyPropagatesPriorityAndAbortAndValidatesInputs() async throws {
        let page = Page(
            html: """
                <script>
                  function errName(fn) {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  }
                  const errs = [
                    errName(() => TaskSignal.any(123)),
                    errName(() => TaskSignal.any([{}])),
                    errName(() => TaskSignal.any([], { priority: new AbortController().signal })),
                    errName(() => TaskSignal.any([], { priority: "bogus" })),
                    errName(() => TaskSignal.any([], 42))
                  ];

                  const log = [];
                  const abortCtrl = new AbortController();
                  const prioCtrl = new TaskController({ priority: "background" });

                  // Default fixed priority when init omitted.
                  const defaultSig = TaskSignal.any([prioCtrl.signal]);
                  // Fixed priority derived from fixed TaskSignal.
                  const fixedSig = TaskSignal.any([], { priority: "user-blocking" });
                  const derivedFixed = TaskSignal.any([], { priority: fixedSig });
                  // Dynamic priority chained through an intermediate TaskSignal.
                  let mid = TaskSignal.any([abortCtrl.signal], { priority: prioCtrl.signal });
                  const leaf = TaskSignal.any([], { priority: mid });
                  mid = null;

                  leaf.addEventListener("prioritychange", (e) => {
                    log.push("leaf:" + e.previousPriority + "->" + leaf.priority);
                  });

                  // Dropped dependent with a listener still receives prioritychange.
                  (() => {
                    const ephemeral = TaskSignal.any([], { priority: prioCtrl.signal });
                    ephemeral.addEventListener("prioritychange", (e) => {
                      log.push("eph:" + e.previousPriority + "->" + ephemeral.priority);
                    });
                  })();

                  // Recursive setPriority from a dependent's listener throws NotAllowedError.
                  const recCtrl = new TaskController({ priority: "background" });
                  const recChild = TaskSignal.any([], { priority: recCtrl.signal });
                  let recErr = "none";
                  recChild.addEventListener("prioritychange", () => {
                    try { recCtrl.setPriority("user-visible"); } catch (e) { recErr = e.name; }
                  });
                  recCtrl.setPriority("user-blocking");

                  // Abort propagation works independently of priority propagation.
                  const abortedSource = AbortSignal.abort("boom");
                  const preAborted = TaskSignal.any([abortedSource], { priority: prioCtrl.signal });
                  preAborted.addEventListener("prioritychange", (e) => {
                    log.push("pre:" + e.previousPriority + "->" + preAborted.priority);
                  });

                  const order = [];
                  scheduler.postTask(() => order.push("leaf-task"), { signal: leaf });
                  scheduler.postTask(() => order.push("uv-task"), { priority: "user-visible" });
                  prioCtrl.setPriority("user-blocking");

                  abortCtrl.abort("stop");

                  scheduler.postTask(() => {
                    document.title = [
                      errs.join(","),
                      defaultSig.priority,
                      derivedFixed.priority,
                      preAborted.aborted + ":" + preAborted.reason,
                      abortCtrl.signal.aborted + ":" + leaf.aborted,
                      recErr,
                      log.join(","),
                      order.join(",")
                    ].join("|");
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
                == "TypeError,TypeError,TypeError,TypeError,TypeError|user-visible|user-blocking|true:boom|true:false|NotAllowedError|leaf:background->user-blocking,eph:background->user-blocking,pre:background->user-blocking|leaf-task,uv-task"
        )
    }

    @Test func delayValidationYieldAndCallbackOutcomes() async throws {
        let page = Page(
            html: """
                <script>
                  const errors = [];
                  const order = [];
                  const checks = [
                    scheduler.postTask(123).catch(e => errors.push("cb:" + e.name)),
                    scheduler.postTask(() => {}, 42).catch(e => errors.push("opt:" + e.name)),
                    scheduler.postTask(() => {}, { priority: "nope" }).catch(e => errors.push("prio:" + e.name)),
                    scheduler.postTask(() => {}, { signal: {} }).catch(e => errors.push("sig:" + e.name)),
                    scheduler.postTask(() => {}, { delay: -1 }).catch(e => errors.push("neg:" + e.name)),
                    scheduler.postTask(() => "trunc", { delay: -0.5 }).then(v => errors.push("negf:" + v)),
                    scheduler.postTask(() => {}, { delay: NaN }).catch(e => errors.push("nan:" + e.name)),
                    scheduler.postTask(() => {}, { delay: Infinity }).catch(e => errors.push("inf:" + e.name)),
                    scheduler.postTask(() => {}, { delay: 2 ** 53 }).catch(e => errors.push("huge:" + e.name)),
                    Scheduler.prototype.postTask.call({}, () => {}).catch(e => errors.push("brandP:" + e.name)),
                    Scheduler.prototype.yield.call({}).catch(e => errors.push("brandY:" + e.name))
                  ];

                  const outcomes = [];
                  const r1 = scheduler.postTask(() => 42).then(v => outcomes.push("sync:" + v));
                  const r2 = scheduler.postTask(async () => "async-val").then(v => outcomes.push("async:" + v));
                  const r3 = scheduler.postTask(() => { throw new RangeError("bad"); })
                    .catch(e => outcomes.push("throw:" + e.name + ":" + e.message));
                  const r4 = scheduler.postTask(() => Promise.reject("rej"))
                    .catch(e => outcomes.push("rej:" + e));

                  // yield() lets user-blocking run before it, and runs before background.
                  scheduler.postTask(() => order.push("ub"), { priority: "user-blocking" });
                  const y = scheduler.yield().then(v => order.push("yield:" + v));
                  const bg = scheduler.postTask(() => order.push("bg"), { priority: "background" });

                  // Delayed task runs after immediate tasks.
                  const delayed = scheduler.postTask(() => order.push("delayed"), { delay: 50 });

                  // Priority inheritance inside postTask callback for yield().
                  const inherited = scheduler.postTask(async () => {
                    order.push("ub-start");
                    await scheduler.yield();
                    order.push("ub-after-yield");
                  }, { priority: "user-blocking" });

                  Promise.all([...checks, r1, r2, r3, r4, y, bg, delayed, inherited]).then(() => {
                    document.title = [
                      errors.sort().join(","),
                      outcomes.sort().join(","),
                      order.join(",")
                    ].join("|");
                  });
                </script>
                """,
            url: Self.origin
        )
        defer { page.close() }
        let session = BrowserSession()
        // The delayed task outranks the background one as soon as it is due.
        let clock = Mutex(ContinuousClock.now)
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        try await Self.drainImmediate(on: page, session: session)
        #expect(page.title == Self.origin.absoluteString)
        clock.withLock { $0 += .milliseconds(50) }
        try await Self.drainUntilTitleChanges(on: page, session: session)
        #expect(
            page.title
                == "brandP:TypeError,brandY:TypeError,cb:TypeError,huge:TypeError,inf:TypeError,nan:TypeError,neg:TypeError,negf:trunc,opt:TypeError,prio:TypeError,sig:TypeError|async:async-val,rej:rej,sync:42,throw:RangeError:bad|ub,ub-start,ub-after-yield,yield:undefined,bg,delayed"
        )
    }

    @Test func workerExecutesPrioritizedTasksSetPriorityAndYield() async throws {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let setup = await worker.run(
            """
            const log = [];
            const c = new TaskController({ priority: "background" });
            c.signal.onprioritychange = (e) => log.push("chg:" + e.previousPriority + "->" + c.signal.priority);
            scheduler.postTask(() => log.push("bg"), { priority: "background" });
            scheduler.postTask(() => log.push("promoted"), { signal: c.signal });
            scheduler.postTask(() => log.push("ub"), { priority: "user-blocking" });
            scheduler.yield().then((v) => log.push("yield:" + v));
            c.setPriority("user-blocking");
            scheduler.postTask(() => { globalThis.__result = log.join(","); }, { priority: "background" });
            "scheduled"
            """
        )
        #expect(setup == .value("scheduled"))
        var result: DedicatedWorkerTaskResult = .value("undefined")
        let limit = ContinuousClock.now + eventWaitLimit
        while result == .value("undefined"), .now < limit {
            try await Task.sleep(for: .milliseconds(10))
            result = await worker.run("globalThis.__result")
        }
        #expect(result == .value("chg:background->user-blocking,ub,promoted,yield:undefined,bg"))
    }

    @Test func pageCloseCancelsPendingImmediateAndDelayedTasks() async throws {
        let page = Page(
            html: """
                <script>
                  window.ran = false;
                  scheduler.postTask(() => { window.ran = true; });
                  scheduler.postTask(() => { window.ran = true; }, { delay: 5000 });
                  scheduler.yield().then(() => { window.ran = true; });
                </script>
                """,
            url: Self.origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        let hadPending = page.scripts?.timers.scheduler?.nextDeadline != nil
        #expect(hadPending)
        page.close()
        #expect(page.scripts?.timers.scheduler?.nextDeadline == nil)
    }
}
