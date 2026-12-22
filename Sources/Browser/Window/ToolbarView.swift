import AppKit
import Interface

/// Navigation, the address field and browser commands below the tab strip.
/// Presses on its empty space reach the chrome view, which drags the window.
@MainActor
final class ToolbarView: NSView {
    let back = IconButton(.back, label: "Back", help: "Back", shortcut: "⌘[")
    let forward = IconButton(.forward, label: "Forward", help: "Forward", shortcut: "⌘]")
    let reload = IconButton(.reload, label: "Reload", help: "Reload", shortcut: "⌘R")
    let address = AddressField()
    let downloads = IconButton(.download, label: "Downloads", help: "Downloads", shortcut: "⌥⌘L")
    let bookmarksPanel = IconButton(
        .sidebar,
        label: "Bookmarks Panel",
        help: "Bookmarks Panel",
        shortcut: "⌥⌘B"
    )
    let more = IconButton(.more, label: "Menu", help: "Menu")
    var onLeave: (KeyboardNavigation.FocusDirection) -> Bool = { _ in false }

    init() {
        super.init(frame: .zero)
        back.action = #selector(BrowserWindow.goBack(_:))
        forward.action = #selector(BrowserWindow.goForward(_:))
        reload.action = #selector(BrowserWindow.reload(_:))
        back.isEnabled = false
        forward.isEnabled = false
        downloads.action = #selector(BrowserWindow.showDownloads(_:))
        bookmarksPanel.action = #selector(BrowserWindow.toggleBookmarksPanel(_:))
        more.opensMenu = true
        more.onPress = { [weak self] in self?.showMenu() }
        address.onLeave = { [weak self] direction in
            guard let self else { return false }
            return moveFocus(from: address.keyView, direction: direction)
        }
        for view in ordered { addSubview(view) }
        setAccessibilityIdentifier("toolbar")
        for (button, identifier) in [
            (back, "back"), (forward, "forward"), (reload, "reload"), (downloads, "downloads"),
            (bookmarksPanel, "bookmarks-panel-toggle"), (more, "menu"),
        ] {
            button.setAccessibilityIdentifier(identifier)
        }
    }

    /// The controls as they read from the leading edge.
    private var ordered: [NSView] {
        [back, forward, reload, address, downloads, bookmarksPanel, more]
    }

    /// Kit buttons answer canBecomeKeyView using the current Full Keyboard Access
    /// preference, visibility and enabled state. The address field always participates.
    private func moveFocus(from view: NSView, direction: KeyboardNavigation.FocusDirection) -> Bool {
        var order = ordered.flatMap {
            $0 === address ? address.leadingControls + [address.keyView, address.star] : [$0]
        }
        if direction == .backward { order.reverse() }
        guard let window, let index = order.firstIndex(of: view) else { return false }
        if let next = order[(index + 1)...].first(where: { $0 === address.keyView || $0.canBecomeKeyView }) {
            return window.makeFirstResponder(next)
        }
        if onLeave(direction) { return true }
        return view !== address.keyView && window.makeFirstResponder(address.keyView)
    }

    override func keyDown(with event: NSEvent) {
        if case .focus(let direction) = KeyboardNavigation.command(for: event),
            let button = window?.firstResponder as? KitControl,
            moveFocus(from: button, direction: direction)
        {
            return
        }
        super.keyDown(with: event)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .toolbar }
    override func accessibilityLabel() -> String? { "Toolbar" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { ordered }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        let side = IconButton.Size.toolbar.side
        let y = ((bounds.height - side) / 2).rounded()
        var x = Space.x10
        for button in [back, forward, reload] {
            button.frame = NSRect(x: x, y: y, width: side, height: side)
            x += side + Space.x4
        }
        var end = bounds.width - Space.x10
        for button in [more, bookmarksPanel, downloads] {
            button.frame = NSRect(x: end - side, y: y, width: side, height: side)
            end -= side + Space.x4
        }
        // The field keeps six points of margin beside the buttons' gap.
        let start = x + Space.x6
        address.frame = NSRect(
            x: start,
            y: ((bounds.height - AddressField.height) / 2).rounded(),
            width: max(0, end - Space.x6 - start),
            height: AddressField.height
        )
    }

    private func showMenu() {
        guard let controller = window?.windowController as? BrowserWindow else { return }
        KitMenu.toggle(MenuCommands.actionsMenu(in: controller), named: .window, under: more)
    }
}
