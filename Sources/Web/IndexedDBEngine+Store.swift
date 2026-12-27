import Foundation
import JavaScript

/// Metadata describing an IndexedDB index.
struct IDBIndexMetadata: Sendable, Equatable {
    var name: String
    var keyPath: IDBKeyPath
    var unique: Bool
    var multiEntry: Bool
}

/// Metadata describing an IndexedDB object store.
/// `indexNames` is always sorted strictly by UTF-16 code units.
struct IDBObjectStoreMetadata: Sendable, Equatable {
    var name: String
    var keyPath: IDBKeyPath?
    var autoIncrement: Bool
    var indexNames: [String]
}

/// An object store record pairing a primary key with its structured-cloned value.
struct IDBRecord: Sendable {
    let key: IDBKey
    let value: JSStructuredClone
}

/// An index record pairing an index key, its primary key, and the referenced value.
struct IDBIndexRecord: Sendable {
    let indexKey: IDBKey
    let primaryKey: IDBKey
    let value: JSStructuredClone
}

/// Target object store or index for cursor iteration.
enum IDBCursorSource: Sendable, Equatable {
    case objectStore(name: String)
    case index(storeName: String, indexName: String)
}

/// The resolved position returned by `IDBDatabaseSnapshot.stepCursor`.
struct IDBCursorStep: Sendable {
    let key: IDBKey
    let primaryKey: IDBKey
    let value: JSStructuredClone
}

/// W3C IndexedDB 3.0 §2.11 key generator.
struct IDBKeyGenerator: Sendable, Equatable {
    static let maximumValue: Int64 = 9_007_199_254_740_992  // 2^53

    var currentNumber: Int64 = 1

    mutating func generateKey() throws -> IDBKey {
        guard currentNumber <= Self.maximumValue else {
            throw IDBEngineError.constraint("Key generator has reached its maximum value")
        }
        let generated = currentNumber
        currentNumber += 1
        return .number(Double(generated))
    }

    mutating func update(for key: IDBKey) {
        guard case .number(let number) = key, !number.isNaN, number >= 1 else { return }
        let floored: Int64
        if number >= Double(Self.maximumValue) {
            floored = Self.maximumValue
        } else {
            floored = Int64(floor(number))
        }
        if floored >= currentNumber {
            currentNumber = floored + 1
        }
    }
}

/// Complete copy-on-write snapshot of an IndexedDB database.
/// Because all nested storage is pure Swift value types, saving or restoring a
/// snapshot for atomic `readwrite` / `versionchange` rollback is O(1).
struct IDBDatabaseSnapshot: Sendable {
    private struct IndexEntry: Sendable {
        let indexKey: IDBKey
        let primaryKey: IDBKey

        static func compare(_ a: IndexEntry, _ b: IndexEntry) -> Int {
            let keyCmp = IDBKey.compare(a.indexKey, b.indexKey)
            if keyCmp != 0 { return keyCmp }
            return IDBKey.compare(a.primaryKey, b.primaryKey)
        }
    }

    private struct IndexState: Sendable {
        var metadata: IDBIndexMetadata
        var entries: [IndexEntry] = []

        func lowerBound(forIndexKey key: IDBKey) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if IDBKey.compare(entries[mid].indexKey, key) < 0 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        func upperBound(forIndexKey key: IDBKey) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if IDBKey.compare(entries[mid].indexKey, key) <= 0 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        func sliceBounds(for range: IDBKeyRangeValue?) -> Range<Int> {
            guard let range else { return 0..<entries.count }
            let start: Int
            if let lower = range.lower {
                start = range.lowerOpen ? upperBound(forIndexKey: lower) : lowerBound(forIndexKey: lower)
            } else {
                start = 0
            }
            let end: Int
            if let upper = range.upper {
                end = range.upperOpen ? lowerBound(forIndexKey: upper) : upperBound(forIndexKey: upper)
            } else {
                end = entries.count
            }
            return start..<max(start, end)
        }

        func insertionIndex(for entry: IndexEntry) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if IndexEntry.compare(entries[mid], entry) < 0 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        func hasConflict(indexKey: IDBKey, excludingPrimaryKey primaryKey: IDBKey?) -> Bool {
            let start = lowerBound(forIndexKey: indexKey)
            var index = start
            while index < entries.count && IDBKey.compare(entries[index].indexKey, indexKey) == 0 {
                if let primaryKey {
                    if IDBKey.compare(entries[index].primaryKey, primaryKey) != 0 {
                        return true
                    }
                } else {
                    return true
                }
                index += 1
            }
            return false
        }

