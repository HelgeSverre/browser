import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Compression streams brotli format")
struct CompressionStreamBrotliTests {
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

    @Test func roundTripsEmptyMultiChunkLargeAndIncompressibleBrotliPayloads() throws {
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
              const cs = new CompressionStream("brotli");
              const writer = cs.writable.getWriter();
              const reading = collect(cs.readable);
              for (const chunk of chunks) {
                await writer.write(chunk);
              }
              await writer.close();
              return await reading;
            }

            async function decompressChunks(chunks) {
              const ds = new DecompressionStream("brotli");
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
              for (let i = 0; i < a.byteLength; i++) {
                if (a[i] !== b[i]) return false;
              }
              return true;
            }

            (async () => {
              // 1. Empty payload and explicit zero-length view
              const emptyCompressed = await compressChunks([]);
              const emptyDecompressed = await decompressChunks([emptyCompressed.bytes]);
              const zeroViewCompressed = await compressChunks([new Uint8Array(0)]);
              const zeroViewDecompressed = await decompressChunks([zeroViewCompressed.bytes]);

              // 2. Multi-chunk views compressed, then decompressed byte-by-byte
              const backing = new Uint8Array([99, 10, 20, 30, 40, 50, 60, 70, 88]);
              const expectedViews = new Uint8Array([10, 20, 30, 40, 50, 60, 70, 71]);
              const viewsCompressed = await compressChunks([
                backing.subarray(1, 4),
                new Uint8Array(0),
                new DataView(backing.buffer, 4, 3),
                new Uint8Array([70, 71]).buffer,
              ]);
              const byteByByte = [];
              for (let i = 0; i < viewsCompressed.bytes.byteLength; i++) {
                byteByByte.push(viewsCompressed.bytes.subarray(i, i + 1));
              }
              const viewsDecompressed = await decompressChunks(byteByByte);

              // 3. Large highly compressible payload (256 KiB repeated pattern -> multiple output chunks)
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

              // 4. Incompressible pseudo-random payload (48 KiB)
              const binaryWords = new Uint32Array(12 * 1024);
              let state = 0x87654321;
              for (let i = 0; i < binaryWords.length; i++) {
                state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
                binaryWords[i] = state;
              }
              const binary = new Uint8Array(binaryWords.buffer);
              const binaryCompressed = await compressChunks([binary]);
              const binaryDecompressed = await decompressChunks([binaryCompressed.bytes]);

              // 5. Known RFC 7932 vector for "hello"
              const rfcHello = new Uint8Array([0x0b, 0x02, 0x80, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x03]);
              const decodedRfc = await decompressChunks([rfcHello]);

              passed =
                emptyCompressed.bytes.byteLength > 0 &&
                emptyDecompressed.bytes.byteLength === 0 &&
                emptyDecompressed.chunkCount === 0 &&
                zeroViewDecompressed.bytes.byteLength === 0 &&
                equal(viewsDecompressed.bytes, expectedViews) &&
                largeCompressed.bytes.byteLength < 8192 &&
                largeDecompressed.chunkCount > 1 &&
                equal(largeDecompressed.bytes, large) &&
                binaryCompressed.chunkCount > 1 &&
                equal(binaryDecompressed.bytes, binary) &&
                String.fromCharCode(...decodedRfc.bytes) === "hello";
            })();
            """
        )
    }

    @Test func pipeThroughChainsBrotliCompressionAndDecompression() throws {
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
                .pipeThrough(new CompressionStream("brotli"))
                .pipeThrough(new DecompressionStream("brotli"));

              const reader = piped.getReader();
              const out = [];
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                for (const b of value) out.push(b);
              }

              const blobStream = new Blob(["one-", "two-", "three"])
                .stream()
                .pipeThrough(new CompressionStream("brotli"))
                .pipeThrough(new DecompressionStream("brotli"));
              const blobReader = blobStream.getReader();
              const blobBytes = [];
              while (true) {
                const { value, done } = await blobReader.read();
                if (done) break;
                for (const b of value) blobBytes.push(b);
              }

              passed =
                out.join(",") === "1,2,3,4,5,6,7,8,9,10,11,12" &&
                String.fromCharCode(...blobBytes) === "one-two-three";
            })();
            """
        )
    }

    @Test func rejectsCorruptTruncatedAndTrailingGarbageBrotliStreams() throws {
        try check(
            """
            async function compress(bytes) {
              const cs = new CompressionStream("brotli");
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
              const ds = new DecompressionStream("brotli");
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
              const payload = new Uint8Array(256);
              for (let i = 0; i < payload.byteLength; i++) payload[i] = (i * 7) & 0xff;
              const valid = await compress(payload);

              const emptyRes = await runDecompress([]);
              const truncatedEnd = await runDecompress([valid.subarray(0, valid.byteLength - 1)]);
              const truncatedMid = await runDecompress([valid.subarray(0, Math.floor(valid.byteLength / 2))]);
              const corruptRes = await runDecompress([new Uint8Array([0xff, 0xff, 0xff, 0xff, 0xff, 0xff])]);

              const withTrailing = new Uint8Array(valid.byteLength + 1);
              withTrailing.set(valid, 0);
              withTrailing[valid.byteLength] = 0x00;
              const trailingSameChunk = await runDecompress([withTrailing]);
              const trailingNextChunk = await runDecompress([valid, new Uint8Array([0x01])]);

              const concatenated = new Uint8Array(valid.byteLength * 2);
              concatenated.set(valid, 0);
              concatenated.set(valid, valid.byteLength);
              const concatRes = await runDecompress([concatenated]);

              const emptyTrailing = await runDecompress([valid, new Uint8Array(0)]);

              const mustFail = [
                emptyRes,
                truncatedEnd,
                truncatedMid,
                corruptRes,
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

    @Test func worksInWindowAndDedicatedWorkerRealmsAndCleansUpOnCancel() async throws {
        let script = """
            (async () => {
              const input = new Uint8Array([66, 114, 111, 116, 108, 105, 45, 79, 75]);
              const stream = new ReadableStream({
                start(c) { c.enqueue(input); c.close(); }
              });
              const out = stream
                .pipeThrough(new CompressionStream("brotli"))
                .pipeThrough(new DecompressionStream("brotli"));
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

        let page = Page(
            html: "<script>\(script).then(text => { document.title = text; });</script>",
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "Brotli-OK")

        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        _ = await worker.run("self.result = ''; \(script).then(t => { self.result = t; });")
        #expect(await worker.run("self.result") == .value("Brotli-OK"))

        weak var realm: JSContext?
        do {
            let context = JSContext()
            realm = context
            ScriptStreams.install(in: context)
            try context.evaluate(
                """
                const cs = new CompressionStream("brotli");
                const ds = new DecompressionStream("brotli");
                cs.readable.cancel("stop");
                ds.writable.abort("abort");
                """
            )
            let checkpoint = try context.performMicrotaskCheckpoint()
            #expect(checkpoint.uncaughtErrors.isEmpty)
            context.invalidate()
        }
        #expect(realm == nil)
    }
}
