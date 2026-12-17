import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Dedicated worker messages")
struct WorkerMessagingTests {
    @Test(arguments: [180, 321])
    func aSlowOwnerReceivesTheWholeBurstBeforeClose(_ count: Int) async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in "onmessage = e => { postMessage(e.data); if (e.data === \(count - 1)) close(); };"
            }
        )
        defer { host.close() }
        try context.evaluate(
            """
            const received = [];
            const worker = new Worker('numbers.js');
            worker.onmessage = event => received.push(event.data);
            for (let i = 0; i < \(count); ++i) worker.postMessage(i);
            """
        )

        host.startPending(session: BrowserSession())
        let deadline = ContinuousClock.now + .seconds(5)
        while !host.hasBlockedWorker, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(host.hasBlockedWorker)
        while host.hasPending, ContinuousClock.now < deadline {
            if try !host.deliverNext() { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(!host.hasPending)
        let received = try context.evaluate("received.join(',')").description
        #expect(received == (0..<count).map(String.init).joined(separator: ","))
    }

    @Test func deliveryResumesBlockedTransfersWithoutLosingMessages() async throws {
        let mailbox = WorkerMailbox(highWaterMark: 2)
        let worker = DedicatedWorkerRuntime(emit: { try mailbox.send($0) })
        defer {
            mailbox.close()
            worker.terminate()
        }
        let posting = Task {
            await worker.run(
                """
                postMessage("first");
                postMessage("second");
                const buffer = new ArrayBuffer(16);
                postMessage(buffer, [buffer]);
                buffer.byteLength;
                """
            )
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !mailbox.isBackpressured, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(mailbox.isBackpressured)
        guard case .message(let first) = mailbox.take() else {
            Issue.record("Missing first message")
            return
        }
        #expect(first.root == .string("first"))
        while worker.isExecuting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(!worker.isExecuting)
        #expect(await posting.value == .value("0"))
        guard case .message(let next) = mailbox.take() else {
            Issue.record("Missing second message")
            return
        }
        #expect(next.root == .string("second"))
        guard case .message = mailbox.take() else {
            Issue.record("Missing transferred buffer")
            return
        }
        #expect(!mailbox.hasEvents)
    }

    @Test func transferIsAtomicAcrossInvalidEntriesAndReentrantGetters() throws {
        let context = JSContext()
        DOMException.install(in: context)
        context.installStructuredClone()
        try context.evaluate(
            """
            const bytes = new Uint8Array([1, 2]);
            const first = bytes.buffer;
            const second = new ArrayBuffer(1);
            const data = new DataView(first);
            const marker = new Error('getter');
            const throwing = { get value() { throw marker; } };
            function rejected(value, transfer) {
                try { structuredClone(value, {transfer}); }
                catch (error) { return error === marker ? 'getter' : error.name; }
                return 'accepted';
            }
            """
        )
        for source in [
            "rejected(throwing, [first, second, first])",
            "rejected(throwing, [first, bytes])",
            "rejected({ bad: () => 0 }, [first, second])",
        ] {
            #expect(try context.evaluate(source).description == "DataCloneError")
        }
        #expect(try context.evaluate("rejected(throwing, [first])").description == "getter")
        #expect(try context.evaluate("!first.detached && !second.detached").description == "true")
        #expect(
            try context.evaluate(
                """
                rejected({ get value() {
                    structuredClone(null, {transfer: [second]});
                } }, [first, second])
                """
            ).description == "DataCloneError"
        )
        #expect(try context.evaluate("second.detached && bytes[1] === 2").description == "true")
        #expect(try context.evaluate("rejected(null, [first, second])").description == "DataCloneError")
        #expect(try context.evaluate("rejected(throwing, [first, second])").description == "getter")
        #expect(
            try context.evaluate(
                """
                const result = structuredClone({ bytes, get end() { bytes[1] = 5; } },
                    { transfer: new Set([first]) });
                result.bytes[1] === 5 && first.detached && bytes.buffer === first && bytes[0] === undefined
                """
            ).description == "true"
        )
        #expect(try context.evaluate("rejected(data, [])").description == "DataCloneError")
        #expect(throws: JSError.self) { try context.evaluate("data.byteLength") }
    }

    @Test func transfersBackingStorageAcrossTheWorkerBoundaryInBothDirections() async throws {
        let context = JSContext()
        let host = WorkerHost(
            context: context,
            base: URL(string: "https://example.invalid/document")!,
            loader: { _ in
                """
                self.onmessage = event => {
                    const [view, data] = event.data;
                    const copy = structuredClone(data);
                    if (view.buffer !== data.buffer || copy.getUint8(0) !== 7) return;
                    view[1] = 42;
                    postMessage([view, data], { transfer: [view.buffer] });
                    postMessage(view.length === 0 && data.buffer.detached);
                };
                """
            }
        )
        try context.evaluate(
            """
            const worker = new Worker('echo.js');
            const results = [];
            worker.onmessage = event => {
                if (typeof event.data === 'boolean') results.push(event.data);
                else {
                    const [view, data] = event.data;
                    results.push(view instanceof Uint8Array && data instanceof DataView &&
                        view.buffer === data.buffer && view.byteOffset === 1 && view[0] === 8 &&
                        data.byteOffset === 2 && data.getUint8(0) === 42);
                }
            };
            const bytes = new Uint8Array([9, 8, 7]);
            const buffer = bytes.buffer;
            worker.postMessage([bytes.subarray(1), new DataView(buffer, 2)], [buffer]);
            results.push(buffer.detached && bytes.buffer === buffer && bytes.length === 0);
            """
        )
        host.startPending(session: BrowserSession())
        for _ in 0..<200 {
            while try host.deliverNext() {}
            if try context.evaluate("results.length").description == "3" { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(try context.evaluate("results.join(',')").description == "true,true,true")
    }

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
            worker.onerror = event => observed.push(event.constructor === Event &&
                !event.cancelable && !('message' in event) ? event.type : 'unexpected');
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
            worker.onerror = event => {
                event.preventDefault();
                observed.push(event instanceof ErrorEvent && event instanceof Event &&
                    event.target === worker && event.cancelable && event.defaultPrevented &&
                    event.error === null && event.message.includes('failed') &&
                    event.filename === 'https://example.invalid/script.js' &&
                    event.lineno === 1 && event.colno > 0);
            };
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

        #expect(try context.evaluate("observed.join()").description == "true")
    }
}
