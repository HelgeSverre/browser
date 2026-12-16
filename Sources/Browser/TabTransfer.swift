import AppKit
import Interface
import Workspace

/// Takes a tab dragged out of its strip to another window's strip or to a window of its own.
///
/// The strip that was pressed follows the pointer in its own loop and asks here about every place
/// beyond itself. While the tab is held there, the strip it would land in makes room for it and a
/// picture of the tab follows the pointer. The release moves the tab with `detach` and `adopt`, so
/// its page, history and loading go with it.
@MainActor
final class TabTransfer {
    private weak var browser: Browser?
    /// Where a window is on the screen, or nil for one a tab cannot be dragged to: a window that
    /// is hidden, miniaturized or on another space. Tests supply their own.
    var frame: (BrowserWindow) -> CGRect? = { controller in
        guard let window = controller.window, window.isVisible, !window.isMiniaturized,
            window.isOnActiveSpace
        else { return nil }
        return window.frame
    }
    /// The usable area of each screen, the main one first. Tests supply their own.
    var screens: () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }
    let preview = TabDragPreview()
    /// The windows the last answer counted, front to back.
    private var candidates: [BrowserWindow] = []
    /// The window whose strip makes room for the held tab.
    private weak var host: BrowserWindow?

    init(browser: Browser) {
        self.browser = browser
    }

    /// Lets tabs be dragged out of a window's strip.
    func connect(_ window: BrowserWindow) {
        window.tabStrip.transfer = TabStripView.Transfer(
            hover: { [weak self, weak window] id, hold in
                guard let self, let window else { return .strip }
                return hover(id, from: window, hold: hold)
            },
            drop: { [weak self, weak window] id, destination in
                guard let self, let window else { return }
                drop(id, from: window, at: destination)
            }
        )
    }

    /// The browser's windows that are on the screen, front to back, as places for a tab.
    /// The window the tab is dragged from always counts.
    private func places(around source: BrowserWindow) -> [(window: BrowserWindow, place: TabDrop.Place)] {
        let stacked = NSApp.orderedWindows
        let ranked = (browser?.windows ?? []).map { controller in
            (controller, stacked.firstIndex { $0 === controller.window } ?? stacked.count)
        }
        return ranked.sorted { $0.1 < $1.1 }.compactMap { controller, _ in
            guard let frame = frame(controller) ?? (controller === source ? controller.window?.frame : nil)
            else { return nil }
            let strip = controller.tabStrip
            return (
                controller,
                TabDrop.Place(
                    window: frame,
                    strip: strip.convert(strip.bounds, to: nil).offsetBy(dx: frame.minX, dy: frame.minY),
                    tabs: controller.strip,
                    arranged: { strip.layout(of: $0) }
                )
            )
        }
    }

    /// Shows where a tab held at a point of its window would go and returns it. No hold ends the
    /// showing.
    func hover(_ id: TabID, from source: BrowserWindow, hold: TabStripView.Hold?) -> TabDrop.Destination {
        guard let hold else {
            endShowing()
            candidates = []
            return .strip
        }
        let places = places(around: source)
        guard let home = places.firstIndex(where: { $0.window === source }) else { return .strip }
        let origin = places[home].place.window.origin
        let pointer = CGPoint(x: origin.x + hold.point.x, y: origin.y + hold.point.y)
        let destination = TabDrop.destination(
            of: .tab(id),
            at: pointer,
            grab: hold.grab,
            width: hold.width,
            from: home,
            among: places.map(\.place),
            isTakenOutside: hold.isTakenOutside
        )
        candidates = places.map(\.window)
        switch destination {
        case .strip, .outside: endShowing()
        case .window(let index, let slot):
            var arrived = TabDrop.arrival(of: id, in: places[index].place.tabs) ?? places[index].place.tabs
            slot.move.apply(to: &arrived)
            show(arrived, in: places[index].window)
            showPreview(of: id, from: source, at: pointer, hold: hold)
        case .newWindow:
            show(nil, in: nil)
            showPreview(of: id, from: source, at: pointer, hold: hold)
        }
        return destination
    }

    private func endShowing() {
        show(nil, in: nil)
        preview.hide()
    }

    /// Makes one window's strip show the room a held tab would take, and no other.
    private func show(_ guest: TabStrip?, in window: BrowserWindow?) {
        if host !== window { host?.tabStrip.guest = nil }
        host = window
        window?.tabStrip.guest = guest
    }

    private func showPreview(
        of id: TabID,
        from source: BrowserWindow,
        at pointer: CGPoint,
        hold: TabStripView.Hold
    ) {
        guard let item = source.tabStrip.item(for: id) else { return }
        preview.show(
            item,
            frame: CGRect(
                x: pointer.x - hold.grab,
                y: pointer.y - TabStripLayout.tabHeight / 2,
                width: hold.width,
                height: TabStripLayout.tabHeight
            ),
            over: source.window
        )
    }

    /// Moves a tab to where `hover` last answered it would go.
    func drop(_ id: TabID, from source: BrowserWindow, at destination: TabDrop.Destination) {
        endShowing()
        guard let browser, let tab = source.tabs[id] else { return }
        switch destination {
        case .strip, .outside: break
        case .window(let index, let slot):
            guard candidates.indices.contains(index), case .tab(_, let place, let group) = slot.move
            else { return }
            browser.move(tab, to: candidates[index], at: place, joining: group)
        case .newWindow(let frame):
            browser.moveToNewWindow(tab, frame: fitted(frame))
        }
    }

    /// A new window's frame moved onto a screen, as a restored window's is.
    func fitted(_ frame: CGRect) -> CGRect {
        WindowSession.placement(
            of: [frame.minX, frame.minY, frame.width, frame.height].map(Double.init),
            on: screens(),
            minimum: WindowChrome.minimumSize
        ) ?? frame
    }
}

