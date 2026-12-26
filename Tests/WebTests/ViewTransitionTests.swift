import Foundation
import Networking
import Testing

@testable import Web

@Suite struct ViewTransitionTests {
    private let origin = URL(string: "https://example.test/")!

    private func runScript(_ script: String) async throws -> [String: Any] {
        let page = Page(
            html: """
                <!doctype html>
                <div id="box">before</div>
                <script>
                (async () => {
                  try {
                    const out = await (async () => {
                      \(script)
                    })();
                    document.title = JSON.stringify({ ok: true, data: out });
                  } catch (e) {
                    document.title = JSON.stringify({
                      ok: false,
                      error: String(e),
                      name: e && e.name,
                    });
                  }
                })();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let data = try #require(page.title.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["ok"] as? Bool == true, "Script error: \(envelope)")
        return try #require(envelope["data"] as? [String: Any])
    }

    @Test func basicLifecycleCallbackOptionsAndActiveViewTransition() async throws {
        let data = try await runScript(
            """
            const log = [];
            const initialActive = document.activeViewTransition;

            const t = document.startViewTransition(() => {
              log.push("update:" + (document.activeViewTransition === t));
              document.getElementById("box").textContent = "after";
              return Promise.resolve("ignored-return-value");
            });

            const syncActive = document.activeViewTransition === t;
            const syncRan = log.length === 0;

            let readyActive = false;
            const pUpdate = t.updateCallbackDone.then(v => { log.push("updateDone:" + v); });
            const pReady = t.ready.then(v => {
              readyActive = document.activeViewTransition === t;
              log.push("ready:" + v);
            });
            const pFinished = t.finished.then(v => {
              log.push("finished:" + v + ":" + (document.activeViewTransition === null));
            });

            await Promise.all([pUpdate, pReady, pFinished]);

            // Calling startViewTransition with undefined, {}, null, and { update, types }
            const tNoArg = document.startViewTransition();
            await tNoArg.finished;

            const tNull = document.startViewTransition(null);
            await tNull.finished;

            let optsRan = false;
            const tOpts = document.startViewTransition({
              update() { optsRan = true; },
              types: ["slide", "fade", "slide"],
            });
            const initialTypes = [...tOpts.types];
            await tOpts.finished;

            return {
              initialActiveIsNull: initialActive === null,
              syncActive,
              syncRan,
              readyActive,
              log,
              boxText: document.getElementById("box").textContent,
              finalActiveIsNull: document.activeViewTransition === null,
              optsRan,
              initialTypes,
              isViewTransition: t instanceof ViewTransition,
              isTypeSet: t.types instanceof ViewTransitionTypeSet,
              toStringTags: [
                Object.prototype.toString.call(t),
                Object.prototype.toString.call(t.types),
              ],
            };
            """
        )
        #expect(data["initialActiveIsNull"] as? Bool == true)
        #expect(data["syncActive"] as? Bool == true)
        #expect(data["syncRan"] as? Bool == true)
        #expect(data["readyActive"] as? Bool == true)
        #expect(
            data["log"] as? [String] == [
                "update:true",
                "updateDone:undefined",
                "ready:undefined",
                "finished:undefined:true",
            ]
        )
        #expect(data["boxText"] as? String == "after")
        #expect(data["finalActiveIsNull"] as? Bool == true)
        #expect(data["optsRan"] as? Bool == true)
        #expect(data["initialTypes"] as? [String] == ["slide", "fade"])
        #expect(data["isViewTransition"] as? Bool == true)
        #expect(data["isTypeSet"] as? Bool == true)
        #expect(
            data["toStringTags"] as? [String] == [
                "[object ViewTransition]",
                "[object ViewTransitionTypeSet]",
            ]
        )
    }

    @Test func reEntrySkipOrderingAndSkipTransitionPhases() async throws {
        let data = try await runScript(
            """
            const order = [];
            // 1. Re-entry while first is still pending-capture:
            //    first is skipped with AbortError, activeViewTransition becomes t2,
            //    and first callback still executes before second callback.
            const t1 = document.startViewTransition(() => { order.push("cb1"); });
            const t2 = document.startViewTransition(() => { order.push("cb2"); });
            const activeAfterReentry = document.activeViewTransition === t2;

            let t1ReadyErr = null;
            await t1.ready.catch(e => { t1ReadyErr = e.name; });
            await Promise.all([t1.updateCallbackDone, t1.finished, t2.ready, t2.finished]);

            // 2. Re-entry inside update callback:
            const innerOrder = [];
            let tInner;
            let resolveOuter;
            const outerPromise = new Promise(r => { resolveOuter = r; });
            const tOuter = document.startViewTransition(() => {
              innerOrder.push("outer-start");
              tInner = document.startViewTransition(() => {
                innerOrder.push("inner");
              });
              innerOrder.push("outer-active-is-inner:" + (document.activeViewTransition === tInner));
              return outerPromise;
            });

            let outerReadyErr = null;
            const outerReadyP = tOuter.ready.catch(e => { outerReadyErr = e.name; });
            let outerFinishedEarly = false;
            const outerFinishedP = tOuter.finished.then(() => { outerFinishedEarly = true; });
            await outerReadyP;
            const finishedBeforeResolve = outerFinishedEarly;
            resolveOuter();
            await Promise.all([outerFinishedP, tOuter.updateCallbackDone, tInner.finished]);

            // 3. skipTransition() before callback still runs callback, rejects ready with AbortError, resolves finished
            let skippedCbRan = false;
            const tSkipEarly = document.startViewTransition(() => { skippedCbRan = true; });
            tSkipEarly.skipTransition();
            const activeAfterSkipEarly = document.activeViewTransition === null;
            let skipEarlyReadyErr = null;
            await tSkipEarly.ready.catch(e => { skipEarlyReadyErr = e.name; });
            await Promise.all([tSkipEarly.updateCallbackDone, tSkipEarly.finished]);

            // 4. skipTransition() during animating phase (inside ready.then) leaves ready fulfilled and resolves finished
            const tSkipAnim = document.startViewTransition(() => {});
            let readySucceeded = false;
            await tSkipAnim.ready.then(() => {
              readySucceeded = true;
              tSkipAnim.skipTransition();
            });
            const activeAfterSkipAnim = document.activeViewTransition === null;
            await tSkipAnim.finished;
            // Calling skipTransition() after done is a no-op
            tSkipAnim.skipTransition();

            return {
              order,
              activeAfterReentry,
              t1ReadyErr,
              innerOrder,
              outerReadyErr,
              finishedBeforeResolve,
              skippedCbRan,
              activeAfterSkipEarly,
              skipEarlyReadyErr,
              readySucceeded,
              activeAfterSkipAnim,
            };
            """
        )
        #expect(data["order"] as? [String] == ["cb1", "cb2"])
        #expect(data["activeAfterReentry"] as? Bool == true)
        #expect(data["t1ReadyErr"] as? String == "AbortError")
        #expect(data["innerOrder"] as? [String] == ["outer-start", "outer-active-is-inner:true", "inner"])
        #expect(data["outerReadyErr"] as? String == "AbortError")
        #expect(data["finishedBeforeResolve"] as? Bool == false)
        #expect(data["skippedCbRan"] as? Bool == true)
        #expect(data["activeAfterSkipEarly"] as? Bool == true)
        #expect(data["skipEarlyReadyErr"] as? String == "AbortError")
        #expect(data["readySucceeded"] as? Bool == true)
        #expect(data["activeAfterSkipAnim"] as? Bool == true)
    }

    @Test func callbackRejectionPropagationAndSkipInteraction() async throws {
        let data = try await runScript(
            """
            // 1. Synchronous throw rejects updateCallbackDone, ready, and finished with the exact thrown error
            const boom = new Error("sync-boom");
            const tSync = document.startViewTransition(() => { throw boom; });
            const syncErrors = await Promise.all([
              tSync.updateCallbackDone.catch(e => e === boom),
              tSync.ready.catch(e => e === boom),
              tSync.finished.catch(e => e === boom),
            ]);
            const activeAfterSync = document.activeViewTransition === null;

            // 2. Async rejection rejects updateCallbackDone, ready, and finished with the exact reason
            const asyncBoom = { code: 42 };
            const tAsync = document.startViewTransition(() => Promise.reject(asyncBoom));
            const asyncErrors = await Promise.all([
              tAsync.updateCallbackDone.catch(e => e === asyncBoom),
              tAsync.ready.catch(e => e === asyncBoom),
              tAsync.finished.catch(e => e === asyncBoom),
            ]);

            // 3. Skipped before callback rejects: ready rejects with AbortError, while updateCallbackDone & finished reject with callback error
            const skipBoom = new Error("after-skip");
            const tSkippedReject = document.startViewTransition(() => Promise.reject(skipBoom));
            tSkippedReject.skipTransition();
            const skippedReadyName = await tSkippedReject.ready.catch(e => e.name);
            const skippedUpdateSame = await tSkippedReject.updateCallbackDone.catch(e => e === skipBoom);
            const skippedFinishedSame = await tSkippedReject.finished.catch(e => e === skipBoom);

            return {
              syncErrors,
              activeAfterSync,
              asyncErrors,
              skippedReadyName,
              skippedUpdateSame,
              skippedFinishedSame,
            };
            """
        )
        #expect(data["syncErrors"] as? [Bool] == [true, true, true])
        #expect(data["activeAfterSync"] as? Bool == true)
        #expect(data["asyncErrors"] as? [Bool] == [true, true, true])
        #expect(data["skippedReadyName"] as? String == "AbortError")
        #expect(data["skippedUpdateSame"] as? Bool == true)
        #expect(data["skippedFinishedSame"] as? Bool == true)
    }

    @Test func viewTransitionTypeSetBrandChecksAndInactiveDocument() async throws {
        let data = try await runScript(
            """
            const t = document.startViewTransition({ types: ["a", "b"] });
            const set = t.types;
            const sameRef = t.types === set;
            const chained = set.add("c") === set;
            set.add("b");
            const sizeAfterAdd = set.size;
            const hasA = set.has("a");
            const hasZ = set.has("z");
            const keysIsValues = set.keys === set.values;
            const spread = [...set];
            const entries = [...set.entries()];
            const forEachSeen = [];
            const ctx = { tag: 1 };
            set.forEach(function (v, k, s) {
              forEachSeen.push(v === k && s === set && this === ctx ? v : "bad");
            }, ctx);
            const delB = set.delete("b");
            const delBAgain = set.delete("b");
            const afterDel = [...set];
            set.clear();
            const sizeAfterClear = set.size;
            await t.finished;

            function expectTypeError(fn) {
              try { fn(); return false; } catch (e) { return e instanceof TypeError; }
            }

            const brandChecks = [
              expectTypeError(() => new ViewTransition()),
              expectTypeError(() => new ViewTransitionTypeSet()),
              expectTypeError(() => Object.getOwnPropertyDescriptor(ViewTransition.prototype, "ready").get.call({})),
              expectTypeError(() => Object.getOwnPropertyDescriptor(ViewTransition.prototype, "finished").get.call({})),
              expectTypeError(() => Object.getOwnPropertyDescriptor(ViewTransition.prototype, "updateCallbackDone").get.call({})),
              expectTypeError(() => Object.getOwnPropertyDescriptor(ViewTransition.prototype, "types").get.call({})),
              expectTypeError(() => ViewTransition.prototype.skipTransition.call({})),
              expectTypeError(() => ViewTransitionTypeSet.prototype.add.call({}, "x")),
              expectTypeError(() => ViewTransitionTypeSet.prototype.has.call({}, "x")),
              expectTypeError(() => ViewTransitionTypeSet.prototype.delete.call({}, "x")),
              expectTypeError(() => ViewTransitionTypeSet.prototype.clear.call({})),
              expectTypeError(() => Object.getOwnPropertyDescriptor(ViewTransitionTypeSet.prototype, "size").get.call({})),
              expectTypeError(() => set.add()),
              expectTypeError(() => set.has()),
              expectTypeError(() => set.delete()),
              expectTypeError(() => Document.prototype.startViewTransition.call({})),
              expectTypeError(() => Object.getOwnPropertyDescriptor(Document.prototype, "activeViewTransition").get.call({})),
              expectTypeError(() => document.startViewTransition(123)),
              expectTypeError(() => document.startViewTransition({ update: 42 })),
              expectTypeError(() => document.startViewTransition({ types: 42 })),
            ];

            // Inactive (windowless) document skips immediately with InvalidStateError and never sets activeViewTransition
            const inertDoc = document.implementation.createHTMLDocument("inert");
            let inertCbRan = false;
            const inertT = inertDoc.startViewTransition(() => { inertCbRan = true; });
            const inertActive = inertDoc.activeViewTransition === null;
            const inertReadyErr = await inertT.ready.catch(e => e.name);
            await Promise.all([inertT.updateCallbackDone, inertT.finished]);

            return {
              sameRef,
              chained,
              sizeAfterAdd,
              hasA,
              hasZ,
              keysIsValues,
              spread,
              entriesMatch: entries.length === 3 && entries.every(([k, v], i) => k === v && k === spread[i]),
              forEachSeen,
              delB,
              delBAgain,
              afterDel,
              sizeAfterClear,
              allBrandChecksPassed: brandChecks.every(Boolean),
              inertActive,
              inertReadyErr,
              inertCbRan,
            };
            """
        )
        #expect(data["sameRef"] as? Bool == true)
        #expect(data["chained"] as? Bool == true)
        #expect(data["sizeAfterAdd"] as? Int == 3)
        #expect(data["hasA"] as? Bool == true)
        #expect(data["hasZ"] as? Bool == false)
        #expect(data["keysIsValues"] as? Bool == true)
        #expect(data["spread"] as? [String] == ["a", "b", "c"])
        #expect(data["entriesMatch"] as? Bool == true)
        #expect(data["forEachSeen"] as? [String] == ["a", "b", "c"])
        #expect(data["delB"] as? Bool == true)
        #expect(data["delBAgain"] as? Bool == false)
        #expect(data["afterDel"] as? [String] == ["a", "c"])
        #expect(data["sizeAfterClear"] as? Int == 0)
        #expect(data["allBrandChecksPassed"] as? Bool == true)
        #expect(data["inertActive"] as? Bool == true)
        #expect(data["inertReadyErr"] as? String == "InvalidStateError")
        #expect(data["inertCbRan"] as? Bool == true)
    }

    @Test func documentTeardownClearsActiveTransitionWithoutCrashing() async throws {
        let page = Page(
            html: """
                <!doctype html>
                <script>
                  window.pendingTransition = document.startViewTransition(() => new Promise(() => {}));
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        // Closing the page while a ViewTransition is mid-flight must clean up cleanly.
        page.close()
    }
}
