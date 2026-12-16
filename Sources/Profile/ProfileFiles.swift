import Darwin
import Foundation

/// The stored form of every profile file: `{"value": …, "version": N}`.
struct Envelope<Value> {
    var version: Int
    var value: Value
}

extension Envelope: Encodable where Value: Encodable {}
extension Envelope: Decodable where Value: Decodable {}

/// The part of an envelope read before its value, to choose how to decode the value.
private struct EnvelopeHeader: Decodable {
    let version: Int
}

/// The files of a profile directory: one `<name>.json` per store with one `<name>.json.bak`, and the
/// `profile.lock` that keeps a second process read-only.
///
/// Every write goes through ``write(_:to:generation:)``. It holds the lock while writing and drops a
/// generation that is not newer than the last one written, so a late queued write cannot replace newer data.
final class ProfileFiles: @unchecked Sendable {
    let directory: URL
    /// Another open descriptor holds `profile.lock`, so this profile reads its files and never changes them.
    let isReadOnly: Bool
    private let lockDescriptor: Int32
    /// Files whose old contents must never be kept in backups or quarantined copies.
    private let unarchived: Set<String>
    private let lock = NSLock()
    private var states: [String: FileState] = [:]

    private struct FileState {
        var issued: UInt64 = 0
        var written: UInt64 = 0
        var failed = false
    }

    /// Creates the directory when missing and takes the profile lock without waiting.
    init(directory: URL, unarchived: Set<String> = []) {
        self.unarchived = unarchived
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "profile.lock").path(percentEncoded: false)
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        if descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            lockDescriptor = descriptor
            isReadOnly = false
        } else {
            // A lock that cannot be taken for another reason leaves the profile writable; writes report errors.
            isReadOnly = descriptor >= 0 && errno == EWOULDBLOCK
            if descriptor >= 0 {
                close(descriptor)
            }
            lockDescriptor = -1
        }
    }

    deinit {
        if lockDescriptor >= 0 {
            close(lockDescriptor)
        }
    }

    // MARK: Reading

    struct Loaded<Value> {
        /// `nil` when the store should start from its default.
        var value: Value?
        var failure: StoreFailure?
    }

    /// Reads a store's file, upgrading an older version with `migrations`.
    ///
    /// A file from a newer build loads as is when it decodes, and is never touched. An unreadable file is
    /// renamed `<name>.corrupt-<time>.json`, unless the profile is read-only, and the backup is tried instead.
    func load<Value: Decodable>(_ type: Value.Type, from name: String, migrations: [Migration]) -> Loaded<
        Value
    > {
        let file = url(name)
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            return Loaded(value: nil, failure: nil)
        }
        switch Self.decode(type, from: try? Data(contentsOf: file), migrations: migrations) {
        case .current(let value):
            return Loaded(value: value, failure: nil)
        case .newer(let value):
            return Loaded(value: value, failure: .newerVersion)
        case .unreadable:
            if unarchived.contains(name) {
                return Loaded(value: nil, failure: .corrupt)
            }
            if !isReadOnly {
                quarantine(file, name: name)
            }
            let backup = try? Data(contentsOf: backupURL(name))
            if case .current(let value) = Self.decode(type, from: backup, migrations: migrations) {
                return Loaded(value: value, failure: .corrupt)
            }
            return Loaded(value: nil, failure: .corrupt)
        }
    }

    enum Decoded<Value> {
        case current(Value)
        case newer(Value?)
        case unreadable
    }

    /// Decodes file contents written at version `migrations.count + 1` or older.
    static func decode<Value: Decodable>(
        _ type: Value.Type,
        from data: Data?,
        migrations: [Migration]
    ) -> Decoded<Value> {
        let current = migrations.count + 1
        let decoder = decoder()
        guard let data, let version = try? decoder.decode(EnvelopeHeader.self, from: data).version,
            version >= 1
        else {
            return .unreadable
        }
        guard version <= current else {
            return .newer(try? decoder.decode(Envelope<Value>.self, from: data).value)
        }
        do {
            if version == current {
                return .current(try decoder.decode(Envelope<Value>.self, from: data).value)
            }
            guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let stored = envelope["value"]
            else { return .unreadable }
            var json = try JSONSerialization.data(withJSONObject: stored, options: [.fragmentsAllowed])
            for migration in migrations[(version - 1)...] {
                json = try migration(json)
            }
            return .current(try decoder.decode(Value.self, from: json))
        } catch {
            return .unreadable
        }
    }

    // MARK: Writing

    /// The next generation for a write of `name`. Later calls return larger numbers.
    func nextGeneration(for name: String) -> UInt64 {
        lock.withLock {
            states[name, default: FileState()].issued += 1
            return states[name, default: FileState()].issued
        }
    }

    /// Whether a write of `generation` or a newer one has succeeded.
    func hasWritten(_ name: String, through generation: UInt64) -> Bool {
        lock.withLock { states[name, default: FileState()].written >= generation }
    }

    /// Whether the last write attempted for `name` failed.
    func writeFailed(_ name: String) -> Bool {
        lock.withLock { states[name]?.failed ?? false }
    }

    /// Replaces `name`'s file with `data`, unless the profile is read-only or a write of this generation or
    /// a newer one already succeeded.
    func write(_ data: Data, to name: String, generation: UInt64) {
        lock.withLock {
            var state = states[name, default: FileState()]
            guard !isReadOnly, generation > state.written else { return }
            do {
                try replace(name, with: data)
                state.written = generation
                state.failed = false
            } catch {
                state.failed = true
            }
            states[name] = state
        }
    }

    /// Writes `data` beside the file, then renames it over the file. Only after the new contents are on disk
    /// does the old file become the backup, through a hard link, so a complete file exists at every moment.
    private func replace(_ name: String, with data: Data) throws {
        let manager = FileManager.default
        let file = url(name)
        let backup = backupURL(name)
        let staged = directory.appending(path: name + ".json.tmp")
        do {
            try Self.writeDurably(data, to: staged)
            if !unarchived.contains(name), manager.fileExists(atPath: file.path(percentEncoded: false)) {
                try? manager.removeItem(at: backup)
                do {
                    try manager.linkItem(at: file, to: backup)
                } catch {
                    try manager.copyItem(at: file, to: backup)
                }
            }
            guard rename(staged.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? manager.removeItem(at: staged)
            throw error
        }
    }

    /// Writes `data` to a new file and waits until it reaches the disk.
    private static func writeDurably(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private func quarantine(_ file: URL, name: String) {
        let stamp = Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted).format(Date())
        var target = directory.appending(path: "\(name).corrupt-\(stamp).json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
            attempt += 1
            target = directory.appending(path: "\(name).corrupt-\(stamp)-\(attempt).json")
        }
        try? FileManager.default.moveItem(at: file, to: target)
    }

    private func url(_ name: String) -> URL {
        directory.appending(path: name + ".json")
    }

    private func backupURL(_ name: String) -> URL {
        directory.appending(path: name + ".json.bak")
    }

    // MARK: Coding

    /// Sorted keys and ISO 8601 dates, so equal values give identical bytes.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// The file contents for `value` at `version`, ending in a newline.
    static func encode<Value: Encodable>(_ value: Value, version: Int) throws -> Data {
        var data = try encoder().encode(Envelope(version: version, value: value))
        data.append(0x0A)
        return data
    }
}
