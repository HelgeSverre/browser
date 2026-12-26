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
            if let transferState = entry.transferState {
                switch transferState {
                case .waiting, .active:
                    downloads.cancel(entry.id)
                case .completed(let destination, _, _):
                    if entry.kind == .download, let destination {
                        panel.dismiss()
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    }
                case .failed, .cancelled:
                    _ = downloads.retry(entry.id)
                }
                return
            }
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
        panel.show(relativeTo: button, alignment: .end, width: 460)
        button.isOn = true
    }

    private func row(for entry: DownloadList.Entry) -> ListRow {
        let identifier = "download-\(entry.id.uuidString)"
        if let transferState = entry.transferState {
            return row(for: entry, transferState: transferState, identifier: identifier)
        }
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
            if let total, total > 0 {
                row.progress = min(1, max(0, Double(bytes) / Double(total)))
            }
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

    private func row(
        for entry: DownloadList.Entry,
        transferState: FileTransferState,
        identifier: String
    ) -> ListRow {
        let defaultIcon: Icon =
            switch entry.kind {
            case .download: .download
            case .upload: .upload
            case .copy: .moveFolder
            }
        let preposition: String =
            switch entry.kind {
            case .download: "from"
            case .upload, .copy: "to"
            }
        var row = ListRow(
            id: entry.id,
            title: entry.filename,
            leading: .icon(defaultIcon),
            identifier: identifier
        )
        switch transferState {
        case .waiting(let detail):
            row.detail = detail ?? entry.destinationLabel.map { "Waiting for \($0)" } ?? "Waiting"
            row.trailing = "Stop"
        case .active(let bytes, let total, let itemsDone, let itemsTotal, let detail):
            let doneText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            let bytesText: String =
                if let total {
                    "\(doneText) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
                } else {
                    doneText
                }
            let destText = detail ?? entry.destinationLabel
            if itemsTotal > 1 {
                row.detail = "\(itemsDone) of \(itemsTotal) · \(bytesText)"
            } else if let destText, !destText.isEmpty {
                row.detail = "\(bytesText) \(preposition) \(destText)"
            } else {
                row.detail = bytesText
            }
            if let total, total > 0 {
                row.progress = min(1, max(0, Double(bytes) / Double(total)))
            }
            row.trailing = "Stop"
        case .completed(_, _, let summary):
            row.leading = .icon(.check)
            row.detail = summary
            row.trailing = entry.kind == .download ? "Show in Finder" : "Done"
            row.isEnabled = entry.kind == .download
        case .cancelled(let summary):
            row.detail = summary
            row.trailing = entry.canRetry ? "Try again" : "Cancelled"
            row.isEnabled = entry.canRetry
        case .failed(let message):
            row.leading = .icon(.warningMark)
            row.detail = message
            row.trailing = entry.canRetry ? "Try again" : "Failed"
            row.isEnabled = entry.canRetry
        }
        return row
    }
}