        mutating func insert(_ entry: IndexEntry) {
            let index = insertionIndex(for: entry)
            entries.insert(entry, at: index)
        }

        mutating func removeEntries(forPrimaryKey primaryKey: IDBKey) {
            entries.removeAll { IDBKey.compare($0.primaryKey, primaryKey) == 0 }
        }
    }

    private struct ObjectStoreState: Sendable {
        var metadata: IDBObjectStoreMetadata
        var keyGenerator = IDBKeyGenerator()
        var records: [IDBRecord] = []
        var indexes: [IDBExactName: IndexState] = [:]

        func lowerBound(for key: IDBKey) -> Int {
            var low = 0
            var high = records.count
            while low < high {
                let mid = low + (high - low) / 2
                if IDBKey.compare(records[mid].key, key) < 0 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        func upperBound(for key: IDBKey) -> Int {
            var low = 0
            var high = records.count
            while low < high {
                let mid = low + (high - low) / 2
                if IDBKey.compare(records[mid].key, key) <= 0 {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        func findRecordIndex(key: IDBKey) -> Int? {
            let index = lowerBound(for: key)
            guard index < records.count, IDBKey.compare(records[index].key, key) == 0 else {
                return nil
            }
            return index
        }

        func sliceBounds(for range: IDBKeyRangeValue?) -> Range<Int> {
            guard let range else { return 0..<records.count }
            let start: Int
            if let lower = range.lower {
                start = range.lowerOpen ? upperBound(for: lower) : lowerBound(for: lower)
            } else {
                start = 0
            }
            let end: Int
            if let upper = range.upper {
                end = range.upperOpen ? lowerBound(for: upper) : upperBound(for: upper)
            } else {
                end = records.count
            }
            return start..<max(start, end)
        }
    }

    var name: String
    var version: UInt64
    private var objectStores: [IDBExactName: ObjectStoreState] = [:]

    init(name: String, version: UInt64 = 0) {
        self.name = name
        self.version = version
    }

    var objectStoreNames: [String] {
        objectStores.values
            .map(\.metadata.name)
            .sorted { IDBKey.compareUTF16($0, $1) < 0 }
    }

    func objectStoreMetadata(named name: String) -> IDBObjectStoreMetadata? {
        objectStores[IDBExactName(name)]?.metadata
    }

    func indexMetadata(storeName: String, indexName: String) -> IDBIndexMetadata? {
        objectStores[IDBExactName(storeName)]?.indexes[IDBExactName(indexName)]?.metadata
    }

    func keyGeneratorCurrentNumber(storeName: String) throws -> Int64 {
        try requireStore(storeName).keyGenerator.currentNumber
    }

    mutating func generateKey(forStore storeName: String) throws -> IDBKey {
        let storeKey = IDBExactName(storeName)
        guard objectStores[storeKey] != nil else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        return try objectStores[storeKey]!.keyGenerator.generateKey()
    }

    mutating func updateKeyGenerator(forStore storeName: String, key: IDBKey) throws {
        let storeKey = IDBExactName(storeName)
        guard objectStores[storeKey] != nil else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        objectStores[storeKey]!.keyGenerator.update(for: key)
    }

    // MARK: - Schema Mutations

    mutating func createObjectStore(
        name: String,
        keyPath: IDBKeyPath? = nil,
        autoIncrement: Bool = false
    ) throws {
        let storeKey = IDBExactName(name)
        guard objectStores[storeKey] == nil else {
            throw IDBEngineError.constraint("Object store '\(name)' already exists")
        }
        if let keyPath {
            try IDBKeyPath.validate(keyPath)
            if autoIncrement {
                if case .single(let path) = keyPath, path.isEmpty {
                    throw IDBEngineError.invalidAccess(
                        "autoIncrement cannot be used with an empty string keyPath"
                    )
                }
                if case .array = keyPath {
                    throw IDBEngineError.invalidAccess(
                        "autoIncrement cannot be used with an array keyPath"
                    )
                }
            }
        }
        let metadata = IDBObjectStoreMetadata(
            name: name,
            keyPath: keyPath,
            autoIncrement: autoIncrement,
            indexNames: []
        )
        objectStores[storeKey] = ObjectStoreState(metadata: metadata)
    }

    mutating func deleteObjectStore(name: String) throws {
        let storeKey = IDBExactName(name)
        guard objectStores.removeValue(forKey: storeKey) != nil else {
            throw IDBEngineError.notFound("Object store '\(name)' not found")
        }
    }

    mutating func renameObjectStore(oldName: String, newName: String) throws {
        let oldKey = IDBExactName(oldName)
        let newKey = IDBExactName(newName)
        guard var store = objectStores[oldKey] else {
            throw IDBEngineError.notFound("Object store '\(oldName)' not found")
        }
        if oldKey == newKey { return }
        guard objectStores[newKey] == nil else {
            throw IDBEngineError.constraint("Object store '\(newName)' already exists")
        }
        objectStores.removeValue(forKey: oldKey)
        store.metadata.name = newName
        objectStores[newKey] = store
    }

    mutating func createIndex(
        storeName: String,
        indexName: String,
        keyPath: IDBKeyPath,
        unique: Bool = false,
        multiEntry: Bool = false,
        populate: (JSStructuredClone) throws -> [IDBKey]
    ) throws {
        let storeKey = IDBExactName(storeName)
        let indexKey = IDBExactName(indexName)
        guard var store = objectStores[storeKey] else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        guard store.indexes[indexKey] == nil else {
            throw IDBEngineError.constraint("Index '\(indexName)' already exists")
        }
        try IDBKeyPath.validate(keyPath)
        if multiEntry, case .array = keyPath {
            throw IDBEngineError.invalidAccess("multiEntry cannot be true for an array keyPath")
        }

        let metadata = IDBIndexMetadata(
            name: indexName,
            keyPath: keyPath,
            unique: unique,
            multiEntry: multiEntry
        )
        var newIndex = IndexState(metadata: metadata)

        for record in store.records {
            let rawKeys = try populate(record.value)
            for key in rawKeys { try key.validate() }
            if !multiEntry && rawKeys.count > 1 {
                throw IDBEngineError.data(
                    "Non-multiEntry index '\(indexName)' produced multiple keys for one record"
                )
            }
            let dedupedKeys = IDBKey.deduplicateAndSort(rawKeys)
            for candidateKey in dedupedKeys {
                if unique && newIndex.hasConflict(indexKey: candidateKey, excludingPrimaryKey: nil) {
                    throw IDBEngineError.constraint(
                        "Unique index '\(indexName)' constraint violation"
                    )
                }
                newIndex.insert(IndexEntry(indexKey: candidateKey, primaryKey: record.key))
            }
        }

        store.indexes[indexKey] = newIndex
        store.metadata.indexNames.append(indexName)
        store.metadata.indexNames.sort { IDBKey.compareUTF16($0, $1) < 0 }
        objectStores[storeKey] = store
    }

    mutating func deleteIndex(storeName: String, indexName: String) throws {
        let storeKey = IDBExactName(storeName)
        let indexKey = IDBExactName(indexName)
        guard objectStores[storeKey] != nil else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        guard objectStores[storeKey]!.indexes.removeValue(forKey: indexKey) != nil else {
            throw IDBEngineError.notFound("Index '\(indexName)' not found")
        }
        objectStores[storeKey]!.metadata.indexNames.removeAll {
            IDBExactName($0) == indexKey
        }
    }

    mutating func renameIndex(storeName: String, oldName: String, newName: String) throws {
        let storeKey = IDBExactName(storeName)
        let oldIndexKey = IDBExactName(oldName)
        let newIndexKey = IDBExactName(newName)
        guard objectStores[storeKey] != nil else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        guard var index = objectStores[storeKey]!.indexes[oldIndexKey] else {
            throw IDBEngineError.notFound("Index '\(oldName)' not found")
        }
        if oldIndexKey == newIndexKey { return }
        guard objectStores[storeKey]!.indexes[newIndexKey] == nil else {
            throw IDBEngineError.constraint("Index '\(newName)' already exists")
        }
        objectStores[storeKey]!.indexes.removeValue(forKey: oldIndexKey)
        index.metadata.name = newName
        objectStores[storeKey]!.indexes[newIndexKey] = index
        objectStores[storeKey]!.metadata.indexNames.removeAll { IDBExactName($0) == oldIndexKey }
        objectStores[storeKey]!.metadata.indexNames.append(newName)
        objectStores[storeKey]!.metadata.indexNames.sort { IDBKey.compareUTF16($0, $1) < 0 }
    }

    // MARK: - Record Mutations

    /// Inserts or replaces a record atomically. Primary key uniqueness (when `noOverwrite`)
    /// and all unique index constraints are verified before any mutation occurs.
    @discardableResult
    mutating func putRecord(
        storeName: String,
        key: IDBKey,
        value: JSStructuredClone,
        noOverwrite: Bool = false,
        indexKeys: [String: [IDBKey]] = [:]
    ) throws -> IDBKey {
        let storeKey = IDBExactName(storeName)
        guard var store = objectStores[storeKey] else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        try key.validate()
        let normalizedKey = key.normalized()

        let existingIndex = store.findRecordIndex(key: normalizedKey)
        if noOverwrite && existingIndex != nil {
            throw IDBEngineError.constraint("Key already exists in object store '\(storeName)'")
        }

        // Map caller-supplied index keys by exact UTF-16 name.
        var exactIndexKeys: [IDBExactName: [IDBKey]] = [:]
        exactIndexKeys.reserveCapacity(indexKeys.count)
        for (name, keys) in indexKeys {
            exactIndexKeys[IDBExactName(name)] = keys
        }

        // Validate all index constraints before mutating any state.
        var validatedEntries: [IDBExactName: [IDBKey]] = [:]
        validatedEntries.reserveCapacity(store.indexes.count)
        for (idxKey, idxState) in store.indexes {
            let rawKeys = exactIndexKeys[idxKey] ?? []
            for candidate in rawKeys { try candidate.validate() }
            if !idxState.metadata.multiEntry && rawKeys.count > 1 {
                throw IDBEngineError.data(
                    "Non-multiEntry index '\(idxState.metadata.name)' produced multiple keys for one record"
                )
            }
            let deduped = IDBKey.deduplicateAndSort(rawKeys)
            if idxState.metadata.unique {
                for candidate in deduped {
                    if idxState.hasConflict(
                        indexKey: candidate,
                        excludingPrimaryKey: existingIndex != nil ? normalizedKey : nil
                    ) {
                        throw IDBEngineError.constraint(
                            "Unique index '\(idxState.metadata.name)' constraint violation"
                        )
                    }
                }
            }
            validatedEntries[idxKey] = deduped
        }

        // Commit object store record.
        let record = IDBRecord(key: normalizedKey, value: value)
        if let existingIndex {
            store.records[existingIndex] = record
        } else {
            let insertAt = store.lowerBound(for: normalizedKey)
            store.records.insert(record, at: insertAt)
        }

        // Commit index updates.
        for idxKey in store.indexes.keys {
            if existingIndex != nil {
                store.indexes[idxKey]!.removeEntries(forPrimaryKey: normalizedKey)
            }
            if let keys = validatedEntries[idxKey] {
                for candidate in keys {
                    store.indexes[idxKey]!.insert(
                        IndexEntry(indexKey: candidate, primaryKey: normalizedKey)
                    )
                }
            }
        }

        if store.metadata.autoIncrement {
            store.keyGenerator.update(for: normalizedKey)
        }
        objectStores[storeKey] = store
        return normalizedKey
    }

    mutating func deleteRecords(storeName: String, range: IDBKeyRangeValue) throws {
        let storeKey = IDBExactName(storeName)
        guard var store = objectStores[storeKey] else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        let bounds = store.sliceBounds(for: range)
        guard !bounds.isEmpty else { return }

        var removedKeys: Set<IDBKey> = []
        removedKeys.reserveCapacity(bounds.count)
        for index in bounds {
            removedKeys.insert(store.records[index].key)
        }
        store.records.removeSubrange(bounds)

        for idxKey in store.indexes.keys {
            store.indexes[idxKey]!.entries.removeAll { removedKeys.contains($0.primaryKey) }
        }
        objectStores[storeKey] = store
    }

    /// Removes all records and index entries without resetting the key generator.
    mutating func clearStore(storeName: String) throws {
        let storeKey = IDBExactName(storeName)
        guard var store = objectStores[storeKey] else {
            throw IDBEngineError.notFound("Object store '\(storeName)' not found")
        }
        store.records.removeAll()
        for idxKey in store.indexes.keys {
            store.indexes[idxKey]!.entries.removeAll()
        }
        objectStores[storeKey] = store
    }

    // MARK: - Object Store Queries

    func getRecord(storeName: String, range: IDBKeyRangeValue) throws -> IDBRecord? {
        let store = try requireStore(storeName)
        let bounds = store.sliceBounds(for: range)
        guard let first = bounds.first else { return nil }
        return store.records[first]
    }

    func getKey(storeName: String, range: IDBKeyRangeValue) throws -> IDBKey? {
        try getRecord(storeName: storeName, range: range)?.key
    }

    /// Per W3C IndexedDB 3.0 §4.2, `count == nil` or `count == 0` returns all matching records.
    func getAll(
        storeName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [IDBRecord] {
        let store = try requireStore(storeName)
        let bounds = store.sliceBounds(for: range)
        let limit = (count ?? 0) > 0 ? count : nil
        if direction.isForward {
            if let limit {
                return Array(store.records[bounds].prefix(limit))
            }
            return Array(store.records[bounds])
        } else {
            let reversed = store.records[bounds].reversed()
            if let limit {
                return Array(reversed.prefix(limit))
            }
            return Array(reversed)
        }
    }

    /// Per W3C IndexedDB 3.0 §4.2, `count == nil` or `count == 0` returns all matching keys.
    func getAllKeys(
        storeName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [IDBKey] {
        try getAll(storeName: storeName, range: range, count: count, direction: direction).map(\.key)
    }

    /// Per W3C IndexedDB 3.0, returns full `(key, value)` store records with directional filtering.
    func getAllRecords(
        storeName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [IDBRecord] {
        try getAll(storeName: storeName, range: range, count: count, direction: direction)
    }

    func count(storeName: String, range: IDBKeyRangeValue? = nil) throws -> Int {
        let store = try requireStore(storeName)
        return store.sliceBounds(for: range).count
    }

    // MARK: - Index Queries

    func indexGetRecord(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue
    ) throws -> IDBIndexRecord? {
        let (store, index) = try requireIndex(storeName: storeName, indexName: indexName)
        let bounds = index.sliceBounds(for: range)
        guard let first = bounds.first else { return nil }
        let entry = index.entries[first]
        guard let recordIdx = store.findRecordIndex(key: entry.primaryKey) else { return nil }
        return IDBIndexRecord(
            indexKey: entry.indexKey,
            primaryKey: entry.primaryKey,
            value: store.records[recordIdx].value
        )
    }

    func indexGet(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue
    ) throws -> JSStructuredClone? {
        try indexGetRecord(storeName: storeName, indexName: indexName, range: range)?.value
    }

    func indexGetKey(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue
    ) throws -> IDBKey? {
        let (_, index) = try requireIndex(storeName: storeName, indexName: indexName)
        let bounds = index.sliceBounds(for: range)
        guard let first = bounds.first else { return nil }
        return index.entries[first].primaryKey
    }

    /// Per W3C IndexedDB 3.0 §4.4, `count == nil` or `count == 0` returns all matching values.
    func indexGetAll(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [JSStructuredClone] {
        try indexGetAllRecords(
            storeName: storeName,
            indexName: indexName,
            range: range,
            count: count,
            direction: direction
        ).map(\.value)
    }

    /// Per W3C IndexedDB 3.0 §4.4, `count == nil` or `count == 0` returns all matching primary keys.
    func indexGetAllKeys(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [IDBKey] {
        let (_, index) = try requireIndex(storeName: storeName, indexName: indexName)
        let entries = selectIndexEntries(
            in: index,
            range: range,
            count: count,
            direction: direction
        )
        return entries.map(\.primaryKey)
    }

    /// Per W3C IndexedDB 3.0, returns `(indexKey, primaryKey, value)` records matching `range` and `direction`.
    func indexGetAllRecords(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue? = nil,
        count: Int? = nil,
        direction: IDBCursorDirection = .next
    ) throws -> [IDBIndexRecord] {
        let (store, index) = try requireIndex(storeName: storeName, indexName: indexName)
        let entries = selectIndexEntries(
            in: index,
            range: range,
            count: count,
            direction: direction
        )
        return entries.compactMap { entry in
            guard let recordIdx = store.findRecordIndex(key: entry.primaryKey) else { return nil }
            return IDBIndexRecord(
                indexKey: entry.indexKey,
                primaryKey: entry.primaryKey,
                value: store.records[recordIdx].value
            )
        }
    }

    private func selectIndexEntries(
        in index: IndexState,
        range: IDBKeyRangeValue?,
        count: Int?,
        direction: IDBCursorDirection
    ) -> [IndexEntry] {
        let bounds = index.sliceBounds(for: range)
        let slice = index.entries[bounds]
        guard !slice.isEmpty else { return [] }
        let limit = (count ?? 0) > 0 ? count : nil

        switch direction {
        case .next:
            if let limit {
                return Array(slice.prefix(limit))
            }
            return Array(slice)

        case .nextUnique:
            var result: [IndexEntry] = []
            var lastKey: IDBKey?
            for entry in slice {
                if let lastKey, IDBKey.compare(entry.indexKey, lastKey) == 0 {
                    continue
                }
                result.append(entry)
                lastKey = entry.indexKey
                if let limit, result.count == limit { break }
            }
            return result

        case .prev:
            let reversed = slice.reversed()
            if let limit {
                return Array(reversed.prefix(limit))
            }
            return Array(reversed)

        case .prevUnique:
            // Per W3C IndexedDB 3.0, prevunique yields descending index keys with
            // the lowest primary key for each duplicate index key.
            var result: [IndexEntry] = []
            var cursor = slice.endIndex - 1
            while cursor >= slice.startIndex {
                let matchedKey = slice[cursor].indexKey
                var lowest = cursor
                while lowest > slice.startIndex
                    && IDBKey.compare(slice[lowest - 1].indexKey, matchedKey) == 0
                {
                    lowest -= 1
                }
                result.append(slice[lowest])
                if let limit, result.count == limit { break }
                if lowest == slice.startIndex { break }
                cursor = lowest - 1
            }
            return result
        }
    }

    func indexCount(
        storeName: String,
        indexName: String,
        range: IDBKeyRangeValue? = nil
    ) throws -> Int {
        let (_, index) = try requireIndex(storeName: storeName, indexName: indexName)
        return index.sliceBounds(for: range).count
    }

    // MARK: - Cursor Iteration (W3C IndexedDB 3.0 §4.7)

    func stepCursor(
        source: IDBCursorSource,
        range: IDBKeyRangeValue?,
        direction: IDBCursorDirection,
        position: IDBKey?,
        objectStorePosition: IDBKey?,
        targetKey: IDBKey? = nil,
        targetPrimaryKey: IDBKey? = nil,
        count: Int = 1
    ) throws -> IDBCursorStep? {
        guard count >= 1 else {
            throw IDBEngineError.data("Cursor advance count must be at least 1")
        }
        if let targetKey { try targetKey.validate() }
        if let targetPrimaryKey {
            try targetPrimaryKey.validate()
            guard targetKey != nil else {
                throw IDBEngineError.data("continuePrimaryKey requires a key argument")
            }
            if case .objectStore = source {
                throw IDBEngineError.invalidAccess(
                    "continuePrimaryKey is only valid on index cursors"
                )
            }
            if direction.isUnique {
                throw IDBEngineError.invalidAccess(
                    "continuePrimaryKey is not valid for unique cursor directions"
                )
            }
        }

        let normTargetKey = targetKey?.normalized()
        let normTargetPK = targetPrimaryKey?.normalized()
        let normPosition = position?.normalized()
        let normObjectStorePos = objectStorePosition?.normalized()

        // Validate target direction constraints against the current position.
        if let normPosition, let normTargetKey {
            let keyCmp = IDBKey.compare(normTargetKey, normPosition)
            if let normTargetPK {
                if direction == .next {
                    if keyCmp < 0
                        || (keyCmp == 0
                            && (normObjectStorePos.map { IDBKey.compare(normTargetPK, $0) <= 0 }
                                ?? false))
                    {
                        throw IDBEngineError.data(
                            "Target (key, primaryKey) is not greater than current cursor position"
                        )
                    }
                } else {
                    if keyCmp > 0
                        || (keyCmp == 0
                            && (normObjectStorePos.map { IDBKey.compare(normTargetPK, $0) >= 0 }
                                ?? false))
                    {
                        throw IDBEngineError.data(
                            "Target (key, primaryKey) is not less than current cursor position"
                        )
                    }
                }
            } else if direction.isForward {
                if keyCmp <= 0 {
                    throw IDBEngineError.data(
                        "Target key is not greater than current cursor position"
                    )
                }
            } else if keyCmp >= 0 {
                throw IDBEngineError.data("Target key is not less than current cursor position")
            }
        }

        let isIndexSource: Bool
        let candidates: [(key: IDBKey, primaryKey: IDBKey, value: JSStructuredClone)]
        switch source {
        case .objectStore(let storeName):
            isIndexSource = false
            let store = try requireStore(storeName)
            let bounds = store.sliceBounds(for: range)
            candidates = store.records[bounds].map {
                (key: $0.key, primaryKey: $0.key, value: $0.value)
            }
        case .index(let storeName, let indexName):
            isIndexSource = true
            let (store, index) = try requireIndex(storeName: storeName, indexName: indexName)
            let bounds = index.sliceBounds(for: range)
            candidates = index.entries[bounds].compactMap { entry in
                guard let recordIdx = store.findRecordIndex(key: entry.primaryKey) else {
                    return nil
                }
                return (
                    key: entry.indexKey,
                    primaryKey: entry.primaryKey,
                    value: store.records[recordIdx].value
                )
            }
        }

        var currentPos = normPosition
        var currentObjPos = normObjectStorePos
        var currentTargetKey = normTargetKey
        var currentTargetPK = normTargetPK
        var lastFound: (key: IDBKey, primaryKey: IDBKey, value: JSStructuredClone)?

        for _ in 0..<count {
            let found = Self.findNextCandidate(
                in: candidates,
                isIndexSource: isIndexSource,
                direction: direction,
                position: currentPos,
                objectStorePosition: currentObjPos,
                targetKey: currentTargetKey,
                targetPrimaryKey: currentTargetPK
            )
            guard let found else { return nil }
            lastFound = found
            currentPos = found.key
            currentObjPos = found.primaryKey
            currentTargetKey = nil
            currentTargetPK = nil
        }

        guard let lastFound else { return nil }
        return IDBCursorStep(
            key: lastFound.key,
            primaryKey: lastFound.primaryKey,
            value: lastFound.value
        )
    }

    private static func findNextCandidate(
        in candidates: [(key: IDBKey, primaryKey: IDBKey, value: JSStructuredClone)],
        isIndexSource: Bool,
        direction: IDBCursorDirection,
        position: IDBKey?,
        objectStorePosition: IDBKey?,
        targetKey: IDBKey?,
        targetPrimaryKey: IDBKey?
    ) -> (key: IDBKey, primaryKey: IDBKey, value: JSStructuredClone)? {
        switch direction {
        case .next:
            for item in candidates {
                if let targetKey {
                    let cmp = IDBKey.compare(item.key, targetKey)
                    if cmp < 0 { continue }
                    if cmp == 0, let targetPrimaryKey,
                        IDBKey.compare(item.primaryKey, targetPrimaryKey) < 0
                    {
                        continue
                    }
                    return item
                }
                if let position {
                    let cmp = IDBKey.compare(item.key, position)
                    if cmp < 0 { continue }
                    if cmp == 0 {
                        guard isIndexSource, let objectStorePosition,
                            IDBKey.compare(item.primaryKey, objectStorePosition) > 0
                        else {
                            continue
                        }
                    }
                }
                return item
            }
            return nil

        case .nextUnique:
            for item in candidates {
                if let targetKey {
                    if IDBKey.compare(item.key, targetKey) < 0 { continue }
                    return item
                }
                if let position {
                    if IDBKey.compare(item.key, position) <= 0 { continue }
                }
                return item
            }
            return nil

        case .prev:
            for item in candidates.reversed() {
                if let targetKey {
                    let cmp = IDBKey.compare(item.key, targetKey)
                    if cmp > 0 { continue }
                    if cmp == 0, let targetPrimaryKey,
                        IDBKey.compare(item.primaryKey, targetPrimaryKey) > 0
                    {
                        continue
                    }
                    return item
                }
                if let position {
                    let cmp = IDBKey.compare(item.key, position)
                    if cmp > 0 { continue }
                    if cmp == 0 {
                        guard isIndexSource, let objectStorePosition,
                            IDBKey.compare(item.primaryKey, objectStorePosition) < 0
                        else {
                            continue
                        }
                    }
                }
                return item
            }
            return nil

        case .prevUnique:
            // Per W3C IndexedDB 3.0 §4.7, prevunique yields the entry with the
            // lowest primary key for the matched index key.
            var matchIndex: Int?
            for index in candidates.indices.reversed() {
                let item = candidates[index]
                if let targetKey {
                    if IDBKey.compare(item.key, targetKey) > 0 { continue }
                } else if let position {
                    if IDBKey.compare(item.key, position) >= 0 { continue }
                }
                matchIndex = index
                break
            }
            guard var lowest = matchIndex else { return nil }
            let matchedKey = candidates[lowest].key
            while lowest > 0 && IDBKey.compare(candidates[lowest - 1].key, matchedKey) == 0 {
                lowest -= 1
            }
            return candidates[lowest]
        }
    }

    // MARK: - Persistence Conversion

    func exportPersistedDatabase() -> IDBPersistedDatabase {
        let stores = objectStores.values
            .sorted { IDBKey.compareUTF16($0.metadata.name, $1.metadata.name) < 0 }
            .map { store -> IDBPersistedObjectStore in
                let indexes = store.indexes.values
                    .sorted { IDBKey.compareUTF16($0.metadata.name, $1.metadata.name) < 0 }
                    .map { index -> IDBPersistedIndex in
                        IDBPersistedIndex(
                            metadata: IDBPersistedIndexMetadata(index.metadata),
                            entries: index.entries.map {
                                IDBPersistedIndexEntry(
                                    indexKey: IDBPersistedKey($0.indexKey),
                                    primaryKey: IDBPersistedKey($0.primaryKey)
                                )
                            }
                        )
                    }
                return IDBPersistedObjectStore(
                    metadata: IDBPersistedObjectStoreMetadata(store.metadata),
                    keyGeneratorCurrentNumber: String(store.keyGenerator.currentNumber),
                    records: store.records.map {
                        IDBPersistedRecord(key: IDBPersistedKey($0.key), value: $0.value)
                    },
                    indexes: indexes
                )
            }
        return IDBPersistedDatabase(
            name: IDBPersistedString(name),
            version: String(version),
            objectStores: stores
        )
    }

    init(persisted: IDBPersistedDatabase) throws {
        guard let parsedVersion = UInt64(persisted.version) else {
            throw IDBEngineError.data("Invalid persisted database version '\(persisted.version)'")
        }
        self.name = persisted.name.value
        self.version = parsedVersion
        var loadedStores: [IDBExactName: ObjectStoreState] = [:]
        loadedStores.reserveCapacity(persisted.objectStores.count)
        for persistedStore in persisted.objectStores {
            let keyPath = try persistedStore.metadata.keyPath?.toKeyPath()
            if let keyPath { try IDBKeyPath.validate(keyPath) }
            guard let generatorNumber = Int64(persistedStore.keyGeneratorCurrentNumber),
                generatorNumber >= 1
            else {
                throw IDBEngineError.data(
                    "Invalid persisted key generator '\(persistedStore.keyGeneratorCurrentNumber)'"
                )
            }
            var records: [IDBRecord] = []
            records.reserveCapacity(persistedStore.records.count)
            for persistedRecord in persistedStore.records {
                let key = try persistedRecord.key.toKey()
                try key.validate()
                records.append(IDBRecord(key: key.normalized(), value: persistedRecord.value))
            }
            records.sort { IDBKey.compare($0.key, $1.key) < 0 }

            var indexes: [IDBExactName: IndexState] = [:]
            indexes.reserveCapacity(persistedStore.indexes.count)
            for persistedIndex in persistedStore.indexes {
                let indexKeyPath = try persistedIndex.metadata.keyPath.toKeyPath()
                try IDBKeyPath.validate(indexKeyPath)
                let indexMetadata = IDBIndexMetadata(
                    name: persistedIndex.metadata.name.value,
                    keyPath: indexKeyPath,
                    unique: persistedIndex.metadata.unique,
                    multiEntry: persistedIndex.metadata.multiEntry
                )
                var entries: [IndexEntry] = []
                entries.reserveCapacity(persistedIndex.entries.count)
                for entry in persistedIndex.entries {
                    let indexKey = try entry.indexKey.toKey()
                    let primaryKey = try entry.primaryKey.toKey()
                    try indexKey.validate()
                    try primaryKey.validate()
                    entries.append(
                        IndexEntry(
                            indexKey: indexKey.normalized(),
                            primaryKey: primaryKey.normalized()
                        )
                    )
                }
                entries.sort { IndexEntry.compare($0, $1) < 0 }
                indexes[IDBExactName(indexMetadata.name)] = IndexState(
                    metadata: indexMetadata,
                    entries: entries
                )
            }

            let sortedIndexNames = indexes.values
                .map(\.metadata.name)
                .sorted { IDBKey.compareUTF16($0, $1) < 0 }
            let metadata = IDBObjectStoreMetadata(
                name: persistedStore.metadata.name.value,
                keyPath: keyPath,
                autoIncrement: persistedStore.metadata.autoIncrement,
                indexNames: sortedIndexNames
            )
            loadedStores[IDBExactName(metadata.name)] = ObjectStoreState(
                metadata: metadata,
                keyGenerator: IDBKeyGenerator(currentNumber: generatorNumber),
                records: records,
                indexes: indexes
            )
        }
        self.objectStores = loadedStores
    }

    // MARK: - Helpers

    private func requireStore(_ name: String) throws -> ObjectStoreState {
        guard let store = objectStores[IDBExactName(name)] else {
            throw IDBEngineError.notFound("Object store '\(name)' not found")
        }
        return store
    }

    private func requireIndex(
        storeName: String,
        indexName: String
    ) throws -> (ObjectStoreState, IndexState) {
        let store = try requireStore(storeName)
        guard let index = store.indexes[IDBExactName(indexName)] else {
            throw IDBEngineError.notFound("Index '\(indexName)' not found")
        }
        return (store, index)
    }
}
