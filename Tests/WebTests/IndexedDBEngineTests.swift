import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

private func makeClone(_ text: String) throws -> JSStructuredClone {
    let context = JSContext()
    return try context.withStructuredClone(.string(text), transfer: .sequence(.undefined)) { $0 }
}

private func cloneString(_ clone: JSStructuredClone) -> String? {
    if case .string(let value) = clone.root { return value.text }
    return nil
}

private func storageKey(origin: String, storage: LocalStorage = LocalStorage()) -> LocalStorage.Key {
    let url = URL(string: origin)!
    return storage.area(for: url, ancestors: [url])!.storageKey
}

@Suite("IndexedDBEngine")
struct IndexedDBEngineTests {
    // MARK: - IDBEngineError

    @Test func errorDOMExceptionNamesAndMessages() {
        let cases: [(IDBEngineError, String, String)] = [
            (.constraint("c"), "ConstraintError", "c"),
            (.data("d"), "DataError", "d"),
            (.notFound("n"), "NotFoundError", "n"),
            (.readOnly("r"), "ReadOnlyError", "r"),
            (.transactionInactive("t"), "TransactionInactiveError", "t"),
            (.invalidState("is"), "InvalidStateError", "is"),
            (.invalidAccess("ia"), "InvalidAccessError", "ia"),
            (.version("v"), "VersionError", "v"),
            (.abort("a"), "AbortError", "a"),
            (.syntax("sy"), "SyntaxError", "sy"),
            (.security("se"), "SecurityError", "se"),
        ]
        for (error, expectedName, expectedMessage) in cases {
            #expect(error.domExceptionName == expectedName)
            #expect(error.message == expectedMessage)
        }
    }

    // MARK: - IDBKey ordering, normalization, equality & hashing

    @Test func keyTypePrecedenceAndOrdering() throws {
        let keys: [IDBKey] = [
            .number(-.infinity),
            .number(-10),
            try IDBKey.makeNumber(-0.0),
            .number(1.5),
            .number(.infinity),
            .date(-100),
            .date(0),
            .date(100),
            .string(""),
            .string("A"),
            .string("a"),
            .binary(Data()),
            .binary(Data([0x00])),
            .binary(Data([0x00, 0x01])),
            .binary(Data([0x7F])),
            .binary(Data([0x80])),
            .binary(Data([0xFF])),
            .array([]),
            .array([.number(1)]),
            .array([.number(1), .number(2)]),
            .array([.number(2)]),
            .array([.string("a")]),
            .array([.array([])]),
        ]
        for i in keys.indices {
            #expect(IDBKey.compare(keys[i], keys[i]) == 0)
            for j in (i + 1)..<keys.count {
                #expect(IDBKey.compare(keys[i], keys[j]) == -1)
                #expect(IDBKey.compare(keys[j], keys[i]) == 1)
                #expect(keys[i] < keys[j])
                #expect(keys[i] != keys[j])
            }
        }
    }

