import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Script streams")
struct ScriptStreamsTests {
    @Test func subclassTransformsChunksAndFlushesInOrder() async throws {
        let page = Page(
            html: """
                <script>
                  class Scale extends TransformStream {
                    constructor(n) {
                      super({
                        n,
                        start(c) { this.controller = c; c.enqueue(0); },
                        async transform(x, c) {
                          await Promise.resolve();
                          if (this.controller === c) c.enqueue(x * this.n);
                        },
                        flush(c) { c.enqueue("end"); }
                      });
                    }
                  }
                  const pair = new Scale(3);
                  const r = pair.readable.getReader(), w = pair.writable.getWriter();
                  const valid = pair instanceof Scale && pair instanceof TransformStream &&
                    pair.readable instanceof ReadableStream && pair.writable instanceof WritableStream &&
                    r instanceof ReadableStreamDefaultReader && w instanceof WritableStreamDefaultWriter;
                  const reads = Promise.all([r.read(), r.read(), r.read(), r.read(), r.read()]);
                  Promise.all([reads, w.write(2), w.write(4), w.close(), r.closed, w.closed])
                    .then(([items]) => document.title = [valid, ...items.map(i => i.done ? "done" : i.value)].join(","));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,0,6,12,end,done")
    }

    @Test func identityTransformWaitsForDemandAndReleasesBackpressure() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const stream = new TransformStream(), writer = stream.writable.getWriter();
            const chunk = {}, log = [writer.desiredSize];
            writer.write(chunk).then(() => log.push('written'));
            writer.ready.then(() => log.push('ready'));
            log.push(writer.desiredSize);
            log.join()
            """
        )
        #expect(result == .value("1,0"))
        #expect(await worker.run("log.join()") == .value("1,0"))
        _ = await worker.run(
            """
            stream.readable.getReader().read().then(r => log.push(r.value === chunk && !r.done))
            """
        )
        #expect(
            await worker.run("log.concat(writer.desiredSize).join()") == .value("1,0,true,written,ready,1")
        )
    }

    private func check(_ program: String, afterCheckpoint: String? = nil) throws {
        let context = JSContext()
        defer { context.invalidate() }
        ScriptBlob.install(in: context, streams: ScriptStreams.install(in: context))
        try context.evaluate("let passed = false;\n" + program)
        if let afterCheckpoint {
            #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
            try context.evaluate(afterCheckpoint)
        }
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(checkpoint.pendingJobs == 0)
        #expect(try context.evaluate("passed").description == "true")
    }

    @Test func byteReadsTransferTheWholeBufferAndPreserveViewBoundaries() throws {
        try check(
            """
            (async () => {
              const stream = new Blob(["abcde"]).stream();
              const reader = stream.getReader({mode: "byob"});
              const dest = new Uint8Array([8, 7, 6, 5, 4, 3, 2, 1]);
              const view = new Uint16Array(dest.buffer, 2, 2);
              Object.defineProperty(view, "constructor", {get() { throw 1; }});
              const pending = reader.read(view);
              const detached = dest.byteLength === 0;
              const first = await pending;
              const tail = await reader.read(new DataView(first.value.buffer, 1, 3));
              const bytes = new Uint8Array(tail.value.buffer);
              const end = await reader.read(new Uint16Array(2));
              await reader.closed;
              passed = reader instanceof ReadableStreamBYOBReader && detached && !first.done &&
                first.value instanceof Uint16Array && !tail.done && tail.value instanceof DataView &&
                tail.value.byteOffset === 1 && tail.value.byteLength === 1 &&
                [...bytes].join() === "8,101,97,98,99,100,2,1" &&
                end.done && end.value instanceof Uint16Array && end.value.length === 0;
            })();
            """
        )
    }

    @Test func byteReaderChecksBrandsAndMinimumBeforeTransferring() throws {
        try check(
            """
            function typeError(f) { try { f(); } catch (e) { return e instanceof TypeError; } }
            const stream = new Blob().stream(), r = new ReadableStreamBYOBReader(stream);
            const view = new Uint16Array(1);
            const bad = e => e instanceof TypeError;
            const checks = [
              typeError(() => new ReadableStream().getReader({mode: "byob"})),
              typeError(() => new ReadableStreamBYOBReader(new Blob().textStream())),
              typeError(() => stream.getReader()),
              ReadableStreamDefaultReader.prototype.read.call(r).catch(bad),
              r.read(view.buffer).catch(bad), r.read(new Uint8Array()).catch(bad),
              r.read(view, {min: 0}).catch(bad), r.read(view, {min: 2}).catch(e => e instanceof RangeError),
              view.byteLength === 2, r.read(view).then(x => x.done && x.value.byteLength === 0),
              r.read(view).catch(bad)
            ];
            r.releaseLock();
            checks.push(!stream.locked, r.read(new Uint8Array(1)).catch(bad));
            Promise.all(checks).then(results => passed = results.every(x => x === true));
            """
        )
    }

    @Test func byteSourceRespondsAcrossPullsAndQueuesPartialElements() throws {
        try check(
            """
            let turn = 0;
            const stream = new ReadableStream({
              type: "bytes",
              pull(c) {
                const req = c.byobRequest, v = req.view;
                if (turn++ === 0) {
                  v[0] = 5;
                  req.respond(1);
                } else {
                  v[0] = 4; v[1] = 3; v[2] = 2; v[3] = 1;
                  req.respondWithNewView(new DataView(v.buffer, v.byteOffset, 4));
                  c.close();
                }
                if (v.byteLength !== 0 || req.view !== null) throw 1;
              }
            });
            (async () => {
              const r = stream.getReader({mode: "byob"});
              const first = await r.read(new Uint16Array(3), {min: 2});
              r.releaseLock();
              const next = stream.getReader(), tail = await next.read();
              passed = first.value.length === 2 && [...new Uint8Array(first.value.buffer)].join() === "5,4,3,2,1,0"
                && tail.value[0] === 1 && (await next.read()).done;
            })();
            """
        )
    }

    @Test func byteQueueFillsPendingViewsBeforeResolvingReads() throws {
        try check(
            """
            let c, drained;
            const stream = new ReadableStream({type: "bytes", start(x) { c = x; }});
            const r = stream.getReader({mode: "byob"});
            const first = r.read(new Uint8Array(1)), second = r.read(new Uint8Array(1));
            Object.defineProperty(Object.prototype, "then", {
              configurable: true,
              get() { if (drained === undefined) drained = c.byobRequest === null; }
            });
            c.enqueue(new Uint8Array([3, 4]));
            delete Object.prototype.then;
            Promise.all([first, second]).then(([a, b]) => {
              passed = drained && a.value[0] === 3 && b.value[0] === 4;
            });
            """
        )
    }

    @Test func byteLengthStrategyMeasuresDefaultStreamsOnly() throws {
        try check(
            """
            const strategy = new ByteLengthQueuingStrategy({highWaterMark: 4});
            let remaining;
            new ReadableStream({ start(c) {
              c.enqueue({byteLength: 3});
              remaining = c.desiredSize;
            } }, strategy);
            try { new ReadableStream({type: "bytes"}, strategy); }
            catch (e) { passed = remaining === 1 && e instanceof RangeError; }
            """
        )
    }

    @Test(arguments: [true, false])
    func byteReadsSettleOnReleaseCancelAndError(_ automatic: Bool) throws {
        try check(
            """
            let c, cancelled;
            const reason = {};
            const stream = new ReadableStream({
              type: "bytes", autoAllocateChunkSize: 5, start(x) { c = x; }, cancel(x) { cancelled = x; }
            });
            const r = stream.getReader({mode: "byob"});
            const checks = [r.read(new Uint8Array(3)).catch(e => e instanceof TypeError)];
            const req = c.byobRequest;
            r.releaseLock();
            const next = \(automatic) ? stream.getReader() : new ReadableStreamBYOBReader(stream);
            checks.push(next.read(new Uint8Array(3)).then(x => !x.done && x.value[0] === 9
              && x.value.buffer.byteLength === (\(automatic) ? 5 : 3)));
            req.view[0] = 9;
            req.respond(1);
            checks.push(next.read(new Uint8Array(3)).then(x => x.done && x.value === undefined));
            checks.push(next.cancel(reason).then(() => cancelled === reason && c.byobRequest === null));
            const failed = new ReadableStream({type: "bytes", pull(x) { x.error(reason); }});
            const last = failed.getReader({mode: "byob"});
            checks.push(last.read(new Uint8Array(1)).catch(e => e === reason), last.closed.catch(e => e === reason));
            Promise.all(checks).then(results => passed = results.every(x => x === true));
            """
        )
    }

    @Test func locksAndBrandsSurviveAliasingAndRelease() throws {
        try check(
            """
            const pair = new TransformStream(), {readable, writable} = pair;
            const r = new ReadableStreamDefaultReader(readable);
            const w = new WritableStreamDefaultWriter(writable);
            function typeError(e) { return e instanceof TypeError; }
            function throwsType(f) { try { f(); } catch (e) { return typeError(e); } }
            const checks = [
              readable.locked, writable.locked, readable === pair.readable, writable === pair.writable,
              throwsType(() => readable.getReader()), throwsType(() => writable.getWriter()),
              throwsType(() => new TransformStreamDefaultController()),
              throwsType(() => Object.create(TransformStream.prototype).readable),
              readable.cancel().catch(typeError), writable.close().catch(typeError),
              r.read.call(w).catch(typeError), w.write.call(r, 5).catch(typeError),
              r.read().catch(typeError)
            ];
            r.releaseLock();
            w.releaseLock();
            checks.push(!readable.locked, !writable.locked, r.read().catch(typeError),
              w.write(1).catch(typeError), throwsType(() => w.desiredSize));
            const empty = new ReadableStream({ start(c) { c.close(); } });
            const output = new WritableStream();
            const drained = empty.pipeTo(output, { preventClose: true });
            checks.push(empty.locked, output.locked, drained.then(() => !empty.locked && !output.locked));
            const next = readable.getReader();
            checks.push(next.read().then(result => result.value === 7));
            writable.getWriter().write(7);
            checks.push((async () => {
              const sink = new WritableStream({ abort() {} });
              const first = sink.getWriter();
              await Promise.resolve();
              const closed = first.closed.catch(typeError);
              const abort = first.abort("stopped");
              first.releaseLock();
              await abort;
              const second = sink.getWriter();
              const ready = second.ready.catch(e => e === "stopped");
              second.releaseLock();
              return await closed && await ready && await second.ready.catch(typeError);
            })());
            Promise.all(checks).then(results => passed = results.every(x => x === true));
            """
        )
    }

    @Test func releasingReaderPreservesAnOutstandingPull() throws {
        try check(
            """
            const pair = new TransformStream(), reader = pair.readable.getReader();
            const writer = pair.writable.getWriter();
            reader.read().catch(() => {});
            Promise.resolve().then(() => {}).then(() => {
              reader.releaseLock();
              return writer.write(42);
            }).then(() => pair.readable.getReader().read())
              .then(result => passed = result.value === 42);
            """
        )
    }

    @Test func abortDuringAnErrorWaitsForTheInFlightWrite() throws {
        try check(
            """
            let finish;
            const reason = {}, writer = new WritableStream({
              write(_, c) { c.error(reason); return new Promise(resolve => finish = resolve); }
            }).getWriter();
            Promise.resolve().then(async () => {
              const write = writer.write(1);
              const abort = writer.abort(), repeated = writer.abort();
              let rejected;
              abort.catch(e => rejected = e);
              repeated.catch(() => {});
              await Promise.resolve();
              const pending = rejected === undefined;
              finish();
              await write;
              await abort.catch(() => {});
              passed = pending && abort === repeated && rejected === reason;
            });
            """
        )
    }

    @Test(arguments: ["start", "transform", "flush"])
    func callbackFailuresPreserveReasonForBothEnds(_ method: String) throws {
        try check(
            """
            const reason = {}, same = e => e === reason;
            const pair = new TransformStream({
              [ '\(method)' ]() { return { then(_, reject) { reject(reason); } }; }
            });
            const r = pair.readable.getReader(), w = pair.writable.getWriter();
            const action = '\(method)' === 'flush' ? w.close() : w.write(1);
            Promise.all([action, r.read(), w.closed, r.closed].map(p => p.catch(same)))
              .then(checks => passed = checks.every(v => v === true));
            """
        )
    }

    @Test(arguments: [true, false])
    func cancellationSettlesTheOppositeEnd(_ abort: Bool) throws {
        try check(
            """
            const reason = {}, failure = {}, abort = \(abort);
            let calls = 0;
            const pair = new TransformStream({
              cancel(r) { if (r === reason) ++calls; throw failure; }
            });
            const r = pair.readable.getReader(), w = pair.writable.getWriter();
            const results = [
              (abort ? w.abort(reason) : r.cancel(reason)).catch(e => e === failure),
              (abort ? r.closed : w.closed).catch(e => e === failure)
            ];
            Promise.all(results).then(checks => passed = calls === 1 && checks.every(Boolean));
            """
        )
    }

    @Test func defaultSourceAndSinkSerializePullsAndWrites() throws {
        try check(
            """
            let i = 0;
            const reader = new ReadableStream({
              async pull(c) { await Promise.resolve(); c.enqueue(++i); if (i === 2) c.close(); }
            }).getReader();
            const log = [];
            const writer = new WritableStream({
              write(n) { log.push(n); return Promise.resolve().then(() => log.push(-n)); },
              close() { log.push(0); }
            }, new CountQueuingStrategy({highWaterMark: 2})).getWriter();
            Promise.all([reader.read(), reader.read(), reader.read()]).then(async ([a,b,end]) => {
              const writes = [writer.write(a.value), writer.write(b.value)];
              const full = writer.desiredSize === 0;
              await writer.close();
              passed = end.done && full && log.join() === '1,-1,2,-2,0';
            });
            """
        )
    }

    @Test func zeroSizedChunksFollowTheQueuingStrategy() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const zero = { size() { return 0; }, highWaterMark: Infinity };
            const stream = new TransformStream({}, zero, zero);
            const writer = stream.writable.getWriter(), reader = stream.readable.getReader();
            for (let i = 0; i < 600; ++i) writer.write(i);
            let passed = false;
            writer.close().then(async () => {
                for (let i = 0; i < 600; ++i) if ((await reader.read()).value !== i) return;
                passed = (await reader.read()).done;
            });
            undefined;
            """
        )
        #expect(result == .value("undefined"))
        #expect(await worker.run("passed") == .value("true"))
    }

    @Test(arguments: [
        """
        const source = new ReadableStream({
          type: "bytes", start(c) { track(c); }, pull(c) { c.byobRequest.view.self = c; }
        });
        source.getReader({mode: "byob"}).read(new Uint8Array(1));
        """,
        "new ReadableStream({ start(c) { track(c); c.error(c); } })",
        """
        const source = new ReadableStream({ start(c) { track(c); } });
        source.getReader().read().then(() => source);
        """,
        """
        const sink = new WritableStream({
          start(c) { track(c); return this.gate = new Promise(() => {}); },
          write() {}
        });
        const writer = sink.getWriter();
        writer.write(1).then(() => sink);
        writer.ready.then(() => writer);
        """,
        """
        const input = new ReadableStream({ start(c) { track(c); } });
        const output = new WritableStream();
        input.pipeTo(output).then(() => input);
        """,
        """
        const source = new ReadableStream({ start(c) { track(c); } });
        const [a, b] = source.tee();
        a.cancel(b);
        b.getReader().read().then(() => source);
        """,
        """
        let controller;
        const pair = new TransformStream({
          start(c) { track(c); controller = c; c.gate = new Promise(() => {}); },
          cancel(reason) { return reason.gate; }
        });
        pair.readable.cancel(controller).then(() => pair);
        """,
        """
        const iterator = {
          [Symbol.asyncIterator]() { return this; },
          next() { return this.pending = new Promise(() => {}); }
        };
        track(iterator);
        ReadableStream.from(iterator).getReader().read();
        """,
        """
        const pair = new TransformStream({ start(c) { track(c); c.error(c); } });
        pair.readable.getReader();
        pair.writable.getWriter();
        """,
    ])
    func cyclePassReleasesDiscardedStreams(_ body: String) throws {
        struct Probe { weak var controller: JSObject? }
        var probes: [Probe] = []
        let context = JSContext()
        defer { context.invalidate() }
        ScriptStreams.install(in: context)
        context.setHostFunction("track") { arguments in
            if case .object(let controller) = arguments.first { probes.append(Probe(controller: controller)) }
            return .undefined
        }
        try context.evaluate("for (let i = 0; i < 32; ++i) { (() => { \(body) })(); }")
        #expect(probes.count == 32)
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(checkpoint.pendingJobs == 0)
        context.collectCycles()
        #expect(probes.compactMap(\.controller).count == 0)
    }

    @Test func cyclePassPreservesLiveStreamOperations() throws {
        let context = JSContext()
        defer { context.invalidate() }
        ScriptStreams.install(in: context)
        try context.evaluate(
            """
            let resume, controller, result, same, deliver, received;
            const reader = ReadableStream.from({
              [Symbol.asyncIterator]() { return this; },
              next() { return new Promise(resolve => { deliver = resolve; }); }
            }).getReader();
            reader.read().then(r => { received = r.value; });
            const failed = new ReadableStream({ start(c) { controller = c; c.error(c); } });
            (() => {
              const source = new ReadableStream({
                start() { return new Promise(resolve => { resume = resolve; }); },
                pull(c) { c.enqueue(7); c.close(); }
              });
              source.getReader().read().then(r => { if (source.locked) result = r.value; });
            })();
            """
        )
        try context.performMicrotaskCheckpoint()
        context.collectCycles()
        try context.evaluate(
            """
            failed.getReader().read().catch(reason => { same = reason === controller; });
            deliver({ value: 42, done: false });
            resume();
            """
        )
        context.collectCycles()
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(try context.evaluate("same && result === 7 && received === 42").description == "true")
    }

    @Test func byteReaderAfterAutomaticAllocationSeesClosedStream() throws {
        try check(
            """
            (async () => {
              const stream = new ReadableStream({
                type: "bytes", autoAllocateChunkSize: 3,
                pull(c) {
                  const request = c.byobRequest;
                  c.close();
                  request.respond(0);
                }
              });
              const reader = stream.getReader();
              const end = await reader.read();
              reader.releaseLock();
              const next = await stream.getReader({mode: "byob"}).read(new Uint8Array(4));
              passed = end.done && next.done && next.value.length === 0 && next.value.buffer.byteLength === 4;
            })();
            """
        )
    }

    @Test func teeObservesInternalPromisesWithoutConsultingScriptConstructors() throws {
        try check(
            """
            const stream = new ReadableStream({type: "bytes", pull(c) { c.enqueue(new Uint8Array([7])); }});
            const saved = Object.getOwnPropertyDescriptor(Promise.prototype, "constructor");
            function guarded(action) {
              Object.defineProperty(Promise.prototype, "constructor", {
                configurable: true, get() { throw new Error("unexpected constructor lookup"); }
              });
              try { return action(); }
              finally { Object.defineProperty(Promise.prototype, "constructor", saved); }
            }
            const [left, right] = guarded(() => stream.tee());
            """,
            afterCheckpoint: """
                const r = left.getReader({mode: "byob"});
                const first = guarded(() => r.read(new Uint8Array(2)));
                Promise.all([first, right.getReader().read()]).then(([a,b]) => {
                  passed = stream.locked && a.value[0] === 7 && b.value[0] === 7;
                });
                """
        )
    }

    @Test func teeKeepsSiblingDemandWhenDeliveryCancelsTheOtherBranch() throws {
        try check(
            """
            let c, deliveries = 0;
            const source = new ReadableStream({start(x) { c = x; }});
            const [a, b] = source.tee().map(branch => branch.getReader());
            const both = [a.read(), b.read(), b.read()];
            """,
            afterCheckpoint: """
                Object.defineProperty(Object.prototype, "then", {
                  configurable: true,
                  get() {
                    if (this.value === "x" && ++deliveries === 2) {
                      delete Object.prototype.then;
                      a.cancel();
                    }
                  }
                });
                c.enqueue("x");
                c.enqueue("y");
                c.close();
                Promise.all(both).then(([x, y, z]) => {
                  passed = deliveries === 2 && x.value === y.value && z.value === "y";
                });
                """
        )
    }

    @Test func teeSharesOrdinaryChunksAndCombinesCancellationInBranchOrder() throws {
        try check(
            """
            (async () => {
              let reasons;
              const item = {};
              const source = new ReadableStream({
                start(c) { c.enqueue(item); }, cancel(r) { reasons = r; }
              });
              const [a, b] = source.tee().map(s => s.getReader());
              const first = await a.read(), second = await b.read();
              const pending = b.cancel("right");
              await Promise.resolve();
              const deferred = reasons === undefined;
              await Promise.all([a.cancel("left"), pending]);
              passed = deferred && source.locked && first.value === item && second.value === item &&
                reasons.join() === "left,right";
            })();
            """
        )
    }

    @Test func teeForwardsByteDemandAndSeparatesBranchBuffers() throws {
        try check(
            """
            (async () => {
              let n = 0;
              const source = new ReadableStream({
                type: "bytes",
                pull(c) {
                  const req = c.byobRequest;
                  req.view[0] = ++n;
                  req.respond(1);
                  if (n === 2) c.close();
                }
              });
              const [a, b] = source.tee().map(s => s.getReader({mode: "byob"}));
              const left = a.read(new Uint8Array(3), {min: 2});
              const right = await b.read(new Uint8Array(1));
              right.value[0] = 9;
              const result = await left, tail = await b.read(new Uint8Array(2));
              passed = [...result.value].join() === "1,2" && tail.value[0] === 2 &&
                (await a.read(new Uint8Array(1))).done && (await b.read(new Uint8Array(1))).done;
            })();
            """
        )
    }

    @Test func pipingLocksBothEndsUntilTheLastWriteSettles() throws {
        let context = JSContext()
        defer { context.invalidate() }
        ScriptStreams.install(in: context)
        try context.evaluate(
            """
            let release, done = false, written = [];
            const source = new ReadableStream({
              start(c) { c.enqueue(3); c.enqueue(5); c.close(); }
            });
            const sink = new WritableStream({
              write(chunk) {
                written.push(chunk);
                if (chunk === 3) return new Promise(resolve => { release = resolve; });
              }
            });
            const middle = source.pipeThrough(new TransformStream());
            middle.pipeTo(sink).then(() => done = true);
            const started = source.locked && middle.locked && sink.locked;
            """
        )
        try context.performMicrotaskCheckpoint()
        context.collectCycles()
        #expect(
            try context.evaluate("started && !done && sink.locked && written.join() === '3'").description
                == "true"
        )
        try context.evaluate("release()")
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(
            try context.evaluate(
                "done && !source.locked && !middle.locked && !sink.locked && written.join() === '3,5'"
            ).description == "true"
        )
    }

    @Test func abortDuringWriteDrainsAndUnlocksOnce() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            const control = new AbortController(), reason = {}, log = [];
            let resume;
            const input = new ReadableStream({
              start(c) { c.enqueue(1); c.enqueue(2); },
              cancel(e) { if (e === reason) log.push('cancel'); }
            });
            const output = new WritableStream({
              write(n) {
                log.push(n);
                control.abort(reason);
                return new Promise(resolve => { resume = resolve; });
              },
              abort(e) { if (e === reason) log.push('abort'); }
            });
            input.pipeTo(output, { signal: control.signal }).catch(e => {
              log.push(e === reason && !input.locked && !output.locked);
            });
            input.locked && output.locked
            """
        )
        #expect(result == .value("true"))
        #expect(await worker.run("resume(); log.join()") == .value("1"))
        #expect(await worker.run("log.join()") == .value("1,abort,cancel,true"))
    }

    @Test func pendingOperationsAndCallbackCyclesReleaseWithTheirRealm() throws {
        weak var realm: JSContext?
        weak var owner: JSObject?
        do {
            let context = JSContext()
            realm = context
            ScriptStreams.install(in: context)
            context.setHostFunction("track") { arguments in
                if case .object(let controller) = arguments.first { owner = controller }
                return .undefined
            }
            try context.evaluate(
                """
                new ReadableStream({ start(c) { track(c); c.enqueue(c); } });
                """
            )
            try context.performMicrotaskCheckpoint()
            context.collectCycles()
            #expect(owner == nil)
            try context.evaluate(
                """
                const pair = new TransformStream({
                  start(c) { track(c); this.controller = c; return new Promise(() => {}); }
                });
                pair.writable.getWriter().write(pair);
                pair.readable.pipeTo(new WritableStream());
                """
            )
            #expect(owner != nil)
            context.invalidate()
            context.invalidate()
        }
        #expect(realm == nil)
        #expect(owner == nil)
    }
}
