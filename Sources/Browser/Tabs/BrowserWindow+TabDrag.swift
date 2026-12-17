import AppKit
import Workspace

/// Reordering tabs: drops from the strip, and single steps for the menu commands and for
/// assistive technology.
extension BrowserWindow {
    func configureTabReordering() {
        tabStrip.onMove = { [weak self] move in self?.update { move.apply(to: &$0) } }
        tabStrip.onStep = { [weak self] id, offset in self?.moveTab(id, by: offset) ?? false }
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
