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
        page.workerScriptLoader = { _ in
            """
            postMessage({ ready: true });
            self.onmessage = event => postMessage({ value: event.data.value + '!' });
            """
        }
        let session = BrowserSession()
        try await page.prepare(session: session)

        for _ in 0..<200 where page.title != "ready,first!,second!" {
            _ = try await page.runDueTask(session: session)
            await Task.yield()
        }

        #expect(page.title == "ready,first!,second!")
        #expect(page.diagnostics.isEmpty)
    }
}
