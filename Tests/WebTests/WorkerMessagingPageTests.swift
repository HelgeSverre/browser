import Foundation
import Networking
import Testing
import Web

@Suite("Worker owner tasks")
struct WorkerMessagingPageTests {
    private func run(_ page: Page, until title: String) async throws {
        let session = BrowserSession()
        try await page.prepare(session: session)
        let end = ContinuousClock.now + .seconds(2)
        while page.title != title, ContinuousClock.now < end {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(page.title == title)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func onlyUncanceledErrorsReachTheOwnerConsole() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('jobs.js');
                  worker.onerror = e => { if (e.message.includes('job')) e.preventDefault() };
                  worker.onmessage = e => document.title = e.data;
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            queueMicrotask(() => { throw new Error('job') });
            setTimeout(() => { throw new Error('timer') });
            setTimeout(() => postMessage('finished'));
            """
        }
        try await run(page, until: "finished")
        let errors = page.console.snapshot.filter { $0.level == .error }
        #expect(errors.count == 1)
        #expect(errors.first?.text.contains("timer") == true)
        #expect(errors.first?.position?.address == "https://example.invalid/jobs.js")
        #expect(errors.first?.position?.line == 2)
    }

    @Test(arguments: ["classic", "module"])
    func runtimeErrorsCanBeCanceledAtEachTargetAndDoNotStopDelivery(_ type: String) async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js', {type: '\(type)'});
                  const seen = [];
                  worker.onmessage = event => { document.title = seen.concat(event.data).join() };
                  worker.onerror = event => {
                    seen.push(event.error === null && event.message.includes('outside') ? 'worker' : 'bad');
                  };
                  window.onerror = (message, file, line, column, error) => {
                    seen.push(error === null && message.includes('outside') ? 'window' : 'bad');
                    return true;
                  };
                  worker.postMessage(1);
                  worker.postMessage(2);
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            """
            const marker = new Error('local');
            let local = false;
            self.addEventListener('error', e => { if (e.error === marker) local = e.target === self });
            self.onerror = (message, file, line, column, error) => error === marker;
            self.onmessage = e => {
              if (e.data === 1) throw new Error('outside');
              postMessage(local ? 'handled' : 'bad');
            };
            throw marker;
            """
        }
        try await run(page, until: "worker,window,handled")
        #expect(!page.console.snapshot.contains { $0.level == .error })
    }

    @Test func unsupportedOwnerMessageDataThrowsDataCloneError() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js');
                  try { worker.postMessage(() => {}); }
                  catch (error) { document.title = error.name; }
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        page.workerScriptLoader = { _ in "" }

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "DataCloneError")
    }

    @Test func pageDeliversWorkerMessagesInOrderThroughItsTaskQueue() async throws {
        let page = Page(
            html: """
                <script>
                  const worker = new Worker('reply.js');
                  const values = [];
                  const removed = event => values.push('removed');
                  worker.addEventListener('message', removed);
                  worker.removeEventListener('message', removed);
                  worker.onmessage = event => {
                    if (event.data.ready) values.push('ready');
                    else values.push(event.data.value);
                    if (values.length === 3) document.title = values.join(',');
                  };
                  worker.postMessage({ value: 'first' });
                  worker.postMessage({ value: 'second' });
                </script>
                """,
            url: URL(string: "https://example.invalid/document")!
        )
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { page.close() }
        page.workerScriptLoader = { _ in
            for await _ in gate.stream { break }
            return """
                const decoder = new TextDecoder();
                const encoder = new TextEncoder();
                postMessage({ ready: true });
                self.onmessage = event => {
                  const bytes = encoder.encode(event.data.value);
                  postMessage({ value: decoder.decode(bytes) + '!' });
                };
                """
        }
        let session = BrowserSession()
        try await page.prepare(session: session)

        let wake = AsyncStream.makeStream(of: Void.self)
        let pending = page.observeTasks(wake.continuation)
        #expect(pending.fetching && pending.deadline == nil)
        gate.continuation.yield()
        gate.continuation.finish()

        let end = ContinuousClock.now + .seconds(2)
        while page.title != "ready,first!,second!", ContinuousClock.now < end {
            if try await page.runDueTask(session: session) == nil {
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        #expect(page.title == "ready,first!,second!")
        #expect(page.diagnostics.isEmpty)
    }
}
