import AppKit
import Interface

/// The window's address field: a borderless text field in a container drawn from the kit tokens.
// The container is drawn here until the kit has its field chrome; switch to `FieldChrome` then.
@MainActor
final class AddressField: NSView, NSTextFieldDelegate {
    static let height = Height.control

    var onChange: (String) -> Void = { _ in }
    var onCommit: () -> Void = {}
    /// Tab or Shift-Tab pressed in the field. Return true when the page took the keyboard.
    var onLeave: (KeyboardNavigation.FocusDirection) -> Bool = { _ in false }
    /// Escape pressed with no suggestions open: the owner puts back the address of the page shown.
    var onRevert: () -> Void = {}

    /// The suggestions shown under the field while the user types.
    let suggestions = AddressSuggestions()

    let star = IconButton(.star, label: "Bookmark This Page", size: .field)
    private let field = NSTextField()
    private var responderWatch: NSKeyValueObservation?
    private let icon = IconView(.search, side: 15)
    private let glow = NSView()
    private let box = NSView()
    /// What the user typed or the owner set. The field shows a highlighted suggestion's address
    /// in its place without changing it.
    private var typed = ""
    private(set) var isFocused = false {
        didSet {
            guard isFocused != oldValue else { return }
            needsDisplay = true
            if !isFocused { suggestions.close() }
            render()
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for view in [glow, box] {
            view.wantsLayer = true
            addSubview(view)
        }
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = TextStyle.body.font
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.target = self
        field.action = #selector(commit)
        // The window enables the star for a page that can be bookmarked.
        star.isEnabled = false
        for view in [icon, field, star] { addSubview(view) }
        setAccessibilityIdentifier("address-bar")
        // Assistive technology reads a text field through its cell. Naming the control as well
        // would list the field twice.
        field.cell?.setAccessibilityIdentifier("address-field")
        field.cell?.setAccessibilityLabel("Address")
        star.setAccessibilityIdentifier("bookmark-star")
        suggestions.onChange = { [weak self] in self?.suggestionsChanged() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Address bar" }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? {
        NSAccessibility.unignoredChildren(from: [field, star])
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    /// The address or the user's draft of one. Setting it is not typing: it closes the suggestions.
    var text: String {
        get { typed }
        set {
            guard newValue != typed else { return }
            typed = newValue
            suggestions.close()
            render()
        }
    }

    /// The text in the field as drawn.
    var displayedText: String { field.stringValue }

    /// Bring the field's text in line with the draft and the highlighted suggestion.
    private func render() {
        let shown = isFocused ? suggestions.preview ?? typed : typed
        guard field.stringValue != shown else { return }
        field.stringValue = shown
        // A suggestion's address is not selected, so typing adds to it.
        if let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (shown as NSString).length, length: 0)
        }
    }

    private func suggestionsChanged() {
        render()
        // Assistive technology follows the list while the keyboard stays in the field.
        field.cell?.setAccessibilitySharedFocusElements(suggestions.isOpen ? [suggestions.list] : nil)
    }

    var isEditing: Bool { field.currentEditor() != nil }

    /// Put the keyboard in the field with its text selected.
    func selectAll() { field.selectText(nil) }

    /// The view that takes the keyboard when the window opens.
    var keyView: NSView { field }

    override var toolTip: String? {
        get { field.toolTip }
        set { field.toolTip = newValue }
    }

    override func layout() {
        super.layout()
        box.frame = bounds
        glow.frame = bounds.insetBy(dx: -3, dy: -3)
        icon.frame = NSRect(x: Space.x10, y: ((bounds.height - 15) / 2).rounded(), width: 15, height: 15)
        let side = IconButton.Size.field.side
        star.frame = NSRect(
            x: bounds.width - Space.x6 - side,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let height = ceil(field.cell?.cellSize.height ?? TextStyle.body.lineHeight)
        // A text field's cell insets its text by two points.
        let start = icon.frame.maxX + Space.x8 - 2
        field.frame = NSRect(
            x: start,
            y: ((bounds.height - height) / 2).rounded(),
            width: max(0, star.frame.minX - Space.x8 - start),
            height: height
        )
    }

    override func updateLayer() {
        let palette = interfaceTheme.palette
        box.layer?.backgroundColor = palette.field.cgColor
        box.layer?.cornerRadius = Radius.field
        box.layer?.borderWidth = 1
        box.layer?.borderColor = (isFocused ? palette.accent : palette.border).cgColor
        glow.isHidden = !isFocused
        glow.layer?.cornerRadius = Radius.field + 3
        glow.layer?.borderWidth = 3
        glow.layer?.borderColor = palette.glow.cgColor
        icon.ink = palette.text3
        field.textColor = palette.text.nsColor
        field.placeholderAttributedString = NSAttributedString(
            string: "Enter a web address",
            attributes: [.foregroundColor: palette.text3.nsColor, .font: TextStyle.body.font]
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The field editor sits inside the field while it has the keyboard. Following the window's
    /// first responder sees every way focus arrives and leaves, including a reselection.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderWatch = window?.observe(\.firstResponder, options: [.initial, .new]) {
            [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isFocused = (window.firstResponder as? NSView)?.isDescendant(of: self.field) == true
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ notification: Notification) {
        typed = field.stringValue
        onChange(typed)
        suggestions.update(for: typed, under: self)
    }

    /// The arrows, Return and Escape go to the open suggestions first.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if suggestions.handle(selector) { return true }
        switch selector {
        case #selector(NSResponder.insertTab(_:)): return onLeave(.forward)
        case #selector(NSResponder.insertBacktab(_:)): return onLeave(.backward)
        case #selector(NSResponder.cancelOperation(_:)):
            onRevert()
            field.currentEditor()?.selectAll(nil)
            return true
        default: return false
        }
    }

    @objc private func commit() {
        // A value set without typing, as assistive technology does, reports no change.
        if suggestions.preview == nil, field.currentEditor() != nil { typed = field.stringValue }
        suggestions.close()
        onCommit()
    }
}

/// The border and the glow of a focused field use the accent, which the window's theme root announces.
extension AddressField: ThemeFollowing {
    func themeDidChange() { needsDisplay = true }
}
