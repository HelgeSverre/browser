import AppKit
import Interface
import Profile

/// The sections of the settings page. Assistive technology meets it as a radio group, and the keyboard
/// as one stop whose arrow keys show the section before or after the shown one.
@MainActor
final class SettingsNavigation: NSView {
    let selected: InternalPage.SettingsSection
    let items: [NavigationItem]
    /// Called with a section other than the shown one that the user chose.
    var onSelect: (InternalPage.SettingsSection) -> Void = { _ in }

    /// Lays the items out in a row, without the heading, for a page too narrow for a column.
    var isStacked = false {
        didSet {
            heading.isHidden = isStacked
            needsLayout = true
        }
    }

    private let heading = Label("Settings", style: SettingsPageStyle.heading)
    private var hasFocus = false {
        didSet {
            for item in items { item.state.isFocused = hasFocus }
        }
    }

    init(selected: InternalPage.SettingsSection) {
        self.selected = selected
        items = InternalPage.SettingsSection.allCases.map(NavigationItem.init)
        super.init(frame: .zero)
        focusRingType = .none
        setAccessibilityIdentifier("settings-nav")
        // The page is already named for assistive technology; the heading only repeats it.
        heading.setAccessibilityElement(false)
        addSubview(heading)
        for item in items {
            item.state.isSelected = item.section == selected
            item.onPress = { [weak self] in self?.choose(item.section) }
            addSubview(item)
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private func choose(_ section: InternalPage.SettingsSection) {
        if section != selected { onSelect(section) }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        hasFocus = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        hasFocus = false
        return true
    }

    override func keyDown(with event: NSEvent) {
        let step: Int? =
            switch event.specialKey {
            case .upArrow?, .leftArrow?: -1
            case .downArrow?, .rightArrow?: 1
            default: nil
            }
        guard let step else {
            super.keyDown(with: event)
            return
        }
        let sections = InternalPage.SettingsSection.allCases
        if let index = sections.firstIndex(of: selected), sections.indices.contains(index + step) {
            choose(sections[index + step])
        }
    }

    // MARK: Layout

    private var headingHeight: CGFloat { heading.fittingSize.height }

    /// On narrow pages keep the sections in reading order across as many lines as needed.
    func stackedFrames(width: CGFloat) -> [NSRect] {
        let style = NavigationItemStyle.self
        var x: CGFloat = 0
        var y: CGFloat = 0
        return items.map { item in
            let itemWidth = min(item.fittingWidth, width)
            if x > 0 && x + itemWidth > width {
                x = 0
                y += style.height + style.gap
            }
            defer { x += itemWidth + style.gap }
            return NSRect(x: x, y: y, width: itemWidth, height: style.height)
        }
    }

    override var intrinsicContentSize: NSSize {
        let style = NavigationItemStyle.self
        let count = CGFloat(items.count)
        if isStacked {
            let widths = items.reduce(0) { $0 + $1.fittingWidth }
            return NSSize(width: widths + (count - 1) * style.gap, height: style.height)
        }
        return NSSize(
            width: SettingsPageStyle.navigationWidth,
            height: headingHeight + SettingsPageStyle.headingGap + count * style.height + (count - 1)
                * style.gap
        )
    }

    override var fittingSize: NSSize { intrinsicContentSize }

    override func layout() {
        super.layout()
        let style = NavigationItemStyle.self
        if isStacked {
            for (item, frame) in zip(items, stackedFrames(width: bounds.width)) {
                item.frame = frame
            }
            return
        }
        let size = heading.fittingSize
        heading.frame = NSRect(
            x: style.padding - Label.inset,
            y: 0,
            width: min(size.width, bounds.width),
            height: size.height
        )
        var y = size.height + SettingsPageStyle.headingGap
        for item in items {
            item.frame = NSRect(x: 0, y: y, width: bounds.width, height: style.height)
            y += style.height + style.gap
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    override func accessibilityLabel() -> String? { "Settings sections" }
    override func accessibilityValue() -> Any? { selected.title }
    override func accessibilityChildren() -> [Any]? { items }
    override func accessibilitySelectedChildren() -> [Any]? { items.filter(\.state.isSelected) }
}
