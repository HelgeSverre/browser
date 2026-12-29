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
    /// The window whose page area shows where the held tab would go.
    private weak var paneHost: BrowserWindow?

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
    private func places(
        around source: BrowserWindow,
        holding id: TabID? = nil,
        origin: TabID? = nil
    ) -> [(window: BrowserWindow, place: TabDrop.Place)] {
        let stacked = NSApp.orderedWindows
        let ranked = (browser?.windows ?? []).map { controller in
            (controller, stacked.firstIndex { $0 === controller.window } ?? stacked.count)
        }
        return ranked.sorted { $0.1 < $1.1 }.compactMap { controller, _ in
            guard let frame = frame(controller) ?? (controller === source ? controller.window?.frame : nil)
            else { return nil }
            let strip = controller.tabStrip
            let pages = controller.pages
            return (
                controller,
                TabDrop.Place(
                    window: frame,
                    strip: strip.convert(strip.bounds, to: nil).offsetBy(dx: frame.minX, dy: frame.minY),
                    tabs: controller.strip,
                    arranged: { strip.layout(of: $0) },
                    page: pages.isHiddenOrHasHiddenAncestor || pages.window == nil
                        ? .null
                        : pages.convert(pages.bounds, to: nil).offsetBy(dx: frame.minX, dy: frame.minY),
                    target: id.flatMap {
                        Self.target(in: controller, holding: $0, from: source, origin: origin)
                    }
                )
            )
        }
    }

    /// The tab a window's page area shows while a tab is held over it, or nil when the window
    /// takes no page from the held tab's window: pages never move between profiles.
    ///
    /// The press that starts a drag selects the pressed tab, so its own window shows the tab that
    /// was selected before, and a tab that was already selected is held over its neighbour: the
    /// tab that closing it would select.
    static func target(
        in window: BrowserWindow,
        holding id: TabID,
        from source: BrowserWindow,
        origin: TabID?
    ) -> TabID? {
        guard window.profile === source.profile else { return nil }
        guard window === source else { return window.strip.selected }
        if let origin, origin != id, window.tabs[origin] != nil { return origin }
        var rest = window.strip
        _ = rest.remove(id)
        return rest.selected
    }

    /// Shows where a tab held at a point of its window would go and returns it. No hold ends the
    /// showing.
    func hover(_ id: TabID, from source: BrowserWindow, hold: TabStripView.Hold?) -> TabDrop.Destination {
        guard let hold else {
            endShowing()
            candidates = []
            return .strip
        }
        let places = places(around: source, holding: id, origin: hold.origin)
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
            var arrived =
                TabDrop.arrival(of: id, in: places[index].place.tabs, from: source.strip)
                ?? places[index].place.tabs
            slot.move.apply(to: &arrived)
            show(arrived, in: places[index].window)
            showPreview(of: id, from: source, at: pointer, hold: hold)
        case .newWindow:
            show(nil, in: nil)
            showPreview(of: id, from: source, at: pointer, hold: hold)
        case .pane(let index, let target):
            show(nil, in: nil)
            show(target, over: places[index].place.target, in: places[index].window)
            showPreview(of: id, from: source, at: pointer, hold: hold)
        }
        if case .pane = destination {} else { show(nil, over: nil, in: nil) }
        return destination
    }

    private func endShowing() {
        show(nil, in: nil)
        show(nil, over: nil, in: nil)
        preview.hide()
    }

    /// Makes one window's page area show the tab a held tab would join and the part it would
    /// take, and no other.
    private func show(_ target: TabDrop.PaneTarget?, over tab: TabID?, in window: BrowserWindow?) {
        if paneHost !== window {
            paneHost?.pages.dropPreview = nil
            paneHost?.paneDropTarget = nil
        }
        paneHost = window
        window?.paneDropTarget = tab
        window?.pages.dropPreview = target.map { PageContainer.DropPreview(frame: $0.frame, title: $0.title) }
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
            if let split = source.strip.split(containing: id) {
                Self.move(split, from: source, to: candidates[index], at: place, joining: group)
            } else {
                browser.move(tab, to: candidates[index], at: place, joining: group)
            }
        case .newWindow(let frame):
            guard let split = source.strip.split(containing: id), let first = source.tabs[split.first],
                source.tabs.count > 2
            else {
                browser.moveToNewWindow(tab, frame: fitted(frame))
                return
            }
            // The first page opens the window and the second follows it there.
            guard let window = browser.moveToNewWindow(first, frame: fitted(frame)) else { return }
            Self.move(split, from: source, to: window, at: 0, joining: nil)
        case .pane(let index, let target):
            guard candidates.indices.contains(index) else { return }
            Self.drop(tab, from: source, as: target.drop, in: candidates[index])
        }
    }

    /// Moves both tabs of a split to another window's strip, where they are the same split again:
    /// the same pages on the same sides, with their share and the focus where it was. A page that
    /// is already in that window stays there. Pages never move between profiles.
    @discardableResult
    static func move(
        _ split: TabSplit,
        from source: BrowserWindow,
        to window: BrowserWindow,
        at index: Int,
        joining group: GroupID?
    ) -> Bool {
        guard window !== source, window.profile === source.profile else { return false }
        let members = split.members.compactMap { source.tabs[$0] ?? window.tabs[$0] }
        guard members.count == 2 else { return false }
        for (offset, tab) in members.enumerated() {
            if tab.host === source {
                window.adopt(source.detach(tab), at: index + offset, select: false, joining: group)
            }
        }
        window.update { strip in
            strip.split(split.first, with: split.second, axis: split.axis)
            strip.move(split.first, to: index, joining: group)
            strip.setSplitFraction(split.fraction, containing: split.first)
            strip.select(split.active)
        }
        window.window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Puts a tab in a pane of a window's page area, checking again that the tabs, the windows and
    /// the profile still allow it. A drop that cannot be made whole is declined: nothing moves.
    ///
    /// A page replaced by a tab from another window goes to that window, where the tab was.
    @discardableResult
    static func drop(
        _ tab: BrowserTab,
        from source: BrowserWindow,
        as drop: PaneDrop,
        in window: BrowserWindow
    ) -> Bool {
        let id = tab.id
        guard source.tabs[id] === tab, window.profile === source.profile, !source.strip.isPinned(id),
            source.strip.split(containing: id) == nil
        else { return false }
        if window === source { return window.drop(id, as: drop) }
        switch drop {
        case .split(let target, _, _):
            guard window.tabs[target] != nil, !window.strip.isPinned(target),
                window.strip.split(containing: target) == nil
            else { return false }
            window.adopt(source.detach(tab), at: window.strip.tabs.count, select: false)
            window.drop(id, as: drop)
        case .replace(let member):
            guard let split = window.strip.split(containing: member), let partner = split.partner(of: member),
                let displaced = window.tabs[member],
                let from = source.strip.tabs.firstIndex(where: { $0.id == id })
            else { return false }
            let group = source.strip.tabs[from].group
            // The displaced page arrives before the tab leaves, so neither window is ever empty.
            source.adopt(window.detach(displaced), at: from, select: false, joining: group)
            window.adopt(source.detach(tab), at: window.strip.tabs.count, select: false)
            window.update { strip in
                strip.split(partner, with: id, axis: split.axis, leading: member == split.first)
                strip.setSplitFraction(split.fraction, containing: id)
                strip.select(id)
            }
        }
        window.window?.makeKeyAndOrderFront(nil)
        return true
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
