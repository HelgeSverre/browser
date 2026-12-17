import AppKit
import Interface
import Networking

/// One session list for all windows. An accepted transfer outlives its initiating tab.
@MainActor
final class DownloadList {
    struct Entry: Identifiable {
        let id = UUID()
        let filename: String
        var state = Download.State.receiving(bytes: 0, total: nil)
    }

    private(set) var entries: [Entry] = []
    private var active: [UUID: Download] = [:]
    private var observers: [UUID: Task<Void, Never>] = [:]
    private var terminationReply: (() -> Void)?
    private let panels = NSHashTable<DownloadsPanel>.weakObjects()

    func connect(_ panel: DownloadsPanel) {
        panels.add(panel)
        panel.update()
    }

    var hasActiveDownloads: Bool { !active.isEmpty }

    /// A terminal update arrives only after the writer has published or removed its staging file.
    func prepareForTermination(reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        guard hasActiveDownloads else { return .terminateNow }
        guard terminationReply == nil else { return .terminateLater }
        terminationReply = reply
        for download in active.values { download.cancel() }
        return .terminateLater
    }

    func add(_ download: Download) {
        let entry = Entry(filename: download.filename)
        entries.insert(entry, at: 0)
        active[entry.id] = download
        if terminationReply != nil { download.cancel() }
        notify()
        observers[entry.id] = Task { [weak self] in
            var nextUpdate = ContinuousClock.now
            for await state in download.updates {
                guard let self, let index = entries.firstIndex(where: { $0.id == entry.id }) else {
                    download.cancel()
                    return
                }
                entries[index].state = state
                if case .receiving = state {
                    // Avoid rebuilding every visible list for every network chunk.
                    guard ContinuousClock.now >= nextUpdate else { continue }
                    nextUpdate = .now + .milliseconds(100)
                    for panel in panels.allObjects where panel.panel.isShown { panel.update() }
                } else {
                    active[entry.id] = nil
                    observers[entry.id] = nil
                    notify()
                    if active.isEmpty, let reply = terminationReply {
                        terminationReply = nil
                        reply()
                    }
                }
            }
        }
    }

    func cancel(_ id: UUID) { active[id]?.cancel() }

    func waitForCompletion(of id: UUID) async {
        await observers[id]?.value
    }

    private func notify() {
        for panel in panels.allObjects { panel.update() }
    }
}
