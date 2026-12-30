import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("TextEncodingStreams")
struct TextEncodingStreamTests {
    private func check(_ program: String) throws {
        let context = JSContext()
        defer { context.invalidate() }
        ScriptStreams.install(in: context)
        TextEncodingStreams.install(in: context)
        try context.evaluate("let passed = false;\n" + program)
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(checkpoint.pendingJobs == 0)
        #expect(try context.evaluate("passed").description == "true")
    }

    @Test func constructorsPrototypesTagsAndReceiverBrandsFollowWebIDL() throws {
        try check(
            """
            function throwsType(fn) {
              try { fn(); return false; } catch (e) { return e instanceof TypeError; }
            }
            function throwsRange(fn) {
              try { fn(); return false; } catch (e) { return e instanceof RangeError; }
            }

            const tes = new TextEncoderStream();
            const tds = new TextDecoderStream();
            const tdsUtf16 = new TextDecoderStream("utf-16", { fatal: true, ignoreBOM: true });
            const tdsWin = new TextDecoderStream("  LATIN1\\r\\n", { fatal: 1, ignoreBOM: 0 });
            const tdsNullOpts = new TextDecoderStream("utf-16be", null);
            const ts = new TransformStream();

            const tesEncodingDesc = Object.getOwnPropertyDescriptor(TextEncoderStream.prototype, "encoding");
            const tesReadDesc = Object.getOwnPropertyDescriptor(TextEncoderStream.prototype, "readable");
            const tesWriteDesc = Object.getOwnPropertyDescriptor(TextEncoderStream.prototype, "writable");
            const tdsEncodingDesc = Object.getOwnPropertyDescriptor(TextDecoderStream.prototype, "encoding");
            const tdsFatalDesc = Object.getOwnPropertyDescriptor(TextDecoderStream.prototype, "fatal");
            const tdsIgnoreDesc = Object.getOwnPropertyDescriptor(TextDecoderStream.prototype, "ignoreBOM");
            const tdsReadDesc = Object.getOwnPropertyDescriptor(TextDecoderStream.prototype, "readable");
            const tdsWriteDesc = Object.getOwnPropertyDescriptor(TextDecoderStream.prototype, "writable");

            class SubEncoder extends TextEncoderStream {}
            class SubDecoder extends TextDecoderStream {}
            const subEnc = new SubEncoder();
            const subDec = new SubDecoder("UTF8");

            // Object.prototype pollution must not interfere with internal transformer records.
            Object.prototype.start = () => { throw new Error("polluted"); };
            Object.prototype.readableType = "bytes";
            let pollutionSafe = false;
            try {
              const e = new TextEncoderStream();
              const d = new TextDecoderStream();
              pollutionSafe = e.readable instanceof ReadableStream && d.readable instanceof ReadableStream;
            } finally {
              delete Object.prototype.start;
              delete Object.prototype.readableType;
            }

            // Replacing global TransformStream or its prototype getters must not break construction.
            const origTransform = globalThis.TransformStream;
            globalThis.TransformStream = function() { throw new Error("hijacked"); };
            const origReadDesc = Object.getOwnPropertyDescriptor(origTransform.prototype, "readable");
            Object.defineProperty(origTransform.prototype, "readable", {
              get() { throw new Error("hijacked getter"); },
              configurable: true,
            });
            let intrinsicSafe = false;
            try {
              const e = new TextEncoderStream();
              const d = new TextDecoderStream();
              intrinsicSafe = e.readable instanceof ReadableStream && d.readable instanceof ReadableStream;
            } finally {
              globalThis.TransformStream = origTransform;
              Object.defineProperty(origTransform.prototype, "readable", origReadDesc);
            }

            // Invalid labels throw RangeError.
            const badLabels = ["", "   ", "unknown-encoding", "replacement", "\\u000Butf-8", "\\u212Aoi8-r"];

            // Option read order follows WebIDL lexicographical order (fatal before ignoreBOM).
            const optOrder = [];
            new TextDecoderStream("utf-8", {
              get ignoreBOM() { optOrder.push("ignoreBOM"); return false; },
              get fatal() { optOrder.push("fatal"); return false; },
            });

            const checks = [
              TextEncoderStream.length === 0,
              TextDecoderStream.length === 0,
              Object.getPrototypeOf(TextEncoderStream.prototype) === Object.prototype,
              Object.getPrototypeOf(TextDecoderStream.prototype) === Object.prototype,
              tes instanceof TextEncoderStream,
              !(tes instanceof TransformStream),
              tds instanceof TextDecoderStream,
              !(tds instanceof TransformStream),
              subEnc instanceof SubEncoder && subEnc instanceof TextEncoderStream,
              subDec instanceof SubDecoder && subDec instanceof TextDecoderStream,
              subDec.encoding === "utf-8",
              Object.prototype.toString.call(tes) === "[object TextEncoderStream]",
              Object.prototype.toString.call(tds) === "[object TextDecoderStream]",
              tes.encoding === "utf-8",
              tes.readable instanceof ReadableStream && tes.writable instanceof WritableStream,
              tes.readable === tes.readable && tes.writable === tes.writable,
              tds.encoding === "utf-8" && tds.fatal === false && tds.ignoreBOM === false,
              tds.readable instanceof ReadableStream && tds.writable instanceof WritableStream,
              tds.readable === tds.readable && tds.writable === tds.writable,
              tdsUtf16.encoding === "utf-16le" && tdsUtf16.fatal === true && tdsUtf16.ignoreBOM === true,
              tdsWin.encoding === "windows-1252" && tdsWin.fatal === true && tdsWin.ignoreBOM === false,
              tdsNullOpts.encoding === "utf-16be" && tdsNullOpts.fatal === false && tdsNullOpts.ignoreBOM === false,
              typeof tesEncodingDesc.get === "function" && tesEncodingDesc.set === undefined,
              typeof tesReadDesc.get === "function" && tesReadDesc.set === undefined,
              typeof tesWriteDesc.get === "function" && tesWriteDesc.set === undefined,
              typeof tdsEncodingDesc.get === "function" && tdsEncodingDesc.set === undefined,
              typeof tdsFatalDesc.get === "function" && tdsFatalDesc.set === undefined,
              typeof tdsIgnoreDesc.get === "function" && tdsIgnoreDesc.set === undefined,
              typeof tdsReadDesc.get === "function" && tdsReadDesc.set === undefined,
              typeof tdsWriteDesc.get === "function" && tdsWriteDesc.set === undefined,
              // Calling without new
              throwsType(() => TextEncoderStream()),
              throwsType(() => TextDecoderStream()),
              // Invalid labels & options
              badLabels.every(l => throwsRange(() => new TextDecoderStream(l))),
              throwsType(() => new TextDecoderStream("utf-8", 42)),
              throwsType(() => new TextDecoderStream("utf-8", "bad")),
              optOrder.join(",") === "fatal,ignoreBOM",
              // Receiver brand checks on TextEncoderStream
              throwsType(() => tesEncodingDesc.get.call(tds)),
              throwsType(() => tesEncodingDesc.get.call(ts)),
              throwsType(() => tesEncodingDesc.get.call(Object.create(TextEncoderStream.prototype))),
              throwsType(() => tesEncodingDesc.get.call({})),
              throwsType(() => tesEncodingDesc.get.call(null)),
              throwsType(() => tesReadDesc.get.call(tds)),
              throwsType(() => tesReadDesc.get.call(Object.create(TextEncoderStream.prototype))),
              throwsType(() => tesWriteDesc.get.call(tds)),
              throwsType(() => tesWriteDesc.get.call({})),
              // Receiver brand checks on TextDecoderStream
              throwsType(() => tdsEncodingDesc.get.call(tes)),
              throwsType(() => tdsEncodingDesc.get.call(ts)),
              throwsType(() => tdsEncodingDesc.get.call(Object.create(TextDecoderStream.prototype))),
              throwsType(() => tdsFatalDesc.get.call(tes)),
              throwsType(() => tdsFatalDesc.get.call({})),
              throwsType(() => tdsIgnoreDesc.get.call(tes)),
              throwsType(() => tdsIgnoreDesc.get.call(null)),
              throwsType(() => tdsReadDesc.get.call(tes)),
              throwsType(() => tdsReadDesc.get.call(Object.create(TextDecoderStream.prototype))),
              throwsType(() => tdsWriteDesc.get.call(tes)),
              throwsType(() => tdsWriteDesc.get.call({})),
              pollutionSafe,
              intrinsicSafe,
            ];

            passed = checks.every(Boolean);
            """
        )
    }

