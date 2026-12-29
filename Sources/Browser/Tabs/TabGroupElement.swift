import AppKit
import Interface
import Workspace

/// A tab group as assistive technology and automation meet it: one element that holds the group's
/// shown tabs. Its press collapses or expands the group, as a press on the chip does, and its
/// show-menu action opens the chip's menu. The chip and the line are not elements of their own.
///
/// It covers the group's part of the strip and draws nothing; the pointer passes through it.
final class TabGroupElement: NSView {
    let id: GroupID
    private weak var strip: TabStripView?
    var name = ""
    var isCollapsed = false
    var count = 0
    /// The group's shown tabs: an item each, or one element for both tabs of a split.
    var tabs: [NSView] = []

    init(_ id: GroupID, in strip: TabStripView) {
        self.id = id
        self.strip = strip
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityRoleDescription() -> String? { "tab group" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityLabel() -> String? { name }
    override func accessibilityParent() -> Any? { strip }
    override func accessibilityChildren() -> [Any]? { tabs }
    override func isAccessibilityExpanded() -> Bool { !isCollapsed }
    override func setAccessibilityExpanded(_ expanded: Bool) {
        if isCollapsed == expanded { _ = accessibilityPerformPress() }
    }

    private var tabCount: String { "\(count) \(count == 1 ? "tab" : "tabs")" }

    private var stateDescription: String { "\(isCollapsed ? "collapsed" : "expanded"), \(tabCount)" }

    override func accessibilityValue() -> Any? { stateDescription }

    override func accessibilityHelp() -> String? {
        "\(isCollapsed ? "Shows" : "Hides") \(tabCount) in this group."
    }

    override func accessibilityPerformPress() -> Bool {
        guard let strip else { return false }
        let wasCollapsed = isCollapsed
        strip.onToggleGroup(id)
        if wasCollapsed != isCollapsed { announceForAccessibility("\(name), \(stateDescription)") }
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let strip else { return false }
        strip.onGroupMenu(id, nil)
        return true
    }
}

/// Clips tabs and chips that slide out of the strip.
final class TabArea: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
}
