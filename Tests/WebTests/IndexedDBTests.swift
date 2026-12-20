import Foundation
import Networking
import Testing
import Web

@Suite("IndexedDB 3.0 bindings")
struct IndexedDBTests {
    private func uniqueOrigin(prefix: String = "idb", scheme: String = "https") -> URL {
        URL(string: "\(scheme)://\(prefix)-\(UUID().uuidString.lowercased()).example.test/")!
    }

    private func runPage(
        _ script: String,
        url: URL,
        session: BrowserSession = BrowserSession(),
        maxTicks: Int = 200
    ) async throws -> String {
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  (async () => {
                    \(script)
                  })().then(
                    () => { if (document.title === "pending") document.title = "ok"; },
                    e => { document.title = "err:" + (e && e.name ? e.name + ":" : "") + (e && e.message ? e.message : String(e)); }
                  );
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        for _ in 0..<maxTicks {
            if page.title != "pending" { break }
            let ran = try await page.runDueTask(session: session)
            if ran == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(page.diagnostics.isEmpty, Comment(rawValue: "diagnostics: \(page.diagnostics)"))
        return page.title
    }

    @Test("Executes full 36-test IndexedDB QA harness page to 100% pass")
    func qaHarnessPassesAll36Tests() async throws {
        let harnessURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // WebTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("agent/qa/pages/indexeddb.html")
        let html = try String(contentsOf: harnessURL, encoding: .utf8)
        let session = BrowserSession()
        let origin = uniqueOrigin(prefix: "harness", scheme: "http")
        let page = Page(html: html, url: origin.appendingPathComponent("indexeddb.html"))
        defer { page.close() }

        try await page.prepare(session: session)
        for _ in 0..<5000 {
            if page.title.hasPrefix("idb-harness:") { break }
            let ran = try await page.runDueTask(session: session)
            if ran == nil {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        #expect(
            page.title == "idb-harness:PASS:36/36",
            Comment(rawValue: "title=\(page.title) diagnostics=\(page.diagnostics)")
        )
    }

    @Test("Exposed in non-secure HTTP Window realms")
    func exposedInInsecureHTTP() async throws {
        let result = try await runPage(
            """
            if (!(indexedDB instanceof IDBFactory)) throw new Error("missing indexedDB");
            const req = indexedDB.open("insecure-db", 1);
            await new Promise((resolve, reject) => {
              req.onupgradeneeded = () => req.result.createObjectStore("s");
              req.onsuccess = () => {
                req.result.close();
                resolve();
              };
              req.onerror = () => reject(req.error);
            });
            """,
            url: uniqueOrigin(prefix: "http-ok", scheme: "http")
        )
        #expect(result == "ok")
    }

    @Test("Rejects opaque origins with SecurityError")
    func opaqueOriginThrowsSecurityError() async throws {
        let result = try await runPage(
            """
            let openErr = null;
            try { indexedDB.open("blocked"); } catch (e) { openErr = e.name; }
            if (openErr !== "SecurityError") throw new Error("open: " + openErr);

            let delErr = null;
            try { indexedDB.deleteDatabase("blocked"); } catch (e) { delErr = e.name; }
            if (delErr !== "SecurityError") throw new Error("deleteDatabase: " + delErr);

            let listErr = null;
            try { await indexedDB.databases(); } catch (e) { listErr = e.name; }
            if (listErr !== "SecurityError") throw new Error("databases: " + listErr);
            """,
            url: URL(string: "file:///tmp/opaque-idb-test.html")!
        )
        #expect(result == "ok")
    }

    @Test("Isolates databases across origins and sessions")
    func crossOriginAndSessionIsolation() async throws {
        let sessionA = BrowserSession()
        let sessionB = BrowserSession()
        let originA = uniqueOrigin(prefix: "origin-a")
        let originB = uniqueOrigin(prefix: "origin-b")

        let writeResult = try await runPage(
            """
            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open("shared-name", 1);
              req.onupgradeneeded = () => req.result.createObjectStore("kv");
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            const tx = db.transaction(["kv"], "readwrite");
            tx.objectStore("kv").put("secret", "k");
            await new Promise((resolve, reject) => {
              tx.oncomplete = resolve;
              tx.onabort = () => reject(tx.error);
            });
            db.close();
            """,
            url: originA,
            session: sessionA
        )
        #expect(writeResult == "ok")

        let sameOriginRead = try await runPage(
            """
            const list = await indexedDB.databases();
            if (list.length !== 1 || list[0].name !== "shared-name") {
              throw new Error("unexpected list: " + JSON.stringify(list));
            }
            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open("shared-name");
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            const tx = db.transaction(["kv"], "readonly");
            const val = await new Promise((resolve, reject) => {
              const r = tx.objectStore("kv").get("k");
              r.onsuccess = () => resolve(r.result);
              r.onerror = () => reject(r.error);
            });
            db.close();
            if (val !== "secret") throw new Error("expected secret, got " + val);
            """,
            url: originA,
            session: sessionA
        )
        #expect(sameOriginRead == "ok")

        let crossOriginCheck = try await runPage(
            """
            const list = await indexedDB.databases();
            if (list.length !== 0) throw new Error("cross-origin leaked: " + JSON.stringify(list));
            """,
            url: originB,
            session: sessionA
        )
        #expect(crossOriginCheck == "ok")

        let otherSessionCheck = try await runPage(
            """
            const list = await indexedDB.databases();
            if (list.length !== 0) throw new Error("session leaked: " + JSON.stringify(list));
            """,
            url: originA,
            session: sessionB
        )
        #expect(otherSessionCheck == "ok")
    }

    @Test("DedicatedWorker shares IndexedDB with same-origin Window")
    func workerSharesDatabaseWithWindow() async throws {
        let session = BrowserSession()
        let origin = uniqueOrigin(prefix: "worker-idb")
        let result = try await runPage(
            """
            const dbName = "worker-shared";
            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open(dbName, 1);
              req.onupgradeneeded = () => req.result.createObjectStore("items", { keyPath: "id" });
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            const wtx = db.transaction(["items"], "readwrite");
            wtx.objectStore("items").put({ id: "win", v: 10 });
            await new Promise((res, rej) => { wtx.oncomplete = res; wtx.onabort = () => rej(wtx.error); });
            db.close();

            const code = `
              self.onmessage = (ev) => {
                const req = indexedDB.open(ev.data);
                req.onerror = () => self.postMessage({ ok: false, err: req.error && req.error.name });
                req.onsuccess = () => {
                  const wdb = req.result;
                  const tx = wdb.transaction(["items"], "readwrite");
                  const store = tx.objectStore("items");
                  const g = store.get("win");
                  g.onsuccess = () => {
                    store.put({ id: "wrk", v: g.result.v * 2 });
                  };
                  tx.oncomplete = () => { wdb.close(); self.postMessage({ ok: true }); };
                  tx.onabort = () => { wdb.close(); self.postMessage({ ok: false, err: tx.error && tx.error.name }); };
                };
              };
            `;
            const url = URL.createObjectURL(new Blob([code], { type: "text/javascript" }));
            const worker = new Worker(url);
            const reply = await new Promise((resolve, reject) => {
              worker.onmessage = (e) => resolve(e.data);
              worker.onerror = (e) => reject(new Error(e.message || "worker error"));
              worker.postMessage(dbName);
            });
            worker.terminate();
            URL.revokeObjectURL(url);
            if (!reply.ok) throw new Error("worker failed: " + reply.err);

            const db2 = await new Promise((resolve, reject) => {
              const req = indexedDB.open(dbName);
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            const rtx = db2.transaction(["items"], "readonly");
            const rec = await new Promise((resolve, reject) => {
              const r = rtx.objectStore("items").get("wrk");
              r.onsuccess = () => resolve(r.result);
              r.onerror = () => reject(r.error);
            });
            db2.close();
            if (!rec || rec.v !== 20) throw new Error("expected 20, got " + JSON.stringify(rec));
            """,
            url: origin,
            session: session,
            maxTicks: 400
        )
        #expect(result == "ok")
    }

    @Test("Page teardown cancels pending IndexedDB tasks cleanly")
    func teardownCancelsPendingTasks() async throws {
        let session = BrowserSession()
        let origin = uniqueOrigin(prefix: "teardown")
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  const req = indexedDB.open("closing-db", 1);
                  req.onupgradeneeded = () => {
                    req.result.createObjectStore("s");
                  };
                  req.onsuccess = () => {
                    document.title = "opened";
                  };
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        page.close()
        let ran = try await page.runDueTask(session: session)
        #expect(ran == nil)
        #expect(page.title == "pending")
    }

    @Test(
        "Out-of-line autoIncrement indexes, pipelined transactions, fire-and-forget, bubbling, and continuePrimaryKey"
    )
    func edgeCasesAndTransactionSerialization() async throws {
        let session = BrowserSession()
        let origin = uniqueOrigin(prefix: "edges")
        let result = try await runPage(
            """
            const dbName = "edge-db";
            const db = await new Promise((resolve, reject) => {
              const req = indexedDB.open(dbName, 1);
              req.onupgradeneeded = () => {
                const autoStore = req.result.createObjectStore("auto", { autoIncrement: true });
                autoStore.createIndex("byEmail", "email", { unique: true });
                const kv = req.result.createObjectStore("kv");
                kv.createIndex("byGroup", "g");
              };
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });

            // 1. Out-of-line autoIncrement must populate unique indexes and reject duplicates.
            await new Promise((resolve, reject) => {
              const tx = db.transaction("auto", "readwrite");
              tx.objectStore("auto").add({ email: "a@example.test" });
              tx.oncomplete = resolve;
              tx.onerror = () => reject(tx.error);
            });
            const foundByEmail = await new Promise((resolve, reject) => {
              const tx = db.transaction("auto", "readonly");
              const req = tx.objectStore("auto").index("byEmail").get("a@example.test");
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error);
            });
            if (!foundByEmail || foundByEmail.email !== "a@example.test") {
              throw new Error("out-of-line autoIncrement index entry missing");
            }

            // 2. Single-DOMEvent bubbling: capture phase, event.target === req, defaultPrevented preserved.
            const bubbleLog = [];
            const dbCapture = (e) => { bubbleLog.push("db-cap:" + e.eventPhase + ":" + (e.currentTarget === db)); };
            const dbBubble = (e) => { bubbleLog.push("db-bub:" + e.eventPhase + ":" + e.defaultPrevented); };
            db.addEventListener("error", dbCapture, true);
            db.addEventListener("error", dbBubble, false);
            await new Promise((resolve, reject) => {
              const tx = db.transaction("auto", "readwrite");
              const req = tx.objectStore("auto").add({ email: "a@example.test" });
              req.onerror = (e) => {
                bubbleLog.push("req:" + (e.target === req) + ":" + (e.currentTarget === req));
                e.preventDefault();
              };
              tx.onerror = (e) => {
                bubbleLog.push("tx:" + (e.target === req) + ":" + (e.currentTarget === tx) + ":" + e.defaultPrevented);
              };
              tx.oncomplete = resolve;
              tx.onabort = () => reject(new Error("preventDefault should keep tx alive"));
            });
            db.removeEventListener("error", dbCapture, true);
            db.removeEventListener("error", dbBubble, false);
            const expectedBubble = "db-cap:1:true|req:true:true|tx:true:true:true|db-bub:3:true";
            if (bubbleLog.join("|") !== expectedBubble) {
              throw new Error("bubbling mismatch: " + bubbleLog.join("|"));
            }

            // 3. Pipelined readwrite transactions must serialize without overwriting each other,
            //    and a pipelined readonly transaction must observe both prior commits.
            const txA = db.transaction("kv", "readwrite");
            txA.objectStore("kv").put({ g: "x", v: 1 }, "k1");
            const txB = db.transaction("kv", "readwrite");
            txB.objectStore("kv").put({ g: "x", v: 2 }, "k2");
            const txC = db.transaction("kv", "readonly");
            const readAll = await new Promise((resolve, reject) => {
              const r = txC.objectStore("kv").getAll();
              r.onsuccess = () => resolve(r.result);
              r.onerror = () => reject(r.error);
            });
            if (readAll.length !== 2) {
              throw new Error("pipelined tx lost writes: " + JSON.stringify(readAll));
            }

            // 4. Fire-and-forget transaction without keeping a JS reference still commits.
            db.transaction("kv", "readwrite").objectStore("kv").put({ g: "x", v: 3 }, "k3");
            const afterFireAndForget = await new Promise((resolve, reject) => {
              const r = db.transaction("kv", "readonly").objectStore("kv").get("k3");
              r.onsuccess = () => resolve(r.result);
              r.onerror = () => reject(r.error);
            });
            if (!afterFireAndForget || afterFireAndForget.v !== 3) {
              throw new Error("fire-and-forget write lost");
            }

            // 5. IDBCursor.continuePrimaryKey validates direction synchronously with DataError.
            const syncErr = await new Promise((resolve, reject) => {
              const tx = db.transaction("kv", "readonly");
              const req = tx.objectStore("kv").index("byGroup").openCursor();
              let seen = 0;
              req.onsuccess = () => {
                const c = req.result;
                if (!c) return;
                seen++;
                if (seen === 1) {
                  c.continue();
                } else {
                  try {
                    c.continuePrimaryKey("x", "k1");
                    resolve("no-throw");
                  } catch (e) {
                    resolve(e.name);
                  }
                }
              };
              req.onerror = () => reject(req.error);
            });
            if (syncErr !== "DataError") {
              throw new Error("expected synchronous DataError from continuePrimaryKey, got " + syncErr);
            }

            db.close();
            // 6. Fire-and-forget deleteDatabase runs without holding request reference.
            indexedDB.deleteDatabase(dbName);
            const dbs = await new Promise((resolve) => setTimeout(() => indexedDB.databases().then(resolve), 10));
            if (dbs.some((d) => d.name === dbName)) {
              throw new Error("fire-and-forget deleteDatabase did not delete db");
            }
            """,
            url: origin,
            session: session,
            maxTicks: 400
        )
        #expect(result == "ok")
    }
}