    @Test func encoderStreamHandlesASCIIUTF8SurrogatesEmptyAndCoercedChunks() throws {
        try check(
            """
            async function encodeChunks(chunks) {
              const tes = new TextEncoderStream();
              const writer = tes.writable.getWriter();
              const reader = tes.readable.getReader();
              const out = [];
              let chunkCount = 0;
              const reading = (async () => {
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) break;
                  if (!(value instanceof Uint8Array) || value.byteLength === 0) {
                    throw new Error("expected non-empty Uint8Array chunk");
                  }
                  chunkCount++;
                  for (const b of value) out.push(b);
                }
              })();
              for (const chunk of chunks) {
                await writer.write(chunk);
              }
              await writer.close();
              await reading;
              return { bytes: out, chunkCount };
            }

            (async () => {
              const hex = arr => arr.map(b => b.toString(16).padStart(2, "0")).join(" ");

              // Empty stream & empty strings enqueue nothing
              const empty = await encodeChunks([]);
              const emptyStrings = await encodeChunks(["", ""]);

              // ASCII + multibyte UTF-8 (2-, 3-, 4-byte)
              const mixed = await encodeChunks(["A", "é", "€", "😀"]);

              // Split surrogate pair across chunks (including empty chunk in between)
              const splitPair = await encodeChunks(["\\uD83D", "\\uDE00"]);
              const splitAcrossEmpty = await encodeChunks(["\\uD83D", "", "\\uDE00"]);

              // Unpaired high surrogate followed by ASCII
              const highThenAscii = await encodeChunks(["\\uD800", "A"]);

              // Unpaired high surrogate followed by a valid surrogate pair
              const highThenPair = await encodeChunks(["\\uD800", "\\uD83D\\uDE00"]);

              // Trailing lone high surrogate at end of stream -> flush emits U+FFFD
              const trailingHigh = await encodeChunks(["hi", "\\uD800"]);

              // Lone low surrogate & reversed surrogates
              const loneLow = await encodeChunks(["\\uDC00"]);
              const reversed = await encodeChunks(["\\uDC00\\uD800"]);

              // WebIDL DOMString conversion (non-strings coerced via ToString)
              const coerced = await encodeChunks([42, null, undefined, { toString() { return "ok"; } }]);

              // Symbol fails ToString and errors the stream with TypeError
              const symStream = new TextEncoderStream();
              const symWriter = symStream.writable.getWriter();
              const symReader = symStream.readable.getReader();
              let symWriteErr = null, symReadErr = null;
              const symReading = symReader.read().catch(e => { symReadErr = e; });
              try {
                await symWriter.write(Symbol("x"));
              } catch (e) {
                symWriteErr = e;
              }
              await symReading;

              passed =
                empty.chunkCount === 0 &&
                emptyStrings.chunkCount === 0 &&
                hex(mixed.bytes) === "41 c3 a9 e2 82 ac f0 9f 98 80" &&
                hex(splitPair.bytes) === "f0 9f 98 80" &&
                hex(splitAcrossEmpty.bytes) === "f0 9f 98 80" &&
                hex(highThenAscii.bytes) === "ef bf bd 41" &&
                hex(highThenPair.bytes) === "ef bf bd f0 9f 98 80" &&
                hex(trailingHigh.bytes) === "68 69 ef bf bd" &&
                hex(loneLow.bytes) === "ef bf bd" &&
                hex(reversed.bytes) === "ef bf bd ef bf bd" &&
                hex(coerced.bytes) === "34 32 6e 75 6c 6c 75 6e 64 65 66 69 6e 65 64 6f 6b" &&
                symWriteErr instanceof TypeError &&
                symReadErr instanceof TypeError;
            })();
            """
        )
    }

