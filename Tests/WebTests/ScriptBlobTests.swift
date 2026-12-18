import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Blob")
struct ScriptBlobTests {
    @Test func clonePreservesInternalDataAndAliasesWithoutTransferring() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            class Part extends File {}
            const file = new Part(["ok"], "plain", {type: "A/B", lastModified: 12});
            const blob = file.slice(0, 1);
            const original = [file, blob, file, blob];
            const buffer = new ArrayBuffer(3);
            function rejects(value) {
              try { structuredClone(null, {transfer: [buffer, value]}); }
              catch (e) { return e.name === "DataCloneError"; }
            }
            Object.defineProperty(file, "name", {enumerable: true, get() { throw 1; }});
            const F = File, B = Blob;
            self.File = self.Blob = null;
            const [a, b, c, d] = structuredClone(original);
            [a !== file, b !== blob, a === c, b === d, Object.getPrototypeOf(a) === F.prototype,
             Object.getPrototypeOf(b) === B.prototype, a.name, a.lastModified, a.type,
             rejects(blob), rejects(file), buffer.byteLength].join("|")
            """
        )
        #expect(result == .value("true|true|true|true|true|true|plain|12|a/b|true|true|3"))
    }

    @Test func binaryObjectsRoundTripWithWorkerRealmPrototypes() async throws {
        let context = JSContext()
        let mailbox = WorkerMailbox()
        let worker = DedicatedWorkerRuntime(emit: { try mailbox.send($0) })
        defer {
            mailbox.close()
            worker.terminate()
            context.invalidate()
        }
        ScriptBlob.install(in: context, streams: ScriptStreams.install(in: context))
        let value = try context.evaluate(
            """
            const file = new File([new Uint8Array([0, 255])], "x", {type: "C/D", lastModified: -5});
            const blob = new Blob(["a", file]);
            [blob, file, file]
            """
        )
        #expect(throws: JSStructuredCloneError.maximumByteCountExceeded) {
            try context.serializeStructuredClone(value, limits: .init(maximumBytes: 4))
        }
        let clone = try context.serializeStructuredClone(value)
        let bare = JSContext()
        defer { bare.invalidate() }
        #expect(throws: JSStructuredCloneError.unsupportedValue) {
            try bare.reconstructStructuredClone(clone)
        }
        _ = await worker.run(
            """
            onmessage = e => {
              const [b, f, alias] = e.data;
              if (b instanceof Blob && !(b instanceof File) && f instanceof File && f === alias)
                postMessage([b, f, alias, f.slice(1)]);
            };
            """
        )
        worker.post(clone)
        _ = await worker.run("void 0")
        guard case .message(let reply) = mailbox.take() else {
            Issue.record("Missing worker response")
            return
        }
        context.setGlobal("reply", value: try context.reconstructStructuredClone(reply))
        try context.evaluate(
            """
            const [b, f, alias, slice] = reply;
            let result;
            Promise.all([b.bytes(), f.bytes(), slice.bytes()]).then(([x, y, z]) => {
              result = [b instanceof Blob, f instanceof File, f === alias, f !== file, f.name, f.type,
                f.lastModified, ...x, ...y, ...z].join("|");
            });
            """
        )
        try context.performMicrotaskCheckpoint()
        #expect(
            try context.evaluate("result").description == "true|true|true|true|x|c/d|-5|97|0|255|0|255|255"
        )
    }

    @Test func snapshotsPartsAfterOptionsAndReturnsIndependentReads() async throws {
        let page = Page(
            html: #"""
                <script>
                  const source = new Uint8Array([0, 1, 66, 67]);
                  const detached = new Uint8Array([90]);
                  const parts = new Set([detached, new Blob(["\uFEFFé"]), source.subarray(1, 2),
                    new DataView(source.buffer, 2, 1), new Uint8Array([68]).buffer, "\r\n\uD800"]);
                  const blob = new Blob(parts, {
                    get type() {
                      source[1] = 65;
                      structuredClone(detached.buffer, {transfer: [detached.buffer]});
                      return "Text/Test";
                    },
                    endings: "native"
                  });
                  source.fill(0);
                  (async () => {
                    const first = await blob.bytes();
                    first.fill(0);
                    const buffer = await blob.arrayBuffer();
                    const response = new Response(blob);
                    const request = new Request("/upload", {method: "POST", body: blob});
                    document.title = [blob.size, blob.type, first instanceof Uint8Array,
                      buffer instanceof ArrayBuffer, new Uint8Array(buffer)[4], (await blob.text()).replace("\n", "~"),
                      response.headers.get("content-type"), (await response.text()).replace("\n", "~"),
                      request.headers.get("content-type"), (await request.bytes())[6]].join("|");
                  })();
                </script>
                """#,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "12|text/test|true|true|169|éABD~�|text/test|éABD~�|text/test|66")
    }

    @Test func slicingClampsByteOffsetsAndNormalizesEachType() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            #"""
            class Part extends Blob {}
            const original = new Part(["é", 123, null], {type: "A/B"});
            const middle = original.slice(1.5, -4, " C/D ");
            [Object.prototype.toString.call(original), original instanceof Blob,
             middle instanceof Part, middle.size, middle.type, original.slice().type,
             original.slice(-Infinity, Infinity, "A\nB").type, original.slice(4, 2).size,
             original.slice(-2).size, new Blob().size].join("|")
            """#
        )
        #expect(result == .value("[object Blob]|true|false|3| c/d |||0|2|0"))
        _ = await worker.run("let value; middle.text().then(text => value = text)")
        #expect(await worker.run("value") == .value("123"))
    }

    @Test func rejectsInvalidArgumentsAndUnbrandedReceivers() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            function fails(f) { try { f(); } catch (error) { return error instanceof TypeError; } }
            const fake = Object.create(Blob.prototype);
            let rejected = false;
            fake.bytes().catch(error => rejected = error instanceof TypeError);
            [() => Blob(), () => new Blob("x"), () => new Blob({length: 0}), () => new Blob([Symbol()]),
             () => new Blob([], {endings: "other"}), () => new Blob([], 1), () => fake.size,
             () => fake.slice(), () => fake.stream()].every(fails) && !rejected
            """
        )
        #expect(result == .value("true"))
        #expect(await worker.run("rejected") == .value("true"))
    }

    @Test func filesInheritBlobReadsAndSlicesDropFileMetadata() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            #"""
            const file = new File([new Blob(["ok"])], "a/\uD800", {type: "A/B", lastModified: -4.8});
            const part = file.slice();
            const getter = Object.getOwnPropertyDescriptor(File.prototype, "name").get;
            function fails(f) { try { f(); } catch (error) { return error instanceof TypeError; } }
            [file instanceof Blob, file instanceof File, file.name, file.size, file.type,
             file.lastModified, part instanceof File, part instanceof Blob, fails(() => getter.call(part)),
             fails(() => new File([])), fails(() => new File(undefined, "a"))].join("|")
            """#
        )
        #expect(result == .value("true|true|a/�|2|a/b|-4|false|true|true|true|true"))
        _ = await worker.run("let value; new Blob([file, part]).text().then(text => value = text)")
        #expect(await worker.run("value") == .value("okok"))
    }

    @Test func streamsReturnFreshReadersAndCloseAtEnd() async {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        _ = await worker.run(
            """
            let result;
            (async () => {
              const blob = new Blob(["Hi"]);
              const stream = blob.stream(), reader = stream.getReader();
              const first = await reader.read();
              first.value[0] = 0;
              const next = await blob.stream().getReader().read();
              result = [stream instanceof ReadableStream, next.value instanceof Uint8Array,
                [...next.value].join(), (await reader.read()).done, (await new Blob().stream().getReader().read()).done,
                (await blob.textStream().getReader().read()).value].join("|");
            })();
            """
        )
        let result = await worker.run("result")
        #expect(result == .value("true|true|72,105|true|true|Hi"))
    }
}
