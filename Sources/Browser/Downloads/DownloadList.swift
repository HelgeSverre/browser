import AppKit
import Automation
import Interface
import Networking
import Profile
import Workspace

/// Handle for a managed upload, remote folder download, or cross-disk/down-and-up copy
/// tracked in `DownloadList` alongside HTTP downloads.
@MainActor
final class ManagedFileTransfer {
    let id: UUID
    let kind: TransferKind
    let title: String
    let destinationLabel: String
    let url: URL?
    let tab: TabID
    let totalBytes: Int64?
    let itemsTotal: Int
    let updates: AsyncStream<FileTransferState>
    private let cancelHandler: @MainActor () -> Void
    private let retryHandler: (@MainActor () -> ManagedFileTransfer)?

    init(
        id: UUID = UUID(),
        kind: TransferKind,
        title: String,
        destinationLabel: String,
        url: URL? = nil,
        tab: TabID,
        totalBytes: Int64? = nil,
        itemsTotal: Int = 1,
        updates: AsyncStream<FileTransferState>,
        cancel: @escaping @MainActor () -> Void,
        retry: (@MainActor () -> ManagedFileTransfer)? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.destinationLabel = destinationLabel
        self.url = url
        self.tab = tab
        self.totalBytes = totalBytes
        self.itemsTotal = itemsTotal
        self.updates = updates
        self.cancelHandler = cancel
        self.retryHandler = retry
    }

    var canRetry: Bool { retryHandler != nil }

    func cancel() {
        cancelHandler()
    }

    func makeRetry() -> ManagedFileTransfer? {
        retryHandler?()
    }
}

/// One session list for all windows. An accepted transfer outlives its initiating tab.
@MainActor
final class DownloadList {
    struct Entry: Identifiable {
        let id: UUID
        let kind: TransferKind
        let filename: String
        let destinationLabel: String?
        let url: URL?
        let tab: TabID
        /// What a remote control client calls the frame and the navigation that led to the file.
        let frameID: String?
        let navigationID: String?
        private(set) var progress: AutomationDownload
        var state = Download.State.receiving(bytes: 0, total: nil) { didSet { progress.update(state) } }
        var transferState: FileTransferState?
        var canRetry: Bool
        var isManagedTransfer: Bool { transferState != nil }

        init(_ download: Download, from tab: TabID, frameID: String?, navigationID: String?) {
            id = UUID()
            kind = .download
            filename = download.filename
            destinationLabel = nil
            url = download.url
            self.tab = tab
            self.frameID = frameID
            self.navigationID = navigationID
            progress = AutomationDownload(id: id.uuidString, total: download.total)
            transferState = nil
            canRetry = false
        }

        @MainActor
        init(_ transfer: ManagedFileTransfer) {
            id = transfer.id
            kind = transfer.kind
            filename = transfer.title
            destinationLabel = transfer.destinationLabel
            url = transfer.url
            tab = transfer.tab
            frameID = nil
            navigationID = nil
            progress = AutomationDownload(id: id.uuidString, total: transfer.totalBytes)
            transferState = .waiting(detail: "Waiting for \(transfer.destinationLabel)")
            canRetry = transfer.canRetry
        }
    }

    enum Change {
        case added(Entry)
        case updated(Entry)
    }

    /// What remote control clients chose instead of the folder in Settings.
    var behaviors = AutomationDownloadBehaviors()
    private var behavior: AutomationDownloadBehavior { behaviors["default"] }

    private(set) var entries: [Entry] = []
    private var active: [UUID: Download] = [:]
    private var activeTransfers: [UUID: ManagedFileTransfer] = [:]
    private var retryableTransfers: [UUID: ManagedFileTransfer] = [:]
    private var observers: [UUID: Task<Void, Never>] = [:]
    private let panels = NSHashTable<DownloadsPanel>.weakObjects()
    private var listeners: [(Change) -> Void] = []

    func connect(_ panel: DownloadsPanel) {
        panels.add(panel)
        panel.update()
    }

