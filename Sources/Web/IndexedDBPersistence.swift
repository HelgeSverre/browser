import CryptoKit
import Darwin
import Foundation
import JavaScript

/// Lossless UTF-16 string container used in persisted IndexedDB JSON files.
/// Well-formed strings serialize as plain UTF-8; strings with lone surrogates
/// fall back to exact UTF-16 code units.
struct IDBPersistedString: Codable, Sendable, Equatable {
    let value: String

    init(_ value: String) {
        self.value = value
    }

    private enum CodingKeys: String, CodingKey {
        case text = "t"
        case utf16 = "u"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try container.decodeIfPresent(String.self, forKey: .text) {
            value = text
        } else if let units = try container.decodeIfPresent([UInt16].self, forKey: .utf16) {
            value = String(decoding: units, as: UTF16.self)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Persisted string must contain either 't' or 'u'"
                )
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let units = Array(value.utf16)
        if String(validating: units, as: UTF16.self) != nil {
            try container.encode(value, forKey: .text)
        } else {
            try container.encode(units, forKey: .utf16)
        }
    }
}

/// Lossless IEEE-754 binary64 encoding via hex bit pattern.
private struct IDBPersistedDouble: Codable, Sendable {
    let bits: UInt64

    init(_ value: Double) {
        bits = value.bitPattern
    }

    var value: Double {
        Double(bitPattern: bits)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let hex = try container.decode(String.self)
        guard let parsed = UInt64(hex, radix: 16) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid IEEE-754 hex bit pattern '\(hex)'"
            )
        }
        bits = parsed
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(bits, radix: 16))
    }
}

struct IDBPersistedKey: Codable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case value = "v"
    }

    private enum Kind: String, Codable {
        case number
        case date
        case string
        case binary
        case array
    }

    private let key: IDBKey

    init(_ key: IDBKey) {
        self.key = key.normalized()
    }

    func toKey() throws -> IDBKey {
        try key.validate()
        return key.normalized()
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .number:
            let value = try container.decode(IDBPersistedDouble.self, forKey: .value).value
            key = try IDBKey.makeNumber(value)
        case .date:
            let value = try container.decode(IDBPersistedDouble.self, forKey: .value).value
            key = try IDBKey.makeDate(value)
        case .string:
            key = .string(try container.decode(IDBPersistedString.self, forKey: .value).value)
        case .binary:
            key = .binary(try container.decode(Data.self, forKey: .value))
        case .array:
            let items = try container.decode([IDBPersistedKey].self, forKey: .value)
            key = .array(try items.map { try $0.toKey() })
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch key {
        case .number(let value):
            try container.encode(Kind.number, forKey: .kind)
            try container.encode(IDBPersistedDouble(value), forKey: .value)
        case .date(let value):
            try container.encode(Kind.date, forKey: .kind)
            try container.encode(IDBPersistedDouble(value), forKey: .value)
        case .string(let text):
            try container.encode(Kind.string, forKey: .kind)
            try container.encode(IDBPersistedString(text), forKey: .value)
        case .binary(let data):
            try container.encode(Kind.binary, forKey: .kind)
            try container.encode(data, forKey: .value)
        case .array(let elements):
            try container.encode(Kind.array, forKey: .kind)
            try container.encode(elements.map(IDBPersistedKey.init), forKey: .value)
        }
    }
}

struct IDBPersistedKeyPath: Codable, Sendable {
    private enum Kind: String, Codable {
        case single
        case array
    }

    let kind: String
    let paths: [IDBPersistedString]

    init(_ keyPath: IDBKeyPath) {
        switch keyPath {
        case .single(let path):
            kind = Kind.single.rawValue
            paths = [IDBPersistedString(path)]
        case .array(let list):
            kind = Kind.array.rawValue
            paths = list.map(IDBPersistedString.init)
        }
    }

    func toKeyPath() throws -> IDBKeyPath {
        switch Kind(rawValue: kind) {
        case .single:
            guard paths.count == 1 else {
                throw IDBEngineError.data("Invalid persisted single keyPath")
            }
            return .single(paths[0].value)
        case .array:
            return .array(paths.map(\.value))
        case nil:
            throw IDBEngineError.data("Unknown persisted keyPath kind '\(kind)'")
        }
    }
}

