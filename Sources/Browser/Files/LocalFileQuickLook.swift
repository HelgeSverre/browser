import AppKit
import QuickLookUI

/// Bridges macOS `QLPreviewPanel` for local files shown in `FileBrowserView`.
@MainActor
final class LocalFileQuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private(set) var items: [URL] = []

    var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    func update(urls: [URL]) {
        items = urls
        if isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    func toggle(urls: [URL]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            return
        }
        guard !urls.isEmpty else { return }
        items = urls
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        if isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)!
    {
        let url: URL? = MainActor.assumeIsolated {
            guard items.indices.contains(index) else { return nil }
            return items[index]
        }
        return url as NSURL?
    }
}
