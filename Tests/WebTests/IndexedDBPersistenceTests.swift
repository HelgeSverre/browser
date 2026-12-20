import Darwin
import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

private func withTempDirectory(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "idb-persistence-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

private func makeStorageKey(
    origin: String,
    directory: URL?,
    isReadOnly: Bool = false
) -> (storage: LocalStorage, key: LocalStorage.Key) {
    let storage = LocalStorage(storageDirectory: directory, isReadOnly: isReadOnly)
    let url = URL(string: origin)!
    let key = storage.area(for: url, ancestors: [url])!.storageKey
    return (storage, key)
}

private func cloneValue(_ js: JSValue, in context: JSContext) throws -> JSStructuredClone {
    try context.withStructuredClone(js, transfer: .sequence(.undefined)) { $0 }
}

private func posixPermissions(of url: URL) throws -> mode_t {
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
    }
    return info.st_mode & 0o777
}

@Suite("IndexedDBPersistence")
struct IndexedDBPersistenceTests {
    @Test func reopenReloadsVersionSchemaIndexesKeyGeneratorAndAllKeyTypes() throws {
        try withTempDirectory { profileDir in
            let registry1 = IDBStorageRegistry()
            let origin = "https://alpha.example"
            let session1 = makeStorageKey(origin: origin, directory: profileDir)
            let context = JSContext()

            var snapshot = IDBDatabaseSnapshot(name: "catalog", version: 9_007_199_254_740_995)
            try snapshot.createObjectStore(
                name: "items",
                keyPath: .single("id"),
                autoIncrement: true
            )
            try snapshot.createObjectStore(
                name: "keys",
                keyPath: .array(["kind", "name"]),
                autoIncrement: false
            )
            try snapshot.createIndex(
                storeName: "items",
                indexName: "byTag",
                keyPath: .single("tags"),
                unique: false,
                multiEntry: true
            ) { _ in [] }
            try snapshot.createIndex(
                storeName: "items",
                indexName: "byCode",
                keyPath: .single("code"),
                unique: true,
                multiEntry: false
            ) { _ in [] }

            let keyNegativeZero = try IDBKey.makeNumber(-0.0)
            let keyDate = try IDBKey.makeDate(1_700_000_000_123.0)
            let keyUTF16Composed = IDBKey.string("\u{00E9}")
            let keyUTF16Decomposed = IDBKey.string("e\u{0301}")
            let keyBinary = IDBKey.binary(Data([0x00, 0x01, 0xFE, 0xFF]))
            let keyNestedArray = IDBKey.array([
                .number(42.5),
                keyDate,
                .string("nested"),
                .binary(Data([0xAA, 0xBB])),
                .array([.number(-1.0)]),
            ])

            try snapshot.putRecord(
                storeName: "items",
                key: keyNegativeZero,
                value: try cloneValue(.string("zero"), in: context),
                indexKeys: ["byTag": [.string("t1"), .string("t2")], "byCode": [.number(10)]]
            )
            try snapshot.putRecord(
                storeName: "items",
                key: keyDate,
                value: try cloneValue(.string("date"), in: context),
                indexKeys: ["byTag": [.string("t1")], "byCode": [.number(20)]]
            )
            try snapshot.putRecord(
                storeName: "items",
                key: keyUTF16Composed,
                value: try cloneValue(.string("composed"), in: context)
            )
            try snapshot.putRecord(
                storeName: "items",
                key: keyUTF16Decomposed,
                value: try cloneValue(.string("decomposed"), in: context)
            )
            try snapshot.putRecord(
                storeName: "items",
                key: keyBinary,
                value: try cloneValue(.string("binary"), in: context)
            )
            try snapshot.putRecord(
                storeName: "items",
                key: keyNestedArray,
                value: try cloneValue(.string("array"), in: context)
            )

            // Advance autoIncrement generator past 100.
            let generated = try snapshot.generateKey(forStore: "items")
            #expect(generated == .number(1))
            try snapshot.updateKeyGenerator(forStore: "items", key: .number(100))
            try registry1.commitSnapshot(snapshot, for: session1.key)

            // Reopen with a completely fresh registry & LocalStorage session.
            let registry2 = IDBStorageRegistry()
            let session2 = makeStorageKey(origin: origin, directory: profileDir)
            let list = try registry2.listDatabases(for: session2.key)
            #expect(list.count == 1)
            #expect(list[0].name == "catalog")
            #expect(list[0].version == 9_007_199_254_740_995)

            var reloaded = try #require(try registry2.database(for: session2.key, name: "catalog"))
            #expect(reloaded.objectStoreNames == ["items", "keys"])

            let itemsMeta = try #require(reloaded.objectStoreMetadata(named: "items"))
            #expect(itemsMeta.keyPath == .single("id"))
            #expect(itemsMeta.autoIncrement == true)
            #expect(itemsMeta.indexNames == ["byCode", "byTag"])

            let keysMeta = try #require(reloaded.objectStoreMetadata(named: "keys"))
            #expect(keysMeta.keyPath == .array(["kind", "name"]))
            #expect(keysMeta.autoIncrement == false)

            let byTagMeta = try #require(reloaded.indexMetadata(storeName: "items", indexName: "byTag"))
            #expect(byTagMeta.unique == false)
            #expect(byTagMeta.multiEntry == true)
            #expect(byTagMeta.keyPath == .single("tags"))

            let byCodeMeta = try #require(reloaded.indexMetadata(storeName: "items", indexName: "byCode"))
            #expect(byCodeMeta.unique == true)
            #expect(byCodeMeta.multiEntry == false)

            // Key generator survived reopen.
            #expect(try reloaded.keyGeneratorCurrentNumber(storeName: "items") == 101)
            #expect(try reloaded.generateKey(forStore: "items") == .number(101))

            // All key types and -0.0 normalization round-trip accurately.
            let zeroRecord = try #require(
                try reloaded.getRecord(storeName: "items", range: .only(.number(0.0)))
            )
            if case .number(let number) = zeroRecord.key {
                #expect(number == 0.0)
                #expect(number.sign == .plus)
            } else {
                Issue.record("Expected normalized number key")
            }
            #expect(zeroRecord.value.root == .string("zero"))

            #expect(
                try reloaded.getRecord(storeName: "items", range: .only(keyDate))?.value.root
                    == .string("date")
            )
            #expect(
                try reloaded.getRecord(storeName: "items", range: .only(keyUTF16Composed))?.value.root
                    == .string("composed")
            )
            #expect(
                try reloaded.getRecord(storeName: "items", range: .only(keyUTF16Decomposed))?.value.root
                    == .string("decomposed")
            )
            #expect(
                try reloaded.getRecord(storeName: "items", range: .only(keyBinary))?.value.root
                    == .string("binary")
            )
            #expect(
                try reloaded.getRecord(storeName: "items", range: .only(keyNestedArray))?.value.root
                    == .string("array")
            )

            // Index entries survived reopen.
            #expect(
                try reloaded.indexCount(storeName: "items", indexName: "byTag", range: .only(.string("t1")))
                    == 2
            )
            #expect(
                try reloaded.indexGetKey(storeName: "items", indexName: "byCode", range: .only(.number(20)))
                    == keyDate
            )

            _ = (session1, session2)
        }
    }

    @Test func reopenPreservesRichStructuredCloneValuesAndCycles() throws {
        try withTempDirectory { profileDir in
            let context = JSContext()
            let jsValue = try context.evaluate(
                """
                (() => {
                    const buf = new ArrayBuffer(16);
                    const u8 = new Uint8Array(buf, 0, 16);
                    for (let i = 0; i < 16; i++) u8[i] = i * 3;
                    const view = new DataView(buf, 4, 8);
                    const f64 = new Float64Array(buf, 8, 1);
                    const sparse = [];
                    sparse[3] = "three";
                    const shared = { label: "shared" };
                    const obj = {
                        undef: undefined,
                        nil: null,
                        flag: true,
                        negZero: -0,
                        posZero: +0,
                        nan: NaN,
                        posInf: Infinity,
                        negInf: -Infinity,
                        bigZero: 0n,
                        bigPos: 123456789012345678901234567890n,
                        bigNeg: -987654321098765432109876543210n,
                        loneSurrogate: "\\uD800x\\uDFFF",
                        date: new Date(1700000000500),
                        badDate: new Date(NaN),
                        re: /ab+c/gi,
                        buf,
                        u8,
                        view,
                        f64,
                        sparse,
                        a: shared,
                        b: shared
                    };
                    obj.self = obj;
                    return obj;
                })()
                """
            )
            let original = try cloneValue(jsValue, in: context)

            let registry1 = IDBStorageRegistry()
            let session1 = makeStorageKey(origin: "https://rich.example", directory: profileDir)
            var db = IDBDatabaseSnapshot(name: "clones", version: 1)
            try db.createObjectStore(name: "values")
            try db.putRecord(storeName: "values", key: .number(1), value: original)
            try registry1.commitSnapshot(db, for: session1.key)

            let registry2 = IDBStorageRegistry()
            let session2 = makeStorageKey(origin: "https://rich.example", directory: profileDir)
            let reloaded = try #require(try registry2.database(for: session2.key, name: "clones"))
            let record = try #require(try reloaded.getRecord(storeName: "values", range: .only(.number(1))))

            let decodeContext = JSContext()
            let restored = try decodeContext.reconstructStructuredClone(record.value)
            decodeContext.globalObject["restored"] = restored

            let check = try decodeContext.evaluate(
                """
                (() => {
                    const r = restored;
                    if (r.undef !== undefined || !("undef" in r)) return "undef";
                    if (r.nil !== null) return "nil";
                    if (r.flag !== true) return "flag";
                    if (!Object.is(r.negZero, -0)) return "negZero";
                    if (!Object.is(r.posZero, +0)) return "posZero";
                    if (!Number.isNaN(r.nan)) return "nan";
                    if (r.posInf !== Infinity) return "posInf";
                    if (r.negInf !== -Infinity) return "negInf";
                    if (r.bigZero !== 0n) return "bigZero";
                    if (r.bigPos !== 123456789012345678901234567890n) return "bigPos";
                    if (r.bigNeg !== -987654321098765432109876543210n) return "bigNeg";
                    if (r.loneSurrogate.length !== 3) return "loneLen";
                    if (r.loneSurrogate.charCodeAt(0) !== 0xD800) return "lone0";
                    if (r.loneSurrogate.charCodeAt(1) !== 0x78) return "lone1";
                    if (r.loneSurrogate.charCodeAt(2) !== 0xDFFF) return "lone2";
                    if (!(r.date instanceof Date) || r.date.getTime() !== 1700000000500) return "date";
                    if (!(r.badDate instanceof Date) || !Number.isNaN(r.badDate.getTime())) return "badDate";
                    if (!(r.re instanceof RegExp) || r.re.source !== "ab+c" || r.re.flags !== "gi") return "re";
                    if (!(r.buf instanceof ArrayBuffer) || r.buf.byteLength !== 16) return "buf";
                    if (!(r.u8 instanceof Uint8Array) || r.u8.buffer !== r.buf || r.u8[5] !== 15) return "u8";
                    if (!(r.view instanceof DataView) || r.view.buffer !== r.buf || r.view.byteOffset !== 4 || r.view.byteLength !== 8) return "view";
                    if (!(r.f64 instanceof Float64Array) || r.f64.buffer !== r.buf || r.f64.byteOffset !== 8) return "f64";
                    if (!Array.isArray(r.sparse) || r.sparse.length !== 4 || (0 in r.sparse) || r.sparse[3] !== "three") return "sparse";
                    if (r.a !== r.b || r.a.label !== "shared") return "shared";
                    if (r.self !== r) return "cycle";
                    return "ok";
                })()
                """
            )
            if case .string(let status) = check {
                #expect(status == "ok")
            } else {
                Issue.record("Expected string result, got \(check)")
            }
            _ = (session1, session2)
        }
    }

    @Test func deleteDatabaseRemovesFileAndPersistsAcrossReopen() throws {
        try withTempDirectory { profileDir in
            let origin = "https://delete.example"
            let session1 = makeStorageKey(origin: origin, directory: profileDir)
            let registry1 = IDBStorageRegistry()
            let db = IDBDatabaseSnapshot(name: "ephemeral", version: 3)
            try registry1.commitSnapshot(db, for: session1.key)

            let fileURL = IndexedDBPersistence.databaseFileURL(
                in: profileDir,
                origin: origin,
                databaseName: "ephemeral"
            )
            #expect(FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))

            // Delete from a fresh registry without reading first.
            let session2 = makeStorageKey(origin: origin, directory: profileDir)
            let registry2 = IDBStorageRegistry()
            let removedVersion = try registry2.deleteDatabase(for: session2.key, name: "ephemeral")
            #expect(removedVersion == 3)
            #expect(!FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))

            let session3 = makeStorageKey(origin: origin, directory: profileDir)
            let registry3 = IDBStorageRegistry()
            #expect(try registry3.listDatabases(for: session3.key).isEmpty)
            #expect(try registry3.database(for: session3.key, name: "ephemeral") == nil)
            _ = (session1, session2, session3)
        }
    }

    @Test func isolatesProfilesAndOrigins() throws {
        try withTempDirectory { profileA in
            try withTempDirectory { profileB in
                let registry = IDBStorageRegistry()
                let aOrigin1 = makeStorageKey(origin: "https://one.example", directory: profileA)
                let aOrigin2 = makeStorageKey(origin: "https://two.example", directory: profileA)
                let bOrigin1 = makeStorageKey(origin: "https://one.example", directory: profileB)

                try registry.commitSnapshot(
                    IDBDatabaseSnapshot(name: "shared-name", version: 1),
                    for: aOrigin1.key
                )
                try registry.commitSnapshot(
                    IDBDatabaseSnapshot(name: "shared-name", version: 2),
                    for: aOrigin2.key
                )
                try registry.commitSnapshot(
                    IDBDatabaseSnapshot(name: "shared-name", version: 3),
                    for: bOrigin1.key
                )

                let reopened = IDBStorageRegistry()
                let a1 = makeStorageKey(origin: "https://one.example", directory: profileA)
                let a2 = makeStorageKey(origin: "https://two.example", directory: profileA)
                let b1 = makeStorageKey(origin: "https://one.example", directory: profileB)

                #expect(try reopened.database(for: a1.key, name: "shared-name")?.version == 1)
                #expect(try reopened.database(for: a2.key, name: "shared-name")?.version == 2)
                #expect(try reopened.database(for: b1.key, name: "shared-name")?.version == 3)
                _ = (aOrigin1, aOrigin2, bOrigin1, a1, a2, b1)
            }
        }
    }

    @Test func readOnlyLoadsWithoutModifyingDiskFiles() throws {
        try withTempDirectory { profileDir in
            let origin = "https://readonly.example"
            let writable = makeStorageKey(origin: origin, directory: profileDir, isReadOnly: false)
            let registry1 = IDBStorageRegistry()
            let initial = IDBDatabaseSnapshot(name: "notes", version: 2)
            try registry1.commitSnapshot(initial, for: writable.key)

            let fileURL = IndexedDBPersistence.databaseFileURL(
                in: profileDir,
                origin: origin,
                databaseName: "notes"
            )
            let beforeBytes = try Data(contentsOf: fileURL)

            let readOnly = makeStorageKey(origin: origin, directory: profileDir, isReadOnly: true)
            let registry2 = IDBStorageRegistry()
            #expect(try registry2.database(for: readOnly.key, name: "notes")?.version == 2)

            // Mutate and delete in read-only session: visible in memory, never on disk.
            try registry2.commitSnapshot(IDBDatabaseSnapshot(name: "notes", version: 9), for: readOnly.key)
            try registry2.commitSnapshot(IDBDatabaseSnapshot(name: "temp", version: 1), for: readOnly.key)
            #expect(try registry2.database(for: readOnly.key, name: "notes")?.version == 9)
            try registry2.deleteDatabase(for: readOnly.key, name: "notes")
            #expect(try registry2.database(for: readOnly.key, name: "notes") == nil)

            let afterBytes = try Data(contentsOf: fileURL)
            #expect(afterBytes == beforeBytes)

            let tempURL = IndexedDBPersistence.databaseFileURL(
                in: profileDir,
                origin: origin,
                databaseName: "temp"
            )
            #expect(!FileManager.default.fileExists(atPath: tempURL.path(percentEncoded: false)))
            _ = (writable, readOnly)
        }
    }

    @Test func memoryDefaultWritesZeroFiles() throws {
        try withTempDirectory { unusedDir in
            let memory = makeStorageKey(origin: "https://mem.example", directory: nil)
            let registry = IDBStorageRegistry()
            try registry.commitSnapshot(IDBDatabaseSnapshot(name: "volatile", version: 1), for: memory.key)
            #expect(try registry.database(for: memory.key, name: "volatile")?.version == 1)
            try registry.deleteDatabase(for: memory.key, name: "volatile")
            let contents = try FileManager.default.contentsOfDirectory(
                atPath: unusedDir.path(percentEncoded: false)
            )
            #expect(contents.isEmpty)
            _ = memory
        }
    }

    @Test func createsPrivateDirectoriesAndFilesStrictlyUnderIndexedDBFolder() throws {
        try withTempDirectory { profileDir in
            let origin = "https://perms.example"
            let session = makeStorageKey(origin: origin, directory: profileDir)
            let registry = IDBStorageRegistry()
            try registry.commitSnapshot(IDBDatabaseSnapshot(name: "secure", version: 1), for: session.key)

            let topEntries = try FileManager.default.contentsOfDirectory(
                atPath: profileDir.path(percentEncoded: false)
            )
            #expect(topEntries == ["indexeddb"])

            let rootDir = IndexedDBPersistence.rootDirectory(in: profileDir)
            let originDir = IndexedDBPersistence.originDirectory(in: profileDir, origin: origin)
            let fileURL = IndexedDBPersistence.databaseFileURL(
                in: profileDir,
                origin: origin,
                databaseName: "secure"
            )
            #expect(try posixPermissions(of: rootDir) == 0o700)
            #expect(try posixPermissions(of: originDir) == 0o700)
            #expect(try posixPermissions(of: fileURL) == 0o600)
            _ = session
        }
    }

    @Test func skipsCorruptNewerVersionAndTempFilesGracefully() throws {
        try withTempDirectory { profileDir in
            let origin = "https://resilient.example"
            let session1 = makeStorageKey(origin: origin, directory: profileDir)
            let registry1 = IDBStorageRegistry()
            try registry1.commitSnapshot(IDBDatabaseSnapshot(name: "good", version: 4), for: session1.key)

            let originDir = IndexedDBPersistence.originDirectory(in: profileDir, origin: origin)
            let corruptURL = originDir.appending(path: "corrupt.json")
            let newerURL = originDir.appending(path: "newer.json")
            let tmpURL = originDir.appending(path: ".leftover.tmp")
            let newerBytes = Data(#"{"formatVersion":99,"origin":"https://resilient.example"}"#.utf8)
            try Data("{invalid json".utf8).write(to: corruptURL)
            try newerBytes.write(to: newerURL)
            try Data("partial".utf8).write(to: tmpURL)

            let session2 = makeStorageKey(origin: origin, directory: profileDir)
            let registry2 = IDBStorageRegistry()
            let list = try registry2.listDatabases(for: session2.key)
            #expect(list.count == 1)
            #expect(list[0].name == "good")
            #expect(list[0].version == 4)
            #expect(try Data(contentsOf: newerURL) == newerBytes)
            _ = (session1, session2)
        }
    }

    @Test func persistsMapSetAndBlobEndToEndAcrossBrowserSessions() async throws {
        let profileDir = FileManager.default.temporaryDirectory
            .appending(path: "idb-e2e-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: profileDir) }

        let url = URL(string: "https://persist-e2e.example/")!

        // Session 1: write Map, Set, and Blob via live window.indexedDB.
        do {
            let session1 = BrowserSession(storageDirectory: profileDir)
            let page1 = Page(
                html: """
                    <script>
                      const req = indexedDB.open("app-db", 1);
                      req.onupgradeneeded = () => {
                        req.result.createObjectStore("items", { keyPath: "id" });
                      };
                      req.onsuccess = () => {
                        const db = req.result;
                        const tx = db.transaction("items", "readwrite");
                        tx.objectStore("items").put({
                          id: "r1",
                          map: new Map([["k1", 10], ["k2", 20]]),
                          set: new Set(["a", "b"]),
                          blob: new Blob(["hello-disk"], { type: "text/plain" }),
                        });
                        tx.oncomplete = () => { db.close(); document.title = "written"; };
                        tx.onerror = () => { document.title = "err:" + tx.error; };
                      };
                    </script>
                    """,
                url: url
            )
            defer { page1.close() }
            try await page1.prepare(session: session1)
            while try await page1.runDueTask(session: session1) != nil {}
            #expect(page1.diagnostics.isEmpty)
            #expect(page1.title == "written")
        }

        // Session 2: brand new BrowserSession pointing to the same profile directory reads it back!
        do {
            let session2 = BrowserSession(storageDirectory: profileDir)
            let page2 = Page(
                html: """
                    <script>
                      const req = indexedDB.open("app-db", 1);
                      req.onsuccess = () => {
                        const db = req.result;
                        const tx = db.transaction("items", "readonly");
                        const getReq = tx.objectStore("items").get("r1");
                        getReq.onsuccess = async () => {
                          const v = getReq.result;
                          const text = await v.blob.text();
                          const ok =
                            v.map instanceof Map && v.map.get("k1") === 10 && v.map.get("k2") === 20 &&
                            v.set instanceof Set && v.set.has("a") && v.set.has("b") && v.set.size === 2 &&
                            v.blob instanceof Blob && v.blob.type === "text/plain" && text === "hello-disk";
                          db.close();
                          document.title = ok ? "reloaded-ok" : "mismatch";
                        };
                      };
                    </script>
                    """,
                url: url
            )
            defer { page2.close() }
            try await page2.prepare(session: session2)
            let deadline = ContinuousClock.now + .seconds(2)
            while page2.title != "reloaded-ok" && !page2.title.hasPrefix("mismatch"),
                ContinuousClock.now < deadline
            {
                if try await page2.runDueTask(session: session2) == nil {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            #expect(page2.diagnostics.isEmpty)
            #expect(page2.title == "reloaded-ok")
        }
    }

    @Test func rejectsSymlinkedIndexedDBDirectories() throws {
        try withTempDirectory { profileDir in
            try withTempDirectory { outsideDir in
                let rootLink = IndexedDBPersistence.rootDirectory(in: profileDir)
                try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: outsideDir)

                let session = makeStorageKey(origin: "https://symlink.example", directory: profileDir)
                let registry = IDBStorageRegistry()
                #expect(throws: (any Error).self) {
                    try registry.commitSnapshot(
                        IDBDatabaseSnapshot(name: "escape", version: 1),
                        for: session.key
                    )
                }
                let outsideEntries = try FileManager.default.contentsOfDirectory(
                    atPath: outsideDir.path(percentEncoded: false)
                )
                #expect(outsideEntries.isEmpty)
                #expect(try registry.listDatabases(for: session.key).isEmpty)
                _ = session
            }
        }
    }
}
