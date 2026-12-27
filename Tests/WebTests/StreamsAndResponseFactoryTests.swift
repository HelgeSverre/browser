import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("Streams async iteration, ReadableStream.from, and Response factories")
struct StreamsAndResponseFactoryTests {
    private func runPage(_ script: String, url: String = "https://example.test/dir/page.html") async throws
        -> String
    {
        let session = BrowserSession()
        let page = Page(
            html: "<script>\(script)</script>",
            url: URL(string: url)!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != url || !$0.diagnostics.isEmpty
        }
        #expect(page.detailedDiagnosticSummary == nil)
        return page.title
    }

    @Test func asyncIteratorIdentityAndFullConsumption() async throws {
        let title = try await runPage(
            """
            (async () => {
              const same = ReadableStream.prototype[Symbol.asyncIterator] === ReadableStream.prototype.values;
              const stream = new ReadableStream({
                start(c) {
                  c.enqueue("a");
                  c.enqueue("b");
                  c.enqueue("c");
                  c.close();
                }
              });
              const it = stream.values();
              const selfSame = it[Symbol.asyncIterator]() === it;
              const collected = [];
              for await (const chunk of it) collected.push(chunk);
              const unlockedAfter = !stream.locked;
              const afterDone = await it.next();
              const stream2 = new ReadableStream({
                start(c) { c.enqueue(1); c.enqueue(2); c.close(); }
              });
              const collected2 = [];
              for await (const chunk of stream2) collected2.push(chunk);
              document.title = [
                same,
                selfSame,
                collected.join(""),
                unlockedAfter,
                afterDone.done && afterDone.value === undefined,
                collected2.join(","),
                !stream2.locked
              ].join("|");
            })().catch(e => { document.title = "ERR:" + e; });
            """
        )
        #expect(title == "true|true|abc|true|true|1,2|true")
    }

    @Test func earlyBreakCancelsByDefaultAndPreventCancelPreservesStream() async throws {
        let title = try await runPage(
            """
            (async () => {
              let cancelled = false;
              let cancelReason = "unset";
              const s1 = new ReadableStream({
                start(c) { c.enqueue(1); c.enqueue(2); c.enqueue(3); },
                cancel(r) { cancelled = true; cancelReason = r; }
              });
              const seen1 = [];
              for await (const chunk of s1) {
                seen1.push(chunk);
                break;
              }
              const s1Unlocked = !s1.locked;

              let cancelled2 = false;
              const s2 = new ReadableStream({
                start(c) { c.enqueue("x"); c.enqueue("y"); c.enqueue("z"); c.close(); },
                cancel() { cancelled2 = true; }
              });
              const seen2 = [];
              for await (const chunk of s2.values({ preventCancel: true })) {
                seen2.push(chunk);
                break;
              }
              const s2Unlocked = !s2.locked;
              const reader = s2.getReader();
              const rest = [];
              while (true) {
                const { value, done } = await reader.read();
                if (done) break;
                rest.push(value);
              }

              document.title = [
                seen1.join(","),
                cancelled,
                cancelReason === undefined,
                s1Unlocked,
                seen2.join(","),
                cancelled2,
                s2Unlocked,
                rest.join(",")
              ].join("|");
            })().catch(e => { document.title = "ERR:" + e; });
            """
        )
        #expect(title == "1|true|true|true|x|false|true|y,z")
    }

    @Test func lockedErroredAndInvalidReceiverBehavior() async throws {
        let title = try await runPage(
            """
            (async () => {
              let badReceiver = false;
              try { ReadableStream.prototype.values.call({}); }
              catch (e) { badReceiver = e instanceof TypeError; }

              let badOptions = false;
              try { new ReadableStream().values(123); }
              catch (e) { badOptions = e instanceof TypeError; }

              const lockedStream = new ReadableStream();
              const lock = lockedStream.getReader();
              let lockedThrows = false;
              try { lockedStream.values(); }
              catch (e) { lockedThrows = e instanceof TypeError; }
              lock.releaseLock();

              const errObj = new Error("boom");
              const errored = new ReadableStream({
                start(c) { c.error(errObj); }
              });
              let caughtSame = false;
              try {
                for await (const _ of errored) {}
              } catch (e) {
                caughtSame = e === errObj;
              }
              const erroredUnlocked = !errored.locked;

              // Serialized concurrent next() calls deliver chunks in order.
              const seq = new ReadableStream({
                start(c) { c.enqueue("p"); c.enqueue("q"); c.close(); }
              });
              const it = seq.values();
              const results = await Promise.all([it.next(), it.next(), it.next()]);
              const seqOut = results.map(r => r.done ? "DONE" : r.value).join(",");

              // Brand check on iterator next/return returns rejected promise.
              let nextBrand = false;
              try { await it.next.call({}); }
              catch (e) { nextBrand = e instanceof TypeError; }
              let retBrand = false;
              try { await it.return.call({}); }
              catch (e) { retBrand = e instanceof TypeError; }

              document.title = [
                badReceiver, badOptions, lockedThrows, caughtSame, erroredUnlocked,
                seqOut, nextBrand, retBrand
              ].join("|");
            })().catch(e => { document.title = "ERR:" + e; });
            """
        )
        #expect(title == "true|true|true|true|true|p,q,DONE|true|true")
    }

