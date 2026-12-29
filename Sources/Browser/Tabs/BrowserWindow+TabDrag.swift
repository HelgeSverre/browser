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

    /// Where a tab ends when it steps past its neighbour, as `TabStrip.move(_:to:joining:)` takes
    /// it: the index among the tabs it does not take along, and the neighbour's group. A tab of a
    /// split steps with the other one, and a split is stepped past as a whole. Nil when there is
    /// no neighbour on the tab's side of the end of the pinned run.
    private func step(of id: TabID, by offset: Int) -> (index: Int, group: GroupID?)? {
        let unit = strip.unit(of: id)
        guard let first = unit.first, let from = strip.tabs.firstIndex(where: { $0.id == first }) else {
            return nil
        }
        let others = strip.tabs.filter { !unit.contains($0.id) }
        let neighbour = offset < 0 ? from - 1 : from
        guard others.indices.contains(neighbour), others[neighbour].isPinned == strip.tabs[from].isPinned
        else { return nil }
        let width = strip.unit(of: others[neighbour].id).count
        return (offset < 0 ? from - width : from + width, others[neighbour].group)
    }

    func canMoveTab(_ id: TabID, by offset: Int) -> Bool { step(of: id, by: offset) != nil }

    /// Steps a tab past its neighbour, into that neighbour's group if it has one. Returns whether
    /// there was a neighbour to step past on the tab's side of the end of the pinned run.
    @discardableResult
    func moveTab(_ id: TabID, by offset: Int) -> Bool {
        guard let step = step(of: id, by: offset) else { return false }
        update { $0.move(id, to: step.index, joining: step.group) }
        return true
    }
}
