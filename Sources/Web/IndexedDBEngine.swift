import Foundation
import Networking
import Synchronization

/// Errors produced by the pure-Swift IndexedDB 3.0 storage engine.
enum IDBEngineError: Error, Sendable, Equatable {
    case constraint(String)
    case data(String)
    case notFound(String)
    case readOnly(String)
    case transactionInactive(String)
    case invalidState(String)
    case invalidAccess(String)
    case version(String)
    case abort(String)
    case syntax(String)
    case security(String)
    case quotaExceeded(String)

    var domExceptionName: String {
        switch self {
        case .constraint: "ConstraintError"
        case .data: "DataError"
        case .notFound: "NotFoundError"
        case .readOnly: "ReadOnlyError"
        case .transactionInactive: "TransactionInactiveError"
        case .invalidState: "InvalidStateError"
        case .invalidAccess: "InvalidAccessError"
        case .version: "VersionError"
        case .abort: "AbortError"
        case .syntax: "SyntaxError"
        case .security: "SecurityError"
        case .quotaExceeded: "QuotaExceededError"
        }
    }

    var message: String {
        switch self {
        case .constraint(let text),
            .data(let text),
            .notFound(let text),
            .readOnly(let text),
            .transactionInactive(let text),
            .invalidState(let text),
            .invalidAccess(let text),
            .version(let text),
            .abort(let text),
            .syntax(let text),
            .security(let text),
            .quotaExceeded(let text):
            text
        }
    }
}

/// Exact UTF-16 code-unit wrapper for IndexedDB database, object store, and index names.
/// Swift `String` equality folds canonically equivalent spellings, which IndexedDB forbids.
struct IDBExactName: Hashable, Comparable, Sendable {
    let text: String

    init(_ text: String) { self.text = text }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf16.elementsEqual(rhs.text.utf16)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        IDBKey.compareUTF16(lhs.text, rhs.text) < 0
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(text.utf16.count)
        for unit in text.utf16 {
            hasher.combine(unit)
        }
    }
}

/// W3C IndexedDB 3.0 §2.4 key value.
///
/// Ordering across types is strictly: `number < date < string < binary < array`.
/// Strings compare strictly by UTF-16 code units; `-0.0` normalizes to `+0.0`.
enum IDBKey: Sendable, Hashable, Comparable {
    case number(Double)
    case date(Double)
    case string(String)
    case binary(Data)
    case array([IDBKey])

    /// Validates and normalizes a numeric key, rejecting `NaN` and folding `-0.0` to `+0.0`.
    static func makeNumber(_ value: Double) throws -> IDBKey {
        guard !value.isNaN else {
            throw IDBEngineError.data("NaN is not a valid IndexedDB key")
        }
        return .number(value == 0 ? 0.0 : value)
    }

    /// Validates and normalizes a date key (milliseconds since epoch), rejecting `NaN` and folding `-0.0` to `+0.0`.
    static func makeDate(_ value: Double) throws -> IDBKey {
        guard !value.isNaN else {
            throw IDBEngineError.data("Invalid Date is not a valid IndexedDB key")
        }
        return .date(value == 0 ? 0.0 : value)
    }

    /// Recursively ensures no `.number` or `.date` component is `NaN`.
    func validate() throws {
        switch self {
        case .number(let value):
            guard !value.isNaN else {
                throw IDBEngineError.data("NaN is not a valid IndexedDB key")
            }
        case .date(let value):
            guard !value.isNaN else {
                throw IDBEngineError.data("Invalid Date is not a valid IndexedDB key")
            }
        case .string, .binary:
            return
        case .array(let elements):
            for element in elements {
                try element.validate()
            }
        }
    }

    /// Returns a copy with `-0.0` normalized to `+0.0` in all numeric/date positions.
    func normalized() -> IDBKey {
        switch self {
        case .number(let value):
            .number(value == 0 ? 0.0 : value)
        case .date(let value):
            .date(value == 0 ? 0.0 : value)
        case .string, .binary:
            self
        case .array(let elements):
            .array(elements.map { $0.normalized() })
        }
    }

    private var typeRank: Int {
        switch self {
        case .number: 0
        case .date: 1
        case .string: 2
        case .binary: 3
        case .array: 4
        }
    }

    /// Compares two strings strictly by their UTF-16 code units, returning `-1`, `0`, or `1`.
    static func compareUTF16(_ a: String, _ b: String) -> Int {
        var iterA = a.utf16.makeIterator()
        var iterB = b.utf16.makeIterator()
        while true {
            switch (iterA.next(), iterB.next()) {
            case (let unitA?, let unitB?):
                if unitA != unitB { return unitA < unitB ? -1 : 1 }
            case (nil, _?):
                return -1
            case (_?, nil):
                return 1
            case (nil, nil):
                return 0
            }
        }
    }

