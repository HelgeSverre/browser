import Darwin
import Foundation
import Synchronization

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
final class ProfileFiles: Sendable {
    let directory: URL
    /// Only the owner of an exclusive lock may change the profile.
    var isReadOnly: Bool { lockDescriptor < 0 }
    @MainActor var onWriteFailure: (@MainActor () -> Void)?
    private let lockDescriptor: Int32
    /// Files whose old contents must never be kept in backups or quarantined copies.
    private let unarchived: Set<String>
    private let states = Mutex<[String: FileState]>([:])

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
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        if descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            lockDescriptor = descriptor
        } else {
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
        let primary: Data?
        do {
            primary = try Self.readFile(file)
        } catch {
            // An inaccessible file may still be valid. Never quarantine or overwrite it.
            return Loaded(value: nil, failure: .locked)
        }
        if let primary {
            switch Self.decode(type, from: primary, migrations: migrations) {
            case .current(let value):
                return Loaded(value: value, failure: nil)
            case .newer(let value):
                return Loaded(value: value, failure: .newerVersion)
            case .unreadable:
                if !isReadOnly, !unarchived.contains(name) { quarantine(file, name: name) }
            }
        }

        // A previous launch may have stopped after quarantine. The backup must survive a quit
        // without edits and remain available even if repairing the primary fails.
        guard !unarchived.contains(name), let backup = try? Self.readFile(backupURL(name)) else {
            return Loaded(value: nil, failure: primary == nil ? nil : .corrupt)
        }
        switch Self.decode(type, from: backup, migrations: migrations) {
        case .current(let value):
            if !isReadOnly {
                guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
                    return Loaded(value: value, failure: .locked)
                }
                try? writeDurably(backup, to: file)
            }
            return Loaded(value: value, failure: .corrupt)
        case .newer(let value):
            return Loaded(value: value, failure: .newerVersion)
        case .unreadable:
            return Loaded(value: nil, failure: .corrupt)
        }
    }

    /// Only a missing file counts as an empty store. Directories and links belong to someone else.
    private static func regularFileExists(at file: URL) throws -> Bool {
        var info = stat()
        guard lstat(file.path(percentEncoded: false), &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        return true
    }

    private static func readFile(_ file: URL) throws -> Data? {
        guard try regularFileExists(at: file) else { return nil }
        return try Data(contentsOf: file)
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
        states.withLock { states in
            states[name, default: FileState()].issued += 1
            return states[name, default: FileState()].issued
        }
    }

    /// Whether a write of `generation` or a newer one has succeeded.
    func hasWritten(_ name: String, through generation: UInt64) -> Bool {
        states.withLock { $0[name, default: FileState()].written >= generation }
    }

    /// Whether the last write attempted for `name` failed.
    func writeFailed(_ name: String) -> Bool {
        states.withLock { $0[name]?.failed ?? false }
    }

    /// Only the latest issued write may replace the file. A failed flush must
    /// not let an older queued snapshot publish stale data or erase the failure.
    func write(_ data: Data, to name: String, generation: UInt64) {
        let failed = states.withLock { states in
            var state = states[name, default: FileState()]
            guard !isReadOnly, generation == state.issued, generation > state.written else { return false }
            do {
                try replace(name, with: data)
                state.written = generation
                state.failed = false
            } catch {
                state.failed = true
            }
            states[name] = state
            return state.failed
        }
        guard failed else { return }
        // A flush or retry may have succeeded before the main queue gets to the notice.
        DispatchQueue.main.async { [weak self] in
            guard let self, writeFailed(name) else { return }
            onWriteFailure?()
        }
    }

    /// Keep the previous contents available until the new file is ready to install.
    private func replace(_ name: String, with data: Data) throws {
        try writeDurably(data, to: url(name), backup: unarchived.contains(name) ? nil : backupURL(name))
    }

    /// Keep the old backup until its replacement is ready. Filesystems without hard links
    /// take the same staged write path as the primary.
    private func saveBackup(of file: URL, to backup: URL) throws {
        let staged = stagingPath()
        if link(file.path(percentEncoded: false), staged) == 0 {
            defer { unlink(staged) }
            try Self.install(staged, at: backup)
        } else if let bytes = try Self.readFile(file) {
            try writeDurably(bytes, to: backup)
        }
    }

    private func stagingPath() -> String {
        directory.appending(path: ".\(UUID().uuidString).tmp").path(percentEncoded: false)
    }

    /// Cleanup owns only the file created here. Neither unlink nor a file rename can remove a directory.
    private func writeDurably(_ data: Data, to file: URL, backup: URL? = nil) throws {
        let staged = stagingPath()
        let descriptor = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(staged) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        if let backup, try Self.regularFileExists(at: file) {
            try saveBackup(of: file, to: backup)
        }
        try Self.install(staged, at: file)
    }

    private static func install(_ staged: String, at file: URL) throws {
        _ = try regularFileExists(at: file)
        guard rename(staged, file.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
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