    func listen(_ listener: @escaping (Change) -> Void) { listeners.append(listener) }

    var hasActiveDownloads: Bool { !active.isEmpty || !activeTransfers.isEmpty }

    func folder(for profile: UserProfile) -> URL {
        behavior.folder(standard: profile.settings.value.downloadDirectory)
    }

    func add(
        _ download: Download,
        from tab: TabID,
        frameID: String? = nil,
        navigationID: String? = nil
    ) {
        let behavior = behavior
        let entry = Entry(download, from: tab, frameID: frameID, navigationID: navigationID)
        entries.insert(entry, at: 0)
        active[entry.id] = download
        notify()
        tell(.added(entry))
        if behavior == .deny { download.cancel() }
        observers[entry.id] = Task { [weak self] in
            var nextUpdate = ContinuousClock.now
            for await state in download.updates {
                guard let self, let index = entries.firstIndex(where: { $0.id == entry.id }) else {
                    download.cancel()
                    return
                }
                entries[index].state = behavior.applied(to: state, of: entry.id)
                if case .receiving = state {
                    // Avoid rebuilding every visible list for every network chunk.
                    guard ContinuousClock.now >= nextUpdate else { continue }
                    nextUpdate = .now + .milliseconds(100)
                    for panel in panels.allObjects where panel.panel.isShown { panel.update() }
                    tell(.updated(entries[index]))
                } else {
                    active[entry.id] = nil
                    observers[entry.id] = nil
                    notify()
                    tell(.updated(entries[index]))
                }
            }
        }
    }

    /// Adds an upload, remote folder download, or cross-disk copy transfer to the shared list.
    @discardableResult
    func add(_ transfer: ManagedFileTransfer) -> UUID {
        let entry = Entry(transfer)
        entries.insert(entry, at: 0)
        observe(transfer, entryID: entry.id)
        notify()
        return entry.id
    }

    private func observe(_ transfer: ManagedFileTransfer, entryID: UUID) {
        activeTransfers[entryID] = transfer
        retryableTransfers[entryID] = transfer
        observers[entryID]?.cancel()
        observers[entryID] = Task { [weak self] in
            var nextUpdate = ContinuousClock.now
            for await state in transfer.updates {
                guard let self, let index = entries.firstIndex(where: { $0.id == entryID }) else {
                    transfer.cancel()
                    return
                }
                entries[index].transferState = state
                entries[index].canRetry = transfer.canRetry
                if !state.isFinished {
                    guard ContinuousClock.now >= nextUpdate else { continue }
                    nextUpdate = .now + .milliseconds(80)
                    for panel in panels.allObjects where panel.panel.isShown { panel.update() }
                } else {
                    activeTransfers[entryID] = nil
                    observers[entryID] = nil
                    if case .completed = state {
                        retryableTransfers[entryID] = nil
                    }
                    notify()
                }
            }
            guard let self else { return }
            if activeTransfers[entryID] != nil {
                activeTransfers[entryID] = nil
                observers[entryID] = nil
                notify()
            }
        }
    }

    func cancel(_ id: UUID) {
        if let download = active[id] {
            download.cancel()
        } else if let transfer = activeTransfers[id] {
            transfer.cancel()
        }
    }

    /// Retries a failed or cancelled managed transfer in place, preserving its row position.
    @discardableResult
    func retry(_ id: UUID) -> Bool {
        guard activeTransfers[id] == nil,
            let previous = retryableTransfers[id],
            let replacement = previous.makeRetry(),
            let index = entries.firstIndex(where: { $0.id == id })
        else { return false }
        entries[index].transferState = .waiting(detail: "Waiting for \(replacement.destinationLabel)")
        observe(replacement, entryID: id)
        notify()
        return true
    }

    func waitForCompletion(of id: UUID) async {
        await observers[id]?.value
    }

    private func tell(_ change: Change) {
        for listener in listeners { listener(change) }
    }

    private func notify() {
        for panel in panels.allObjects { panel.update() }
    }
}
