import JavaScript
import Testing

@testable import Web

@Suite("Dedicated worker runtime")
struct DedicatedWorkerRuntimeTests {
    @Test func animationCallbacksRequireADocumentOwner() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            function errorName(action) {
              try { action(); } catch (e) { return e.name; }
            }
            [errorName(() => requestAnimationFrame(null)),
             errorName(() => cancelAnimationFrame()),
             errorName(() => requestAnimationFrame(() => {})),
             errorName(() => cancelAnimationFrame(1))].join()
            """
        )
        #expect(result == .value("TypeError,TypeError,NotSupportedError,NotSupportedError"))
    }

    @Test func workerBase64PreservesByteValues() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            #"self.btoa(String.fromCharCode(0, 255)) + "/" + self.atob("/w").charCodeAt(0)"#
        )
        #expect(result == .value("AP8=/255"))
    }

    @Test func workerNavigatorIsStableAndLocalToEachWorker() async {
        let worker = DedicatedWorkerRuntime()
        let result = await worker.run(
            """
            const n = navigator;
            WorkerNavigator.prototype.label = "local";
            n.onLine = false;
            let rejected = false;
            try { new WorkerNavigator(); } catch (e) { rejected = e instanceof TypeError; }
            const windowOnlyAbsent = [
              "vendor", "vendorSub", "productSub", "oscpu", "taintEnabled",
              "cookieEnabled", "webdriver", "maxTouchPoints", "pdfViewerEnabled",
              "javaEnabled", "plugins", "mimeTypes"
            ].every(name => !(name in n));
            rejected && n instanceof WorkerNavigator && typeof Navigator === "undefined" &&
              !("clientInformation" in self) &&
              typeof Plugin === "undefined" && typeof MimeType === "undefined" &&
              typeof PluginArray === "undefined" && typeof MimeTypeArray === "undefined" &&
              windowOnlyAbsent &&
              n.appCodeName === "Mozilla" && n.appName === "Netscape" &&
              typeof n.appVersion === "string" && n.appVersion.length > 0 &&
              n.product === "Gecko" &&
              Number.isInteger(n.hardwareConcurrency) && n.hardwareConcurrency >= 1 &&
              n.onLine && n.language === n.languages[0] && Object.isFrozen(n.languages)
            """
        )
        #expect(result == .value("true"))
        #expect(await worker.run("self.navigator === n && n.label === 'local'") == .value("true"))
        #expect(await DedicatedWorkerRuntime().run("typeof navigator.label") == .value("undefined"))
    }

    @Test func nativeEventsDrainMicrotasksBetweenListenersButNestedDispatchDoesNot() async throws {
        let context = JSContext()
        let worker = DedicatedWorkerRuntime()
        defer {
            context.invalidate()
            worker.terminate()
        }
        _ = await worker.run(
            """
            const order = [];
            addEventListener("message", () => {
              order.push("first");
              queueMicrotask(() => order.push("job"));
            });
            addEventListener("message", () => order.push("second"));
            dispatchEvent(new Event("message"));
            """
        )
        worker.post(try context.serializeStructuredClone(.null))
        let result = await worker.run("order.join()")
        #expect(result == .value("first,second,job,first,job,second"))
    }

    @Test func workerGlobalsAndMicrotasksStayIsolated() async {
        let first = DedicatedWorkerRuntime(limits: .init(maximumJobsPerCheckpoint: 1))
        let second = DedicatedWorkerRuntime()

        let initial = await first.run(
            """
            self.label = 'first';
            let steps = 100;
            function advance() {
                if (--steps) queueMicrotask(advance);
                else self.label += '-job';
            }
            Promise.resolve().then(advance);
            """
        )
        guard case .value = initial else {
            Issue.record("expected the initial worker task to complete")
            return
        }
        #expect(await first.run("label") == .value("first-job"))
        #expect(await second.run("typeof label") == .value("undefined"))
        #expect(
            await second.run("[typeof sessionStorage, typeof Storage, typeof StorageEvent].join()")
                == .value("undefined,undefined,undefined")
        )
    }

    @Test(arguments: ["while (true) {}", "btoa('a'.repeat(1024))", "atob('AAAA'.repeat(256))"])
    func workerStopsAtTheExecutionBudget(_ source: String) async {
        let worker = DedicatedWorkerRuntime(limits: .init(maximumSteps: 128))

        guard case .failure(.budgetExceeded) = await worker.run(source) else {
            Issue.record("expected a bounded task failure")
            return
        }
    }

    @Test func closeAndTerminateDiscardFutureWork() async {
        let worker = DedicatedWorkerRuntime(emit: { _ in Issue.record("Task ran after close") })
        let result = await worker.run(
            """
            const {port1, port2} = new MessageChannel();
            port2.onmessage = e => postMessage(e.data);
            port1.postMessage("queued");
            close();
            port1.postMessage("late");
            self.state = 'finished';
            """
        )
        #expect(result == .value("finished"))
        #expect(await worker.run("state") == .terminated)

        worker.terminate()
        worker.terminate()
        #expect(await worker.run("1") == .terminated)
    }

    @Test(arguments: ["while (true) {}", "function spin() { queueMicrotask(spin) } spin()"])
    func terminateDiscardsWorkQueuedBehindTheCurrentTask(_ source: String) async {
        let worker = DedicatedWorkerRuntime()
        let active = Task { await worker.run(source) }
        for _ in 0..<100 where !worker.isExecuting { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(worker.isExecuting)

        let queued = Task { await worker.run("self.shouldNotRun = true") }
        for _ in 0..<100 where worker.pendingTaskCount == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(worker.pendingTaskCount == 1)
        worker.terminate()

        #expect(await active.value == .terminated)
        #expect(await queued.value == .terminated)
    }
}