    @Test func keyNegativeZeroNormalizationAndNaNRejection() throws {
        let pos = try IDBKey.makeNumber(0.0)
        let neg = try IDBKey.makeNumber(-0.0)
        if case .number(let raw) = neg {
            #expect(raw.bitPattern == 0)
        } else {
            Issue.record("Expected number key")
        }
        #expect(pos == neg)
        #expect(IDBKey.compare(.number(-0.0), .number(0.0)) == 0)
        #expect(IDBKey.compare(.date(-0.0), .date(0.0)) == 0)
        var set: Set<IDBKey> = [.number(-0.0)]
        #expect(set.contains(.number(0.0)))
        set.insert(.date(-0.0))
        #expect(set.contains(.date(0.0)))
        #expect(set.count == 2)

        #expect(throws: IDBEngineError.self) {
            _ = try IDBKey.makeNumber(.nan)
        }
        #expect(throws: IDBEngineError.self) {
            _ = try IDBKey.makeDate(.nan)
        }
    }

    @Test func keyUTF16StringOrdering() {
        // U+10000 encodes as surrogate pair [0xD800, 0xDC00], which is less than U+FF00 [0xFF00] in UTF-16.
        let supplementary = IDBKey.string("\u{10000}")
        let bmpHigh = IDBKey.string("\u{FF00}")
        #expect(IDBKey.compare(supplementary, bmpHigh) == -1)
        #expect(supplementary < bmpHigh)

        // Canonically equivalent strings must remain distinct under UTF-16 code-unit equality.
        let decomposed = IDBKey.string("e\u{0301}")  // [0x0065, 0x0301]
        let precomposed = IDBKey.string("\u{00E9}")  // [0x00E9]
        #expect(decomposed != precomposed)
        #expect(IDBKey.compare(decomposed, precomposed) == -1)
        let set: Set<IDBKey> = [decomposed, precomposed]
        #expect(set.count == 2)
    }

    @Test func keyBinarySliceOrdering() {
        let base = Data([0xAA, 0x01, 0x80, 0xBB])
        let slice = base[1..<3]  // non-zero startIndex: [0x01, 0x80]
        #expect(IDBKey.compare(.binary(slice), .binary(Data([0x01, 0x80]))) == 0)
        #expect(IDBKey.compare(.binary(slice), .binary(Data([0x01, 0x7F]))) == 1)
        #expect(IDBKey.compare(.binary(slice), .binary(Data([0x01, 0x81]))) == -1)
    }

    // MARK: - IDBKeyRangeValue

    @Test func keyRangeInclusionAndValidation() throws {
        let only = try IDBKeyRangeValue.only(.number(5))
        #expect(only.includes(.number(5)))
        #expect(only.includes(.number(5.0)))
        #expect(!only.includes(.number(4)))
        #expect(!only.includes(.number(6)))

        let lowerClosed = try IDBKeyRangeValue.lowerBound(.number(5))
        #expect(lowerClosed.includes(.number(5)))
        #expect(lowerClosed.includes(.number(10)))
        #expect(!lowerClosed.includes(.number(4.9)))

        let lowerOpen = try IDBKeyRangeValue.lowerBound(.number(5), open: true)
        #expect(!lowerOpen.includes(.number(5)))
        #expect(lowerOpen.includes(.number(5.1)))

        let upperClosed = try IDBKeyRangeValue.upperBound(.number(5))
        #expect(upperClosed.includes(.number(5)))
        #expect(upperClosed.includes(.number(-100)))
        #expect(!upperClosed.includes(.number(5.1)))

        let upperOpen = try IDBKeyRangeValue.upperBound(.number(5), open: true)
        #expect(!upperOpen.includes(.number(5)))
        #expect(upperOpen.includes(.number(4.9)))

        let bounded = try IDBKeyRangeValue.bound(.number(2), .number(8), lowerOpen: true, upperOpen: false)
        #expect(!bounded.includes(.number(2)))
        #expect(bounded.includes(.number(5)))
        #expect(bounded.includes(.number(8)))
        #expect(!bounded.includes(.number(9)))

        // Invalid ranges throw DataError.
        do {
            _ = try IDBKeyRangeValue.bound(.number(5), .number(4))
            Issue.record("Expected DataError for lower > upper")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "DataError")
        }
        do {
            _ = try IDBKeyRangeValue.bound(.number(5), .number(5), lowerOpen: true)
            Issue.record("Expected DataError for equal open lower bound")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "DataError")
        }
        do {
            _ = try IDBKeyRangeValue.bound(.number(5), .number(5), upperOpen: true)
            Issue.record("Expected DataError for equal open upper bound")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "DataError")
        }
        do {
            _ = try IDBKeyRangeValue.only(.array([.number(.nan)]))
            Issue.record("Expected DataError for nested NaN key")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "DataError")
        }
    }

    // MARK: - IDBKeyPath validation

    @Test func keyPathValidation() throws {
        // Valid key paths.
        try IDBKeyPath.validate(.single(""))
        try IDBKeyPath.validate(.single("id"))
        try IDBKeyPath.validate(.single("user.profile.email"))
        try IDBKeyPath.validate(.single("$foo._bar.class"))
        try IDBKeyPath.validate(.single("naïve.αβ"))
        try IDBKeyPath.validate(.array(["a", "b.c", "$d"]))

        // Invalid key paths must throw SyntaxError.
        let invalid: [IDBKeyPath] = [
            .array([]),
            .array([""]),
            .array(["valid", "bad-segment"]),
            .single(".a"),
            .single("a."),
            .single("a..b"),
            .single("a b"),
            .single("a[0]"),
            .single("0abc"),
            .single("a-b"),
            .single("a\\b"),
        ]
        for path in invalid {
            do {
                try IDBKeyPath.validate(path)
                Issue.record("Expected SyntaxError for keyPath \(path)")
            } catch let error as IDBEngineError {
                #expect(error.domExceptionName == "SyntaxError")
            }
        }
    }

    // MARK: - Key generator

    @Test func keyGeneratorAdvancementAndOverflow() throws {
        var gen = IDBKeyGenerator()
        #expect(gen.currentNumber == 1)
        #expect(try gen.generateKey() == .number(1))
        #expect(try gen.generateKey() == .number(2))

        // Keys < currentNumber or non-numeric keys do not move the generator backward or forward.
        gen.update(for: .number(-5))
        gen.update(for: .number(0.5))
        gen.update(for: .number(1.9))
        gen.update(for: .string("zzz"))
        #expect(gen.currentNumber == 3)

        // Explicit numeric key >= currentNumber advances to floor(key) + 1.
        gen.update(for: .number(10.8))
        #expect(gen.currentNumber == 11)
        #expect(try gen.generateKey() == .number(11))

        // Near 2^53 boundary: inserting 2^53 - 1 allows generating 2^53, then overflows.
        let maxVal = IDBKeyGenerator.maximumValue
        gen.update(for: .number(Double(maxVal - 1)))
        #expect(try gen.generateKey() == .number(Double(maxVal)))
        do {
            _ = try gen.generateKey()
            Issue.record("Expected ConstraintError on overflow")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "ConstraintError")
        }

        // Huge explicit numeric key clamps cleanly without trapping.
        var gen2 = IDBKeyGenerator()
        gen2.update(for: .number(1e30))
        #expect(throws: IDBEngineError.self) {
            _ = try gen2.generateKey()
        }
        var gen3 = IDBKeyGenerator()
        gen3.update(for: .number(.infinity))
        #expect(throws: IDBEngineError.self) {
            _ = try gen3.generateKey()
        }
    }

    // MARK: - Schema, CRUD, unique & multiEntry indexes

    @Test func storeAndIndexSchemaValidationAndSorting() throws {
        var db = IDBDatabaseSnapshot(name: "items", version: 1)
        try db.createObjectStore(name: "zebra", keyPath: .single("id"), autoIncrement: true)
        try db.createObjectStore(name: "alpha")
        try db.createObjectStore(name: "\u{10000}")
        try db.createObjectStore(name: "\u{FF00}")
        #expect(db.objectStoreNames == ["alpha", "zebra", "\u{10000}", "\u{FF00}"])

        // Invalid store configurations.
        do {
            try db.createObjectStore(name: "bad", keyPath: .single(""), autoIncrement: true)
            Issue.record("Expected InvalidAccessError")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "InvalidAccessError")
        }
        do {
            try db.createObjectStore(name: "bad2", keyPath: .array(["a"]), autoIncrement: true)
            Issue.record("Expected InvalidAccessError")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "InvalidAccessError")
        }
        do {
            try db.createObjectStore(name: "alpha")
            Issue.record("Expected ConstraintError")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "ConstraintError")
        }

        // Indexes sorted by UTF-16 code units.
        try db.createIndex(
            storeName: "alpha",
            indexName: "zIdx",
            keyPath: .single("z"),
            populate: { _ in [] }
        )
        try db.createIndex(
            storeName: "alpha",
            indexName: "aIdx",
            keyPath: .single("a"),
            populate: { _ in [] }
        )
        #expect(db.objectStoreMetadata(named: "alpha")?.indexNames == ["aIdx", "zIdx"])

        // multiEntry + array keyPath throws InvalidAccessError.
        do {
            try db.createIndex(
                storeName: "alpha",
                indexName: "badIdx",
                keyPath: .array(["a", "b"]),
                multiEntry: true,
                populate: { _ in [] }
            )
            Issue.record("Expected InvalidAccessError")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "InvalidAccessError")
        }

        // Rename store & index (including self-rename no-op).
        try db.renameObjectStore(oldName: "alpha", newName: "alpha")
        try db.renameObjectStore(oldName: "alpha", newName: "beta")
        #expect(db.objectStoreMetadata(named: "alpha") == nil)
        #expect(db.objectStoreMetadata(named: "beta")?.name == "beta")
        try db.renameIndex(storeName: "beta", oldName: "zIdx", newName: "0Idx")
        #expect(db.objectStoreMetadata(named: "beta")?.indexNames == ["0Idx", "aIdx"])
    }

    @Test func atomicPutAddUniqueIndexAndQueries() throws {
        var db = IDBDatabaseSnapshot(name: "records", version: 1)
        try db.createObjectStore(name: "docs", autoIncrement: true)
        try db.createIndex(
            storeName: "docs",
            indexName: "email",
            keyPath: .single("email"),
            unique: true,
            populate: { _ in [] }
        )
        try db.createIndex(
            storeName: "docs",
            indexName: "tags",
            keyPath: .single("tags"),
            unique: true,
            multiEntry: true,
            populate: { _ in [] }
        )

        let v1 = try makeClone("first")
        let v2 = try makeClone("second")
        let v3 = try makeClone("third")

        // Duplicate keys within a single record's multiEntry array deduplicate instead of violating unique.
        try db.putRecord(
            storeName: "docs",
            key: .number(1),
            value: v1,
            noOverwrite: true,
            indexKeys: [
                "email": [.string("a@example.test")],
                "tags": [.string("t1"), .string("t1"), .number(-0.0), .number(0.0)],
            ]
        )
        #expect(try db.indexCount(storeName: "docs", indexName: "tags") == 2)

        // add (noOverwrite: true) rejects existing primary key.
        do {
            try db.putRecord(storeName: "docs", key: .number(1), value: v2, noOverwrite: true)
            Issue.record("Expected ConstraintError on duplicate primary key")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "ConstraintError")
        }

        // Atomic rollback when unique index fails: record 2 is not inserted, generator stays at 2.
        let genBefore = try db.keyGeneratorCurrentNumber(storeName: "docs")
        do {
            try db.putRecord(
                storeName: "docs",
                key: .number(2),
                value: v2,
                indexKeys: ["email": [.string("a@example.test")]]
            )
            Issue.record("Expected ConstraintError on duplicate unique index key")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "ConstraintError")
        }
        #expect(try db.count(storeName: "docs") == 1)
        #expect(try db.keyGeneratorCurrentNumber(storeName: "docs") == genBefore)

        // Overwriting the same primary key with the same unique index key succeeds.
        try db.putRecord(
            storeName: "docs",
            key: .number(1),
            value: v2,
            noOverwrite: false,
            indexKeys: [
                "email": [.string("a@example.test")],
                "tags": [.string("t2")],
            ]
        )
        #expect(cloneString(try db.getRecord(storeName: "docs", range: .only(.number(1)))!.value) == "second")
        #expect(try db.indexGetKey(storeName: "docs", indexName: "tags", range: .only(.string("t1"))) == nil)
        #expect(
            try db.indexGetKey(storeName: "docs", indexName: "tags", range: .only(.string("t2")))
                == .number(1)
        )

        // Insert another record, test getAll / getAllKeys / count / delete / clear.
        try db.putRecord(
            storeName: "docs",
            key: .number(5),
            value: v3,
            indexKeys: ["email": [.string("b@example.test")], "tags": [.string("t3")]]
        )
        #expect(try db.getAllKeys(storeName: "docs") == [.number(1), .number(5)])
        #expect(try db.getAll(storeName: "docs", count: 1).count == 1)
        #expect(try db.getAll(storeName: "docs", count: 0).count == 2)  // 0 means unbounded per spec
        #expect(
            cloneString(
                try db.indexGet(
                    storeName: "docs",
                    indexName: "email",
                    range: .only(.string("b@example.test"))
                )!
            ) == "third"
        )
        #expect(
            try db.indexGetAllKeys(storeName: "docs", indexName: "email") == [.number(1), .number(5)]
        )
        #expect(try db.indexGetAll(storeName: "docs", indexName: "email", count: 1).count == 1)

        try db.deleteRecords(storeName: "docs", range: .only(.number(1)))
        #expect(try db.count(storeName: "docs") == 1)
        #expect(try db.indexCount(storeName: "docs", indexName: "email") == 1)

        // clear() removes all records & index entries but does NOT reset the key generator.
        let genBeforeClear = try db.keyGeneratorCurrentNumber(storeName: "docs")
        try db.clearStore(storeName: "docs")
        #expect(try db.count(storeName: "docs") == 0)
        #expect(try db.indexCount(storeName: "docs", indexName: "email") == 0)
        #expect(try db.keyGeneratorCurrentNumber(storeName: "docs") == genBeforeClear)
    }

    @Test func createIndexPopulateFailureLeavesStoreUnchanged() throws {
        var db = IDBDatabaseSnapshot(name: "pop", version: 1)
        try db.createObjectStore(name: "s")
        try db.putRecord(storeName: "s", key: .number(1), value: try makeClone("x"))
        try db.putRecord(storeName: "s", key: .number(2), value: try makeClone("x"))

        do {
            try db.createIndex(
                storeName: "s",
                indexName: "dup",
                keyPath: .single("v"),
                unique: true,
                populate: { clone in [.string(cloneString(clone) ?? "")] }
            )
            Issue.record("Expected ConstraintError during index population")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "ConstraintError")
        }
        #expect(db.objectStoreMetadata(named: "s")?.indexNames.isEmpty == true)
    }

    // MARK: - Cursors

    @Test func cursorAllDirectionsContinuePrimaryKeyAndAdvance() throws {
        var db = IDBDatabaseSnapshot(name: "cur", version: 1)
        try db.createObjectStore(name: "s")
        try db.createIndex(storeName: "s", indexName: "group", keyPath: .single("g"), populate: { _ in [] })

        let entries: [(Double, String, String)] = [
            (1, "a", "a1"),
            (2, "a", "a2"),
            (10, "b", "b10"),
            (20, "b", "b20"),
            (30, "c", "c30"),
        ]
        for (pk, g, label) in entries {
            try db.putRecord(
                storeName: "s",
                key: .number(pk),
                value: try makeClone(label),
                indexKeys: ["group": [.string(g)]]
            )
        }

        let source = IDBCursorSource.index(storeName: "s", indexName: "group")

        func collect(_ direction: IDBCursorDirection, range: IDBKeyRangeValue? = nil) throws -> [(
            String, Double
        )] {
            var out: [(String, Double)] = []
            var pos: IDBKey?
            var pk: IDBKey?
            while let step = try db.stepCursor(
                source: source,
                range: range,
                direction: direction,
                position: pos,
                objectStorePosition: pk
            ) {
                guard case .string(let k) = step.key, case .number(let p) = step.primaryKey else {
                    Issue.record("Unexpected key types")
                    break
                }
                out.append((k, p))
                pos = step.key
                pk = step.primaryKey
            }
            return out
        }

        let next = try collect(.next)
        #expect(next.count == 5)
        #expect(next.map(\.1) == [1, 2, 10, 20, 30])

        let nextUnique = try collect(.nextUnique)
        #expect(nextUnique.map(\.0) == ["a", "b", "c"])
        #expect(nextUnique.map(\.1) == [1, 10, 30])

        let prev = try collect(.prev)
        #expect(prev.map(\.1) == [30, 20, 10, 2, 1])

        // Per W3C IndexedDB §4.7, prevunique returns the LOWEST primary key for each duplicate index key.
        let prevUnique = try collect(.prevUnique)
        #expect(prevUnique.map(\.0) == ["c", "b", "a"])
        #expect(prevUnique.map(\.1) == [30, 10, 1])

        // continue(key) & continuePrimaryKey(key, primaryKey).
        let seekForward = try db.stepCursor(
            source: source,
            range: nil,
            direction: .next,
            position: .string("a"),
            objectStorePosition: .number(1),
            targetKey: .string("b"),
            targetPrimaryKey: .number(15)
        )
        #expect(seekForward?.key == .string("b"))
        #expect(seekForward?.primaryKey == .number(20))

        let seekBackward = try db.stepCursor(
            source: source,
            range: nil,
            direction: .prev,
            position: .string("c"),
            objectStorePosition: .number(30),
            targetKey: .string("b"),
            targetPrimaryKey: .number(15)
        )
        #expect(seekBackward?.key == .string("b"))
        #expect(seekBackward?.primaryKey == .number(10))

        // advance(count) skips unique keys when direction is unique.
        let advancedUnique = try db.stepCursor(
            source: source,
            range: nil,
            direction: .prevUnique,
            position: nil,
            objectStorePosition: nil,
            count: 2
        )
        #expect(advancedUnique?.key == .string("b"))
        #expect(advancedUnique?.primaryKey == .number(10))

        // Deleting the current record still allows continuing to the next key cleanly.
        try db.deleteRecords(storeName: "s", range: .only(.number(10)))
        let afterDelete = try db.stepCursor(
            source: source,
            range: nil,
            direction: .next,
            position: .string("b"),
            objectStorePosition: .number(10)
        )
        #expect(afterDelete?.primaryKey == .number(20))

        // Direction violation throws DataError.
        do {
            _ = try db.stepCursor(
                source: source,
                range: nil,
                direction: .next,
                position: .string("b"),
                objectStorePosition: .number(20),
                targetKey: .string("a")
            )
            Issue.record("Expected DataError for backward continue on forward cursor")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "DataError")
        }

        // continuePrimaryKey on unique cursor throws InvalidAccessError.
        do {
            _ = try db.stepCursor(
                source: source,
                range: nil,
                direction: .nextUnique,
                position: nil,
                objectStorePosition: nil,
                targetKey: .string("a"),
                targetPrimaryKey: .number(1)
            )
            Issue.record("Expected InvalidAccessError for continuePrimaryKey on nextunique")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "InvalidAccessError")
        }
    }

    // MARK: - Snapshot rollback

    @Test func snapshotRollbackRestoresSchemaAndData() throws {
        var db = IDBDatabaseSnapshot(name: "tx", version: 1)
        try db.createObjectStore(name: "users", autoIncrement: true)
        try db.createIndex(
            storeName: "users",
            indexName: "byName",
            keyPath: .single("name"),
            populate: { _ in [] }
        )
        try db.putRecord(
            storeName: "users",
            key: .number(1),
            value: try makeClone("alice"),
            indexKeys: ["byName": [.string("alice")]]
        )

        let saved = db

        // Simulate a versionchange transaction that mutates version, schema, key generator, and records.
        db.version = 2
        try db.createObjectStore(name: "logs")
        try db.renameIndex(storeName: "users", oldName: "byName", newName: "renamed")
        try db.putRecord(
            storeName: "users",
            key: .number(100),
            value: try makeClone("bob"),
            indexKeys: ["renamed": [.string("bob")]]
        )
        try db.deleteRecords(storeName: "users", range: .only(.number(1)))

        // Roll back atomically.
        db = saved
        #expect(db.version == 1)
        #expect(db.objectStoreNames == ["users"])
        #expect(db.objectStoreMetadata(named: "users")?.indexNames == ["byName"])
        #expect(try db.keyGeneratorCurrentNumber(storeName: "users") == 2)
        #expect(try db.count(storeName: "users") == 1)
        #expect(cloneString(try db.getRecord(storeName: "users", range: .only(.number(1)))!.value) == "alice")
    }

    // MARK: - IDBStorageRegistry isolation & session cleanup

    @Test func storageRegistryIsolationOpaqueOriginAndCleanup() throws {
        let registry = IDBStorageRegistry()
        var sessionA: LocalStorage? = LocalStorage()
        let sessionB = LocalStorage()

        let keyA1 = storageKey(origin: "https://one.example", storage: sessionA!)
        let keyA2 = storageKey(origin: "https://two.example", storage: sessionA!)
        let keyB1 = storageKey(origin: "https://one.example", storage: sessionB)
        let opaque = LocalStorage.Key()

        // Opaque origin rejected with SecurityError.
        do {
            _ = try registry.listDatabases(for: opaque)
            Issue.record("Expected SecurityError for opaque origin")
        } catch let error as IDBEngineError {
            #expect(error.domExceptionName == "SecurityError")
        }

        // Exact UTF-16 database names stay distinct and sort by UTF-16 code units.
        try registry.commitSnapshot(IDBDatabaseSnapshot(name: "\u{00E9}", version: 2), for: keyA1)
        try registry.commitSnapshot(IDBDatabaseSnapshot(name: "e\u{0301}", version: 1), for: keyA1)
        try registry.commitSnapshot(IDBDatabaseSnapshot(name: "other", version: 3), for: keyA2)
        try registry.commitSnapshot(IDBDatabaseSnapshot(name: "sessionB-db", version: 1), for: keyB1)

        let listedA1 = try registry.listDatabases(for: keyA1)
        #expect(listedA1.map(\.name) == ["e\u{0301}", "\u{00E9}"])
        #expect(listedA1.map(\.version) == [1, 2])
        #expect(try registry.listDatabases(for: keyA2).map(\.name) == ["other"])
        #expect(try registry.listDatabases(for: keyB1).map(\.name) == ["sessionB-db"])

        #expect(try registry.deleteDatabase(for: keyA1, name: "e\u{0301}") == 1)
        #expect(try registry.listDatabases(for: keyA1).map(\.name) == ["\u{00E9}"])

        // Releasing sessionA's LocalStorage triggers automatic cleanup via LocalStorage.registerSessionCleanup.
        sessionA = nil
        #expect(try registry.listDatabases(for: keyA1).isEmpty)
        #expect(try registry.listDatabases(for: keyA2).isEmpty)
        #expect(try registry.listDatabases(for: keyB1).map(\.name) == ["sessionB-db"])
    }
}