struct IDBPersistedIndexMetadata: Codable, Sendable {
    let name: IDBPersistedString
    let keyPath: IDBPersistedKeyPath
    let unique: Bool
    let multiEntry: Bool

    init(_ metadata: IDBIndexMetadata) {
        name = IDBPersistedString(metadata.name)
        keyPath = IDBPersistedKeyPath(metadata.keyPath)
        unique = metadata.unique
        multiEntry = metadata.multiEntry
    }
}

struct IDBPersistedObjectStoreMetadata: Codable, Sendable {
    let name: IDBPersistedString
    let keyPath: IDBPersistedKeyPath?
    let autoIncrement: Bool
    let indexNames: [IDBPersistedString]

    init(_ metadata: IDBObjectStoreMetadata) {
        name = IDBPersistedString(metadata.name)
        keyPath = metadata.keyPath.map(IDBPersistedKeyPath.init)
        autoIncrement = metadata.autoIncrement
        indexNames = metadata.indexNames.map(IDBPersistedString.init)
    }
}

struct IDBPersistedRecord: Codable, Sendable {
    let key: IDBPersistedKey
    let value: JSStructuredClone
}

struct IDBPersistedIndexEntry: Codable, Sendable {
    let indexKey: IDBPersistedKey
    let primaryKey: IDBPersistedKey
}

struct IDBPersistedIndex: Codable, Sendable {
    let metadata: IDBPersistedIndexMetadata
    let entries: [IDBPersistedIndexEntry]
}

struct IDBPersistedObjectStore: Codable, Sendable {
    let metadata: IDBPersistedObjectStoreMetadata
    let keyGeneratorCurrentNumber: String
    let records: [IDBPersistedRecord]
    let indexes: [IDBPersistedIndex]
}

struct IDBPersistedDatabase: Codable, Sendable {
    let name: IDBPersistedString
    let version: String
    let objectStores: [IDBPersistedObjectStore]
}

private struct IDBDatabaseEnvelope: Codable, Sendable {
    static let currentFormatVersion = 1
    let formatVersion: Int
    let origin: String
    let database: IDBPersistedDatabase
}

private struct IDBDatabaseEnvelopeHeader: Decodable {
    let formatVersion: Int
}

/// Manages atomic, profile-scoped on-disk persistence for IndexedDB databases.
///
/// Layout: `<storageDirectory>/indexeddb/<origin-sha256>/<db-utf16le-sha256>.json`.
/// Directories use mode `0o700` and database files use mode `0o600`.
enum IndexedDBPersistence {
    private static let rootFolderName = "indexeddb"

    static func rootDirectory(in storageDirectory: URL) -> URL {
        storageDirectory.appending(path: rootFolderName, directoryHint: .isDirectory)
    }

    static func originDirectory(in storageDirectory: URL, origin: String) -> URL {
        rootDirectory(in: storageDirectory)
            .appending(path: sha256Hex(Data(origin.utf8)), directoryHint: .isDirectory)
    }

    static func databaseFileURL(in storageDirectory: URL, origin: String, databaseName: String) -> URL {
        var bytes = Data()
        bytes.reserveCapacity(databaseName.utf16.count * 2)
        for unit in databaseName.utf16 {
            let le = unit.littleEndian
            bytes.append(UInt8(truncatingIfNeeded: le))
            bytes.append(UInt8(truncatingIfNeeded: le >> 8))
        }
        return originDirectory(in: storageDirectory, origin: origin)
            .appending(path: sha256Hex(bytes) + ".json", directoryHint: .notDirectory)
    }

    /// Loads all readable, version-compatible databases for `(storageDirectory, origin)`.
    /// Missing directories, symlinks, corrupt files, and files from newer formats are skipped gracefully.
    static func loadOrigin(storageDirectory: URL, origin: String) -> [IDBExactName: IDBDatabaseSnapshot] {
        let root = rootDirectory(in: storageDirectory)
        let dir = originDirectory(in: storageDirectory, origin: origin)
        guard isRegularDirectory(root), isRegularDirectory(dir) else { return [:] }
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else { return [:] }

        let decoder = makeDecoder()
        var databases: [IDBExactName: IDBDatabaseSnapshot] = [:]
        for file in entries where file.pathExtension == "json" {
            guard (try? regularFileExists(at: file)) == true,
                let data = try? Data(contentsOf: file),
                let header = try? decoder.decode(IDBDatabaseEnvelopeHeader.self, from: data),
                header.formatVersion == IDBDatabaseEnvelope.currentFormatVersion,
                let envelope = try? decoder.decode(IDBDatabaseEnvelope.self, from: data),
                envelope.origin == origin,
                let snapshot = try? IDBDatabaseSnapshot(persisted: envelope.database)
            else {
                continue
            }
            databases[IDBExactName(snapshot.name)] = snapshot
        }
        return databases
    }

