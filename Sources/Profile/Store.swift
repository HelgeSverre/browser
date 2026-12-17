import Foundation

/// Upgrades the JSON of a stored value by one version. A store with N migrations is at version N + 1; the
/// first migration upgrades version 1.
public typealias Migration = @Sendable (Data) throws -> Data

/// Why a store is not saving normally. The browser shows one notice for it.
public enum StoreFailure: Sendable, Equatable {
    /// The file could not be read. It was set aside, and the backup or the default loaded.
    case corrupt
    /// A newer build wrote the file. The store is read-only and the file is never written.
    case newerVersion
    /// The last write failed. Memory keeps the change, and the next change or flush writes again.
    case write
    /// Exclusive access to the file or profile is unavailable. The store is read-only.
    case locked
}

/// Keeps an observer registered. The handler stops when this is cancelled or released.
@MainActor public final class Observation {
    private(set) var isCancelled = false

    init() {}

    public func cancel() {
        isCancelled = true
    }
}

/// One value of the profile, kept in memory and, for a profile on disk, saved to its own file.
///
/// Changes are written through the profile's ``WriteScheduler``: each change replaces the pending write, so
/// a burst of changes makes one write. A read-only store keeps changes in memory and never writes them.
@MainActor public final class Store<Value: Codable & Sendable & Equatable> {
    public private(set) var value: Value

    private let file: (files: ProfileFiles, name: String)?
    private let version: Int
    private let scheduler: any WriteScheduler
    private let loadFailure: StoreFailure?
    private var encodingFailed = false
    private var pending: (any Cancellable)?
    /// The generation of the newest value handed to the files; `nil` until the first change.
    private var latest: UInt64?
    private var observers: [Observer] = []

    private struct Observer {
        weak var observation: Observation?
        let handler: @MainActor (Value, Value) -> Void
    }

    init(
        value: Value,
        file: (files: ProfileFiles, name: String)?,
        version: Int,
        scheduler: any WriteScheduler,
        loadFailure: StoreFailure?
    ) {
        self.value = value
        self.file = file
        self.version = version
        self.scheduler = scheduler
        self.loadFailure = loadFailure
    }

    /// The most important current problem: read-only states first, then a failed write, then a corrupt file
    /// found at launch.
    public var failure: StoreFailure? {
        if loadFailure == .locked || loadFailure == .newerVersion {
            return loadFailure
        }
        if encodingFailed || file.map({ $0.files.writeFailed($0.name) }) == true {
            return .write
        }
        return loadFailure
    }

    private var isReadOnly: Bool {
        loadFailure == .locked || loadFailure == .newerVersion
    }

    /// Applies `change` to a copy of the value. When it returns and the value differs, the store keeps it,
    /// schedules a write and notifies observers. When it throws, nothing changes.
    public func update(_ change: (inout Value) throws -> Void) rethrows {
        var next = value
        try change(&next)
        guard next != value else { return }
        let old = value
        value = next
        scheduleWrite()
        notify(old: old, new: next)
    }

    /// Calls `handler` with the old and new value after every change, until the returned observation is
    /// cancelled or released.
    public func observe(_ handler: @escaping @MainActor (_ old: Value, _ new: Value) -> Void) -> Observation {
        let observation = Observation()
        observers.append(Observer(observation: observation, handler: handler))
        return observation
    }

    /// Writes unsaved changes now, on the calling thread, through the same path as scheduled writes. A
    /// scheduled write that is already running when this is called is older and is dropped.
    public func flush() {
        pending?.cancel()
        pending = nil
        guard let file, let latest, !file.files.hasWritten(file.name, through: latest),
            let data = encode()
        else { return }
        let generation = file.files.nextGeneration(for: file.name)
        self.latest = generation
        file.files.write(data, to: file.name, generation: generation)
    }

    private func scheduleWrite() {
        guard let file, !isReadOnly else { return }
        pending?.cancel()
        pending = nil
        guard let data = encode() else { return }
        let (files, name) = file
        let generation = files.nextGeneration(for: name)
        latest = generation
        pending = scheduler.schedule {
            files.write(data, to: name, generation: generation)
        }
    }

    private func encode() -> Data? {
        let data = try? ProfileFiles.encode(value, version: version)
        encodingFailed = data == nil
        return data
    }

    private func notify(old: Value, new: Value) {
        observers.removeAll { $0.observation?.isCancelled ?? true }
        for observer in observers where observer.observation?.isCancelled == false {
            observer.handler(old, new)
        }
    }
}

/// Lets a profile flush stores of any value type.
@MainActor protocol FlushableStore: AnyObject {
    func flush()
}

extension Store: FlushableStore {}
