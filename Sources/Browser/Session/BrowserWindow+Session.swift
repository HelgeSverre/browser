import AppKit
import Profile
import Workspace

extension BrowserWindow {
    /// The window as the session saves it: its strip, each tab's committed address and title, and
    /// its frame.
    ///
    /// A full-screen window keeps its previous frame.
    func snapshot(after previous: WindowSnapshot?) -> WindowSnapshot {
        let pages = strip.tabs.compactMap { entry -> SavedTab? in
            guard let tab = tabs[entry.id] else { return nil }
            return SavedTab(id: entry.id, url: tab.savedAddress, title: tab.committedTitle)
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