    /// Atomically persists a database snapshot to disk with `0o700` directories and `0o600` file mode.
    static func save(
        _ snapshot: IDBDatabaseSnapshot,
        storageDirectory: URL,
        origin: String
    ) throws {
        let root = rootDirectory(in: storageDirectory)
        let dir = originDirectory(in: storageDirectory, origin: origin)
        try ensurePrivateDirectory(root)
        try ensurePrivateDirectory(dir)

        let envelope = IDBDatabaseEnvelope(
            formatVersion: IDBDatabaseEnvelope.currentFormatVersion,
            origin: origin,
            database: snapshot.exportPersistedDatabase()
        )
        var data = try makeEncoder().encode(envelope)
        data.append(0x0A)

        let target = databaseFileURL(in: storageDirectory, origin: origin, databaseName: snapshot.name)
        try writeDurably(data, to: target, in: dir)
    }

    /// Removes the persisted database file if present, ignoring `ENOENT`.
    static func delete(
        databaseName: String,
        storageDirectory: URL,
        origin: String
    ) throws {
        let root = rootDirectory(in: storageDirectory)
        let dir = originDirectory(in: storageDirectory, origin: origin)
        guard isRegularDirectory(root), isRegularDirectory(dir) else { return }
        let target = databaseFileURL(in: storageDirectory, origin: origin, databaseName: databaseName)
        let path = posixPath(target)
        if unlink(path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = rmdir(posixPath(dir))
    }

    // MARK: - Helpers

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var hex = ""
        hex.reserveCapacity(64)
        for byte in digest {
            let high = byte >> 4
            let low = byte & 0x0F
            hex.append(hexDigit(high))
            hex.append(hexDigit(low))
        }
        return hex
    }

    private static func hexDigit(_ nibble: UInt8) -> Character {
        let scalar = nibble < 10 ? (UInt32(0x30) + UInt32(nibble)) : (UInt32(0x61) + UInt32(nibble - 10))
        return Character(Unicode.Scalar(scalar)!)
    }

    private static func posixPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func ensurePrivateDirectory(_ url: URL) throws {
        let path = posixPath(url)
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else if errno == ENOENT {
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard isRegularDirectory(url) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if chmod(path, 0o700) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func isRegularDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(posixPath(url), &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    private static func regularFileExists(at url: URL) throws -> Bool {
        var info = stat()
        guard lstat(posixPath(url), &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        return true
    }

    private static func writeDurably(_ data: Data, to file: URL, in directory: URL) throws {
        let staged = posixPath(directory.appending(path: ".\(UUID().uuidString).tmp"))
        let descriptor = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { unlink(staged) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        _ = try regularFileExists(at: file)
        guard rename(staged, posixPath(file)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private struct PersistedBlobPayload: Codable {
        let bytes: Data
        let type: String
        let name: IDBPersistedString?
        let lastModified: IDBPersistedDouble?
    }

    private static let hostCodec = JSStructuredCloneHostCodec(
        encode: { state in
            guard let blob = state as? ScriptBlob else { return nil }
            let payload = PersistedBlobPayload(
                bytes: blob.bytes,
                type: blob.type,
                name: blob.name.map(IDBPersistedString.init),
                lastModified: blob.fileLastModified.map(IDBPersistedDouble.init)
            )
            let data = try JSONEncoder().encode(payload)
            return JSHostCloneEncoding(type: "Blob", payload: data)
        },
        decode: { encoded in
            guard encoded.type == "Blob" else { return nil }
            let payload = try JSONDecoder().decode(PersistedBlobPayload.self, from: encoded.payload)
            return ScriptBlob.restored(
                bytes: payload.bytes,
                type: payload.type,
                name: payload.name?.value,
                lastModified: payload.lastModified?.value
            )
        }
    )

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[.jsStructuredCloneHostCodec] = hostCodec
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.jsStructuredCloneHostCodec] = hostCodec
        return decoder
    }
}
