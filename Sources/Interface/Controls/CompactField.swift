import AppKit

public enum CompactFieldStyle {
    public static let height = Height.barItem
    public static let padding = Space.x8
    public static let gap = Space.x6
    public static let radius = Radius.item
    public static let icon: CGFloat = 13
    public static let text = TextStyle.label
    /// Width of a field that has not been given one.
    public static let width: CGFloat = 160

    /// The field's colours are those of `TextField`, in its smaller container.
    public static func resolve(_ state: FieldChromeState, _ theme: Theme) -> TextFieldAppearance {
        TextFieldStyle.resolve(state, theme)
    }
}

/// A single-line text field as low as a bar item, with an icon before the text: the filter of a
/// list in a bar. Escape empties it.
public final class CompactField: KitView, NSTextFieldDelegate {
    public var text: String {
        get { editor.stringValue }
        set { editor.stringValue = newValue }
    }

    public var placeholder: String {
        didSet { needsDisplay = true }
    }

    /// The name of the field, read by assistive technology.
    public var label: String {
        didSet { describe() }
    }

    /// Shows the focused look without keyboard focus, for a gallery or a test.
    public var showsFocus: Bool? {
        didSet { needsDisplay = true }
    }

    public private(set) var isFocused = false {
        didSet { if isFocused != oldValue { needsDisplay = true } }
    }

    /// Called after each edit by the user, and when Escape empties the field.
    public var onChange: ((String) -> Void)?

    /// The system field that holds the text and takes keyboard focus.
    public let editor: NSTextField

    private let chrome = FieldChrome(radius: CompactFieldStyle.radius)
    private let glyph: IconView

    public init(_ icon: Icon, placeholder: String = "", label: String) {
        self.placeholder = placeholder
        self.label = label
        glyph = IconView(icon, side: CompactFieldStyle.icon)
        let field = Editor()
        editor = field
        super.init(frame: .zero)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = CompactFieldStyle.text.font
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        field.onFocus = { [weak self] in self?.isFocused = true }
        for view in [chrome, glyph, field] as [NSView] { addSubview(view) }
        setAccessibilityElement(false)
        describe()
    }

    private func describe() {
        for element in [editor, editor.cell].compactMap({ $0 as (any NSAccessibilityProtocol)? }) {
            element.setAccessibilityLabel(label)
        }
    }

    public var state: FieldChromeState { FieldChromeState(isFocused: showsFocus ?? isFocused) }

    @discardableResult public func focus() -> Bool { window?.makeFirstResponder(editor) ?? false }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: CompactFieldStyle.width, height: CompactFieldStyle.height)
    }

    public override func layout() {
        super.layout()
        let style = CompactFieldStyle.self
        chrome.frame = bounds
        glyph.frame = NSRect(
            x: style.padding,
            y: ((bounds.height - style.icon) / 2).rounded(),
            width: style.icon,
            height: style.icon
        )
        let line = ceil(editor.cell?.cellSize.height ?? style.text.lineHeight)
        let start = glyph.frame.maxX + style.gap - Label.inset
        editor.frame = NSRect(
            x: start,
            y: ((bounds.height - line) / 2).rounded(.down),
            width: max(0, bounds.width - start - style.padding + Label.inset),
            height: line
        )
    }

    public override func refresh() { apply(CompactFieldStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: TextFieldAppearance) {
        chrome.isFocused = state.isFocused
        chrome.apply(appearance.chrome)
        glyph.ink = appearance.placeholder
        editor.textColor = appearance.ink.nsColor
        editor.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: CompactFieldStyle.text.font,
                .foregroundColor: appearance.placeholder.nsColor,
            ]
        )
        (editor.currentEditor() as? NSTextView)?.insertionPointColor = appearance.caret.nsColor
    }

    public override func setAccessibilityIdentifier(_ identifier: String?) {
        editor.setAccessibilityIdentifier(identifier)
        editor.cell?.setAccessibilityIdentifier(identifier)
    }

    public override func accessibilityIdentifier() -> String { editor.accessibilityIdentifier() }

    // A press on the icon or the edge is kept here and gives the field the keyboard.
    public override func mouseDown(with event: NSEvent) { focus() }

    public func controlTextDidChange(_ notification: Notification) { onChange?(text) }

    public func controlTextDidEndEditing(_ notification: Notification) { isFocused = false }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)), !textView.string.isEmpty else {
            return false
        }
        textView.string = ""
        text = ""
        onChange?("")
        return true
    }

    private final class Editor: NSTextField {
        var onFocus: (() -> Void)?

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocus?()
            return true
        }
    }
}
