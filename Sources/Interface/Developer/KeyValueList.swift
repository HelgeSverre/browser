import AppKit

/// A name with its value, as in a list of headers. Both are shown exactly as given.
public struct KeyValueItem: Hashable, Sendable {
    public enum Tone: Sendable, CaseIterable {
        case primary, error, warning
    }

    public var key: String
    public var value: String
    public var tone: Tone

    public init(_ key: String, _ value: String, tone: Tone = .primary) {
        self.key = key
        self.value = value
        self.tone = tone
    }
}

/// Items under a heading.
public struct KeyValueGroup: Hashable, Sendable {
    public var title: String
    public var items: [KeyValueItem]

    public init(_ title: String, _ items: [KeyValueItem]) {
        self.title = title
        self.items = items
    }
}

public struct KeyValueListAppearance: Hashable, Sendable {
    public let heading, key, value, error, warning: RGBA

    public func ink(of tone: KeyValueItem.Tone) -> RGBA {
        switch tone {
        case .primary: value
        case .error: error
        case .warning: warning
        }
    }
}

public enum KeyValueListStyle {
    public static let paddingX = Space.x14
    public static let paddingY = Space.x10
    /// Space between two groups, and between two items.
    public static let groupGap = Space.x14
    public static let itemGap = Space.x2
    /// Space under a heading, before the gap to its first item.
    public static let headingBottom = Space.x2
    public static let keyWidth: CGFloat = 132
    public static let gap = Space.x12
    public static let lineHeight = CodeText.lineHeight
    public static let keyText = TextStyle.label
    public static var headingFont: NSFont { NSFont.systemFont(ofSize: 11, weight: .semibold) }
    public static var valueFont: NSFont { NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular) }

    public static func resolve(_ theme: Theme) -> KeyValueListAppearance {
        let palette = theme.palette
        return KeyValueListAppearance(
            heading: palette.text3,
            key: palette.text2,
            value: palette.text,
            error: palette.error,
            warning: palette.warning
        )
    }
}

/// Groups of names with their values, each group under a heading. A long value wraps onto as many
/// lines as it needs. To assistive technology each group is a group of texts, a text being named by
/// its key and holding its value.
public final class KeyValueList: KitView, HeightForWidth {
    public var groups: [KeyValueGroup] {
        didSet { if groups != oldValue { rebuild() } }
    }

    /// The name of the list, read by assistive technology.
    public var label: String

    private var sections: [Section] = []

