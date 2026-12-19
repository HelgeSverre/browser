import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Compression streams")
struct CompressionStreamTests {
    private func check(_ program: String) throws {
        let context = JSContext()
        defer { context.invalidate() }
        ScriptBlob.install(in: context, streams: ScriptStreams.install(in: context))
        try context.evaluate("let passed = false;\n" + program)
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors.isEmpty)
        #expect(checkpoint.pendingJobs == 0)
        #expect(try context.evaluate("passed").description == "true")
    }

    @Test(arguments: ["gzip", "deflate", "deflate-raw"])
    func roundTripsEmptyTinyMultiChunkViewsLargeAndIncompressiblePayloads(_ format: String) throws {
        try check(
            """
            async function collect(readable) {
              const reader = readable.getReader();
              const chunks = [];
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                if (!(value instanceof Uint8Array) || value.byteLength === 0) {
                  throw new Error("expected non-empty Uint8Array chunk");
                }
                chunks.push(value);
              }
              const total = chunks.reduce((sum, c) => sum + c.byteLength, 0);
              const out = new Uint8Array(total);
              let offset = 0;
              for (const c of chunks) {
                out.set(c, offset);
                offset += c.byteLength;
              }
              return { bytes: out, chunkCount: chunks.length };
            }

            async function compressChunks(chunks) {
              const cs = new CompressionStream("\(format)");
              const writer = cs.writable.getWriter();
              const reading = collect(cs.readable);
              for (const chunk of chunks) {
                await writer.write(chunk);
              }
              await writer.close();
              return await reading;
            }

            async function decompressChunks(chunks) {
              const ds = new DecompressionStream("\(format)");
              const writer = ds.writable.getWriter();
              const reading = collect(ds.readable);
              for (const chunk of chunks) {
                await writer.write(chunk);
              }
              await writer.close();
              return await reading;
            }

            function equal(a, b) {
              if (a.byteLength !== b.byteLength) return false;
              const words = a.byteLength >>> 2;
              if (words > 0) {
                const aw = new Uint32Array(a.buffer, a.byteOffset, words);
                const bw = new Uint32Array(b.buffer, b.byteOffset, words);
                for (let i = 0; i < words; i++) {
                  if (aw[i] !== bw[i]) return false;
                }
              }
              for (let i = words << 2; i < a.byteLength; i++) {
                if (a[i] !== b[i]) return false;
              }
              return true;
            }

            (async () => {
              // 1. Empty stream (no writes) and explicit empty view
              const emptyCompressed = await compressChunks([]);
              const emptyDecompressed = await decompressChunks([emptyCompressed.bytes]);
              const zeroViewCompressed = await compressChunks([new Uint8Array(0)]);
              const zeroViewDecompressed = await decompressChunks([zeroViewCompressed.bytes]);

              // 2. Tiny single-byte payload
              const tiny = new Uint8Array([0x42]);
              const tinyCompressed = await compressChunks([tiny]);
              const tinyDecompressed = await decompressChunks([tinyCompressed.bytes]);

              // 3. BufferSource views (ArrayBuffer, sliced Uint8Array, DataView, Int16Array, empty view)
              const backing = new Uint8Array([99, 10, 20, 30, 40, 50, 60, 70, 88]);
              const sliceView = backing.subarray(1, 4); // [10, 20, 30]
              const dataView = new DataView(backing.buffer, 4, 3); // [40, 50, 60]
              const tailBuf = new Uint8Array([70, 71]).buffer;
              const expectedViews = new Uint8Array([10, 20, 30, 40, 50, 60, 70, 71]);
              const viewsCompressed = await compressChunks([
                sliceView,
                new Uint8Array(0),
                dataView,
                new DataView(backing.buffer, 2, 0),
                tailBuf,
              ]);
              // Feed compressed stream 1 byte at a time into DecompressionStream
              const byteByByte = [];
              for (let i = 0; i < viewsCompressed.bytes.byteLength; i++) {
                byteByByte.push(viewsCompressed.bytes.subarray(i, i + 1));
              }
              const viewsDecompressed = await decompressChunks(byteByByte);

              // 4. Large highly compressible payload (256 KiB repeated pattern -> multiple output chunks)
              const large = new Uint8Array(256 * 1024);
              for (let i = 0; i < 64; i++) large[i] = i + 32;
              for (let size = 64; size < large.byteLength; size *= 2) {
                large.set(large.subarray(0, size), size);
              }
              const largeCompressed = await compressChunks([
                large.subarray(0, 100000),
                large.subarray(100000, 200000),
                large.subarray(200000),
              ]);
              const largeDecompressed = await decompressChunks([largeCompressed.bytes]);

              // 5. Binary incompressible pseudo-random payload (48 KiB)
              const binaryWords = new Uint32Array(12 * 1024);
              let state = 0x12345678;
              for (let i = 0; i < binaryWords.length; i++) {
                state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
                binaryWords[i] = state;
              }
              const binary = new Uint8Array(binaryWords.buffer);
              const binaryCompressed = await compressChunks([binary]);
              const binaryDecompressed = await decompressChunks([binaryCompressed.bytes]);

              passed =
                emptyCompressed.bytes.byteLength > 0 &&
                emptyDecompressed.bytes.byteLength === 0 &&
                emptyDecompressed.chunkCount === 0 &&
                zeroViewDecompressed.bytes.byteLength === 0 &&
                equal(tinyDecompressed.bytes, tiny) &&
                equal(viewsDecompressed.bytes, expectedViews) &&
                largeCompressed.bytes.byteLength < 8192 &&
                largeDecompressed.chunkCount > 1 &&
                equal(largeDecompressed.bytes, large) &&
                binaryCompressed.chunkCount > 1 &&
                equal(binaryDecompressed.bytes, binary);
            })();
            """
        )
    }

    @Test func wireHeadersMatchFormatSpecificationsAndRejectMismatches() throws {
        try check(
            """
            async function compress(format, bytes) {
              const cs = new CompressionStream(format);
              const writer = cs.writable.getWriter();
              const chunks = [];
              const reader = cs.readable.getReader();
              const reading = (async () => {
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) break;
                  chunks.push(value);
                }
              })();
              if (bytes.byteLength > 0) await writer.write(bytes);
              await writer.close();
              await reading;
              const out = new Uint8Array(chunks.reduce((n, c) => n + c.byteLength, 0));
              let offset = 0;
              for (const c of chunks) { out.set(c, offset); offset += c.byteLength; }
              return out;
            }

            async function decompressRejectsTypeError(format, bytes) {
              const ds = new DecompressionStream(format);
              const writer = ds.writable.getWriter();
              const reader = ds.readable.getReader();
              const readAll = (async () => {
                while (true) {
                  const { done } = await reader.read();
                  if (done) break;
                }
              })();
              const writeAll = (async () => {
                await writer.write(bytes);
                await writer.close();
              })();
              let readErr = null, writeErr = null;
              try { await readAll; } catch (e) { readErr = e; }
              try { await writeAll; } catch (e) { writeErr = e; }
              return (readErr instanceof TypeError) && (writeErr instanceof TypeError);
            }

            async function decompressText(format, bytes) {
              const ds = new DecompressionStream(format);
              const writer = ds.writable.getWriter();
              const reader = ds.readable.getReader();
              const parts = [];
              const reading = (async () => {
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) break;
                  parts.push(...value);
                }
              })();
              await writer.write(bytes);
              await writer.close();
              await reading;
              return String.fromCharCode(...parts);
            }

            (async () => {
              const payload = new Uint8Array([104, 101, 108, 108, 111]); // "hello"
              const gz = await compress("gzip", payload);
              const zlib = await compress("deflate", payload);
              const raw = await compress("deflate-raw", payload);
              const rawEmpty = await compress("deflate-raw", new Uint8Array(0));

              const validGzipHeader = gz.byteLength >= 18 && gz[0] === 0x1f && gz[1] === 0x8b && gz[2] === 0x08;
              const validZlibHeader =
                zlib.byteLength >= 6 &&
                (zlib[0] & 0x0f) === 8 &&
                (zlib[0] >> 4) <= 7 &&
                (((zlib[0] << 8) | zlib[1]) % 31) === 0;
              const validRawEmpty = rawEmpty.byteLength === 2 && rawEmpty[0] === 0x03 && rawEmpty[1] === 0x00;
              const rawDistinct = !(raw[0] === 0x1f && raw[1] === 0x8b) && raw[0] !== 0x78;

              // Known RFC 1952 / RFC 1950 / RFC 1951 reference encodings of "hello"
              const rfcGzip = new Uint8Array([
                31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 203, 72, 205, 201, 201, 7, 0, 134, 166, 16, 54, 5, 0, 0, 0,
              ]);
              const rfcDeflate = new Uint8Array([120, 156, 203, 72, 205, 201, 201, 7, 0, 6, 44, 2, 21]);
              const rfcRaw = new Uint8Array([203, 72, 205, 201, 201, 7, 0]);
              const vectorsMatch =
                (await decompressText("gzip", rfcGzip)) === "hello" &&
                (await decompressText("deflate", rfcDeflate)) === "hello" &&
                (await decompressText("deflate-raw", rfcRaw)) === "hello";

              const mismatches = await Promise.all([
                decompressRejectsTypeError("deflate", gz),
                decompressRejectsTypeError("deflate-raw", gz),
                decompressRejectsTypeError("gzip", zlib),
                decompressRejectsTypeError("deflate-raw", zlib),
                decompressRejectsTypeError("gzip", raw),
                decompressRejectsTypeError("deflate", raw),
              ]);

              passed = validGzipHeader && validZlibHeader && validRawEmpty && rawDistinct &&
                vectorsMatch && mismatches.every(x => x === true);
            })();
            """
        )
    }

    @Test(arguments: ["gzip", "deflate", "deflate-raw"])
    func pipeThroughChainsCompressionAndDecompression(_ format: String) throws {
        try check(
            """
            (async () => {
              const source = new ReadableStream({
                start(controller) {
                  controller.enqueue(new Uint8Array([1, 2, 3, 4]));
                  controller.enqueue(new Uint8Array([5, 6, 7, 8]));
                  controller.enqueue(new Uint8Array([9, 10, 11, 12]));
                  controller.close();
                }
              });

              const piped = source
                .pipeThrough(new CompressionStream("\(format)"))
                .pipeThrough(new DecompressionStream("\(format)"));

              const reader = piped.getReader();
              const out = [];
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                for (const b of value) out.push(b);
              }

              const blobRoundTrip = await new Blob(["alpha-", "beta-", "gamma"])
                .stream()
                .pipeThrough(new CompressionStream("\(format)"))
                .pipeThrough(new DecompressionStream("\(format)"))
                .getReader()
                .read();

              passed =
                out.join(",") === "1,2,3,4,5,6,7,8,9,10,11,12" &&
                !blobRoundTrip.done &&
                blobRoundTrip.value instanceof Uint8Array &&
                String.fromCharCode(...blobRoundTrip.value) === "alpha-beta-gamma";
            })();
            """
        )
    }

    @Test func constructorsPrototypesAndReceiverBrandsFollowWebIDL() throws {
        try check(
            """
            function throwsType(fn) {
              try { fn(); return false; } catch (e) { return e instanceof TypeError; }
            }

            const cs = new CompressionStream("gzip");
            const ds = new DecompressionStream("deflate");
            const ts = new TransformStream();

            const csReadDesc = Object.getOwnPropertyDescriptor(CompressionStream.prototype, "readable");
            const csWriteDesc = Object.getOwnPropertyDescriptor(CompressionStream.prototype, "writable");
            const dsReadDesc = Object.getOwnPropertyDescriptor(DecompressionStream.prototype, "readable");
            const dsWriteDesc = Object.getOwnPropertyDescriptor(DecompressionStream.prototype, "writable");
            const tsReadDesc = Object.getOwnPropertyDescriptor(TransformStream.prototype, "readable");
            const tsWriteDesc = Object.getOwnPropertyDescriptor(TransformStream.prototype, "writable");

            class CustomCompression extends CompressionStream {}
            const sub = new CustomCompression({ toString() { return "deflate-raw"; } });

            let toStringError = false;
            try {
              new CompressionStream({ toString() { throw new RangeError("bad"); } });
            } catch (e) {
              toStringError = e instanceof RangeError;
            }

            // Object.prototype pollution must not interfere with internal transformer slots.
            Object.prototype.start = () => { throw new Error("polluted"); };
            Object.prototype.readableType = "bytes";
            let pollutionSafe = false;
            try {
              const clean = new CompressionStream("gzip");
              pollutionSafe = clean.readable instanceof ReadableStream;
            } finally {
              delete Object.prototype.start;
              delete Object.prototype.readableType;
            }

            const checks = [
              CompressionStream.length === 1,
              DecompressionStream.length === 1,
              Object.getPrototypeOf(CompressionStream.prototype) === Object.prototype,
              Object.getPrototypeOf(DecompressionStream.prototype) === Object.prototype,
              cs instanceof CompressionStream,
              !(cs instanceof TransformStream),
              ds instanceof DecompressionStream,
              !(ds instanceof TransformStream),
              sub instanceof CustomCompression && sub instanceof CompressionStream,
              Object.prototype.toString.call(cs) === "[object CompressionStream]",
              Object.prototype.toString.call(ds) === "[object DecompressionStream]",
              cs.readable instanceof ReadableStream && cs.writable instanceof WritableStream,
              cs.readable === cs.readable && cs.writable === cs.writable,
              ds.readable instanceof ReadableStream && ds.writable instanceof WritableStream,
              typeof csReadDesc.get === "function" && csReadDesc.set === undefined,
              typeof csWriteDesc.get === "function" && csWriteDesc.set === undefined,
              typeof dsReadDesc.get === "function" && dsReadDesc.set === undefined,
              typeof dsWriteDesc.get === "function" && dsWriteDesc.set === undefined,
              // Invalid formats & missing arguments
              throwsType(() => new CompressionStream()),
              throwsType(() => new DecompressionStream()),
              throwsType(() => new CompressionStream(undefined)),
              throwsType(() => new CompressionStream(null)),
              throwsType(() => new CompressionStream("")),
              throwsType(() => new CompressionStream("GZIP")),
              throwsType(() => new CompressionStream("br")),
              throwsType(() => new CompressionStream(Symbol("gzip"))),
              throwsType(() => new DecompressionStream("unknown")),
              toStringError,
              // Calling without new
              throwsType(() => CompressionStream("gzip")),
              throwsType(() => DecompressionStream("gzip")),
              // Receiver brand checks
              throwsType(() => csReadDesc.get.call(ds)),
              throwsType(() => csReadDesc.get.call(ts)),
              throwsType(() => csReadDesc.get.call(Object.create(CompressionStream.prototype))),
              throwsType(() => csReadDesc.get.call({})),
              throwsType(() => csReadDesc.get.call(null)),
              throwsType(() => csWriteDesc.get.call(ds)),
              throwsType(() => csWriteDesc.get.call(ts)),
              throwsType(() => dsReadDesc.get.call(cs)),
              throwsType(() => dsReadDesc.get.call(ts)),
              throwsType(() => dsReadDesc.get.call(Object.create(DecompressionStream.prototype))),
              throwsType(() => dsWriteDesc.get.call(cs)),
              throwsType(() => tsReadDesc.get.call(cs)),
              throwsType(() => tsWriteDesc.get.call(ds)),
              pollutionSafe,
            ];

            passed = checks.every(x => x === true);
            """
        )
    }

    @Test func rejectsNonBufferSourceChunksIncludingDetachedBuffers() throws {
        try check(
            """
            async function rejectsChunk(makeStream, chunk) {
              const stream = makeStream();
              const writer = stream.writable.getWriter();
              const reader = stream.readable.getReader();
              let writeErr = null, readErr = null;
              const reading = reader.read().catch(e => { readErr = e; });
              try {
                await writer.write(chunk);
              } catch (e) {
                writeErr = e;
              }
              await reading;
              return (writeErr instanceof TypeError) && (readErr instanceof TypeError);
            }

            (async () => {
              const detached = new Uint8Array([1, 2, 3]);
              detached.buffer.transfer();

              const badChunks = ["hello", 42, {}, null, undefined, [1, 2], detached, detached.buffer];
              const checks = [];
              for (const chunk of badChunks) {
                checks.push(await rejectsChunk(() => new CompressionStream("gzip"), chunk));
                checks.push(await rejectsChunk(() => new DecompressionStream("gzip"), chunk));
              }
              passed = checks.every(x => x === true);
            })();
            """
        )
    }

    @Test(arguments: ["gzip", "deflate", "deflate-raw"])
    func rejectsCorruptTruncatedAndTrailingGarbageInputs(_ format: String) throws {
        try check(
            """
            async function compress(bytes) {
              const cs = new CompressionStream("\(format)");
              const writer = cs.writable.getWriter();
              const reader = cs.readable.getReader();
              const chunks = [];
              const reading = (async () => {
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) break;
                  chunks.push(value);
                }
              })();
              await writer.write(bytes);
              await writer.close();
              await reading;
              const out = new Uint8Array(chunks.reduce((n, c) => n + c.byteLength, 0));
              let offset = 0;
              for (const c of chunks) { out.set(c, offset); offset += c.byteLength; }
              return out;
            }

            async function runDecompress(chunks) {
              const ds = new DecompressionStream("\(format)");
              const writer = ds.writable.getWriter();
              const reader = ds.readable.getReader();
              const readPromise = (async () => {
                let total = 0;
                while (true) {
                  const { value, done } = await reader.read();
                  if (done) return total;
                  total += value.byteLength;
                }
              })();
              const writePromise = (async () => {
                for (const c of chunks) {
                  await writer.write(c);
                }
                await writer.close();
              })();
              let readErr = null, writeErr = null, total = -1;
              try { total = await readPromise; } catch (e) { readErr = e; }
              try { await writePromise; } catch (e) { writeErr = e; }
              return { total, readErr, writeErr };
            }

            (async () => {
              const payload = new Uint8Array(128);
              for (let i = 0; i < payload.byteLength; i++) payload[i] = i & 0xff;
              const valid = await compress(payload);

              // 1. Completely empty input (truncated to 0 bytes)
              const emptyRes = await runDecompress([]);

              // 2. Truncated by 1 byte at the very end (cuts gzip trailer / adler32 / final deflate block)
              const truncatedEnd = await runDecompress([valid.subarray(0, valid.byteLength - 1)]);

              // 3. Truncated mid-stream
              const truncatedMid = await runDecompress([valid.subarray(0, Math.floor(valid.byteLength / 2))]);

              // 4. Corrupt bytes (flipped last byte - breaks CRC/ISIZE/Adler32 or deflate data)
              const flipped = new Uint8Array(valid);
              flipped[flipped.byteLength - 1] ^= 0xff;
              const corruptRes = await runDecompress([flipped]);

              // 5. Garbage bytes (invalid deflate block type 3 or invalid header)
              const garbageRes = await runDecompress([new Uint8Array([0xff, 0xff, 0xff, 0xff, 0xff, 0xff])]);

              // 6. Trailing garbage byte in the SAME chunk after valid compressed stream
              const withTrailing = new Uint8Array(valid.byteLength + 1);
              withTrailing.set(valid, 0);
              withTrailing[valid.byteLength] = 0x00;
              const trailingSameChunk = await runDecompress([withTrailing]);

              // 7. Trailing garbage byte in a SEPARATE chunk after valid compressed stream
              const trailingNextChunk = await runDecompress([valid, new Uint8Array([0x01])]);

              // 8. Concatenated second valid stream after first stream
              const concatenated = new Uint8Array(valid.byteLength * 2);
              concatenated.set(valid, 0);
              concatenated.set(valid, valid.byteLength);
              const concatRes = await runDecompress([concatenated]);

              // 9. Empty trailing Uint8Array(0) after valid stream is allowed
              const emptyTrailing = await runDecompress([valid, new Uint8Array(0)]);

              const mustFail = [
                emptyRes,
                truncatedEnd,
                truncatedMid,
                corruptRes,
                garbageRes,
                trailingSameChunk,
                trailingNextChunk,
                concatRes,
              ];

              passed =
                mustFail.every(r => r.readErr instanceof TypeError && r.writeErr instanceof TypeError) &&
                emptyTrailing.readErr === null &&
                emptyTrailing.writeErr === null &&
                emptyTrailing.total === payload.byteLength;
            })();
            """
        )
    }

    @Test func rejectsZlibPresetDictionaryStream() throws {
        try check(
            """
            (async () => {
              // RFC 1950 header with CM=8, CINFO=7, FDICT=1, FCHECK valid: (0x78 << 8 | 0xbb) % 31 === 0
              const presetDict = new Uint8Array([0x78, 0xbb, 0x00, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01]);
              const ds = new DecompressionStream("deflate");
              const writer = ds.writable.getWriter();
              const reader = ds.readable.getReader();
              let readErr = null, writeErr = null;
              const r = reader.read().catch(e => { readErr = e; });
              try {
                await writer.write(presetDict);
                await writer.close();
              } catch (e) {
                writeErr = e;
              }
              await r;
              passed = (readErr instanceof TypeError) && (writeErr instanceof TypeError);
            })();
            """
        )
    }

    @Test func exposedAndFunctionalInWindowAndDedicatedWorkerRealms() async throws {
        let script = """
            (async () => {
              const input = new Uint8Array([87, 101, 98, 45, 83, 116, 114, 101, 97, 109, 115]);
              const stream = new ReadableStream({
                start(c) { c.enqueue(input); c.close(); }
              });
              const out = stream
                .pipeThrough(new CompressionStream("gzip"))
                .pipeThrough(new DecompressionStream("gzip"));
              const reader = out.getReader();
              const parts = [];
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                parts.push(...value);
              }
              return String.fromCharCode(...parts);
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
        #expect(page.title == "Web-Streams")

        // DedicatedWorker realm
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        _ = await worker.run("self.result = ''; \(script).then(t => { self.result = t; });")
        #expect(await worker.run("self.result") == .value("Web-Streams"))
    }

    @Test(arguments: ["gzip", "deflate", "deflate-raw"])
    func writeAfterReadableCancelRejectsWithCancelReason(_ format: String) throws {
        try check(
            """
            async function verifyCancelThenWrite(makeStream, waitStart, chunk) {
              const stream = makeStream();
              const w = stream.writable.getWriter();
              const r = stream.readable.getReader();
              if (waitStart) {
                await Promise.resolve();
                await Promise.resolve();
              }
              const readP = r.read();
              const cancelP = r.cancel("stop");
              const writeP = w.write(chunk);
              const readRes = await readP;
              let cancelErr = null;
              try { await cancelP; } catch (e) { cancelErr = e; }
              let writeErr = null;
              try { await writeP; } catch (e) { writeErr = e; }
              let closedErr = null;
              try { await w.closed; } catch (e) { closedErr = e; }
              return readRes.done === true && cancelErr === null && writeErr === "stop" && closedErr === "stop";
            }

            (async () => {
              const bytes = new Uint8Array([1, 2, 3]);
              const results = await Promise.all([
                verifyCancelThenWrite(() => new CompressionStream("\(format)"), false, bytes),
                verifyCancelThenWrite(() => new CompressionStream("\(format)"), true, bytes),
                verifyCancelThenWrite(() => new DecompressionStream("\(format)"), true, bytes),
                verifyCancelThenWrite(() => new TransformStream(), true, bytes),
              ]);
              passed = results.every(x => x === true);
            })();
            """
        )
    }

    @Test func cancellationAndRealmInvalidationReleaseCompressionStreams() throws {
        weak var realm: JSContext?
        do {
            let context = JSContext()
            realm = context
            ScriptStreams.install(in: context)
            try context.evaluate(
                """
                const cs = new CompressionStream("gzip");
                const ds = new DecompressionStream("deflate");
                const cancelled = cs.readable.cancel("stop");
                const aborted = ds.writable.abort("abort");
                const idle = new CompressionStream("deflate-raw");
                """
            )
            let checkpoint = try context.performMicrotaskCheckpoint()
            #expect(checkpoint.uncaughtErrors.isEmpty)
            context.invalidate()
        }
        #expect(realm == nil)
    }
}