    @Test func decoderStreamHandlesSplitUTF8UTF16BOMFatalAndSingleByte() throws {
        try check(
            """
            async function decodeChunks(label, options, chunks) {
              const tds = new TextDecoderStream(label, options);
              const writer = tds.writable.getWriter();
              const reader = tds.readable.getReader();
              let text = "";
              let chunkCount = 0;
              const reading = (async () => {
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) break;
                  if (typeof value !== "string" || value.length === 0) {
                    throw new Error("expected non-empty string chunk");
                  }
                  chunkCount++;
                  text += value;
                }
              })();
              for (const c of chunks) {
                await writer.write(c);
              }
              await writer.close();
              await reading;
              return { text, chunkCount };
            }

            async function decodeFailsTypeError(label, options, chunks) {
              const tds = new TextDecoderStream(label, options);
              const writer = tds.writable.getWriter();
              const reader = tds.readable.getReader();
              let readErr = null, writeErr = null;
              const reading = (async () => {
                while (true) {
                  const { done } = await reader.read();
                  if (done) break;
                }
              })().catch(e => { readErr = e; });
              const writing = (async () => {
                for (const c of chunks) await writer.write(c);
                await writer.close();
              })().catch(e => { writeErr = e; });
              await reading;
              await writing;
              return readErr instanceof TypeError && writeErr instanceof TypeError;
            }

            const oneByteChunks = bytes => bytes.map(b => new Uint8Array([b]));

            (async () => {
              // UTF-8 split across 1-byte chunks: "Aé€😀"
              const utf8Split = await decodeChunks(
                "utf-8",
                {},
                oneByteChunks([0x41, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80])
              );

              // UTF-8 empty chunk enqueues nothing
              const utf8Empty = await decodeChunks("utf-8", {}, [new Uint8Array(0)]);

              // UTF-8 BOM stripping vs ignoreBOM: true (split across 1-byte chunks)
              const bomBytes = [0xEF, 0xBB, 0xBF, 0x41, 0xEF, 0xBB, 0xBF];
              const utf8StripBOM = await decodeChunks("utf-8", {}, oneByteChunks(bomBytes));
              const utf8KeepBOM = await decodeChunks("utf-8", { ignoreBOM: true }, oneByteChunks(bomBytes));

              // UTF-8 truncated trailing sequence: non-fatal vs fatal
              const utf8TruncReplace = await decodeChunks("utf-8", {}, [new Uint8Array([0x41, 0xE2, 0x82])]);
              const utf8TruncFatal = await decodeFailsTypeError(
                "utf-8",
                { fatal: true },
                [new Uint8Array([0x41, 0xE2, 0x82])]
              );
              const utf8InvalidFatal = await decodeFailsTypeError(
                "utf-8",
                { fatal: true },
                [new Uint8Array([0xFF])]
              );

              // UTF-16LE split across 1-byte chunks: BOM + "A" + "😀" + second BOM
              const utf16LEBytes = [0xFF, 0xFE, 0x41, 0x00, 0x3D, 0xD8, 0x00, 0xDE, 0xFF, 0xFE];
              const utf16LEStrip = await decodeChunks("utf-16le", {}, oneByteChunks(utf16LEBytes));
              const utf16LEKeep = await decodeChunks("utf-16le", { ignoreBOM: true }, oneByteChunks(utf16LEBytes));

              // UTF-16BE split across 1-byte chunks: BOM + "A" + "😀"
              const utf16BEBytes = [0xFE, 0xFF, 0x00, 0x41, 0xD8, 0x3D, 0xDE, 0x00];
              const utf16BEStrip = await decodeChunks("utf-16be", {}, oneByteChunks(utf16BEBytes));
              const utf16BEKeep = await decodeChunks("utf-16be", { ignoreBOM: true }, oneByteChunks(utf16BEBytes));

              // UTF-16 unpaired surrogate followed by ASCII & truncated trailing byte
              const utf16Unpaired = await decodeChunks(
                "utf-16le",
                {},
                [new Uint8Array([0x00, 0xD8, 0x41, 0x00])]
              );
              const utf16TruncReplace = await decodeChunks("utf-16le", {}, [new Uint8Array([0x41, 0x00, 0x42])]);
              const utf16TruncFatal = await decodeFailsTypeError(
                "utf-16le",
                { fatal: true },
                [new Uint8Array([0x41, 0x00, 0x42])]
              );
              const utf16SurrogateFatal = await decodeFailsTypeError(
                "utf-16be",
                { fatal: true },
                [new Uint8Array([0xD8, 0x00]), new Uint8Array([0x00, 0x41])]
              );

              // Legacy single-byte: windows-1252 byte 0x80 -> €; unmapped byte in windows-1253
              const win1252 = await decodeChunks("windows-1252", {}, [new Uint8Array([0x80, 0x41])]);
              const win1252BOM = await decodeChunks("windows-1252", {}, [new Uint8Array([0xEF, 0xBB, 0xBF])]);
              const win1253Replace = await decodeChunks("windows-1253", {}, [new Uint8Array([0xAA])]);
              const win1253Fatal = await decodeFailsTypeError(
                "windows-1253",
                { fatal: true },
                [new Uint8Array([0xAA])]
              );

              // BufferSource view variants (ArrayBuffer, DataView, sliced Uint8Array)
              const backing = new Uint8Array([0xFF, 0x61, 0x62, 0x63, 0x64, 0xFF]);
              const views = await decodeChunks("utf-8", {}, [
                backing.subarray(1, 3),
                new DataView(backing.buffer, 3, 2),
                new Uint8Array([0x65]).buffer,
              ]);

              // Non-BufferSource chunks and detached buffers reject with TypeError
              const detached = new Uint8Array([65, 66]);
              detached.buffer.transfer();
              const badChunks = ["hello", 42, {}, null, undefined, [65], detached, detached.buffer];
              const badRejected = await Promise.all(
                badChunks.map(chunk => decodeFailsTypeError("utf-8", {}, [chunk]))
              );

              passed =
                utf8Split.text === "Aé€😀" &&
                utf8Empty.chunkCount === 0 &&
                utf8StripBOM.text === "A\\uFEFF" &&
                utf8KeepBOM.text === "\\uFEFFA\\uFEFF" &&
                utf8TruncReplace.text === "A\\uFFFD" &&
                utf8TruncFatal &&
                utf8InvalidFatal &&
                utf16LEStrip.text === "A😀\\uFEFF" &&
                utf16LEKeep.text === "\\uFEFFA😀\\uFEFF" &&
                utf16BEStrip.text === "A😀" &&
                utf16BEKeep.text === "\\uFEFFA😀" &&
                utf16Unpaired.text === "\\uFFFDA" &&
                utf16TruncReplace.text === "A\\uFFFD" &&
                utf16TruncFatal &&
                utf16SurrogateFatal &&
                win1252.text === "€A" &&
                win1252BOM.text === "ï»¿" &&
                win1253Replace.text === "\\uFFFD" &&
                win1253Fatal &&
                views.text === "abcde" &&
                badRejected.every(Boolean);
            })();
            """
        )
    }

