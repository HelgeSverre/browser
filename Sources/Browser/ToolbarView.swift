import AppKit
import Interface

/// The bar under the strip: navigation, the address field, and the buttons for what is to come.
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
    let developer = CountButton(.terminal, label: "Developer panel", help: "Console", shortcut: "⌥⌘J")
    let more = IconButton(.more, label: "Menu", help: "Menu")

    init() {
        super.init(frame: .zero)
        back.action = #selector(BrowserWindow.goBack(_:))
        forward.action = #selector(BrowserWindow.goForward(_:))
        reload.action = #selector(BrowserWindow.reload(_:))
        back.isEnabled = false
        forward.isEnabled = false
        downloads.action = #selector(BrowserWindow.showDownloads(_:))
        bookmarksPanel.action = #selector(BrowserWindow.toggleBookmarksPanel(_:))
        developer.action = #selector(BrowserWindow.toggleConsole(_:))
        developer.setAccessibilityIdentifier("developer-panel-toggle")
        more.onPress = { [weak self] in self?.showMenu() }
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
        [back, forward, reload, address, downloads, bookmarksPanel, developer, more]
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
        for button in [more, developer, bookmarksPanel, downloads] as [NSView] {
            // The developer button is as wide as its counts; the others are square.
            let size =
                button === developer ? developer.intrinsicContentSize : NSSize(width: side, height: side)
            button.frame = NSRect(
                x: end - size.width,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            end -= size.width + Space.x4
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
