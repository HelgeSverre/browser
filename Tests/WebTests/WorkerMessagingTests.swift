import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Dedicated worker messages")
struct WorkerMessagingTests {
    @Test func messagesAreClonedOrderedAndAsynchronous() async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in
                """
                const scope = self instanceof DedicatedWorkerGlobalScope && self instanceof WorkerGlobalScope;
                postMessage({ kind: scope ? 'ready' : 'wrong scope' });
                const removed = event => postMessage({ value: 'removed' });
                self.addEventListener('message', removed);
                self.removeEventListener('message', removed);
                self.addEventListener('message', event => {
                  if (event instanceof MessageEvent && event.target === self)
                    postMessage({ value: 'listener-' + event.data.value });
                }, { once: true });
                self.onmessage = event => postMessage({ value: event.data.value + '!' });
                """
            }
        )
        try context.evaluate(
            """
            let observed = [];
            const worker = new Worker('script.js');
            const workerIdentity = worker instanceof Worker;
            const removed = event => observed.push('removed');
            worker.addEventListener('message', removed);
            worker.removeEventListener('message', removed);
            worker.onmessage = event => {
                if (event instanceof MessageEvent && event.currentTarget === worker)
                  observed.push(event.data.kind || event.data.value);
            };
            worker.postMessage({ value: 'first' });
            worker.postMessage({ value: 'second' });
            """
        )

        host.startPending(session: BrowserSession())
        for _ in 0..<200 {
            while try host.deliverNext() {
                _ = try context.performMicrotaskCheckpoint()
            }
            if try context.evaluate("observed.join(',')").description
                == "ready,listener-first,first!,second!"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(
            try context.evaluate("observed.join(',')").description
                == "ready,listener-first,first!,second!"
        )
        #expect(try context.evaluate("workerIdentity").description == "true")
    }

    @Test func cloneAndStartupFailuresDispatchTheMatchingOwnerEvents() async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in throw URLError(.fileDoesNotExist) }
        )
        try context.evaluate(
            """
            let observed = [];
            const worker = new Worker('missing.js');
            worker.onmessageerror = event => observed.push('messageerror');
            worker.onerror = event => observed.push('error');
            """
        )

        host.startPending(session: BrowserSession())
        for _ in 0..<200 {
            while try host.deliverNext() {
                _ = try context.performMicrotaskCheckpoint()
            }
            if try context.evaluate("observed.length").description == "1" { break }
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(try context.evaluate("observed.join(',')").description == "error")
    }

    @Test func terminationPreventsLateWorkerEventsFromReachingTheOwner() async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in "postMessage({ value: 'late' });" }
        )
        try context.evaluate(
            """
            let observed = [];
            const worker = new Worker('script.js');
            worker.onmessage = event => observed.push(event.data.value);
            worker.terminate();
            """
        )

        host.startPending(session: BrowserSession())
        for _ in 0..<20 {
            while try host.deliverNext() {}
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(try context.evaluate("observed.length").description == "0")
    }

    @Test func uncaughtWorkerMessageExceptionDispatchesAnErrorEvent() async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in "self.onmessage = event => { throw new Error('failed'); };" }
        )
        try context.evaluate(
            """
            let observed = [];
            const worker = new Worker('script.js');
            worker.onerror = event => observed.push(event.message);
            worker.postMessage({ value: 'request' });
            """
        )

        host.startPending(session: BrowserSession())
        for _ in 0..<200 {
            while try host.deliverNext() {
                _ = try context.performMicrotaskCheckpoint()
            }
            if try context.evaluate("observed.length").description == "1" { break }
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(try context.evaluate("observed.length").description == "1")
    }
}