    /// Compares two binary keys unsigned byte-by-byte, returning `-1`, `0`, or `1`.
    private static func compareBytes(_ a: Data, _ b: Data) -> Int {
        var iterA = a.makeIterator()
        var iterB = b.makeIterator()
        while true {
            switch (iterA.next(), iterB.next()) {
            case (let byteA?, let byteB?):
                if byteA != byteB { return byteA < byteB ? -1 : 1 }
            case (nil, _?):
                return -1
            case (_?, nil):
                return 1
            case (nil, nil):
                return 0
            }
        }
    }

    private static func compareDoubles(_ a: Double, _ b: Double) -> Int {
        let na = a == 0 ? 0.0 : a
        let nb = b == 0 ? 0.0 : b
        if na < nb { return -1 }
        if na > nb { return 1 }
        return 0
    }

    /// Total ordering per W3C IndexedDB 3.0 §2.4, returning `-1`, `0`, or `1`.
    static func compare(_ a: IDBKey, _ b: IDBKey) -> Int {
        let rankA = a.typeRank
        let rankB = b.typeRank
        if rankA != rankB {
            return rankA < rankB ? -1 : 1
        }
        switch (a, b) {
        case (.number(let lhs), .number(let rhs)), (.date(let lhs), .date(let rhs)):
            return compareDoubles(lhs, rhs)
        case (.string(let lhs), .string(let rhs)):
            return compareUTF16(lhs, rhs)
        case (.binary(let lhs), .binary(let rhs)):
            return compareBytes(lhs, rhs)
        case (.array(let lhs), .array(let rhs)):
            let shared = min(lhs.count, rhs.count)
            for index in 0..<shared {
                let cmp = compare(lhs[index], rhs[index])
                if cmp != 0 { return cmp }
            }
            if lhs.count != rhs.count {
                return lhs.count < rhs.count ? -1 : 1
            }
            return 0
        default:
            return 0
        }
    }

    static func == (lhs: IDBKey, rhs: IDBKey) -> Bool {
        compare(lhs, rhs) == 0
    }

    static func < (lhs: IDBKey, rhs: IDBKey) -> Bool {
        compare(lhs, rhs) < 0
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(typeRank)
        switch self {
        case .number(let value), .date(let value):
            hasher.combine(value == 0 ? 0.0 : value)
        case .string(let text):
            hasher.combine(text.utf16.count)
            for unit in text.utf16 {
                hasher.combine(unit)
            }
        case .binary(let data):
            hasher.combine(data.count)
            for byte in data {
                hasher.combine(byte)
            }
        case .array(let elements):
            hasher.combine(elements.count)
            for element in elements {
                hasher.combine(element)
            }
        }
    }

    /// Deduplicates keys using IndexedDB equality and returns them in ascending key order.
    static func deduplicateAndSort(_ keys: [IDBKey]) -> [IDBKey] {
        guard !keys.isEmpty else { return [] }
        let sorted = keys.map { $0.normalized() }.sorted()
        var unique: [IDBKey] = []
        unique.reserveCapacity(sorted.count)
        for key in sorted {
            if let last = unique.last, compare(last, key) == 0 { continue }
            unique.append(key)
        }
        return unique
    }
}

/// W3C IndexedDB 3.0 §2.6 key range.
struct IDBKeyRangeValue: Sendable, Equatable {
    let lower: IDBKey?
    let upper: IDBKey?
    let lowerOpen: Bool
    let upperOpen: Bool

    private init(lower: IDBKey?, upper: IDBKey?, lowerOpen: Bool, upperOpen: Bool) {
        self.lower = lower
        self.upper = upper
        self.lowerOpen = lowerOpen
        self.upperOpen = upperOpen
    }

    static func only(_ value: IDBKey) throws -> IDBKeyRangeValue {
        try value.validate()
        let normalized = value.normalized()
        return IDBKeyRangeValue(lower: normalized, upper: normalized, lowerOpen: false, upperOpen: false)
    }

    static func lowerBound(_ lower: IDBKey, open: Bool = false) throws -> IDBKeyRangeValue {
        try lower.validate()
        return IDBKeyRangeValue(lower: lower.normalized(), upper: nil, lowerOpen: open, upperOpen: false)
    }

    static func upperBound(_ upper: IDBKey, open: Bool = false) throws -> IDBKeyRangeValue {
        try upper.validate()
        return IDBKeyRangeValue(lower: nil, upper: upper.normalized(), lowerOpen: false, upperOpen: open)
    }

