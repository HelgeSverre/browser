import CryptoKit
import Darwin
import Foundation
import JavaScript
import Networking
import Platform
import Synchronization

/// Origin private file system handles used by `StorageManager.getDirectory()`.
/// Files live in an origin-partitioned tree shared by Window and DedicatedWorker
/// realms in the same browsing session. When the profile has a `storageDirectory`,
/// files persist under `<storageDirectory>/opfs/<origin-sha256>/` using `0o700`
/// directories and `0o600` files via `PrivateFile`. Private windows keep them in
/// memory for the session only.
enum ScriptFileSystem {
    private static let rootFolderName = "opfs"
    private static let manifestFileName = "manifest.json"

    private enum Kind: String, Codable {
        case file, directory
    }

    private struct ManifestEntry: Codable {
        let path: [String]
        let kind: Kind
        let blob: String?
    }

    /// A handle is a locator. Resolve it against the current tree for each operation
    /// so a removed subtree cannot remain accessible through an old handle.
    private typealias Path = [String]

    private final class Entry {
        let kind: Kind
        let blobName: String?
        var data = Data()
        var locked = false

        init(kind: Kind, blobName: String? = nil) {
            self.kind = kind
            self.blobName = blobName
        }
    }

    private struct Contents {
        var entries: [Path: Entry] = [[]: Entry(kind: .directory)]
        var usage = 0
        var loaded = false
        let storageDirectory: URL?
        let origin: String
        let isReadOnly: Bool

        init(storageDirectory: URL? = nil, origin: String = "", isReadOnly: Bool = false) {
            self.storageDirectory = storageDirectory
            self.origin = origin
            self.isReadOnly = isReadOnly
        }

        private var originDirectory: URL? {
            storageDirectory.map { ScriptFileSystem.originDirectory(in: $0, origin: origin) }
        }

        mutating func ensureLoaded() {
            guard !loaded else { return }
            loaded = true
            guard let root = storageDirectory.map(ScriptFileSystem.rootDirectory(in:)),
                let dir = originDirectory,
                (try? PrivateFile.directoryExists(at: root)) == true,
                (try? PrivateFile.directoryExists(at: dir)) == true,
                let manifestData = try? PrivateFile.read(
                    at: dir.appending(path: manifestFileName, directoryHint: .notDirectory)
                ),
                let items = try? JSONDecoder().decode([ManifestEntry].self, from: manifestData)
            else { return }
            for item in items where !item.path.isEmpty {
                let entry = Entry(kind: item.kind, blobName: item.blob)
                if item.kind == .file, let blob = item.blob {
                    let blobURL = dir.appending(path: blob + ".bin", directoryHint: .notDirectory)
                    if let bytes = try? PrivateFile.read(at: blobURL) {
                        entry.data = bytes
                        usage += bytes.count
                    }
                }
                entries[item.path] = entry
            }
        }

        private func persistManifest() {
            guard !isReadOnly, let root = storageDirectory.map(ScriptFileSystem.rootDirectory(in:)),
                let dir = originDirectory
            else { return }
            let items = entries.compactMap { path, entry -> ManifestEntry? in
                guard !path.isEmpty else { return nil }
                return ManifestEntry(path: path, kind: entry.kind, blob: entry.blobName)
            }.sorted { $0.path.lexicographicallyPrecedes($1.path) }
            if items.isEmpty {
                try? PrivateFile.remove(
                    at: dir.appending(path: manifestFileName, directoryHint: .notDirectory)
                )
                _ = rmdir(ScriptFileSystem.posixPath(dir))
                return
            }
            guard let data = try? JSONEncoder().encode(items) else { return }
            try? PrivateFile.ensurePrivateDirectory(at: root)
            try? PrivateFile.ensurePrivateDirectory(at: dir)
            try? PrivateFile.write(
                data,
                to: dir.appending(path: manifestFileName, directoryHint: .notDirectory)
            )
        }

        func persistFile(_ entry: Entry) {
            guard !isReadOnly, entry.kind == .file, let blob = entry.blobName,
                let root = storageDirectory.map(ScriptFileSystem.rootDirectory(in:)),
                let dir = originDirectory
            else { return }
            try? PrivateFile.ensurePrivateDirectory(at: root)
            try? PrivateFile.ensurePrivateDirectory(at: dir)
            try? PrivateFile.write(
                entry.data,
                to: dir.appending(path: blob + ".bin", directoryHint: .notDirectory)
            )
        }

        private func removeBlob(_ blob: String) {
            guard !isReadOnly, let dir = originDirectory else { return }
            try? PrivateFile.remove(at: dir.appending(path: blob + ".bin", directoryHint: .notDirectory))
        }

