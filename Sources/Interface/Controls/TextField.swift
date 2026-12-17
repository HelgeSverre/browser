import AppKit

public struct TextFieldAppearance: Hashable, Sendable {
    public let chrome: FieldChromeAppearance
    public let ink, placeholder, caret: RGBA
}

public enum TextFieldStyle {
    public static let height = Height.control
    public static let padding = Space.x10
    public static let radius = Radius.control
    public static let text = TextStyle.body
    /// Space between the field and the message under it.
    public static let messageGap = Space.x6
    public static let messageText = TextStyle.label
    /// Width of a field that has not been given one.
    public static let width: CGFloat = 220

    public static func resolve(_ state: FieldChromeState, _ theme: Theme) -> TextFieldAppearance {
        let palette = theme.palette
        return TextFieldAppearance(
            chrome: FieldChromeStyle.resolve(state, theme),
            ink: state.isEnabled ? palette.text : palette.disabled,
            placeholder: state.isEnabled ? palette.text3 : palette.disabled,
            caret: state.isInvalid ? palette.danger : palette.accent
        )
    }
}

/// A single-line text field: a borderless system field in a kit-drawn container, with a message
/// under it while its content is invalid.
public final class TextField: KitView, NSTextFieldDelegate {
    /// A key the owner may act on while the field is being edited.
    public enum Command: Sendable, CaseIterable {
        case commit, cancel, moveUp, moveDown
    }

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

    /// Why the content is not accepted. The field is drawn as invalid while this is set.
    public var invalidMessage: String? {
        didSet {
            message.text = invalidMessage ?? ""
            message.isHidden = invalidMessage == nil
            describe()
            invalidateIntrinsicContentSize()
            needsLayout = true
            needsDisplay = true
        }
    }

    public var isEnabled = true {
        didSet {
            editor.isEnabled = isEnabled
            needsDisplay = true
        }
    }

    /// Shows the focused look without keyboard focus, for a gallery or a test.
    public var showsFocus: Bool? {
        didSet { needsDisplay = true }
    }

    public private(set) var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            needsDisplay = true
            onFocusChange?(isFocused)
        }
    }

    /// Called after each edit by the user.
    public var onChange: ((String) -> Void)?
    /// Called for Return, Escape and the vertical arrows. Return true when the key was used.
    public var onCommand: ((Command) -> Bool)?
    public var onFocusChange: ((Bool) -> Void)?

    /// The system field that holds the text and takes keyboard focus.
    public let editor: NSTextField

    private let chrome = FieldChrome(radius: TextFieldStyle.radius)
    private let message = Label(style: TextFieldStyle.messageText, tone: .danger)

    public init(_ text: String = "", placeholder: String = "", label: String) {
        self.placeholder = placeholder
        self.label = label
        let field = Editor()
        editor = field
        super.init(frame: .zero)
        field.stringValue = text
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = TextFieldStyle.text.font
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        field.onFocus = { [weak self] in self?.isFocused = true }
        message.isHidden = true
        addSubview(chrome)
        addSubview(field)
        addSubview(message)
        setAccessibilityElement(false)
        message.setAccessibilityElement(false)
        describe()
    }

    /// A system field is represented to assistive technology by its cell, so both are described.
    private func describe() {
        for element in [editor, editor.cell].compactMap({ $0 as (any NSAccessibilityProtocol)? }) {
            element.setAccessibilityLabel(label)
            element.setAccessibilityHelp(invalidMessage)
        }
    }

    public var state: FieldChromeState {
        FieldChromeState(
            isFocused: showsFocus ?? isFocused,
            isInvalid: invalidMessage != nil,
            isEnabled: isEnabled
        )
    }

    /// Gives the field keyboard focus. It returns false when the field is not in a window.
    @discardableResult public func focus() -> Bool { window?.makeFirstResponder(editor) ?? false }

    public override var intrinsicContentSize: NSSize {
        var height = TextFieldStyle.height
        if invalidMessage != nil { height += TextFieldStyle.messageGap + message.fittingSize.height }
        return NSSize(width: TextFieldStyle.width, height: height)
    }

    public override func layout() {
        super.layout()
        let top = bounds.height - TextFieldStyle.height
        chrome.frame = NSRect(x: 0, y: top, width: bounds.width, height: TextFieldStyle.height)
        let line = ceil(editor.cell?.cellSize.height ?? TextFieldStyle.text.lineHeight)
        editor.frame = NSRect(
            x: TextFieldStyle.padding - Label.inset,
            y: top + ((TextFieldStyle.height - line) / 2).rounded(.down),
            width: max(0, bounds.width - 2 * (TextFieldStyle.padding - Label.inset)),
            height: line
        )
        let size = message.fittingSize
        message.frame = NSRect(
            x: -Label.inset,
            y: top - TextFieldStyle.messageGap - size.height,
            width: min(size.width, bounds.width + 2 * Label.inset),
            height: size.height
        )
    }

    public override func refresh() { apply(TextFieldStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: TextFieldAppearance) {
        chrome.isFocused = state.isFocused
        chrome.isInvalid = state.isInvalid
        chrome.isEnabled = state.isEnabled
        chrome.apply(appearance.chrome)
        editor.textColor = appearance.ink.nsColor
        editor.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: TextFieldStyle.text.font,
                .foregroundColor: appearance.placeholder.nsColor,
            ]
        )
        (editor.currentEditor() as? NSTextView)?.insertionPointColor = appearance.caret.nsColor
    }

    // The system field is the accessibility element, so it carries the identifier.
    public override func setAccessibilityIdentifier(_ identifier: String?) {
        editor.setAccessibilityIdentifier(identifier)
        editor.cell?.setAccessibilityIdentifier(identifier)
    }

    public override func accessibilityIdentifier() -> String { editor.accessibilityIdentifier() }

    // MARK: Editing

    public func controlTextDidChange(_ notification: Notification) { onChange?(text) }

    public func controlTextDidEndEditing(_ notification: Notification) { isFocused = false }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let command: Command? =
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): .commit
            case #selector(NSResponder.cancelOperation(_:)): .cancel
            case #selector(NSResponder.moveUp(_:)): .moveUp
            case #selector(NSResponder.moveDown(_:)): .moveDown
            default: nil
            }
        guard let command, let onCommand else { return false }
        return onCommand(command)
    }

    /// Reports when the field takes keyboard focus; the field editor then becomes the first responder.
    private final class Editor: NSTextField {
        var onFocus: (() -> Void)?

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocus?()
            return true
        }
    }
}