    public init(_ groups: [KeyValueGroup] = [], label: String) {
        self.groups = groups
        self.label = label
        super.init(frame: .zero)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    private func rebuild() {
        for section in sections { section.removeFromSuperview() }
        sections = groups.indices.map { index in
            let section = Section(groups[index], index: index)
            addSubview(section)
            return section
        }
        (superview as? ScrollPane)?.contentChanged()
        needsLayout = true
        needsDisplay = true
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = KeyValueListStyle.self
        let inner = max(0, width - 2 * style.paddingX)
        let heights = sections.map { $0.height(forWidth: inner) }
        return 2 * style.paddingY + heights.reduce(0, +) + style.groupGap * CGFloat(max(0, heights.count - 1))
    }

    public override func layout() {
        super.layout()
        let style = KeyValueListStyle.self
        let inner = max(0, bounds.width - 2 * style.paddingX)
        var y = style.paddingY
        for section in sections {
            let height = section.height(forWidth: inner)
            section.frame = NSRect(x: style.paddingX, y: y, width: inner, height: height)
            y += height + style.groupGap
        }
    }

    /// Where an item's value is shown in the list's coordinates.
    public func frame(ofValue item: Int, inGroup group: Int) -> NSRect? {
        layoutSubtreeIfNeeded()
        guard sections.indices.contains(group), sections[group].items.indices.contains(item) else {
            return nil
        }
        let view = sections[group].items[item]
        view.layoutSubtreeIfNeeded()
        return convert(view.valueFrame, from: view)
    }

    public override func refresh() {
        let appearance = KeyValueListStyle.resolve(interfaceTheme)
        for section in sections { section.apply(appearance) }
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityChildren() -> [Any]? { sections }

    /// A heading with its items.
    final class Section: NSView {
        let group: KeyValueGroup
        let index: Int
        let items: [Item]
        private let heading = Label(style: .caption)

        init(_ group: KeyValueGroup, index: Int) {
            self.group = group
            self.index = index
            items = group.items.indices.map { Item(group.items[$0], index: $0) }
            super.init(frame: .zero)
            heading.fontOverride = KeyValueListStyle.headingFont
            heading.text = group.title
            heading.takesPointer = false
            heading.setAccessibilityElement(false)
            addSubview(heading)
            for item in items { addSubview(item) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        private var headingHeight: CGFloat {
            KeyValueListStyle.lineHeight + KeyValueListStyle.headingBottom
        }

        func height(forWidth width: CGFloat) -> CGFloat {
            items.reduce(headingHeight) { $0 + KeyValueListStyle.itemGap + $1.height(forWidth: width) }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = KeyValueListStyle.self
            let size = heading.fittingSize
            heading.frame = NSRect(
                x: -Label.inset,
                y: ((style.lineHeight - size.height) / 2).rounded(.down),
                width: min(size.width, bounds.width + 2 * Label.inset),
                height: size.height
            )
            var y = headingHeight
            for item in items {
                let height = item.height(forWidth: bounds.width)
                item.frame = NSRect(x: 0, y: y + style.itemGap, width: bounds.width, height: height)
                y += style.itemGap + height
            }
        }

        func apply(_ appearance: KeyValueListAppearance) {
            heading.ink = appearance.heading
            for item in items { item.apply(appearance) }
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .group }
        override func accessibilityLabel() -> String? { group.title }
        override func accessibilityChildren() -> [Any]? { items }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "\(index)") ?? ""
        }
    }

    /// One name with its value.
    final class Item: NSView {
        let item: KeyValueItem
        let index: Int
        private let key = Label(style: KeyValueListStyle.keyText)
        private let value = RunsLabel()

        init(_ item: KeyValueItem, index: Int) {
            self.item = item
            self.index = index
            super.init(frame: .zero)
            key.text = item.key
            key.takesPointer = false
            key.setAccessibilityElement(false)
            addSubview(key)
            addSubview(value)
            // The value is measured before it is first drawn, so it holds its text from the start.
            write(ink: .clear)
        }

        private func write(ink: RGBA) {
            value.attributedStringValue = NSAttributedString(
                string: item.value,
                attributes: CodeText.attributes(ink: ink, font: KeyValueListStyle.valueFont)
            )
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        private func valueWidth(in width: CGFloat) -> CGFloat {
            max(0, width - KeyValueListStyle.keyWidth - KeyValueListStyle.gap)
        }

        func height(forWidth width: CGFloat) -> CGFloat {
            value.height(forTextWidth: valueWidth(in: width))
        }

        var valueFrame: NSRect { value.frame.insetBy(dx: Label.inset, dy: 0) }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = KeyValueListStyle.self
            let size = key.fittingSize
            key.frame = NSRect(
                x: -Label.inset,
                y: ((style.lineHeight - size.height) / 2).rounded(.down),
                width: min(size.width, style.keyWidth + 2 * Label.inset),
                height: size.height
            )
            let width = valueWidth(in: bounds.width)
            value.frame = NSRect(
                x: style.keyWidth + style.gap - Label.inset,
                y: 0,
                width: width + 2 * Label.inset,
                height: bounds.height
            )
        }

        func apply(_ appearance: KeyValueListAppearance) {
            key.ink = appearance.key
            write(ink: appearance.ink(of: item.tone))
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityLabel() -> String? { item.key }
        override func accessibilityValue() -> Any? { item.value }
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            (superview as? Section)?.accessibilityIdentifier().nonEmpty.map { "\($0).\(index)" } ?? ""
        }
    }
}

extension String {
    /// The string, or nil when it is empty.
    var nonEmpty: String? { isEmpty ? nil : self }
}