    @Test func readableStreamFromIterablesAndCancellation() async throws {
        let title = try await runPage(
            """
            (async () => {
              const fromArray = [];
              for await (const x of ReadableStream.from([10, 20, 30])) fromArray.push(x);

              function* syncGen() { yield "a"; yield Promise.resolve("b"); yield "c"; }
              const fromSync = [];
              for await (const x of ReadableStream.from(syncGen())) fromSync.push(x);

              async function* asyncGen() {
                yield 1;
                await Promise.resolve();
                yield 2;
              }
              const fromAsync = [];
              for await (const x of ReadableStream.from(asyncGen())) fromAsync.push(x);

              // Cancellation forwards reason to iterator.return(reason).
              let returnReason = null;
              let pulls = 0;
              const iterable = {
                [Symbol.asyncIterator]() {
                  return {
                    async next() { return { value: ++pulls, done: false }; },
                    async return(reason) { returnReason = reason; return { value: undefined, done: true }; }
                  };
                }
              };
              const s = ReadableStream.from(iterable);
              const pulledBeforeRead = pulls;
              const r = s.getReader();
              const first = await r.read();
              await r.cancel("stop-now");

              // Non-object return() result rejects cancel().
              const badReturn = ReadableStream.from({
                [Symbol.asyncIterator]() {
                  return {
                    async next() { return { value: 1, done: false }; },
                    async return() { return 42; }
                  };
                }
              });
              let badReturnErr = false;
              try { await badReturn.cancel(); }
              catch (e) { badReturnErr = e instanceof TypeError; }

              let nullErr = false;
              try { ReadableStream.from(null); } catch (e) { nullErr = e instanceof TypeError; }
              let plainErr = false;
              try { ReadableStream.from({}); } catch (e) { plainErr = e instanceof TypeError; }

              document.title = [
                fromArray.join(","),
                fromSync.join(","),
                fromAsync.join(","),
                pulledBeforeRead,
                first.value,
                returnReason,
                badReturnErr,
                nullErr,
                plainErr
              ].join("|");
            })().catch(e => { document.title = "ERR:" + e; });
            """
        )
        #expect(title == "10,20,30|a,b,c|1,2|0|1|stop-now|true|true|true")
    }

    @Test func responseErrorFactory() async throws {
        let title = try await runPage(
            """
            (() => {
              const r = Response.error();
              let setThrew = false;
              try { r.headers.set("x-a", "1"); } catch (e) { setThrew = e instanceof TypeError; }
              let appendThrew = false;
              try { r.headers.append("x-a", "1"); } catch (e) { appendThrew = e instanceof TypeError; }
              let deleteThrew = false;
              try { r.headers.delete("x-a"); } catch (e) { deleteThrew = e instanceof TypeError; }
              document.title = [
                r instanceof Response,
                r.type,
                r.status,
                r.statusText === "",
                r.ok,
                r.url === "",
                r.body === null,
                [...r.headers].length,
                setThrew,
                appendThrew,
                deleteThrew
              ].join("|");
            })();
            """
        )
        #expect(title == "true|error|0|true|false|true|true|0|true|true|true")
    }

