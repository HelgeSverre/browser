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
    private let panels = NSHashTable<DownloadsPanel>.weakObjects()

    func connect(_ panel: DownloadsPanel) {
        panels.add(panel)
        panel.update()
    }

    var hasActiveDownloads: Bool { !active.isEmpty }

    func add(_ download: Download) {
        let entry = Entry(filename: download.filename)
        entries.insert(entry, at: 0)
        active[entry.id] = download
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

@MainActor
final class DownloadsPanel {
    private let downloads: DownloadList
    private let button: IconButton
    private let list = ListPanel(label: "Downloads", highlight: .hover)
    let panel: PopoverPanel

    init(downloads: DownloadList, button: IconButton) {
        self.downloads = downloads
        self.button = button
        panel = PopoverPanel(content: list, mode: .interactive)
        panel.automationIdentifier = "downloads-panel"
        panel.initialFirstResponder = list
        panel.onDismiss = { [weak self] in self?.update() }
        list.automationIdentifier = "downloads-list"
        list.handlesKeys = true
        list.onActivate = { [weak self] id in
            guard let self, let id = id.base as? UUID,
                let entry = downloads.entries.first(where: { $0.id == id })
            else { return }
            switch entry.state {
            case .receiving: downloads.cancel(entry.id)
            case .saved(let url):
                panel.dismiss()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            case .failed, .cancelled: break
            }
        }
        downloads.connect(self)
    }

    func toggle() {
        if panel.isShown {
            panel.dismiss()
        } else if !panel.wasClosed(by: NSApp.currentEvent) {
            show()
        }
    }

    func update() {
        button.isOn = downloads.hasActiveDownloads || panel.isShown
        if panel.isShown { show() }
    }

    private func show() {
        if downloads.entries.isEmpty {
            list.items = [
                .row(
                    ListRow(
                        id: "empty",
                        title: "No downloads",
                        isEnabled: false,
                        identifier: "downloads-empty"
                    )
                )
            ]
        } else {
            list.items = downloads.entries.map { .row(row(for: $0)) }
        }
        panel.show(relativeTo: button, alignment: .end, width: 400)
        button.isOn = true
    }

    private func row(for entry: DownloadList.Entry) -> ListRow {
        let identifier = "download-\(entry.id.uuidString)"
        var row = ListRow(
            id: entry.id,
            title: entry.filename,
            leading: .icon(.download),
            identifier: identifier
        )
        switch entry.state {
        case .receiving(let bytes, let total):
            let received = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            let size = total.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            row.trailing = (size.map { "\(received) of \($0)" } ?? received) + " · Cancel"
        case .saved(let url):
            row.title = url.lastPathComponent
            row.leading = .icon(.check)
            row.trailing = "Show in Finder"
        case .cancelled:
            row.trailing = "Cancelled"
            row.isEnabled = false
        case .failed(let message):
            row.detail = message
            row.trailing = "Failed"
            row.isEnabled = false
        }
        return row
    }
}

extension BrowserWindow {
    static let downloadCommands = [
        MenuCommand(
            menu: .window,
            title: "Downloads",
            action: #selector(showDownloads(_:)),
            key: "l",
            modifiers: [.command, .option]
        )
    ]

    @objc func showDownloads(_ sender: Any?) {
        downloadsPanel.toggle()
    }
}
