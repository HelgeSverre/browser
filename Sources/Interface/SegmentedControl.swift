import AppKit

public struct SegmentState: Hashable, Sendable {
    public var isSelected: Bool
    public var interaction: InteractionOverride

    public init(isSelected: Bool = false, interaction: InteractionOverride = []) {
        self.isSelected = isSelected
        self.interaction = interaction
    }
}

public struct SegmentAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// A one-point ring inside the edge of the segment.
    public let outline: RGBA?
}

public struct SegmentTrackAppearance: Hashable, Sendable {
    public let fill, outline: RGBA
    public let glow: RGBA?
}

public enum SegmentedControlStyle {
    public static let segmentHeight = Height.segment
    public static let padding = Space.x12
    public static let inset = Space.x2
    public static let gap = Space.x2
    public static let radius = Radius.control
    public static let segmentRadius = Radius.item
    public static let text = TextStyle.body
    public static let selectedText = TextStyle.bodyStrong
    public static let height = segmentHeight + 2 * inset

    public static func resolve(_ state: SegmentState, _ theme: Theme) -> SegmentAppearance {
        let palette = theme.palette
        let disabled = state.interaction.contains(.disabled)
        if state.isSelected {
            return SegmentAppearance(
                fill: palette.surface,
                ink: disabled ? palette.disabled : palette.text,
                outline: palette.border
            )
        }
        return SegmentAppearance(fill: .clear, ink: disabled ? palette.disabled : palette.text2, outline: nil)
    }

    public static func track(_ interaction: InteractionOverride, _ theme: Theme) -> SegmentTrackAppearance {
        let palette = theme.palette
        let focused = interaction.contains(.focused) && !interaction.contains(.disabled)
        return SegmentTrackAppearance(
            fill: palette.field,
            outline: focused ? palette.accent : palette.border,
            glow: focused ? palette.glow : nil
        )
    }
}

/// A row of choices of which one is selected.
public final class SegmentedControl: KitControl {
    public var titles: [String] {
        didSet { rebuild() }
    }

    public var selectedIndex: Int {
        didSet {
            markSelection()
            needsDisplay = true
        }
    }

    /// The name of the setting, read by assistive technology.
    public var label: String

    /// Called after the user selects another segment.
    public var onChange: ((Int) -> Void)?

    private var segments: [Segment] = []

    public init(_ titles: [String], label: String, selectedIndex: Int = 0) {
        self.titles = titles
        self.label = label
        self.selectedIndex = selectedIndex
        super.init(frame: .zero)
        rebuild()
    }

    public func state(of index: Int) -> SegmentState {
        SegmentState(isSelected: index == selectedIndex, interaction: interaction)
    }

    private func rebuild() {
        for segment in segments { segment.removeFromSuperview() }
        segments = titles.indices.map { index in
            let segment = Segment(titles[index], index: index)
            segment.onPress = { [weak self] in self?.select(index) }
            addSubview(segment)
            return segment
        }
        markSelection()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    /// Assistive technology reads each segment's selection before the control is drawn.
    private func markSelection() {
        for (index, segment) in segments.enumerated() { segment.isSelected = index == selectedIndex }
    }

    /// Selects a segment as the user would, telling the owner.
    public func select(_ index: Int) {
        guard isEnabled, titles.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        onChange?(index)
        if let action { NSApplication.shared.sendAction(action, to: target, from: self) }
    }

    public override var intrinsicContentSize: NSSize {
        let style = SegmentedControlStyle.self
        let widths = segments.reduce(0) { $0 + $1.width }
        let gaps = CGFloat(max(0, segments.count - 1)) * style.gap
        return NSSize(width: widths + gaps + 2 * style.inset, height: style.height)
    }

    public override func layout() {
        super.layout()
        let style = SegmentedControlStyle.self
        var x = style.inset
        for segment in segments {
            segment.frame = NSRect(
                x: x,
                y: ((bounds.height - style.segmentHeight) / 2).rounded(),
                width: segment.width,
                height: style.segmentHeight
            )
            x += segment.width + style.gap
        }
    }

    public override func refresh() {
        let theme = interfaceTheme
        apply(SegmentedControlStyle.track(interaction, theme))
        for (index, segment) in segments.enumerated() {
            segment.isSelected = index == selectedIndex
            segment.apply(SegmentedControlStyle.resolve(state(of: index), theme))
        }
    }

    public func apply(_ appearance: SegmentTrackAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = SegmentedControlStyle.radius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.outline.cgColor
        setGlow(appearance.glow, cornerRadius: SegmentedControlStyle.radius)
    }

    // MARK: Pointer and keys

    public override func mouseUp(with event: NSEvent) {
        guard liveInteraction.contains(.pressed) else { return }
        liveInteraction.remove(.pressed)
        let point = convert(event.locationInWindow, from: nil)
        if let index = segments.firstIndex(where: { $0.frame.contains(point) }) { select(index) }
    }

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: select(selectedIndex - 1)
        case 124: select(selectedIndex + 1)
        default: super.keyDown(with: event)
        }
    }

    // A press on the control as a whole has no meaning; each segment is pressed on its own.
    public override func performPress() {}

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? {
        titles.indices.contains(selectedIndex) ? titles[selectedIndex] : nil
    }
    public override func accessibilityPerformPress() -> Bool { false }
    public override func accessibilityChildren() -> [Any]? { segments }

    public override func accessibilitySelectedChildren() -> [Any]? {
        segments.indices.contains(selectedIndex) ? [segments[selectedIndex]] : []
    }

    /// One choice. The control handles the pointer; assistive technology presses the segment itself.
    private final class Segment: NSView {
        let title: String
        let index: Int
        var isSelected = false
        var onPress: (() -> Void)?
        private let label = Label(style: SegmentedControlStyle.text)

        /// The segment is as wide as its title in the selected weight, so selecting it moves nothing.
        let width: CGFloat

        init(_ title: String, index: Int) {
            self.title = title
            self.index = index
            let strong = NSAttributedString(
                string: title,
                attributes: [.font: SegmentedControlStyle.selectedText.font]
            )
            width = ceil(strong.size().width) + 2 * SegmentedControlStyle.padding
            super.init(frame: .zero)
            wantsLayer = true
            label.text = title
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            let padding = SegmentedControlStyle.padding
            label.place(
                textX: padding,
                width: bounds.width - 2 * padding,
                parentHeight: bounds.height,
                centered: true
            )
        }

        func apply(_ appearance: SegmentAppearance) {
            layer?.backgroundColor = appearance.fill.cgColor
            layer?.cornerRadius = SegmentedControlStyle.segmentRadius
            layer?.borderWidth = appearance.outline == nil ? 0 : 1
            layer?.borderColor = appearance.outline?.cgColor
            label.style = isSelected ? SegmentedControlStyle.selectedText : SegmentedControlStyle.text
            label.ink = appearance.ink
            needsLayout = true
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
        override func accessibilityLabel() -> String? { title }
        override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
        override func isAccessibilitySelected() -> Bool { isSelected }
        /// A segment can be chosen while its control can.
        override func isAccessibilityEnabled() -> Bool { (superview as? NSControl)?.isEnabled ?? true }
        /// The title is the segment's label, not a child of its own.
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "\(index)") ?? ""
        }

        override func accessibilityPerformPress() -> Bool {
            guard isAccessibilityEnabled() else { return false }
            onPress?()
            return true
        }
    }
}
