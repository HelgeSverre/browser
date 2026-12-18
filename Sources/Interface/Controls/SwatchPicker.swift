import AppKit

public struct SwatchState: Hashable, Sendable {
    public var hue: Hue
    public var colors: SwatchPicker.Colors
    public var isSelected: Bool
    public var interaction: InteractionOverride

    public init(
        hue: Hue,
        colors: SwatchPicker.Colors = .accent,
        isSelected: Bool = false,
        interaction: InteractionOverride = []
    ) {
        self.hue = hue
        self.colors = colors
        self.isSelected = isSelected
        self.interaction = interaction
    }
}

public struct SwatchAppearance: Hashable, Sendable {
    public let fill: RGBA
    /// A ring around the swatch, `SwatchPickerStyle.ringGap` away from it.
    public let ring: RGBA?
}

public enum SwatchPickerStyle {
    public static let side: CGFloat = 20
    public static let gap = Space.x12
    /// The space between a selected swatch and its ring, and the width of the ring.
    public static let ringGap = Space.x2
    public static let ringWidth = Space.x2
    /// Alpha of a disabled picker's swatches.
    public static let disabledAlpha = 0.4

    public static func resolve(_ state: SwatchState, _ theme: Theme) -> SwatchAppearance {
        let color =
            switch state.colors {
            // Blue stands for the design's own accent, which is not the blue of the hue table.
            case .accent: Theme.resolve(scheme: theme.scheme, accent: state.hue).palette.accent
            case .hue: theme.hue(state.hue).solid
            }
        if state.interaction.contains(.disabled) {
            return SwatchAppearance(
                fill: color.withAlpha(disabledAlpha),
                ring: state.isSelected ? color.withAlpha(disabledAlpha) : nil
            )
        }
        let focused = state.isSelected && state.interaction.contains(.focused)
        return SwatchAppearance(
            fill: color,
            ring: state.isSelected ? (focused ? theme.palette.text : color) : nil
        )
    }
}

/// A row of colour swatches of which one is chosen.
public final class SwatchPicker: InteractiveView {
    /// Which colour a hue is shown in.
    public enum Colors: Sendable, CaseIterable {
        /// The accent the hue gives the interface.
        case accent
        /// The hue's own solid colour, as used for groups.
        case hue
    }

    public let hues: [Hue]
    public let colors: Colors

    public var selected: Hue {
        didSet {
            for swatch in swatches { swatch.isSelected = swatch.hue == selected }
            needsDisplay = true
        }
    }

    /// The name of the setting, read by assistive technology.
    public var label: String

    public var isEnabled = true {
        didSet { needsDisplay = true }
    }

    /// When the picker joins the key loop.
    public var keyboardFocus = KeyboardFocus.fullKeyboardAccess

    /// Called after the user chooses another colour.
    public var onChange: ((Hue) -> Void)?

    private var swatches: [Swatch] = []
    private var hasFocus = false {
        didSet { needsDisplay = true }
    }

    public init(label: String, selected: Hue = .blue, hues: [Hue] = Hue.allCases, colors: Colors = .accent) {
        self.label = label
        self.selected = selected
        self.hues = hues
        self.colors = colors
        super.init(frame: .zero)
        swatches = hues.map { hue in
            let swatch = Swatch(hue)
            swatch.onPress = { [weak self] in self?.choose(hue) }
            swatch.isSelected = hue == selected
            addSubview(swatch)
            return swatch
        }
    }

    public func state(of hue: Hue) -> SwatchState {
        var interaction = interaction
        if !isEnabled { interaction.insert(.disabled) }
        if hasFocus { interaction.insert(.focused) }
        return SwatchState(hue: hue, colors: colors, isSelected: hue == selected, interaction: interaction)
    }

    /// Chooses a colour as the user would, telling the owner.
    public func choose(_ hue: Hue) {
        guard isEnabled, hues.contains(hue), hue != selected else { return }
        selected = hue
        onChange?(hue)
    }