/// The picture of a tab held outside every strip, in a small window that follows the pointer.
///
/// It is decoration: it takes neither the pointer nor the keyboard, and assistive technology does
/// not meet it. The command "Move Tab to New Window" is what moves a tab without a pointer.
@MainActor
final class TabDragPreview {
    /// The item drawn. It mirrors the dragged tab's item.
    let item = TabItem("")
    private let root = ThemeRoot()
    private let panel: Panel
    private weak var parent: NSWindow?
    private(set) var isShown = false
    /// Where the picture was last put, in screen coordinates.
    private(set) var frame = CGRect.zero
    var window: NSWindow { panel }

    init() {
        panel = Panel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let content = Decoration()
        panel.contentView = content
        root.autoresizingMask = [.width, .height]
        item.autoresizingMask = [.width, .height]
        item.isSelected = true
        content.addSubview(root)
        root.addSubview(item)
    }

    /// Draws `source` at `frame`, a rectangle of the screen, above the window it is dragged from.
    func show(_ source: TabItem, frame: CGRect, over parent: NSWindow?) {
        item.title = source.title
        item.leading = source.leading
        item.isLoading = source.isLoading
        item.progress = source.progress
        item.isAudible = source.isAudible
        item.isMuted = source.isMuted
        item.isPinned = source.isPinned
        self.frame = frame
        panel.setFrame(frame, display: false)
        root.frame = NSRect(origin: .zero, size: frame.size)
        item.frame = root.bounds
        guard !isShown else { return }
        isShown = true
        // A child window has no ancestor in the window it is shown over, so it copies the theme.
        panel.appearance = source.effectiveAppearance
        root.adopt(source.interfaceTheme)
        self.parent = parent
        parent?.addChildWindow(panel, ordered: .above)
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        parent?.removeChildWindow(panel)
        parent = nil
        panel.orderOut(nil)
    }

    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityChildren() -> [Any]? { [] }
    }

    /// Holds the picture and keeps it from assistive technology.
    private final class Decoration: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
        override func accessibilityChildren() -> [Any]? { [] }
    }
}
