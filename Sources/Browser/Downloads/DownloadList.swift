import AppKit
import Automation
import Interface
import Networking
import Profile
import Workspace

/// One session list for all windows. An accepted transfer outlives its initiating tab.
@MainActor
final class DownloadList {
    struct Entry: Identifiable {
        let id = UUID()
        let filename: String
        let url: URL?
        let tab: TabID
        /// What a remote control client calls the frame and the navigation that led to the file.
        let frameID: String?
        let navigationID: String?
        private(set) var progress: AutomationDownload
        var state = Download.State.receiving(bytes: 0, total: nil) { didSet { progress.update(state) } }

        init(_ download: Download, from tab: TabID, frameID: String?, navigationID: String?) {
            filename = download.filename
            url = download.url
            self.tab = tab
            self.frameID = frameID
            self.navigationID = navigationID
            progress = AutomationDownload(id: id.uuidString, total: download.total)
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
    private var observers: [UUID: Task<Void, Never>] = [:]
    private let panels = NSHashTable<DownloadsPanel>.weakObjects()
    private var listeners: [(Change) -> Void] = []

    func connect(_ panel: DownloadsPanel) {
        panels.add(panel)
        panel.update()
    }

    func listen(_ listener: @escaping (Change) -> Void) { listeners.append(listener) }

    var hasActiveDownloads: Bool { !active.isEmpty }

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

    func cancel(_ id: UUID) { active[id]?.cancel() }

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
