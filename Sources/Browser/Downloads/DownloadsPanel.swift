import AppKit
import Interface
import Networking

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
