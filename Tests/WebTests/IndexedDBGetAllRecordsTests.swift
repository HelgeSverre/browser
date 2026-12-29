import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite("IndexedDB 3.0 getAllRecords and IDBGetAllOptions")
struct IndexedDBGetAllRecordsTests {
    private func uniqueOrigin(prefix: String = "idb-records") -> URL {
        URL(string: "https://\(prefix)-\(UUID().uuidString.lowercased()).example.test/")!
    }

    private func runPage(_ script: String) async throws -> [String: Any] {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>pending</title>
                <script>
                  (async () => {
                    function req(r) {
                      return new Promise((resolve, reject) => {
                        r.onsuccess = () => resolve(r.result);
                        r.onerror = () => reject(r.error);
                      });
                    }
                    function complete(tx) {
                      return new Promise((resolve, reject) => {
                        tx.oncomplete = resolve;
                        tx.onabort = () => reject(tx.error || new Error("Transaction aborted"));
                      });
                    }
                    const out = await (async () => {
                      \(script)
                    })();
                    document.title = JSON.stringify({ ok: true, data: out });
                  })().catch(e => {
                    document.title = JSON.stringify({
                      ok: false,
                      name: e && e.name,
                      message: e && e.message ? e.message : String(e),
                    });
                  });
                </script>
                """,
            url: uniqueOrigin()
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session)
        #expect(page.diagnostics.isEmpty, Comment(rawValue: "diagnostics: \(page.diagnostics)"))
        try #require(page.title != "pending", "Timed out waiting for the IndexedDB script")
        let data = try #require(page.title.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try #require(envelope["ok"] as? Bool == true, Comment(rawValue: "script error: \(envelope)"))
        return try #require(envelope["data"] as? [String: Any])
    }

    @Test("Engine directional and unique query helpers match IndexedDB 3.0 semantics")
    func engineDirectionalAndUniqueQueries() throws {
        let context = JSContext()
        func clone(_ number: Double) throws -> JSStructuredClone {
            try context.withStructuredClone(.number(number), transfer: .sequence(.undefined)) { $0 }
        }

        var db = IDBDatabaseSnapshot(name: "engine-dir", version: 1)
        try db.createObjectStore(name: "items")
        try db.createIndex(
            storeName: "items",
            indexName: "byGroup",
            keyPath: .single("group"),
            unique: false,
            multiEntry: false,
            populate: { _ in [] }
        )

        // (pk, group): (1,"a"), (2,"a"), (3,"b"), (4,"b"), (5,"c")
        try db.putRecord(
            storeName: "items",
            key: .number(1),
            value: clone(10),
            indexKeys: ["byGroup": [.string("a")]]
        )
        try db.putRecord(
            storeName: "items",
            key: .number(2),
            value: clone(20),
            indexKeys: ["byGroup": [.string("a")]]
        )
        try db.putRecord(
            storeName: "items",
            key: .number(3),
            value: clone(30),
            indexKeys: ["byGroup": [.string("b")]]
        )
        try db.putRecord(
            storeName: "items",
            key: .number(4),
            value: clone(40),
            indexKeys: ["byGroup": [.string("b")]]
        )
        try db.putRecord(
            storeName: "items",
            key: .number(5),
            value: clone(50),
            indexKeys: ["byGroup": [.string("c")]]
        )

        // Object store directions & counts
        #expect(
            try db.getAllKeys(storeName: "items", direction: .next) == [
                .number(1), .number(2), .number(3), .number(4), .number(5),
            ]
        )
        #expect(
            try db.getAllKeys(storeName: "items", direction: .prev) == [
                .number(5), .number(4), .number(3), .number(2), .number(1),
            ]
        )
        #expect(
            try db.getAllRecords(storeName: "items", count: 2, direction: .prevUnique).map(\.key) == [
                .number(5), .number(4),
            ]
        )
        let storeRange = try IDBKeyRangeValue.bound(.number(2), .number(4))
        #expect(
            try db.getAllKeys(storeName: "items", range: storeRange, count: 0, direction: .prev) == [
                .number(4), .number(3), .number(2),
            ]
        )

        // Index directions: next, nextunique, prev, prevunique
        let nextRecs = try db.indexGetAllRecords(storeName: "items", indexName: "byGroup", direction: .next)
        #expect(nextRecs.map(\.primaryKey) == [.number(1), .number(2), .number(3), .number(4), .number(5)])

        let nextUniqueRecs = try db.indexGetAllRecords(
            storeName: "items",
            indexName: "byGroup",
            direction: .nextUnique
        )
        #expect(nextUniqueRecs.map(\.indexKey) == [.string("a"), .string("b"), .string("c")])
        #expect(nextUniqueRecs.map(\.primaryKey) == [.number(1), .number(3), .number(5)])

        let prevRecs = try db.indexGetAllRecords(storeName: "items", indexName: "byGroup", direction: .prev)
        #expect(prevRecs.map(\.primaryKey) == [.number(5), .number(4), .number(3), .number(2), .number(1)])

        // prevunique yields descending index keys with the LOWEST primary key for each duplicate key.
        let prevUniqueRecs = try db.indexGetAllRecords(
            storeName: "items",
            indexName: "byGroup",
            direction: .prevUnique
        )
        #expect(prevUniqueRecs.map(\.indexKey) == [.string("c"), .string("b"), .string("a")])
        #expect(prevUniqueRecs.map(\.primaryKey) == [.number(5), .number(3), .number(1)])

        // Limited count + key range on prevunique
        let indexRange = try IDBKeyRangeValue.bound(.string("a"), .string("b"))
        let limitedPrevUnique = try db.indexGetAllKeys(
            storeName: "items",
            indexName: "byGroup",
            range: indexRange,
            count: 1,
            direction: .prevUnique
        )
        #expect(limitedPrevUnique == [.number(3)])
    }

    @Test("IDBObjectStore and IDBIndex getAllRecords, IDBRecord, and directional getAll/getAllKeys")
    func storeAndIndexGetAllRecordsAndDirections() async throws {
        let data = try await runPage(
            """
            const openReq = indexedDB.open("records-db", 1);
            openReq.onupgradeneeded = () => {
              const db = openReq.result;
              const store = db.createObjectStore("items", { keyPath: "id" });
              store.createIndex("byTag", "tag");
              store.createIndex("byLabels", "labels", { multiEntry: true });
            };
            const db = await req(openReq);

            const writeTx = db.transaction("items", "readwrite");
            const writeStore = writeTx.objectStore("items");
            for (const item of [
              { id: 1, tag: "alpha", labels: ["x", "y"], payload: { n: 1 } },
              { id: 2, tag: "alpha", labels: ["x"], payload: { n: 2 } },
              { id: 3, tag: "beta", labels: ["y", "z"], payload: { n: 3 } },
              { id: 4, tag: "beta", labels: ["z"], payload: { n: 4 } },
              { id: 5, tag: "gamma", labels: ["x", "z"], payload: { n: 5 } },
            ]) {
              writeStore.put(item);
            }
            await complete(writeTx);

            const tx = db.transaction("items", "readonly");
            const store = tx.objectStore("items");
            const byTag = store.index("byTag");
            const byLabels = store.index("byLabels");

            const storeAll = await req(store.getAllRecords());
            const storePrev2 = await req(store.getAllRecords({
              query: IDBKeyRange.bound(2, 5),
              count: 2,
              direction: "prev",
            }));
            const storeGetAllPrev = await req(store.getAll({ direction: "prev", count: 3 }));
            const storeGetAllKeysPrev = await req(store.getAllKeys({
              query: IDBKeyRange.bound(1, 4),
              direction: "prev",
            }));
            const storeEmptyOpts = await req(store.getAll({}));
            const storeCountZero = await req(store.getAllRecords({ count: 0, direction: "prev" }));

            const idxNext = await req(byTag.getAllRecords());
            const idxNextUnique = await req(byTag.getAllRecords({ direction: "nextunique" }));
            const idxPrev = await req(byTag.getAllRecords({ direction: "prev" }));
            const idxPrevUnique = await req(byTag.getAllRecords({ direction: "prevunique" }));
            const idxGetAllPrevUnique = await req(byTag.getAll({ direction: "prevunique" }));
            const idxGetAllKeysPrevUnique = await req(byTag.getAllKeys({ direction: "prevunique", count: 2 }));
            const multiPrevUnique = await req(byLabels.getAllRecords({ direction: "prevunique" }));

            // IDBRecord identity, tag, and cached getter values
            const first = storeAll[0];
            const firstIdx = idxPrevUnique[0];

            db.close();
            return {
              firstInstanceOf: first instanceof IDBRecord,
              firstToString: Object.prototype.toString.call(first),
              firstCachedValue: first.value === first.value,
              storeAllKeys: storeAll.map(r => [r.key, r.primaryKey, r.value.id]),
              storePrev2Keys: storePrev2.map(r => r.primaryKey),
              storeGetAllPrevIds: storeGetAllPrev.map(v => v.id),
              storeGetAllKeysPrev,
              storeEmptyOptsCount: storeEmptyOpts.length,
              storeCountZeroIds: storeCountZero.map(r => r.primaryKey),
              idxNextPairs: idxNext.map(r => [r.key, r.primaryKey]),
              idxNextUniquePairs: idxNextUnique.map(r => [r.key, r.primaryKey]),
              idxPrevPairs: idxPrev.map(r => [r.key, r.primaryKey]),
              idxPrevUniquePairs: idxPrevUnique.map(r => [r.key, r.primaryKey, r.value.id]),
              idxGetAllPrevUniqueIds: idxGetAllPrevUnique.map(v => v.id),
              idxGetAllKeysPrevUnique,
              multiPrevUniquePairs: multiPrevUnique.map(r => [r.key, r.primaryKey]),
              firstIdxDifferentKeyAndPK: firstIdx.key === "gamma" && firstIdx.primaryKey === 5,
            };
            """
        )

        #expect(data["firstInstanceOf"] as? Bool == true)
        #expect(data["firstToString"] as? String == "[object IDBRecord]")
        #expect(data["firstCachedValue"] as? Bool == true)
        #expect(data["storePrev2Keys"] as? [Int] == [5, 4])
        #expect(data["storeGetAllPrevIds"] as? [Int] == [5, 4, 3])
        #expect(data["storeGetAllKeysPrev"] as? [Int] == [4, 3, 2, 1])
        #expect(data["storeEmptyOptsCount"] as? Int == 5)
        #expect(data["storeCountZeroIds"] as? [Int] == [5, 4, 3, 2, 1])
        #expect(data["idxGetAllPrevUniqueIds"] as? [Int] == [5, 3, 1])
        #expect(data["idxGetAllKeysPrevUnique"] as? [Int] == [5, 3])
        #expect(data["firstIdxDifferentKeyAndPK"] as? Bool == true)

        let idxNextUnique = try #require(data["idxNextUniquePairs"] as? [[Any]])
        #expect(idxNextUnique.map { "\($0[0]):\($0[1])" } == ["alpha:1", "beta:3", "gamma:5"])

        let idxPrevUnique = try #require(data["idxPrevUniquePairs"] as? [[Any]])
        #expect(idxPrevUnique.map { "\($0[0]):\($0[1]):\($0[2])" } == ["gamma:5:5", "beta:3:3", "alpha:1:1"])

        let multiPrevUnique = try #require(data["multiPrevUniquePairs"] as? [[Any]])
        #expect(multiPrevUnique.map { "\($0[0]):\($0[1])" } == ["z:3", "y:1", "x:1"])
    }

    @Test("IDBRecord brand checks, non-constructibility, and IDBGetAllOptions validation")
    func validationAndBrandChecks() async throws {
        let data = try await runPage(
            """
            function catchName(fn) {
              try { fn(); return "none"; } catch (e) { return e.name; }
            }

            const openReq = indexedDB.open("validation-db", 1);
            openReq.onupgradeneeded = () => {
              const db = openReq.result;
              const store = db.createObjectStore("s");
              store.createIndex("idx", "k");
            };
            const db = await req(openReq);

            // Insert Date and Array keys to ensure getAll(key, count) distinguishes them from options
            const wtx = db.transaction("s", "readwrite");
            const ws = wtx.objectStore("s");
            const d1 = new Date(1000);
            const dateWrite = ws.put({ k: "d" }, d1);
            ws.put({ k: "a" }, [1, 2]);
            await complete(wtx);

            const tx = db.transaction("s", "readonly");
            const store = tx.objectStore("s");
            const idx = store.index("idx");

            const dateRes = await req(store.getAll(new Date(1000), 1));
            const arrRes = await req(store.getAll([1, 2], 1));

            const errors = {
              ctor: catchName(() => new IDBRecord()),
              keyBrand: catchName(() => Object.getOwnPropertyDescriptor(IDBRecord.prototype, "key").get.call({})),
              pkBrand: catchName(() => Object.getOwnPropertyDescriptor(IDBRecord.prototype, "primaryKey").get.call({})),
              valBrand: catchName(() => Object.getOwnPropertyDescriptor(IDBRecord.prototype, "value").get.call({})),
              storeBadDir: catchName(() => store.getAllRecords({ direction: "sideways" })),
              indexBadDir: catchName(() => idx.getAll({ direction: "bad" })),
              storeNegCount: catchName(() => store.getAllRecords({ count: -1 })),
              storePrimOpts: catchName(() => store.getAllRecords("not-an-object")),
              indexPrimOpts: catchName(() => idx.getAllRecords(42)),
              badDateKey: catchName(() => store.getAll(new Date(NaN))),
              badQueryInOpts: catchName(() => store.getAllRecords({ query: {} })),
            };

            // Wait for transaction completion then verify TransactionInactiveError
            await complete(tx);
            const inactiveErr = catchName(() => store.getAllRecords());
            const inactiveIdxErr = catchName(() => idx.getAllRecords());

            db.close();
            return {
              dateReturned: dateWrite.result !== d1 && dateWrite.result.getTime() === 1000,
              dateMatched: dateRes.length === 1 && dateRes[0].k === "d",
              arrMatched: arrRes.length === 1 && arrRes[0].k === "a",
              errors,
              inactiveErr,
              inactiveIdxErr,
            };
            """
        )

        #expect(data["dateReturned"] as? Bool == true)
        #expect(data["dateMatched"] as? Bool == true)
        #expect(data["arrMatched"] as? Bool == true)
        let errors = try #require(data["errors"] as? [String: String])
        #expect(errors["ctor"] == "TypeError")
        #expect(errors["keyBrand"] == "TypeError")
        #expect(errors["pkBrand"] == "TypeError")
        #expect(errors["valBrand"] == "TypeError")
        #expect(errors["storeBadDir"] == "TypeError")
        #expect(errors["indexBadDir"] == "TypeError")
        #expect(errors["storeNegCount"] == "TypeError")
        #expect(errors["storePrimOpts"] == "TypeError")
        #expect(errors["indexPrimOpts"] == "TypeError")
        #expect(errors["badDateKey"] == "DataError")
        #expect(errors["badQueryInOpts"] == "DataError")
        #expect(data["inactiveErr"] as? String == "TransactionInactiveError")
        #expect(data["inactiveIdxErr"] as? String == "TransactionInactiveError")
    }
}
