import AppKit
import Profile
import Workspace

extension BrowserWindow {
    /// The window as the session saves it: its strip, each tab's committed address and title, and
    /// its frame.
    ///
    /// A tab that is loading or failed to load shows a passing title, so it keeps the title saved in
    /// `previous`. A full-screen window keeps the frame saved there too.
    func snapshot(after previous: WindowSnapshot?) -> WindowSnapshot {
        let pages = strip.tabs.compactMap { entry -> SavedTab? in
            guard let tab = tabs[entry.id] else { return nil }
            let settled = previous?.pages.first { $0.id == entry.id }?.title ?? ""
            return SavedTab(id: entry.id, url: tab.current, title: tab.load == .idle ? tab.title : settled)
        }
        var frame = previous?.frame
        if let window, (window as? ChromeWindow)?.isFullScreen != true {
            frame = [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height].map(
                Double.init
            )
        }
        return WindowSnapshot(strip: strip, pages: pages, frame: frame)
    }
}
