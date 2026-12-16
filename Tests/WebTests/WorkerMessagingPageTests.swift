import Foundation
import Networking
import Testing
import Web

@Suite("Worker owner tasks")
struct WorkerMessagingPageTests {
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