        mutating func createEntry(at path: Path, kind: Kind) {
            let blob = kind == .file ? ScriptFileSystem.blobName(for: path) : nil
            let entry = Entry(kind: kind, blobName: blob)
            entries[path] = entry
            if kind == .file { persistFile(entry) }
            persistManifest()
        }

        @discardableResult
        func require(_ path: Path, kind: Kind) throws -> Entry {
            guard let entry = entries[path], entry.kind == kind else {
                throw JSHostException("NotFoundError", "The entry no longer exists")
            }
            return entry
        }

        mutating func remove(_ path: Path, recursive: Bool) throws {
            guard let entry = entries[path] else {
                throw JSHostException("NotFoundError", "The entry does not exist")
            }
            let targets = entry.kind == .file ? [path] : entries.keys.filter { $0.starts(with: path) }
            guard recursive || targets.count == 1 else {
                throw JSHostException("InvalidModificationError", "The directory is not empty")
            }
            guard !targets.contains(where: { entries[$0]?.locked == true }) else {
                throw JSHostException("NoModificationAllowedError", "The file is locked")
            }
            for target in targets {
                if let removed = entries.removeValue(forKey: target) {
                    usage -= removed.data.count
                    if let blob = removed.blobName { removeBlob(blob) }
                }
            }
            persistManifest()
        }

        mutating func moveFile(from sourcePath: Path, to destParentPath: Path, name newName: String) throws
            -> Path
        {
            let sourceEntry = try require(sourcePath, kind: .file)
            try require(destParentPath, kind: .directory)
            guard !sourceEntry.locked else {
                throw JSHostException("NoModificationAllowedError", "The file is locked")
            }
            let destPath = destParentPath + [newName]
            if destPath == sourcePath {
                return destPath
            }
            if let existing = entries[destPath] {
                guard existing.kind == .file else {
                    throw JSHostException(
                        "InvalidModificationError",
                        "Cannot overwrite a directory with a file"
                    )
                }
                guard !existing.locked else {
                    throw JSHostException("NoModificationAllowedError", "The destination file is locked")
                }
                usage -= existing.data.count
                if let oldBlob = existing.blobName { removeBlob(oldBlob) }
                entries.removeValue(forKey: destPath)
            }
            entries.removeValue(forKey: sourcePath)
            if let sourceBlob = sourceEntry.blobName { removeBlob(sourceBlob) }
            let moved = Entry(kind: .file, blobName: ScriptFileSystem.blobName(for: destPath))
            moved.data = sourceEntry.data
            entries[destPath] = moved
            persistFile(moved)
            persistManifest()
            return destPath
        }

        // The exclusive access lock keeps the file present while its size changes.
        // Check the origin's shared quota before allocating any zero-filled gap.
        mutating func resize(_ entry: Entry, to size: Int, externalUsage: Int, quota: Int) throws {
            let delta = size - entry.data.count
            guard delta <= 0 || delta <= quota - externalUsage - usage else {
                throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
            }
            entry.data.count = size
            usage += delta
        }
    }

    /// Serialize tree edits, locks and usage accounting across Window and workers.
    /// Argument conversion and promise settlement always happen outside this lock.
    private final class Bucket: Sendable {
        let key: LocalStorage.Key
        let contents: Mutex<Contents>

        init(key: LocalStorage.Key) {
            self.key = key
            var initial = Contents(
                storageDirectory: key.storageDirectory,
                origin: key.origin,
                isReadOnly: key.isReadOnly
            )
            initial.ensureLoaded()
            contents = Mutex(initial)
        }
    }

    private final class HandleState {
        let bucket: Bucket
        var path: Path
        let kind: Kind
        var name: String { path.last ?? "" }

        init(bucket: Bucket, path: Path, kind: Kind) {
            self.bucket = bucket
            self.path = path
            self.kind = kind
        }

        func entry(named name: String, kind: Kind, create: Bool) throws -> HandleState {
            let child = path + [name]
            try bucket.contents.withLock { contents in
                try contents.require(path, kind: .directory)
                if let entry = contents.entries[child] {
                    guard entry.kind == kind else {
                        throw JSHostException("TypeMismatchError", "The entry is not a \(kind.rawValue)")
                    }
                } else if create {
                    contents.createEntry(at: child, kind: kind)
                } else {
                    throw JSHostException("NotFoundError", "The entry does not exist")
                }
            }
            return HandleState(bucket: bucket, path: child, kind: kind)
        }

        func snapshot() throws -> Data {
            try bucket.contents.withLock { contents in
                try contents.require(path, kind: .file).data
            }
        }
    }

    private final class WritableState {
        let file: HandleState
        var staging: Data
        var cursor = 0
        private var state: StreamState = .open

        private enum StreamState { case open, closed, aborted }

