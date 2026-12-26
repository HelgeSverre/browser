import AppKit
import Workspace

/// Reordering tabs: drops from the strip, and single steps for the menu commands and for
/// assistive technology.
extension BrowserWindow {
    func configureTabReordering() {
        tabStrip.onMove = { [weak self] move in self?.update { move.apply(to: &$0) } }
        tabStrip.onStep = { [weak self] id, offset in self?.moveTab(id, by: offset) ?? false }
        tabStrip.canDropFiles = { [weak self] id in
            guard let self, let tab = self.tabs[id], let folder = tab.folder else { return false }
            return tab.makeFileMutationBackend(for: folder.place) != nil
        }
        tabStrip.onFileDrop = { [weak self] id, urls, isCopy in
            guard let self, let tab = self.tabs[id], let folder = tab.folder,
                let fileView = self.fileView(for: tab)
            else { return }
            let controller =
                fileView.mutationController
                ?? tab.makeFileMutationBackend(for: folder.place).map {
                    FileMutationController(backend: $0, place: folder.place)
                }
            guard let controller else { return }
            let currentURL = self.shown?.folder?.url ?? folder.url
            Task { @MainActor in
                _ = await controller.transferURLs(
                    urls,
                    to: folder.url,
                    copy: isCopy,
                    currentFolderURL: currentURL
                )
            }
        }
    }

    func canMoveTab(_ id: TabID, by offset: Int) -> Bool {
        guard let index = strip.tabs.firstIndex(where: { $0.id == id }) else { return false }
        return strip.tabs.indices.contains(index + offset)
            && strip.tabs[index + offset].isPinned == strip.tabs[index].isPinned
    }

    /// Steps a tab past its neighbour, into that neighbour's group if it has one. Returns whether
    /// there was a neighbour to step past on the tab's side of the end of the pinned run.
    @discardableResult
    func moveTab(_ id: TabID, by offset: Int) -> Bool {
        guard canMoveTab(id, by: offset), let index = strip.tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }
        update { $0.move(id, to: index + offset, joining: $0.tabs[index + offset].group) }
        return true
    }
}
