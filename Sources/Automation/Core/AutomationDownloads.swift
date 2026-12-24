import Foundation
import Networking

/// What happens to a response that no tab can show.
public enum AutomationDownloadBehavior: Sendable, Equatable {
    /// Save it where the user's settings say.
    case standard
    case deny
    /// - Parameter namedByID: Name the file after the download's ID instead of the server's suggestion.
    case allow(folder: String, namedByID: Bool)

    /// A file can arrive whole before it is cancelled, so a denied download gets a folder that no
    /// file fits in.
    package func folder(standard: URL) -> URL {
        switch self {
        case .standard: standard
        case .deny: URL(fileURLWithPath: "/dev/null", isDirectory: true)
        case .allow(let path, _): URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    package func createFolder() throws {
        guard case .allow(let path, _) = self else { return }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw AutomationError.invalidParams(error.localizedDescription)
        }
    }

    /// The state to show for a download that began under this behavior.
    package func applied(to state: Download.State, of id: UUID) -> Download.State {
        switch (self, state) {
        case (.deny, .failed):
            return .cancelled
        case (.allow(_, namedByID: true), .saved(let file)):
            let named = file.deletingLastPathComponent()
                .appending(component: id.uuidString, directoryHint: .notDirectory)
            do {
                try FileManager.default.moveItem(at: file, to: named)
                return .saved(named)
            } catch {
                return .failed(error.localizedDescription)
            }
        default:
            return state
        }
    }
}

/// The behavior of each browser context, and under `nil` the one of all others.
package struct AutomationDownloadBehaviors: Sendable {
    private var chosen: [String?: AutomationDownloadBehavior] = [:]

    package init() {}

    package subscript(context: String) -> AutomationDownloadBehavior {
        chosen[context] ?? chosen[nil] ?? .standard
    }

    /// Without a `behavior` the choice of an earlier call ends.
    package mutating func set(_ behavior: AutomationDownloadBehavior?, for context: String?) throws {
        try behavior?.createFolder()
        chosen[context] = behavior
    }
}

/// Ends the download behaviors that a client chose when it disconnects.
actor AutomationDownloadClients {
    private let backend: any AutomationBackend
    private var owners: [String?: UUID] = [:]

    init(_ backend: any AutomationBackend) { self.backend = backend }

    func set(_ behavior: AutomationDownloadBehavior?, for contexts: [String?], by client: UUID) async throws {
        for context in contexts {
            let previous = owners[context]
            owners[context] = client
            do {
                try await backend.setDownloadBehavior(behavior, userContextId: context)
            } catch {
                if owners[context] == client { owners[context] = previous }
                throw error
            }
            // The command of a client that disconnects can finish after `release`.
            if behavior == nil || Task.isCancelled, owners[context] == client { owners[context] = nil }
            if behavior != nil, owners[context] == nil {
                try await backend.setDownloadBehavior(nil, userContextId: context)
            }
        }
    }

    /// `client` disconnected or ended its session.
    func release(_ client: UUID) async {
        let contexts = owners.filter { $0.value == client }.map(\.key)
        for context in contexts { owners[context] = nil }
        // Another client can choose for a context while this waits.
        for context in contexts where owners[context] == nil {
            try? await backend.setDownloadBehavior(nil, userContextId: context)
        }
    }
}

public struct AutomationDownload: Sendable, Equatable {
    public enum State: String, Sendable {
        case inProgress
        case completed
        case canceled
    }

    public let id: String
    public private(set) var received: Int64
    /// Absent until the server tells the size.
    public private(set) var total: Int64?
    public private(set) var state: State
    /// Where a completed file is.
    public private(set) var path: String?

    public init(
        id: String,
        received: Int64 = 0,
        total: Int64? = nil,
        state: State = .inProgress,
        path: String? = nil
    ) {
        self.id = id
        self.received = received
        self.total = total
        self.state = state
        self.path = path
    }

    package mutating func update(_ new: Download.State) {
        switch new {
        case .receiving(let bytes, let size):
            (received, total) = (bytes, size)
        case .saved(let file):
            // The updates before the last one can be missing.
            let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            received = size.map(Int64.init) ?? received
            total = received
            (state, path) = (.completed, file.path)
        case .cancelled, .failed:
            state = .canceled
        }
    }
}

/// The downloads of a browser without windows. They outlive the tabs that began them.
actor HeadlessDownloads {
    private let standardFolder: URL
    private let eventBus: AutomationEventBus
    private var behaviors = AutomationDownloadBehaviors()
    private var known: Set<UUID> = []
    private var active: [UUID: (download: Download, updates: Task<Void, Never>)] = [:]

    init(folder: URL, eventBus: AutomationEventBus) {
        standardFolder = folder
        self.eventBus = eventBus
    }

    func folder(in context: String) -> URL { behaviors[context].folder(standard: standardFolder) }

    func setBehavior(_ new: AutomationDownloadBehavior?, for context: String?) throws {
        try behaviors.set(new, for: context)
    }

    func add(
        _ download: Download,
        from targetId: String,
        in context: String,
        frameId: String? = nil,
        navigationId: String? = nil
    ) {
        let id = UUID()
        let behavior = behaviors[context]
        known.insert(id)
        eventBus.emit(
            .downloadStarted(
                targetId: targetId,
                frameId: frameId ?? targetId,
                navigationId: navigationId,
                id: id.uuidString,
                url: download.url?.absoluteString ?? "",
                filename: download.filename
            )
        )
        let updates = Task {
            var progress = AutomationDownload(id: id.uuidString, total: download.total)
            var nextUpdate = ContinuousClock.now
            for await state in download.updates {
                progress.update(behavior.applied(to: state, of: id))
                if progress.state == .inProgress {
                    guard ContinuousClock.now >= nextUpdate else { continue }
                    nextUpdate = .now + .milliseconds(100)
                } else {
                    active[id] = nil
                }
                eventBus.emit(.downloadChanged(progress))
            }
        }
        active[id] = (download, updates)
        if behavior == .deny { download.cancel() }
    }

    func cancel(_ id: String) throws {
        guard let id = UUID(uuidString: id), known.contains(id) else {
            throw AutomationError.invalidParams("No download found for the given GUID")
        }
        active[id]?.download.cancel()
    }

    /// Cancel what is still arriving and wait until its partial files are gone.
    func close() async {
        let pending = active.values
        for item in pending { item.download.cancel() }
        for item in pending { await item.updates.value }
    }
}
