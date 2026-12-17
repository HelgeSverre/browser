import AppKit
import Interface
import Profile
import Workspace

/// Drops on the bar and the side panel: a bookmark moved by dragging it, and a tab dragged from
/// the strip, which leaves a link to its page.
extension BookmarkController {
    func configureDrops(in window: BrowserWindow) {
        bar.onDrop = { [weak self] id, target in self?.drop(id, at: target) }
        panel.onDrop = { [weak self] id, target in self?.drop(id, at: target) }
        window.tabStrip.outsideDrop = TabStripView.OutsideDrop(
            hover: { [weak self] tab, point in self?.indicateDrop(ofTab: tab, at: point) != nil },
            drop: { [weak self] tab, point in self?.dropTab(tab, at: point) }
        )
    }

    /// Move a bookmark, with everything a folder holds, to where it was dropped. A folder that
    /// takes it opens in the panel, so the row stays in view.
    func drop(_ id: BookmarkID, at target: BookmarkDrop.Target) {
        if case .folder(let folder) = target.mark { panel.expand(folder) }
        try? store.update { try $0.move(id, to: target.folder, at: target.index) }
    }

    /// The link a dragged tab leaves. The pages the shell draws itself have no bookmark, as with
    /// "Bookmark This Page".
    private func link(forTab id: TabID) -> Bookmark? {
        guard let page = window?.tabs[id]?.committedWebPage else { return nil }
        return Bookmark(title: page.title, url: page.url, added: now())
    }

    /// Shows where a tab held at a point of the window would leave its link, in whichever of the
    /// bar and the panel is on screen. Nil, and nothing shown, where neither takes it.
    @discardableResult
    func indicateDrop(ofTab id: TabID, at point: NSPoint?) -> BookmarkDrop.Target? {
        func isShown(_ view: NSView) -> Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }
        let held = window?.tabs[id]?.committedWebPage == nil ? nil : point
        let inBar = bar.indicateDrop(at: isShown(bar) ? held.map { bar.convert($0, from: nil) } : nil)
        let inPanel = panel.indicateDrop(
            at: isShown(panel) ? held.map { panel.convert($0, from: nil) } : nil
        )
        return inBar ?? inPanel
    }

    /// Add one link to the tab's page where the tab was dropped. The tab stays in the strip.
    private func dropTab(_ id: TabID, at point: NSPoint) {
        let target = indicateDrop(ofTab: id, at: point)
        indicateDrop(ofTab: id, at: nil)
        guard let target, let link = link(forTab: id) else { return }
        if case .folder(let folder) = target.mark { panel.expand(folder) }
        try? store.update { try $0.add(link, to: target.folder, at: target.index) }
    }
}
