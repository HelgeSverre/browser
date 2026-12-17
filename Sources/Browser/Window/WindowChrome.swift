import AppKit
import Interface

@MainActor
enum WindowChrome {
    static let minimumSize = NSSize(width: 480, height: 600)
    static let spaceAfterButtons: CGFloat = 8
    /// The toolbar hides with the menu bar, so nothing covers the content of a full-screen window.
    static let fullScreenOptions: NSApplication.PresentationOptions = [
        .fullScreen, .autoHideMenuBar, .autoHideToolbar,
    ]

    static func makeWindow(size: NSSize) -> ChromeWindow {
        NSWindow.allowsAutomaticWindowTabbing = false
        let window = ChromeWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let toolbar = NSToolbar(identifier: "chrome")
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        // The system would move the window for a press on a tab as well. Every move goes
        // through `performDrag` from empty space instead.
        window.isMovable = false
        window.minSize = minimumSize
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        return window
    }

    enum DoubleClickAction: Equatable {
        case zoom, miniaturize, none

        /// The action for the system's "double-click a window's title bar" setting.
        init(preference: String?) {
            switch preference {
            case "Minimize": self = .miniaturize
            case "None": self = .none
            default: self = .zoom
            }
        }
    }

    /// A press on empty strip or toolbar space: a double-click follows the system setting, and
    /// anything else may become a window drag.
    static func mouseDownOnEmptySpace(_ event: NSEvent, in window: NSWindow) {
        guard event.clickCount == 2 else {
            window.performDrag(with: event)
            return
        }
        let preference = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        switch DoubleClickAction(preference: preference) {
        case .zoom: window.zoom(nil)
        case .miniaturize: window.miniaturize(nil)
        case .none: break
        }
    }
}