    public override var intrinsicContentSize: NSSize {
        let style = SwatchPickerStyle.self
        let count = CGFloat(hues.count)
        return NSSize(width: count * style.side + max(0, count - 1) * style.gap, height: style.side)
    }

    public override func layout() {
        super.layout()
        let style = SwatchPickerStyle.self
        for (index, swatch) in swatches.enumerated() {
            swatch.frame = NSRect(
                x: CGFloat(index) * (style.side + style.gap),
                y: ((bounds.height - style.side) / 2).rounded(),
                width: style.side,
                height: style.side
            )
        }
    }

    public override func refresh() {
        let theme = interfaceTheme
        for swatch in swatches {
            swatch.isSelected = swatch.hue == selected
            swatch.apply(SwatchPickerStyle.resolve(state(of: swatch.hue), theme))
        }
    }

    // MARK: Pointer and keys

    public override func pressed(at point: NSPoint) {
        // The space between two swatches belongs to the nearer one.
        let reach = SwatchPickerStyle.gap / 2
        if let swatch = swatches.first(where: { $0.frame.insetBy(dx: -reach, dy: -reach).contains(point) }) {
            choose(swatch.hue)
        }
    }

    public override var acceptsFirstResponder: Bool {
        isEnabled && keyboardFocus.isAvailable
    }

    public override func becomeFirstResponder() -> Bool {
        hasFocus = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        hasFocus = false
        return true
    }

    public override func keyDown(with event: NSEvent) {
        guard let index = hues.firstIndex(of: selected), [123, 124].contains(event.keyCode) else {
            super.keyDown(with: event)
            return
        }
        let next = index + (event.keyCode == 124 ? 1 : -1)
        if hues.indices.contains(next) { choose(hues[next]) }
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { "\(selected)".capitalized }
    public override func isAccessibilityEnabled() -> Bool { isEnabled }
    public override func accessibilityChildren() -> [Any]? { swatches }
    public override func accessibilitySelectedChildren() -> [Any]? { swatches.filter(\.isSelected) }

    /// One colour: a disc, and a ring around it while it is the chosen one.
    private final class Swatch: NSView {
        let hue: Hue
        var isSelected = false
        var onPress: (() -> Void)?
        private let ring = GlowView()

        init(_ hue: Hue) {
            self.hue = hue
            super.init(frame: .zero)
            wantsLayer = true
            ring.isHidden = true
            addSubview(ring)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // The ring lies outside the disc.
        override var clipsToBounds: Bool {
            get { false }
            set {}
        }

        private var reach: CGFloat { SwatchPickerStyle.ringGap + SwatchPickerStyle.ringWidth }

        override func layout() {
            super.layout()
            ring.frame = bounds.insetBy(dx: -reach, dy: -reach)
        }

        func apply(_ appearance: SwatchAppearance) {
            layer?.backgroundColor = appearance.fill.cgColor
            layer?.cornerRadius = SwatchPickerStyle.side / 2
            ring.isHidden = appearance.ring == nil
            ring.frame = bounds.insetBy(dx: -reach, dy: -reach)
            ring.layer?.cornerRadius = SwatchPickerStyle.side / 2 + reach
            ring.layer?.borderWidth = SwatchPickerStyle.ringWidth
            ring.layer?.borderColor = appearance.ring?.cgColor
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
        override func accessibilityLabel() -> String? { "\(hue)".capitalized }
        override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
        override func isAccessibilitySelected() -> Bool { isSelected }
        /// A colour can be chosen while its picker can.
        override func isAccessibilityEnabled() -> Bool { (superview as? SwatchPicker)?.isEnabled ?? true }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "\(hue)") ?? ""
        }

        override func accessibilityPerformPress() -> Bool {
            guard isAccessibilityEnabled() else { return false }
            onPress?()
            return true
        }
    }
}