    static func bound(
        _ lower: IDBKey,
        _ upper: IDBKey,
        lowerOpen: Bool = false,
        upperOpen: Bool = false
    ) throws -> IDBKeyRangeValue {
        try lower.validate()
        try upper.validate()
        let normLower = lower.normalized()
        let normUpper = upper.normalized()
        let cmp = IDBKey.compare(normLower, normUpper)
        if cmp > 0 {
            throw IDBEngineError.data("Lower bound is greater than upper bound")
        }
        if cmp == 0 && (lowerOpen || upperOpen) {
            throw IDBEngineError.data("Equal bounds cannot be open")
        }
        return IDBKeyRangeValue(
            lower: normLower,
            upper: normUpper,
            lowerOpen: lowerOpen,
            upperOpen: upperOpen
        )
    }

    func includes(_ key: IDBKey) -> Bool {
        if let lower {
            let cmp = IDBKey.compare(key, lower)
            if cmp < 0 || (lowerOpen && cmp == 0) { return false }
        }
        if let upper {
            let cmp = IDBKey.compare(key, upper)
            if cmp > 0 || (upperOpen && cmp == 0) { return false }
        }
        return true
    }
}

/// W3C IndexedDB 3.0 §2.5 key path.
enum IDBKeyPath: Sendable, Equatable {
    case single(String)
    case array([String])

    static func validate(_ keyPath: IDBKeyPath) throws {
        switch keyPath {
        case .single(let path):
            if path.isEmpty { return }
            guard isValidNonEmptyPath(path) else {
                throw IDBEngineError.syntax("Invalid key path '\(path)'")
            }
        case .array(let paths):
            guard !paths.isEmpty else {
                throw IDBEngineError.syntax("Array key path must not be empty")
            }
            for path in paths {
                guard !path.isEmpty, isValidNonEmptyPath(path) else {
                    throw IDBEngineError.syntax("Invalid key path segment '\(path)'")
                }
            }
        }
    }

    private static func isValidNonEmptyPath(_ path: String) -> Bool {
        let segments = path.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy(isValidIdentifierName)
    }

    private static func isValidIdentifierName(_ segment: Substring) -> Bool {
        var scalars = segment.unicodeScalars.makeIterator()
        guard let first = scalars.next(), isIdentifierStart(first) else { return false }
        while let scalar = scalars.next() {
            if !isIdentifierPart(scalar) { return false }
        }
        return true
    }

    private static func isIdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "$" || scalar == "_" || scalar.properties.isIDStart
    }

    private static func isIdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "$"
            || scalar == "_"
            || scalar == "\u{200C}"
            || scalar == "\u{200D}"
            || scalar.properties.isIDContinue
    }
}

/// W3C IndexedDB 3.0 cursor direction.
enum IDBCursorDirection: String, Sendable {
    case next
    case nextUnique = "nextunique"
    case prev
    case prevUnique = "prevunique"

    var isForward: Bool { self == .next || self == .nextUnique }
    var isUnique: Bool { self == .nextUnique || self == .prevUnique }
}

/// Session- and origin-partitioned IndexedDB registry keyed by `LocalStorage.Key`.
/// Automatically evicts all databases for a session when its `LocalStorage` is released.
final class IDBStorageRegistry: Sendable {
    static let shared = IDBStorageRegistry()

    private struct WeakRegistry: Sendable {
        weak var value: IDBStorageRegistry?
    }

    private struct OriginStore: Sendable {
        var databases: [IDBExactName: IDBDatabaseSnapshot] = [:]
        var sizes: [IDBExactName: Int] = [:]
        var loaded = false
        var totalBytes: Int { sizes.values.reduce(0, +) }
    }

    private static let activeRegistries = Mutex<[ObjectIdentifier: WeakRegistry]>([:])
    private static let registerCleanupOnce: Void = {
        LocalStorage.registerSessionCleanup { sessionID in
            let live: [IDBStorageRegistry] = activeRegistries.withLock { map in
                var result: [IDBStorageRegistry] = []
                for (id, box) in map {
                    if let registry = box.value {
                        result.append(registry)
                    } else {
                        map[id] = nil
                    }
                }
                return result
            }
            for registry in live {
                registry.removeSession(sessionID)
            }
        }
    }()

    private let stores = Mutex<[LocalStorage.Key: OriginStore]>([:])

    init() {
        _ = Self.registerCleanupOnce
        let id = ObjectIdentifier(self)
        Self.activeRegistries.withLock { $0[id] = WeakRegistry(value: self) }
    }

    deinit {
        let id = ObjectIdentifier(self)
        Self.activeRegistries.withLock { $0[id] = nil }
    }

