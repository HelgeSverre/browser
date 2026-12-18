import AppKit
import Interface
import Profile

/// One item of the bar: a kit item button, described to assistive technology as a link with its
/// address or as a folder that opens a menu.
@MainActor
final class BookmarkBarItem: NSView {
    enum Kind: Equatable {
        case link(URL)
        case folder
    }

    let kind: Kind
    let button: ItemButton
    var onPress: () -> Void = {}
    /// Opens the bookmark's context menu without a pointer.
    var onShowMenu: (() -> Void)?

    /// Whether the folder's list is showing. The button then keeps its hovered look.
    var isOpen: Bool {
        get { button.isOpen }
        set { button.isOpen = newValue }
    }

    init(title: String, leading: Leading, kind: Kind) {
        self.kind = kind
        button = ItemButton(title, leading: leading)
        super.init(frame: .zero)
        button.onPress = { [weak self] in self?.onPress() }
        if case .link(let url) = kind { button.help = "\(title)\n\(url.absoluteString)" }
        addSubview(button)
    }

    convenience init(_ bookmark: Bookmark, image: NSImage? = nil) {
        self.init(
            title: BookmarkLook.title(of: bookmark),
            leading: BookmarkLook.leading(of: bookmark, image: image),
            kind: bookmark.url.map(Kind.link) ?? .folder
        )
    }

    required init?(coder: NSCoder) { nil }

    var title: String { button.title }

    var fittingWidth: CGFloat {
        min(button.intrinsicContentSize.width, BookmarksBarLayout.maximumItemWidth)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        button.frame = bounds
    }

    // The item speaks for its button, so the button is not listed a second time.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { kind == .folder ? .menuButton : .button }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityHelp() -> String? {
        kind == .folder ? "Shows the bookmarks in this folder" : nil
    }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { self }
    override func isAccessibilityExpanded() -> Bool { isOpen }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(isAccessibilityExpanded) { return kind == .folder }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityValue() -> Any? {
        if case .link(let url) = kind { url.absoluteString } else { nil }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard kind == .folder else { return showContextMenu() }
        if !isOpen { onPress() }
        return isOpen
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard kind == .folder, onShowMenu != nil else { return nil }
        return [
            NSAccessibilityCustomAction(name: "Manage Folder") { [weak self] in
                self?.showContextMenu() ?? false
            }
        ]
    }

    private func showContextMenu() -> Bool {
        guard let onShowMenu else { return false }
        onShowMenu()
        return true
    }
}
