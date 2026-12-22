import AppKit

public enum DetailCheckboxStyle {
    public static let side = Height.mini
    public static let radius = Radius.mini
    public static let mark: CGFloat = 12
    public static let markWidth: CGFloat = 3
    /// The ring of an empty box.
    public static let ringWidth: CGFloat = 1.5
    /// Between the box and the text.
    public static let gap = Space.x10
    /// Between the title and the detail.
    public static let lineGap = Space.x2
    public static let text = TextStyle.body
    public static let detail = TextStyle.label

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> DetailCheckboxAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return DetailCheckboxAppearance(
                fill: state.isOn ? palette.disabled : palette.field,
                mark: palette.raised,
                ink: palette.disabled,
                detail: palette.disabled,
                outline: state.isOn ? nil : palette.disabled,
                glow: nil
            )
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        let active = !interaction.isDisjoint(with: [.hovered, .pressed])
        if state.isOn {
            return DetailCheckboxAppearance(
                fill: palette.accent.mixed(with: palette.text, amount: ButtonStyle.shift(interaction)),
                mark: palette.onAccent,
                ink: palette.text,
                detail: palette.text2,
                outline: nil,
                glow: glow
            )
        }
        return DetailCheckboxAppearance(
            fill: palette.field,
            mark: .clear,
            ink: palette.text,
            detail: palette.text2,
            outline: active ? palette.text2 : palette.textMenu,
            glow: glow
        )
    }
}

public struct DetailCheckboxAppearance: Hashable, Sendable {
    public let fill, mark, ink, detail: RGBA
    /// A ring inside the edge of the box.
    public let outline: RGBA?
    public let glow: RGBA?
}

/// A checkbox with a title and a line of detail under it that wraps: a choice of a prompt that
/// needs a sentence of explanation.
public final class DetailCheckbox: KitControl, HeightForWidth {
    public var isChecked: Bool {
        didSet { if isChecked != oldValue { needsDisplay = true } }
    }

    public var title: String {
        didSet { update() }
    }

    public var detail: String {
        didSet { update() }
    }

    /// Called after the user changes the box.
    public var onChange: ((Bool) -> Void)?

    private let box = NSView()
    private let check = IconView(.check, side: DetailCheckboxStyle.mark)
    private let label = Label(style: DetailCheckboxStyle.text)
    private let note = WrappedLabel(style: DetailCheckboxStyle.detail)

    public init(_ title: String, detail: String = "", isChecked: Bool = false) {
        self.title = title
        self.detail = detail
        self.isChecked = isChecked
        super.init(frame: .zero)
        box.wantsLayer = true
        check.lineWidth = DetailCheckboxStyle.markWidth
        label.takesPointer = false
        label.setAccessibilityElement(false)
        note.setAccessibilityElement(false)
        note.cell?.setAccessibilityElement(false)
        box.addSubview(check)
        for view in [box, label, note] { addSubview(view) }
        update()
    }

    public override var isFlipped: Bool { true }

    public var state: ToggleState { ToggleState(isOn: isChecked, interaction: interaction) }

    private func update() {
        label.text = title
        note.text = detail
        note.isHidden = detail.isEmpty
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private static let textX = DetailCheckboxStyle.side + DetailCheckboxStyle.gap

    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = DetailCheckboxStyle.self
        var height = label.fittingSize.height
        if !detail.isEmpty {
            let room = width - Self.textX + 2 * Label.inset
            height += style.lineGap + note.size(forWidth: room).height
        }
        return max(style.side, height)
    }

    /// The size with the detail on one line.
    public override var intrinsicContentSize: NSSize {
        let noteWidth = detail.isEmpty ? 0 : note.size(forWidth: 10_000).width - 2 * Label.inset
        let width = Self.textX + max(label.textWidth, noteWidth)
        return NSSize(width: width, height: height(forWidth: width))
    }

    /// Where the box is drawn, for a test.
    public var boxFrame: NSRect {
        NSRect(x: 0, y: 0, width: DetailCheckboxStyle.side, height: DetailCheckboxStyle.side)
    }

    public override func layout() {
        super.layout()
        let style = DetailCheckboxStyle.self
        box.frame = boxFrame
        check.frame = box.bounds
        let room = max(0, bounds.width - Self.textX)
        let titleHeight = label.fittingSize.height
        label.frame = NSRect(
            x: Self.textX - Label.inset,
            y: 0,
            width: room + 2 * Label.inset,
            height: titleHeight
        )
        let noteSize = note.size(forWidth: room + 2 * Label.inset)
        note.frame = NSRect(
            x: Self.textX - Label.inset,
            y: titleHeight + style.lineGap,
            width: room + 2 * Label.inset,
            height: noteSize.height
        )
    }

    public override func refresh() { apply(DetailCheckboxStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: DetailCheckboxAppearance) {
        let style = DetailCheckboxStyle.self
        box.layer?.backgroundColor = appearance.fill.cgColor
        box.layer?.cornerRadius = style.radius
        box.layer?.borderWidth = appearance.outline == nil ? 0 : style.ringWidth
        box.layer?.borderColor = appearance.outline?.cgColor
        check.isHidden = !isChecked
        check.ink = appearance.mark
        label.ink = appearance.ink
        note.ink = appearance.detail
        setGlow(appearance.glow, cornerRadius: style.radius, around: boxFrame)
    }

    public override func performPress() {
        guard isEnabled else { return }
        isChecked.toggle()
        onChange?(isChecked)
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityValue() -> Any? { isChecked ? 1 : 0 }
    public override func accessibilityChildren() -> [Any]? { [] }

    /// The detail is part of what the box means, so it is read with it.
    public override func accessibilityHelp() -> String? {
        let parts = [detail.isEmpty ? nil : detail, super.accessibilityHelp()].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