    @Test func responseRedirectFactory() async throws {
        let title = try await runPage(
            """
            (() => {
              const rel = Response.redirect("../next?a=1");
              const abs = Response.redirect("https://other.example/dest", 307);
              const statuses = [301, 302, 303, 307, 308].map(s => Response.redirect("/x", s).status).join(",");
              const invalidStatuses = [200, 300, 304, 305, 306, 404].every(s => {
                try { Response.redirect("/x", s); return false; }
                catch (e) { return e instanceof RangeError; }
              });
              let badURL = false;
              try { Response.redirect("http://[bad"); } catch (e) { badURL = e instanceof TypeError; }
              let immutable = false;
              try { rel.headers.set("location", "https://changed.test/"); }
              catch (e) { immutable = e instanceof TypeError; }
              document.title = [
                rel.status,
                rel.headers.get("location"),
                rel.body === null,
                rel.ok,
                abs.status,
                abs.headers.get("location"),
                statuses,
                invalidStatuses,
                badURL,
                immutable
              ].join("|");
            })();
            """
        )
        #expect(
            title
                == "302|https://example.test/next?a=1|true|false|307|https://other.example/dest|301,302,303,307,308|true|true|true"
        )
    }

    @Test func responseJsonFactory() async throws {
        let title = try await runPage(
            """
            (async () => {
              const obj = Response.json({ a: 1, b: [true, null, "hi"] });
              const objCT = obj.headers.get("content-type");
              const objBody = await obj.text();

              const custom = Response.json([1, 2], {
                status: 201,
                statusText: "Created",
                headers: { "Content-Type": "application/vnd.example+json" }
              });
              const customCT = custom.headers.get("content-type");
              const customBody = await custom.json();

              const prim = await Response.json(42).text();
              const nul = await Response.json(null).text();

              let undefThrew = false;
              try { Response.json(undefined); } catch (e) { undefThrew = e instanceof TypeError; }
              let fnThrew = false;
              try { Response.json(() => {}); } catch (e) { fnThrew = e instanceof TypeError; }
              const cyc = {}; cyc.self = cyc;
              let cycThrew = false;
              try { Response.json(cyc); } catch (e) { cycThrew = e instanceof TypeError; }
              let nullBodyThrew = false;
              try { Response.json({ ok: true }, { status: 204 }); } catch (e) { nullBodyThrew = e instanceof TypeError; }
              let rangeThrew = false;
              try { Response.json({ ok: true }, { status: 999 }); } catch (e) { rangeThrew = e instanceof RangeError; }

              document.title = [
                obj.status,
                objCT,
                objBody,
                custom.status,
                custom.statusText,
                customCT,
                customBody.join(","),
                prim,
                nul,
                undefThrew,
                fnThrew,
                cycThrew,
                nullBodyThrew,
                rangeThrew
              ].join("|");
            })().catch(e => { document.title = "ERR:" + e; });
            """
        )
        #expect(
            title
                == "200|application/json|{\"a\":1,\"b\":[true,null,\"hi\"]}|201|Created|application/vnd.example+json|1,2|42|null|true|true|true|true|true"
        )
    }

    @Test func dedicatedWorkerExposure() async throws {
        let title = try await runPage(
            """
            const workerCode = `
              (async () => {
                const same = ReadableStream.prototype[Symbol.asyncIterator] === ReadableStream.prototype.values;
                const items = [];
                for await (const x of ReadableStream.from(["w1", "w2"])) items.push(x);
                const err = Response.error();
                const redir = Response.redirect("https://example.test/moved", 308);
                const jsonRes = Response.json({ ok: true });
                const jsonText = await jsonRes.text();
                postMessage([
                  same,
                  items.join(","),
                  err.type,
                  err.status,
                  redir.status,
                  redir.headers.get("location"),
                  jsonRes.headers.get("content-type"),
                  jsonText
                ].join("|"));
              })().catch(e => postMessage("ERR:" + e));
            `;
            const url = URL.createObjectURL(new Blob([workerCode], { type: "text/javascript" }));
            const worker = new Worker(url);
            worker.onmessage = (e) => { document.title = e.data; };
            worker.onerror = (e) => { document.title = "WORKER_ERR:" + e.message; };
            """
        )
        #expect(
            title
                == "true|w1,w2|error|0|308|https://example.test/moved|application/json|{\"ok\":true}"
        )
    }

    @Test func responseStatusTextPreservesHTTP1AndLeavesHTTP2Empty() async throws {
        let title = try await runPage(
            """
            const constructed = new Response("", { status: 201, statusText: "Custom" });
            const err = Response.error();
            document.title = [constructed.status, constructed.statusText, err.statusText === ""].join("|");
            """
        )
        #expect(title == "201|Custom|true")

        let url = URL(string: "https://example.test/item")!
        let http1 = Response(
            data: Data("ok".utf8),
            url: url,
            status: 200,
            mimeType: "text/plain",
            statusText: Response.reasonPhrase(for: 200, networkProtocol: "http/1.1")
        )
        let http2 = Response(
            data: Data("ok".utf8),
            url: url,
            status: 200,
            mimeType: "text/plain",
            statusText: Response.reasonPhrase(for: 200, networkProtocol: "h2")
        )
        let missing = Response(
            data: Data("missing".utf8),
            url: url,
            status: 404,
            mimeType: "text/plain",
            statusText: Response.reasonPhrase(for: 404, networkProtocol: "http/1.1")
        )
        let http3 = Response(
            data: Data("ok".utf8),
            url: url,
            status: 200,
            mimeType: "text/plain",
            statusText: Response.reasonPhrase(for: 200, networkProtocol: "h3")
        )
        #expect(http1.statusText == "OK")
        #expect(missing.statusText == "Not Found")
        #expect(http2.statusText == "")
        #expect(http3.statusText == "")
    }
}