        init(file: HandleState, keepExistingData: Bool) throws {
            let initial: Data = try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                guard !entry.locked else {
                    throw JSHostException("NoModificationAllowedError", "The file is already locked")
                }
                entry.locked = true
                return keepExistingData ? entry.data : Data()
            }
            self.file = file
            self.staging = initial
        }

        deinit {
            if state == .open {
                state = .aborted
                file.bucket.contents.withLock { $0.entries[file.path]?.locked = false }
            }
        }

        func requireOpen() throws {
            guard state == .open else {
                throw JSError.type("The writable file stream is closed")
            }
        }

        private func checkQuota(stagedSize: Int) throws {
            let key = file.bucket.key
            let external = IDBStorageRegistry.shared.usage(for: key) + ScriptCacheStorage.usage(for: key)
            let quota = ScriptStorageManager.quota(for: key)
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                let delta = stagedSize - entry.data.count
                guard delta <= 0 || delta <= quota - external - contents.usage else {
                    throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
                }
            }
        }

        func write(_ bytes: Data, at offset: Int?) throws {
            try requireOpen()
            let position = offset ?? cursor
            let end = position + bytes.count
            guard end >= position else {
                throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
            }
            if end > staging.count {
                try checkQuota(stagedSize: end)
                staging.count = end
            }
            staging.replaceSubrange(position..<end, with: bytes)
            cursor = end
        }

        func seek(to position: Int) throws {
            try requireOpen()
            cursor = position
        }

        func truncate(to size: Int) throws {
            try requireOpen()
            if size > staging.count {
                try checkQuota(stagedSize: size)
            }
            staging.count = size
            cursor = min(cursor, size)
        }

        func close() throws {
            try requireOpen()
            let committed = staging
            let key = file.bucket.key
            let external = IDBStorageRegistry.shared.usage(for: key) + ScriptCacheStorage.usage(for: key)
            let quota = ScriptStorageManager.quota(for: key)
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                let delta = committed.count - entry.data.count
                guard delta <= 0 || delta <= quota - external - contents.usage else {
                    throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
                }
                entry.data = committed
                contents.usage += delta
                entry.locked = false
                contents.persistFile(entry)
            }
            staging = Data()
            state = .closed
        }

        func abort() {
            guard state == .open else { return }
            state = .aborted
            staging = Data()
            file.bucket.contents.withLock { $0.entries[file.path]?.locked = false }
        }
    }

    private final class SyncAccessState {
        let file: HandleState
        var cursor = 0
        private var closed = false

        init(file: HandleState) throws {
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                guard !entry.locked else {
                    throw JSHostException("NoModificationAllowedError", "The file is already locked")
                }
                entry.locked = true
            }
            self.file = file
        }

        deinit { close() }

        func close() {
            guard !closed else { return }
            closed = true
            file.bucket.contents.withLock { $0.entries[file.path]?.locked = false }
        }

        func requireOpen() throws {
            guard !closed else {
                throw JSHostException("InvalidStateError", "The access handle is closed")
            }
        }

        func write(_ bytes: [UInt8], at offset: Int) throws {
            let end = offset + bytes.count
            let key = file.bucket.key
            let external = IDBStorageRegistry.shared.usage(for: key) + ScriptCacheStorage.usage(for: key)
            let quota = ScriptStorageManager.quota(for: key)
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                if end > entry.data.count {
                    try contents.resize(entry, to: end, externalUsage: external, quota: quota)
                }
                entry.data.replaceSubrange(offset..<end, with: bytes)
                contents.persistFile(entry)
            }
            cursor = end
        }

        func truncate(to size: Int) throws {
            let key = file.bucket.key
            let external = IDBStorageRegistry.shared.usage(for: key) + ScriptCacheStorage.usage(for: key)
            let quota = ScriptStorageManager.quota(for: key)
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                try contents.resize(entry, to: size, externalUsage: external, quota: quota)
                contents.persistFile(entry)
            }
            cursor = min(cursor, size)
        }

        func flush() throws {
            try file.bucket.contents.withLock { contents in
                let entry = try contents.require(file.path, kind: .file)
                contents.persistFile(entry)
            }
        }
    }

    private static let roots = Mutex<[LocalStorage.Key: Bucket]>([:])
    private static let directoryPrototypeSlot = JSHostSlot("fileSystemDirectoryHandlePrototype")
    private static let filePrototypeSlot = JSHostSlot("fileSystemFileHandlePrototype")
    private static let writablePrototypeSlot = JSHostSlot("fileSystemWritableFileStreamPrototype")
    private static let syncAccessPrototypeSlot = JSHostSlot("fileSystemSyncAccessHandlePrototype")
    private static let registerCleanupOnce: Void = {
        LocalStorage.registerSessionCleanup { sessionID in
            roots.withLock { map in
                map = map.filter { $0.key.sessionID != sessionID }
            }
        }
    }()

    private static func root(for key: LocalStorage.Key) -> Bucket {
        _ = registerCleanupOnce
        return roots.withLock { map in
            if let existing = map[key] { return existing }
            let created = Bucket(key: key)
            map[key] = created
            return created
        }
    }

    static func usage(for key: LocalStorage.Key) -> Int {
        guard key.origin != "null" else { return 0 }
        if key.storageDirectory == nil {
            let bucket = roots.withLock { $0[key] }
            return bucket?.contents.withLock { $0.usage } ?? 0
        }
        return root(for: key).contents.withLock { $0.usage }
    }

    /// Removes all persisted and in-memory private files for an origin in the given profile.
    package static func removeOrigin(storageDirectory: URL, origin: String) throws {
        let normalized = storageDirectory.standardizedFileURL
        roots.withLock { map in
            map = map.filter { key, _ in
                !(key.storageDirectory == normalized && key.origin == origin)
            }
        }
        let root = rootDirectory(in: normalized)
        let dir = originDirectory(in: normalized, origin: origin)
        guard try PrivateFile.directoryExists(at: root),
            try PrivateFile.directoryExists(at: dir)
        else { return }
        try FileManager.default.removeItem(at: dir)
    }

    static func rootDirectory(in storageDirectory: URL) -> URL {
        storageDirectory.appending(path: rootFolderName, directoryHint: .isDirectory)
    }

    static func originDirectory(in storageDirectory: URL, origin: String) -> URL {
        rootDirectory(in: storageDirectory)
            .appending(path: sha256Hex(Data(origin.utf8)), directoryHint: .isDirectory)
    }

    private static func blobName(for path: Path) -> String {
        var bytes = Data()
        for component in path {
            bytes.append(Data(component.utf8))
            bytes.append(0)
        }
        return sha256Hex(bytes)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let high = byte >> 4
            let low = byte & 0x0F
            let h = high < 10 ? (UInt32(0x30) + UInt32(high)) : (UInt32(0x61) + UInt32(high - 10))
            let l = low < 10 ? (UInt32(0x30) + UInt32(low)) : (UInt32(0x61) + UInt32(low - 10))
            return String(Unicode.Scalar(h)!) + String(Unicode.Scalar(l)!)
        }.joined()
    }

    private static func posixPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func validName(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
            !name.contains("\0")
        else {
            throw JSError.type("Invalid file or directory name")
        }
        return name
    }

    private static func requireName(_ arguments: [JSValue], in context: JSContext) throws -> String {
        guard let first = arguments.first else {
            throw JSError.type("A file or directory name is required")
        }
        return try context.string(first)
    }

    private static func option(_ key: String, in arguments: [JSValue], context: JSContext) throws -> JSValue {
        switch arguments.dropFirst().first ?? .undefined {
        case .undefined, .null: return .undefined
        case .object(let options): return try context.property(key, of: .object(options))
        default: throw JSError.type("Expected an options dictionary")
        }
    }

    private static func ioOffset(_ arguments: [JSValue], in context: JSContext) throws -> Int? {
        let at = try option("at", in: arguments, context: context)
        if case .undefined = at { return nil }
        return try enforcingUnsignedLongLong(at, in: context)
    }

    // Web IDL [EnforceRange] rounds toward zero before checking the safe integer range.
    private static func enforcingUnsignedLongLong(_ value: JSValue, in context: JSContext) throws -> Int {
        let number = try context.number(value).rounded(.towardZero)
        guard number >= 0, number < 0x1p53 else { throw JSError.type("Expected an unsigned long long") }
        return Int(number)
    }

    private static func requireHandle(_ value: JSValue) throws -> HandleState {
        guard case .object(let object) = value, let state = object.hostState as? HandleState else {
            throw JSError.type("Expected a FileSystemHandle")
        }
        return state
    }

    private static func requireDirectory(_ value: JSValue) throws -> HandleState {
        let handle = try requireHandle(value)
        guard handle.kind == .directory else { throw JSError.type("Expected a FileSystemDirectoryHandle") }
        return handle
    }

    private static func requireFile(_ value: JSValue) throws -> HandleState {
        let handle = try requireHandle(value)
        guard handle.kind == .file else { throw JSError.type("Expected a FileSystemFileHandle") }
        return handle
    }

    private static func requireSyncAccess(_ value: JSValue) throws -> SyncAccessState {
        guard case .object(let object) = value,
            let state = object.hostState as? SyncAccessState
        else {
            throw JSError.type("Expected a FileSystemSyncAccessHandle")
        }
        return state
    }

    private static func requireWritable(_ value: JSValue) throws -> WritableState {
        guard case .object(let object) = value,
            let state = object.hostState as? WritableState
        else {
            throw JSError.type("Expected a FileSystemWritableFileStream")
        }
        return state
    }

    private static func extractWriteData(_ value: JSValue, in context: JSContext) throws -> Data {
        switch try ScriptBlob.Part(value, in: context) {
        case .blob(let blob): return blob.bytes
        case .buffer(let buffer): return Data(try context.bufferSourceBytes(buffer, operation: "write"))
        case .text(let text): return Data(text.utf8)
        }
    }

    private static func applyWriteChunk(
        _ chunk: JSValue,
        to state: WritableState,
        in context: JSContext
    ) throws {
        if case .object(let object) = chunk,
            !(object.resolvingView.hostState is ScriptBlob),
            (try? context.validateBufferSource(chunk, operation: "write")) == nil
        {
            let typeValue = try context.property("type", of: chunk)
            if case .undefined = typeValue {
                // Not a WriteParams dictionary; coerce as USVString.
            } else {
                let kind = try context.string(typeValue)
                switch kind {
                case "write":
                    let positionValue = try context.property("position", of: chunk)
                    let position: Int? =
                        if case .undefined = positionValue {
                            nil
                        } else if case .null = positionValue {
                            nil
                        } else {
                            try enforcingUnsignedLongLong(positionValue, in: context)
                        }
                    let dataValue = try context.property("data", of: chunk)
                    guard case .undefined = dataValue else {
                        if case .null = dataValue {
                            throw JSHostException("SyntaxError", "write requires data")
                        }
                        let bytes = try extractWriteData(dataValue, in: context)
                        try state.write(bytes, at: position)
                        return
                    }
                    throw JSHostException("SyntaxError", "write requires data")
                case "seek":
                    let positionValue = try context.property("position", of: chunk)
                    if case .undefined = positionValue {
                        throw JSHostException("SyntaxError", "seek requires position")
                    }
                    if case .null = positionValue {
                        throw JSHostException("SyntaxError", "seek requires position")
                    }
                    try state.seek(to: try enforcingUnsignedLongLong(positionValue, in: context))
                    return
                case "truncate":
                    let sizeValue = try context.property("size", of: chunk)
                    if case .undefined = sizeValue {
                        throw JSHostException("SyntaxError", "truncate requires size")
                    }
                    if case .null = sizeValue {
                        throw JSHostException("SyntaxError", "truncate requires size")
                    }
                    try state.truncate(to: try enforcingUnsignedLongLong(sizeValue, in: context))
                    return
                default:
                    throw JSError.type("Unsupported write command type '\(kind)'")
                }
            }
        }
        let bytes = try extractWriteData(chunk, in: context)
        try state.write(bytes, at: nil)
    }

    private final class DirectoryAsyncIterator {
        enum Mode { case entries, keys, values }

        let directory: HandleState
        let mode: Mode
        private var snapshot: [(name: String, kind: Kind)]?
        private var index = 0
        private var done = false

        init(directory: HandleState, mode: Mode) {
            self.directory = directory
            self.mode = mode
        }

        func next(in context: JSContext) throws -> JSValue {
            if done {
                return try ScriptFileSystem.iteratorResult(value: .undefined, done: true, in: context)
            }
            let items: [(name: String, kind: Kind)]
            if let snapshot {
                items = snapshot
            } else {
                let dirPath = directory.path
                let loaded: [(name: String, kind: Kind)] = try directory.bucket.contents.withLock {
                    contents in
                    try contents.require(dirPath, kind: .directory)
                    let prefixCount = dirPath.count
                    return contents.entries.compactMap { path, entry -> (String, Kind)? in
                        guard path.count == prefixCount + 1, path.starts(with: dirPath),
                            let name = path.last
                        else { return nil }
                        return (name, entry.kind)
                    }.sorted { $0.0 < $1.0 }
                }
                snapshot = loaded
                items = loaded
            }
            guard index < items.count else {
                done = true
                return try ScriptFileSystem.iteratorResult(value: .undefined, done: true, in: context)
            }
            let item = items[index]
            index += 1
            let value: JSValue
            switch mode {
            case .keys:
                value = .string(item.name)
            case .values:
                let child = HandleState(
                    bucket: directory.bucket,
                    path: directory.path + [item.name],
                    kind: item.kind
                )
                value = try ScriptFileSystem.makeHandle(child, in: context)
            case .entries:
                let child = HandleState(
                    bucket: directory.bucket,
                    path: directory.path + [item.name],
                    kind: item.kind
                )
                let handle = try ScriptFileSystem.makeHandle(child, in: context)
                value = try context.makeArray([.string(item.name), handle])
            }
            return try ScriptFileSystem.iteratorResult(value: value, done: false, in: context)
        }

        func finish(_ value: JSValue, in context: JSContext) throws -> JSValue {
            done = true
            return try ScriptFileSystem.iteratorResult(value: value, done: true, in: context)
        }
    }

    private static func iteratorResult(
        value: JSValue,
        done: Bool,
        in context: JSContext
    ) throws -> JSValue {
        let object = try context.makeObject()
        object["value"] = value
        object["done"] = .boolean(done)
        return .object(object)
    }

    private static func writeThroughStream(
        _ receiver: JSValue,
        chunk: JSValue,
        in context: JSContext
    ) throws -> JSValue {
        do {
            _ = try requireWritable(receiver)
            guard let bindings = ScriptStreams.writable(in: context) else {
                throw JSError.host("WritableStream bindings unavailable")
            }
            let stream = try bindings.stream(receiver)
            let writer = try StreamWriter(stream: stream)
            do {
                let result = try stream.write(chunk, from: writer)
                try writer.release(from: stream)
                return result
            } catch {
                try? writer.release(from: stream)
                throw error
            }
        } catch {
            let rejected = try context.makePromise()
            try context.reject(rejected, because: error)
            return rejected.value
        }
    }

    private static func makeWritableStream(
        file: HandleState,
        keepExistingData: Bool,
        in context: JSContext
    ) throws -> JSValue {
        guard let bindings = ScriptStreams.writable(in: context) else {
            throw JSError.host("WritableStream bindings unavailable")
        }
        let state = try WritableState(file: file, keepExistingData: keepExistingData)
        let prototype = try interfacePrototype(writablePrototypeSlot, in: context)
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = state

        let sink = try context.makeObject()
        sink["write"] = .object(
            context.makeHostFunction("write", length: 1) { [weak context, weak state] args in
                guard let context, let state else { throw JSError.host("Context closed") }
                do {
                    try applyWriteChunk(args.first ?? .undefined, to: state, in: context)
                    return .undefined
                } catch {
                    state.abort()
                    throw error
                }
            }
        )
        sink["close"] = .object(
            context.makeHostFunction("close", length: 0) { [weak state] _ in
                guard let state else { throw JSError.host("Context closed") }
                do {
                    try state.close()
                    return .undefined
                } catch {
                    state.abort()
                    throw error
                }
            }
        )
        sink["abort"] = .object(
            context.makeHostFunction("abort", length: 0) { [weak state] _ in
                state?.abort()
                return .undefined
            }
        )

        do {
            try bindings.attach(to: object, sink: sink, in: context)
        } catch {
            state.abort()
            throw error
        }
        return .object(object)
    }

    private static func promise(
        in context: JSContext,
        _ body: () throws -> JSValue
    ) throws -> JSValue {
        let promise = try context.makePromise()
        do {
            let value = try body()
            try context.resolve(promise, with: value)
        } catch {
            try context.reject(promise, because: error)
        }
        return promise.value
    }

    private static func makeHandle(
        _ handle: HandleState,
        in context: JSContext
    ) throws -> JSValue {
        let slot = handle.kind == .file ? filePrototypeSlot : directoryPrototypeSlot
        let object = context.makeHostObject(prototype: try interfacePrototype(slot, in: context))
        object.hostState = handle
        return .object(object)
    }

    private static func interfacePrototype(_ slot: JSHostSlot, in context: JSContext) throws -> JSObject {
        guard case .object(let prototype) = slot[context.globalObject] else {
            throw JSError.host("File system interface is not installed")
        }
        return prototype
    }

    static func install(in context: JSContext, isWindow: Bool) {
        let handle = context.installHostInterface("FileSystemHandle") { interface in
            interface.getter("kind") { .string(try requireHandle($0).kind.rawValue) }
            interface.getter("name") { .string(try requireHandle($0).name) }
            interface.method("isSameEntry", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let state = try requireHandle(receiver)
                    let other = try requireHandle(arguments.first ?? .undefined)
                    return .boolean(
                        state.bucket === other.bucket && state.path == other.path && state.kind == other.kind
                    )
                }
            }
        }

        let directory = context.installHostInterface(
            "FileSystemDirectoryHandle",
            inheriting: handle
        ) { interface in
            for (method, kind) in [("getFileHandle", Kind.file), ("getDirectoryHandle", .directory)] {
                interface.method(method, length: 1) { [weak context] receiver, arguments in
                    guard let context else { return .undefined }
                    return try promise(in: context) {
                        let directory = try requireDirectory(receiver)
                        let name = try validName(requireName(arguments, in: context))
                        let create = try option("create", in: arguments, context: context).isTruthy
                        let entry = try directory.entry(named: name, kind: kind, create: create)
                        return try makeHandle(entry, in: context)
                    }
                }
            }

            interface.method("removeEntry", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let directory = try requireDirectory(receiver)
                    let name = try validName(requireName(arguments, in: context))
                    let recursive = try option("recursive", in: arguments, context: context).isTruthy
                    try directory.bucket.contents.withLock {
                        try $0.require(directory.path, kind: .directory)
                        try $0.remove(directory.path + [name], recursive: recursive)
                    }
                    return .undefined
                }
            }

            interface.method("resolve", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let directory = try requireDirectory(receiver)
                    let other = try requireHandle(arguments.first ?? .undefined)
                    guard directory.bucket === other.bucket, other.path.starts(with: directory.path) else {
                        return .null
                    }
                    let path = other.path.dropFirst(directory.path.count)
                    return try context.makeArray(path.map(JSValue.string))
                }
            }

            let dirIterator = context.makeHostAsyncIteratorPrototype(
                "FileSystemDirectoryHandleAsyncIterator"
            )
            dirIterator.method("next", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    guard case .object(let object) = receiver,
                        let iterator = object.hostState as? DirectoryAsyncIterator
                    else {
                        throw JSError.type("Expected a FileSystemDirectoryHandleAsyncIterator")
                    }
                    return try iterator.next(in: context)
                }
            }
            dirIterator.method("return", length: 0) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    guard case .object(let object) = receiver,
                        let iterator = object.hostState as? DirectoryAsyncIterator
                    else {
                        throw JSError.type("Expected a FileSystemDirectoryHandleAsyncIterator")
                    }
                    return try iterator.finish(arguments.first ?? .undefined, in: context)
                }
            }
            let dirIteratorPrototype = dirIterator.prototype
            for (method, mode) in [
                ("entries", DirectoryAsyncIterator.Mode.entries),
                ("keys", .keys),
                ("values", .values),
            ] {
                interface.method(method, length: 0) { [weak context] receiver, _ in
                    guard let context else { return .undefined }
                    let directory = try requireDirectory(receiver)
                    let object = context.makeHostObject(prototype: dirIteratorPrototype)
                    object.hostState = DirectoryAsyncIterator(directory: directory, mode: mode)
                    return .object(object)
                }
            }
        }
        context.installAsyncIterator(on: directory, method: "entries")

        directoryPrototypeSlot[context.globalObject] = .object(directory)
        let file = context.installHostInterface("FileSystemFileHandle", inheriting: handle) {
            interface in
            interface.method("getFile", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let file = try requireFile(receiver)
                    return .object(
                        try ScriptDataTransfer.makeFile(
                            .init(name: file.name, type: "", data: file.snapshot()),
                            in: context
                        )
                    )
                }
            }
            interface.method("createWritable", length: 0) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let file = try requireFile(receiver)
                    let keepExistingData: Bool
                    switch arguments.first ?? .undefined {
                    case .undefined, .null:
                        keepExistingData = false
                    case .object(let options):
                        keepExistingData = try context.property("keepExistingData", of: .object(options))
                            .isTruthy
                    default:
                        throw JSError.type("Expected an options dictionary")
                    }
                    return try makeWritableStream(
                        file: file,
                        keepExistingData: keepExistingData,
                        in: context
                    )
                }
            }
            interface.method("move", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                return try promise(in: context) {
                    let file = try requireFile(receiver)
                    guard let first = arguments.first else {
                        throw JSError.type("move requires a destination name or directory")
                    }
                    let destParentPath: Path
                    let newName: String
                    let isHandleArgument: Bool =
                        if case .object(let obj) = first, obj.hostState is HandleState { true } else { false }
                    let hasDefinedSecondArg: Bool =
                        if arguments.count >= 2, case .undefined = arguments[1] {
                            false
                        } else {
                            arguments.count >= 2
                        }
                    if isHandleArgument || hasDefinedSecondArg {
                        let destinationDirectory = try requireDirectory(first)
                        guard destinationDirectory.bucket === file.bucket else {
                            throw JSHostException(
                                "InvalidModificationError",
                                "Cannot move a file across different origins"
                            )
                        }
                        destParentPath = destinationDirectory.path
                        if hasDefinedSecondArg {
                            newName = try validName(context.string(arguments[1]))
                        } else {
                            newName = try validName(file.name)
                        }
                    } else {
                        newName = try validName(context.string(first))
                        destParentPath = Array(file.path.dropLast())
                    }
                    let sourcePath = file.path
                    let updatedPath = try file.bucket.contents.withLock { contents in
                        try contents.moveFile(from: sourcePath, to: destParentPath, name: newName)
                    }
                    file.path = updatedPath
                    return .undefined
                }
            }
            if !isWindow {
                interface.method("createSyncAccessHandle", length: 0) {
                    [weak context] receiver, _ in
                    guard let context else { return .undefined }
                    return try promise(in: context) {
                        let file = try requireFile(receiver)
                        let prototype = try interfacePrototype(syncAccessPrototypeSlot, in: context)
                        let object = context.makeHostObject(prototype: prototype)
                        object.hostState = try SyncAccessState(file: file)
                        return .object(object)
                    }
                }
            }
        }

        filePrototypeSlot[context.globalObject] = .object(file)
        let writableStreamPrototype = ScriptStreams.writable(in: context)?.prototype
        let writable = context.installHostInterface(
            "FileSystemWritableFileStream",
            inheriting: writableStreamPrototype
        ) { interface in
            interface.method("write", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                guard let chunk = arguments.first else {
                    return try promise(in: context) {
                        _ = try requireWritable(receiver)
                        throw JSError.type("write requires a data argument")
                    }
                }
                return try writeThroughStream(receiver, chunk: chunk, in: context)
            }

            interface.method("seek", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                do {
                    _ = try requireWritable(receiver)
                    guard let position = arguments.first else {
                        throw JSError.type("seek requires a position argument")
                    }
                    let offset = try enforcingUnsignedLongLong(position, in: context)
                    let command = try context.makeObject()
                    command["type"] = .string("seek")
                    command["position"] = .number(Double(offset))
                    return try writeThroughStream(receiver, chunk: .object(command), in: context)
                } catch {
                    let rejected = try context.makePromise()
                    try context.reject(rejected, because: error)
                    return rejected.value
                }
            }

            interface.method("truncate", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                do {
                    _ = try requireWritable(receiver)
                    guard let size = arguments.first else {
                        throw JSError.type("truncate requires a size argument")
                    }
                    let length = try enforcingUnsignedLongLong(size, in: context)
                    let command = try context.makeObject()
                    command["type"] = .string("truncate")
                    command["size"] = .number(Double(length))
                    return try writeThroughStream(receiver, chunk: .object(command), in: context)
                } catch {
                    let rejected = try context.makePromise()
                    try context.reject(rejected, because: error)
                    return rejected.value
                }
            }
        }
        writablePrototypeSlot[context.globalObject] = .object(writable)
        ScriptStreams.registerWritableSubclass(writable, in: context)
        if !isWindow {
            let sync = context.installHostInterface("FileSystemSyncAccessHandle") { interface in
                interface.method("write", length: 1) { [weak context] receiver, arguments in
                    guard let context else { return .undefined }
                    let state = try requireSyncAccess(receiver)
                    guard let buffer = arguments.first else {
                        throw JSError.type("A buffer is required")
                    }
                    try context.validateBufferSource(buffer, operation: "write")
                    let at = try ioOffset(arguments, in: context) ?? state.cursor
                    try state.requireOpen()
                    let bytes = try context.bufferSourceBytes(buffer, operation: "write")
                    try state.write(bytes, at: at)
                    return .number(Double(bytes.count))
                }

                interface.method("read", length: 1) { [weak context] receiver, arguments in
                    guard let context else { return .undefined }
                    let state = try requireSyncAccess(receiver)
                    guard let buffer = arguments.first else {
                        throw JSError.type("A buffer is required")
                    }
                    try context.validateBufferSource(buffer, operation: "read")
                    let at = try ioOffset(arguments, in: context) ?? state.cursor
                    try state.requireOpen()
                    let data = try state.file.snapshot()
                    let start = min(data.count, at)
                    let count = try context.fillBufferSource(buffer, operation: "read") { capacity in
                        Array(data[start...].prefix(capacity))
                    }
                    state.cursor = start + count
                    return .number(Double(count))
                }

                interface.method("truncate", length: 1) { [weak context] receiver, arguments in
                    guard let context else { return .undefined }
                    let state = try requireSyncAccess(receiver)
                    guard let value = arguments.first else {
                        throw JSError.type("A size is required")
                    }
                    let size = try enforcingUnsignedLongLong(value, in: context)
                    try state.requireOpen()
                    try state.truncate(to: size)
                    return .undefined
                }

                interface.method("getSize", length: 0) { receiver, _ in
                    let state = try requireSyncAccess(receiver)
                    try state.requireOpen()
                    return .number(Double(try state.file.snapshot().count))
                }

                interface.method("flush", length: 0) { receiver, _ in
                    let state = try requireSyncAccess(receiver)
                    try state.requireOpen()
                    try state.flush()
                    return .undefined
                }

                interface.method("close", length: 0) { receiver, _ in
                    let state = try requireSyncAccess(receiver)
                    state.close()
                    return .undefined
                }
            }
            syncAccessPrototypeSlot[context.globalObject] = .object(sync)
        }
    }

    static func makeRootHandle(
        key: LocalStorage.Key,
        in context: JSContext
    ) throws -> JSValue {
        try makeHandle(HandleState(bucket: root(for: key), path: [], kind: .directory), in: context)
    }
}
