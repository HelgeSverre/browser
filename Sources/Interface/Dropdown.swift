import AppKit

public struct DropdownState: Hashable, Sendable {
    /// Whether the list of options is showing.
    public var isOpen: Bool
    public var interaction: InteractionOverride

    public init(isOpen: Bool = false, interaction: InteractionOverride = []) {
        self.isOpen = isOpen
        self.interaction = interaction
    }
}

public struct DropdownAppearance: Hashable, Sendable {
    public let fill, ink, outline: RGBA
    public let glow: RGBA?
}

public enum DropdownStyle {
    public static let height = Height.toolButton
    public static let minWidth: CGFloat = 180
    public static let padding = Space.x10
    public static let gap = Space.x12
    public static let radius = Radius.control
    public static let chevron: CGFloat = 12
    public static let text = TextStyle.body

    public static func resolve(_ state: DropdownState, _ theme: Theme) -> DropdownAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return DropdownAppearance(
                fill: palette.field,
                ink: palette.disabled,
                outline: palette.border,
                glow: nil
            )
        }
        // An open dropdown is drawn as a focused field.
        let ringed = state.isOpen || interaction.contains(.focused)
        return DropdownAppearance(
            fill: palette.field,
            ink: palette.text,
            outline: ringed
                ? palette.accent
                : interaction.isDisjoint(with: [.hovered, .pressed]) ? palette.border : palette.text3,
            glow: ringed ? palette.glow : nil
        )
    }
}

/// A button that shows the chosen option and opens a list of all of them.
public final class Dropdown: KitControl {
    public var options: [String] {
        didSet { update() }
    }

    public var selectedIndex: Int {
        didSet { update() }
    }

    /// The name of the setting, read by assistive technology.
    public var label: String

    /// Called after the user chooses another option.
    public var onChange: ((Int) -> Void)?

    /// Shows the open look without the list, for a gallery or a test.
    public var showsOpen: Bool? {
        didSet { needsDisplay = true }
    }

    /// The panel of options, once it has been opened.
    public private(set) var popover: PopoverPanel?

    private let title = Label(style: DropdownStyle.text)
    private let chevron = IconView(.chevronDown, side: DropdownStyle.chevron)

    public init(_ options: [String], label: String, selectedIndex: Int = 0) {
        self.options = options
        self.label = label
        self.selectedIndex = selectedIndex
        super.init(frame: .zero)
        title.takesPointer = false
        title.setAccessibilityElement(false)
        addSubview(title)
        addSubview(chevron)
        update()
    }

    public var isOpen: Bool { popover?.isShown ?? false }

    public var state: DropdownState {
        DropdownState(isOpen: showsOpen ?? isOpen, interaction: interaction)
    }

    public var selectedOption: String? {
        options.indices.contains(selectedIndex) ? options[selectedIndex] : nil
    }

    private func update() {
        title.text = selectedOption ?? ""
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        let style = DropdownStyle.self
        let widest = options.map { text in
            ceil(NSAttributedString(string: text, attributes: [.font: style.text.font]).size().width)
        }.max()
        let width = 2 * style.padding + (widest ?? 0) + style.gap + style.chevron
        return NSSize(width: max(style.minWidth, width), height: style.height)
    }

    public override func layout() {
        super.layout()
        let style = DropdownStyle.self
        chevron.frame = NSRect(
            x: bounds.width - style.padding - style.chevron,
            y: ((bounds.height - style.chevron) / 2).rounded(),
            width: style.chevron,
            height: style.chevron
        )
        title.place(
            textX: style.padding,
            width: chevron.frame.minX - style.gap - style.padding,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { apply(DropdownStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: DropdownAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = DropdownStyle.radius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.outline.cgColor
        title.ink = appearance.ink
        chevron.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: DropdownStyle.radius)
    }

    // MARK: The list

    private func makeList() -> ListPanel {
        let list = ListPanel(
            options.indices.map { index in
                .row(
                    ListRow(
                        id: index,
                        title: options[index],
                        check: index == selectedIndex ? .on : .off,
                        identifier: automationIdentifier(suffix: "option.\(index)")
                    )
                )
            },
            label: label
        )
        list.automationIdentifier = automationIdentifier(suffix: "list")
        list.handlesKeys = true
        list.highlightedID = options.indices.contains(selectedIndex) ? AnyHashable(selectedIndex) : nil
        list.onActivate = { [weak self] id in
            guard let self, let index = id.base as? Int else { return }
            self.close()
            self.choose(index)
        }
        return list
    }

    /// Opens the list of options under the button, as wide as the button.
    public func open() {
        guard isEnabled, !isOpen, window != nil else { return }
        let list = makeList()
        let panel = PopoverPanel(content: list, mode: .interactive)
        panel.automationIdentifier = automationIdentifier(suffix: "panel")
        panel.initialFirstResponder = list
        panel.onDismiss = { [weak self] in self?.needsDisplay = true }
        popover = panel
        panel.show(relativeTo: self, width: max(bounds.width, list.fittingSize.width))
        needsDisplay = true
    }

    public func close() { popover?.dismiss() }

    /// Selects an option as the user would, telling the owner.
    public func choose(_ index: Int) {
        guard options.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        onChange?(index)
        if let action { NSApplication.shared.sendAction(action, to: target, from: self) }
    }

    public override func performPress() {
        guard isEnabled else { return }
        onPress?()
        if isOpen {
            close()
        } else if let popover, popover.wasClosed(by: NSApp.currentEvent) {
            // The press that ends here has already closed the list by taking key status from it.
        } else {
            open()
        }
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .popUpButton }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { selectedOption }

    public override func accessibilityPerformShowMenu() -> Bool {
        guard isEnabled else { return false }
        open()
        return isOpen
    }
}