    @Test func pipeThroughRoundTripsTextEncoderStreamAndTextDecoderStream() throws {
        try check(
            """
            (async () => {
              const source = new ReadableStream({
                start(controller) {
                  controller.enqueue("Hello, ");
                  controller.enqueue("café ");
                  controller.enqueue("日本語 ");
                  controller.enqueue("\\uD83D");
                  controller.enqueue("\\uDE00!");
                  controller.close();
                }
              });

              const reader = source
                .pipeThrough(new TextEncoderStream())
                .pipeThrough(new TextDecoderStream())
                .getReader();

              let out = "";
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                out += value;
              }
              passed = out === "Hello, café 日本語 😀!";
            })();
            """
        )
    }

    @Test(arguments: [false, true])
    func streamOperationsKeepTheirCreatorsRealm(detach: Bool) async throws {
        let page = Page(
            html: """
                <body><script>
                const f = document.body.appendChild(document.createElement("iframe"));
                const other = f.contentWindow;
                const codec = new other.TextEncoderStream();
                const bytes = other.Uint8Array;
                const record = other.Object;
                const writer = codec.writable.getWriter();
                const reader = codec.readable.getReader();
                async function run() {
                    if (\(detach)) {
                        const reading = reader.read();
                        await writer.ready;
                        f.remove();
                        await writer.write("w");
                        await writer.close();
                        return [(await reading).value[0], (await reader.read()).done].join("/");
                    }
                    const get = Object.getOwnPropertyDescriptor(TextEncoderStream.prototype, "readable").get;
                    if (get.call(codec) !== codec.readable) return "changed stream";
                    const reading = ReadableStreamDefaultReader.prototype.read.call(reader);
                    await WritableStreamDefaultWriter.prototype.write.call(writer, "z");
                    const result = await reading;
                    await WritableStreamDefaultWriter.prototype.close.call(writer);
                    return [result instanceof record, result.value instanceof bytes, result.value[0]].join("/");
                }
                run().then(value => document.title = value, error => document.title = String(error));
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        while page.nextTaskDeadline != nil { _ = try await page.runDueTask(session: session) }
        #expect(page.title == (detach ? "119/true" : "true/true/122"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func exposedAndFunctionalInWindowAndDedicatedWorkerRealms() async throws {
        let script = """
            (async () => {
              const source = new ReadableStream({
                start(c) {
                  c.enqueue("stream-");
                  c.enqueue("\\uD83D");
                  c.enqueue("\\uDE80");
                  c.close();
                }
              });
              const reader = source
                .pipeThrough(new TextEncoderStream())
                .pipeThrough(new TextDecoderStream())
                .getReader();
              let text = "";
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                text += value;
              }
              const euro = new TextDecoderStream("windows-1252");
              const w = euro.writable.getWriter();
              const r = euro.readable.getReader();
              const reading = r.read();
              await w.write(new Uint8Array([0x80]));
              await w.close();
              const { value: euroText } = await reading;
              return text + "|" + euro.encoding + "|" + euroText;
            })()
            """

        // Window realm
        let page = Page(
            html: """
                <script>
                  \(script).then(text => { document.title = text; });
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "stream-🚀|windows-1252|€")

        // DedicatedWorker realm
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        _ = await worker.run("self.result = ''; \(script).then(t => { self.result = t; });")
        #expect(await worker.run("self.result") == .value("stream-🚀|windows-1252|€"))
    }
}
