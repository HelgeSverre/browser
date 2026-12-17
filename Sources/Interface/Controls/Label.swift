import AppKit

/// Resolves the colour of a label that follows the theme.
public enum LabelStyle {
    public static func resolve(_ tone: Label.Tone, _ theme: Theme) -> RGBA {
        let palette = theme.palette
        return switch tone {
        case .primary: palette.text
        case .secondary: palette.text2
        case .tertiary: palette.text3
        case .accent: palette.accent
        case .danger: palette.danger
        case .disabled: palette.disabled
        }
    }
}

/// A single line of static text in a kit text style. It truncates at the tail.
public final class Label: NSTextField, ThemeFollowing {
    /// A text colour that follows the theme.
    public enum Tone: Sendable, CaseIterable {
        case primary, secondary, tertiary, accent, danger, disabled
    }

    /// A text field's cell insets its text by this much on each side.
    public static let inset: CGFloat = 2

    public var text: String {
        didSet { if text != oldValue { update() } }
    }

    public var style: TextStyle {
        didSet { if style != oldValue { update() } }
    }

    public var tone: Tone {
        didSet { if tone != oldValue { update() } }
    }

    /// A fixed colour. When set it replaces the tone; components set it from their resolved appearance.
    public var ink: RGBA? {
        didSet { if ink != oldValue { update() } }
    }

    /// A font that replaces the style's font, for glyphs drawn as marks.
    public var fontOverride: NSFont? {
        didSet { update() }
    }

    /// When false the label takes no pointer events, so the component around it receives them.
    var takesPointer = true

    public init(_ text: String = "", style: TextStyle = .body, tone: Tone = .primary) {
        self.text = text
        self.style = style
        self.tone = tone
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        isBordered = false
        drawsBackground = false
        maximumNumberOfLines = 1
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        update()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var resolvedFont: NSFont { fontOverride ?? style.font }

    // A kern attribute of zero would switch the font's own kerning off, so it is set only when used.
    private var textAttributes: [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.font: resolvedFont]
        if fontOverride == nil, style.tracking != 0 { attributes[.kern] = style.tracking }
        return attributes
    }

    /// Width of the text itself, without the cell's inset.
    public var textWidth: CGFloat {
        ceil(NSAttributedString(string: text, attributes: textAttributes).size().width)
    }

    /// The size that shows the whole text.
    public override var fittingSize: NSSize {
        NSSize(width: textWidth + 2 * Self.inset, height: ceil(cell?.cellSize.height ?? style.lineHeight))
    }

    public override var intrinsicContentSize: NSSize { fittingSize }

    /// Places the label so its text starts at `x`, takes at most `width`, and is centred on the height
    /// of an unflipped parent. With `centered`, text narrower than `width` sits in the middle of it.
    /// The frame hugs the text because a centred paragraph style makes the cell ask for more room.
    public func place(textX x: CGFloat, width: CGFloat, parentHeight: CGFloat, centered: Bool = false) {
        let height = fittingSize.height
        let available = max(0, width)
        let used = min(textWidth, available)
        let start = centered ? x + ((available - used) / 2).rounded() : x
        frame = NSRect(
            x: start - Self.inset,
            y: ((parentHeight - height) / 2).rounded(.down),
            width: (centered ? used : available) + 2 * Self.inset,
            height: height
        )
    }

    public func themeDidChange() { update() }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update()
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        update()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        takesPointer ? super.hitTest(point) : nil
    }

    // The cell is the element assistive technology meets, so it is the one shown, hidden or named.
    public override func setAccessibilityElement(_ accessibilityElement: Bool) {
        super.setAccessibilityElement(accessibilityElement)
        cell?.setAccessibilityElement(accessibilityElement)
    }

    public override func setAccessibilityIdentifier(_ identifier: String?) {
        super.setAccessibilityIdentifier(identifier)
        cell?.setAccessibilityIdentifier(identifier)
    }

    private func update() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        // The cell places the first baseline by its own font, so it must match the text's.
        font = resolvedFont
        var attributes = textAttributes
        attributes[.foregroundColor] = (ink ?? LabelStyle.resolve(tone, interfaceTheme)).nsColor
        attributes[.paragraphStyle] = paragraph
        attributedStringValue = NSAttributedString(string: text, attributes: attributes)
        invalidateIntrinsicContentSize()
    }
}