    private static func requireOrigin(_ key: LocalStorage.Key) throws {
        guard key.origin != "null" else {
            throw IDBEngineError.security("IndexedDB is unavailable in an opaque origin")
        }
    }

    private static func ensureLoaded(_ key: LocalStorage.Key, in map: inout [LocalStorage.Key: OriginStore]) {
        if map[key]?.loaded == true { return }
        if let storageDirectory = key.storageDirectory {
            let loaded = IndexedDBPersistence.loadOrigin(
                storageDirectory: storageDirectory,
                origin: key.origin
            )
            map[key] = OriginStore(databases: loaded.databases, sizes: loaded.sizes, loaded: true)
        } else {
            map[key] = OriginStore(databases: [:], sizes: [:], loaded: true)
        }
    }

    func usage(for key: LocalStorage.Key) -> Int {
        guard key.origin != "null" else { return 0 }
        return stores.withLock { map in
            Self.ensureLoaded(key, in: &map)
            return map[key]?.totalBytes ?? 0
        }
    }

    /// Returns `(name, version)` pairs for the origin sorted by UTF-16 code units.
    func listDatabases(for key: LocalStorage.Key) throws -> [(name: String, version: UInt64)] {
        try Self.requireOrigin(key)
        return stores.withLock { map in
            Self.ensureLoaded(key, in: &map)
            guard let origin = map[key] else { return [] }
            return origin.databases.values
                .sorted { IDBKey.compareUTF16($0.name, $1.name) < 0 }
                .map { (name: $0.name, version: $0.version) }
        }
    }

    func database(for key: LocalStorage.Key, name: String) throws -> IDBDatabaseSnapshot? {
        try Self.requireOrigin(key)
        let exact = IDBExactName(name)
        return stores.withLock { map in
            Self.ensureLoaded(key, in: &map)
            return map[key]?.databases[exact]
        }
    }

    func commitSnapshot(_ snapshot: IDBDatabaseSnapshot, for key: LocalStorage.Key) throws {
        try Self.requireOrigin(key)
        let exact = IDBExactName(snapshot.name)
        let encoded: Data
        do {
            encoded = try IndexedDBPersistence.encode(snapshot, origin: key.origin)
        } catch {
            throw IDBEngineError.abort("Failed to encode IndexedDB database '\(snapshot.name)': \(error)")
        }
        let externalUsage = ScriptFileSystem.usage(for: key) + ScriptCacheStorage.usage(for: key)
        let quota = ScriptStorageManager.quota(for: key)
        try stores.withLock { map in
            Self.ensureLoaded(key, in: &map)
            let existingStore = map[key] ?? OriginStore(databases: [:], sizes: [:], loaded: true)
            let oldSize = existingStore.sizes[exact] ?? 0
            let delta = encoded.count - oldSize
            if delta > 0 && delta > quota - externalUsage - existingStore.totalBytes {
                throw IDBEngineError.quotaExceeded("The storage quota was exceeded")
            }
            if let storageDirectory = key.storageDirectory, !key.isReadOnly {
                do {
                    try IndexedDBPersistence.save(
                        encoded,
                        databaseName: snapshot.name,
                        storageDirectory: storageDirectory,
                        origin: key.origin
                    )
                } catch {
                    throw IDBEngineError.abort(
                        "Failed to persist IndexedDB database '\(snapshot.name)': \(error)"
                    )
                }
            }
            var updated = existingStore
            updated.databases[exact] = snapshot
            updated.sizes[exact] = encoded.count
            map[key] = updated
        }
    }

    /// Removes the named database, returning its previous version if it existed.
    @discardableResult
    func deleteDatabase(for key: LocalStorage.Key, name: String) throws -> UInt64? {
        try Self.requireOrigin(key)
        let exact = IDBExactName(name)
        return try stores.withLock { map in
            Self.ensureLoaded(key, in: &map)
            if let storageDirectory = key.storageDirectory, !key.isReadOnly {
                do {
                    try IndexedDBPersistence.delete(
                        databaseName: name,
                        storageDirectory: storageDirectory,
                        origin: key.origin
                    )
                } catch {
                    throw IDBEngineError.abort(
                        "Failed to delete persisted IndexedDB database '\(name)': \(error)"
                    )
                }
            }
            map[key]?.sizes.removeValue(forKey: exact)
            return map[key]?.databases.removeValue(forKey: exact)?.version
        }
    }

    /// Drops all databases belonging to the given session identifier.
    func removeSession(_ sessionID: UUID) {
        stores.withLock { map in
            map = map.filter { $0.key.sessionID != sessionID }
        }
    }
}
