import AppKit

public struct PromptFieldState: Hashable, Sendable {
    public var isFocused: Bool
    public var isEnabled: Bool
    /// Whether the field is a bar along the edge of a panel, which draws no ring of its own at rest.
    public var isEmbedded: Bool

    public init(isFocused: Bool = false, isEnabled: Bool = true, isEmbedded: Bool = false) {
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.isEmbedded = isEmbedded
    }
}

public struct PromptFieldAppearance: Hashable, Sendable {
    public let fill: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA?
    /// The focus glow outside the edge.
    public let glow: RGBA?
    public let ink, placeholder, mark, hint, caret: RGBA
}

public enum PromptFieldStyle {
    public static let minimumHeight = Height.control
    public static let leading = Space.x10
    public static let trailing = Space.x12
    public static let gap = Space.x8
    public static let radius = Radius.control
    public static let mark: CGFloat = 14
    /// The mark's stroke in the icon's 24-unit box.
    public static let markLineWidth: CGFloat = 2.25
    public static var hintFont: NSFont { NSFont.systemFont(ofSize: 11) }
    /// The most lines the field grows to before its text scrolls.
    public static let maximumLines = 6
    public static let completionWidth: CGFloat = 260
    public static let completionGap = Space.x4
    /// The most completions offered at once.
    public static let maximumCompletions = 8

    /// The glow of the focused field: the accent at the alpha the design gives a selection.
    public static func selection(_ theme: Theme) -> RGBA {
        theme.palette.accent.withAlpha(Double(theme.scheme == .dark ? 0x2E : 0x1F) / 255)
    }

    public static func resolve(_ state: PromptFieldState, _ theme: Theme) -> PromptFieldAppearance {
        let palette = theme.palette
        let focused = state.isFocused && state.isEnabled
        return PromptFieldAppearance(
            fill: palette.page,
            outline: focused ? palette.accent : state.isEmbedded ? nil : palette.border,
            // A bar at the edge of a panel has no room outside it for the glow.
            glow: focused && !state.isEmbedded ? selection(theme) : nil,
            ink: state.isEnabled ? palette.text : palette.disabled,
            placeholder: palette.text3,
            mark: state.isEnabled ? palette.accent : palette.disabled,
            hint: palette.text3,
            caret: palette.accent
        )
    }
}

/// An insertable name with an optional label shown only in the list.
public struct PromptCompletion: Equatable, Sendable {
    public let name: String
    public let kind: String?

    public init(_ name: String, kind: String? = nil) {
        self.name = name
        self.kind = kind
    }
}

/// A field for a line of code to run: a mark, the text in the code face and a hint at the end.
/// Return submits, Shift-Return starts a new line, and the vertical arrows step through what was
/// submitted before. A field that cannot run anything is disabled and says why in place of its
/// placeholder.
///
/// An owner that can complete what is being typed sets `onCompletionQuery` and answers with
/// `showCompletions`. The names show in a list above the field: the vertical arrows then move
/// through them, Tab takes the highlighted one and Escape closes the list.
public final class PromptField: KitView, NSTextFieldDelegate {
    public var text: String {
        get { editor.stringValue }
        set {
            hideCompletions()
            editor.stringValue = newValue
            textDidChange()
        }
    }

    public var placeholder: String {
        didSet { needsDisplay = true }
    }

    /// The name of the field, read by assistive technology.
    public var label: String {
        didSet { describe() }
    }

    /// Shown at the trailing edge while there is room, such as "↑ history".
    public var hint: String {
        didSet {
            hintLabel.text = hint
            needsLayout = true
        }
    }

    /// Why the field takes no input. While it is set the field is disabled and shows the reason.
    public var disabledReason: String? {
        didSet {
            if !isEnabled { hideCompletions() }
            editor.isEnabled = isEnabled
            describe()
            needsLayout = true
            needsDisplay = true
        }
    }

    public var isEnabled: Bool { disabledReason == nil }

    public var isEmbedded = false {
        didSet { needsDisplay = true }
    }

    /// Shows the focused look without keyboard focus, for a gallery or a test.
    public var showsFocus: Bool? {
        didSet { needsDisplay = true }
    }

    public private(set) var isFocused = false {
        didSet { if isFocused != oldValue { needsDisplay = true } }
    }

    public var history = PromptHistory()

    /// Called with the text when the user submits it. The field is then emptied.
    public var onSubmit: ((String) -> Void)?
    /// Called when the text needs another height.
    public var onHeightChange: (() -> Void)?

    /// Called after each edit with the text before the caret.
    public var onCompletionQuery: ((String) -> Void)?
    /// Stop waiting for suggestions when an edit, dismissal or focus change invalidates them.
    public var onCancelCompletion: (() -> Void)?
    /// The names offered for the word before the caret. Empty while no list shows.
    public private(set) var completions: [PromptCompletion] = []
    public var highlightedCompletion: Int { completionList.highlightedID?.base as? Int ?? 0 }
    /// The list the completions show in.
    public let completionList = ListPanel(label: "Completions", highlight: .accent)
    private lazy var completionPanel: PopoverPanel = {
        let panel = PopoverPanel(content: completionList, mode: .passive)
        panel.label = "Completions"
        completionList.onHighlight = { [weak self] _ in self?.needsLayout = true }
        completionList.onActivate = { [weak self] _ in self?.acceptCompletion() }
        panel.onDismiss = { [weak self] in self?.clearSuggestions() }
        return panel
    }()

    /// The system field that holds the text and takes keyboard focus.
    public let editor: NSTextField

    /// Whether Shift is held for the key being handled.
    var shiftIsDown: () -> Bool = { NSApp.currentEvent?.modifierFlags.contains(.shift) == true }

    private let chrome = NSView()
    private let glow = GlowView()
    private let mark = IconView(.chevronRight, side: PromptFieldStyle.mark)
    private let hintLabel = Label(style: .caption)
    let ghost = Label(style: .label, tone: .tertiary)
    private var lastHeight: CGFloat = 0

    public init(placeholder: String = "", label: String, hint: String = "") {
        self.placeholder = placeholder
        self.label = label
        self.hint = hint
        let field = Editor()
        editor = field
        super.init(frame: .zero)
        chrome.wantsLayer = true
        glow.isHidden = true
        mark.lineWidth = PromptFieldStyle.markLineWidth
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = CodeText.font
        field.maximumNumberOfLines = 0
        field.cell?.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.cell?.lineBreakMode = .byWordWrapping
        field.allowsEditingTextAttributes = false
        field.delegate = self
        field.onFocus = { [weak self] in self?.isFocused = true }
        hintLabel.fontOverride = PromptFieldStyle.hintFont
        hintLabel.text = hint
        ghost.fontOverride = CodeText.font
        ghost.isHidden = true
        for decoration in [hintLabel, ghost] {
            decoration.takesPointer = false
            decoration.setAccessibilityElement(false)
            decoration.cell?.setAccessibilityElement(false)
        }
        chrome.setAccessibilityElement(false)
        for view in [glow, chrome, mark, field, hintLabel, ghost] as [NSView] { addSubview(view) }
        setAccessibilityElement(false)
        describe()
    }

    /// A system field is represented to assistive technology by its cell, so both are described.
    private func describe() {
        for element in [editor, editor.cell].compactMap({ $0 as (any NSAccessibilityProtocol)? }) {
            element.setAccessibilityLabel(label)
            element.setAccessibilityHelp(disabledReason)
        }
    }

    public var state: PromptFieldState {
        PromptFieldState(isFocused: showsFocus ?? isFocused, isEnabled: isEnabled, isEmbedded: isEmbedded)
    }

    /// Gives the field keyboard focus. It returns false when it is disabled or not in a window.
    @discardableResult public func focus() -> Bool {
        isEnabled && window?.makeFirstResponder(editor) == true
    }

    // MARK: Layout

    private var textX: CGFloat { PromptFieldStyle.leading + PromptFieldStyle.mark + PromptFieldStyle.gap }

    /// The height of the text wrapped to a width that includes the cell's inset on both sides. The
    /// text is measured as typed: the cell learns of it only when editing ends.
    private func textHeight(forWidth width: CGFloat) -> CGFloat {
        let line = ceil(CodeText.font.ascender - CodeText.font.descender + CodeText.font.leading)
        // A trailing line break opens a line that has no glyph of its own to measure.
        let content = editor.stringValue.hasSuffix("\n") ? editor.stringValue + " " : editor.stringValue
        let wanted = NSAttributedString(string: content, attributes: [.font: CodeText.font]).boundingRect(
            with: NSSize(width: max(1, width - 2 * Label.inset), height: 100_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height
        return min(max(line, ceil(wanted)), line * CGFloat(PromptFieldStyle.maximumLines))
    }

    /// The height the field needs at a width: the minimum for one line, more as the text wraps.
    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = PromptFieldStyle.self
        let room = width - textX - style.trailing + 2 * Label.inset
        return max(
            style.minimumHeight,
            textHeight(forWidth: room) + (style.minimumHeight - CodeText.lineHeight)
        )
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: height(forWidth: bounds.width))
    }

    public override func layout() {
        super.layout()
        let style = PromptFieldStyle.self
        chrome.frame = bounds
        glow.frame = bounds.insetBy(dx: -focusGlowWidth, dy: -focusGlowWidth)
        // The mark stays beside the first line as the field grows.
        let firstLine = bounds.height - style.minimumHeight
        mark.frame = NSRect(
            x: style.leading,
            y: firstLine + ((style.minimumHeight - style.mark) / 2).rounded(),
            width: style.mark,
            height: style.mark
        )
        // The hint gives way to the text: it shows only for one line and with room to spare.
        let hintWidth = hintLabel.textWidth
        let showsHint =
            isEnabled && !hint.isEmpty && !editor.stringValue.contains("\n")
            && bounds.width - textX - style.trailing - hintWidth - style.gap > 120
        hintLabel.isHidden = !showsHint
        var end = bounds.width - style.trailing
        if showsHint {
            hintLabel.place(textX: end - hintWidth, width: hintWidth, parentHeight: style.minimumHeight)
            hintLabel.frame.origin.y += firstLine
            end -= hintWidth + style.gap
        }
        let width = max(0, end - textX + 2 * Label.inset)
        let height = textHeight(forWidth: width)
        editor.frame = NSRect(
            x: textX - Label.inset,
            y: ((bounds.height - height) / 2).rounded(.down),
            width: width,
            height: height
        )
        layoutGhost()
    }

    /// Draw only the suffix at an empty caret at the end. A separate label leaves
    /// selection, undo, copy, history and the value read by VoiceOver untouched.
    private func layoutGhost() {
        ghost.isHidden = true
        guard completions.indices.contains(highlightedCompletion),
            let view = editor.currentEditor() as? NSTextView, let window,
            let prefix = completionPrefix, prefix == view.string
        else { return }
        let name = completions[highlightedCompletion].name
        let caret = view.selectedRange()
        let result = Self.completing(prefix, caret: caret.location, with: name).text
        guard result.hasPrefix(prefix), result != prefix, !name.contains(where: \.isNewline) else { return }
        let rect = view.firstRect(forCharacterRange: caret, actualRange: nil)
        let insertion = convert(window.convertFromScreen(rect), from: nil)
        let x = insertion.minX.rounded(.up)
        ghost.text = String(result.dropFirst(prefix.count))
        guard x >= textX, x + ghost.textWidth <= editor.frame.maxX - Label.inset,
            editor.frame.contains(NSPoint(x: x, y: insertion.midY))
        else { return }
        ghost.place(textX: x, width: ghost.textWidth, parentHeight: insertion.height)
        ghost.frame.origin.y += insertion.minY
        ghost.isHidden = false
    }

    public override func refresh() { apply(PromptFieldStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: PromptFieldAppearance) {
        let radius = PromptFieldStyle.radius
        chrome.layer?.backgroundColor = appearance.fill.cgColor
        chrome.layer?.cornerRadius = isEmbedded ? 0 : radius
        chrome.layer?.borderWidth = appearance.outline == nil ? 0 : 1
        chrome.layer?.borderColor = appearance.outline?.cgColor
        glow.isHidden = appearance.glow == nil
        glow.layer?.cornerRadius = radius + focusGlowWidth
        glow.layer?.borderWidth = focusGlowWidth
        glow.layer?.borderColor = appearance.glow?.cgColor
        mark.ink = appearance.mark
        hintLabel.ink = appearance.hint
        editor.textColor = appearance.ink.nsColor
        editor.placeholderAttributedString = NSAttributedString(
            string: disabledReason ?? placeholder,
            attributes: [.font: CodeText.font, .foregroundColor: appearance.placeholder.nsColor]
        )
        (editor.currentEditor() as? NSTextView)?.insertionPointColor = appearance.caret.nsColor
    }

    // The system field is the accessibility element, so it carries the identifier.
    public override func setAccessibilityIdentifier(_ identifier: String?) {
        editor.setAccessibilityIdentifier(identifier)
        editor.cell?.setAccessibilityIdentifier(identifier)
    }

    public override func accessibilityIdentifier() -> String { editor.accessibilityIdentifier() }

    // MARK: Completion

    /// The text with the word that ends at `caret` replaced by `name`, and where the caret then is.
    /// A word is letters, digits, `_` and `$`; after a dot it is empty and the name is put in.
    public static func completing(_ text: String, caret: Int, with name: String) -> (text: String, caret: Int)
    {
        let content = text as NSString
        let end = min(max(0, caret), content.length)
        var start = end
        let word = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_$"))
        while start > 0, let scalar = Unicode.Scalar(content.character(at: start - 1)), word.contains(scalar)
        {
            start -= 1
        }
        let result = content.replacingCharacters(
            in: NSRange(location: start, length: end - start),
            with: name
        )
        return (result, start + (name as NSString).length)
    }

    /// Offer names for the word before the caret, in a list above the field. None closes the list.
    public func showCompletions(_ names: [PromptCompletion], for prefix: String? = nil) {
        if let prefix, prefix != completionPrefix { return }
        guard isEnabled, window != nil, !names.isEmpty else { return hideCompletions() }
        if !completions.isEmpty { clearSuggestions() }
        completions = Array(names.prefix(PromptFieldStyle.maximumCompletions))
        let owner = automationIdentifier
        completionPanel.automationIdentifier = owner.map { "\($0).completions.panel" }
        completionList.automationIdentifier = owner.map { "\($0).completions" }
        completionList.items = completions.enumerated().map { index, completion in
            .row(
                ListRow(
                    id: index,
                    title: completion.name,
                    trailing: completion.kind,
                    identifier: owner.map { "\($0).completion.\(index)" }
                )
            )
        }
        completionList.highlightedID = 0
        needsLayout = true
        if let editor = editor.currentEditor() {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(selectionChanged(_:)),
                name: NSTextView.didChangeSelectionNotification,
                object: editor
            )
        }
        completionPanel.show(
            relativeTo: self,
            rect: NSRect(x: textX, y: 0, width: 1, height: bounds.height),
            edge: .above,
            gap: PromptFieldStyle.completionGap,
            width: PromptFieldStyle.completionWidth
        )
    }

    @objc private func selectionChanged(_ notification: Notification) {
        hideCompletions()
    }

    private func clearSuggestions() {
        NotificationCenter.default.removeObserver(
            self,
            name: NSTextView.didChangeSelectionNotification,
            object: nil
        )
        completions = []
        ghost.isHidden = true
    }

    public func hideCompletions() {
        onCancelCompletion?()
        guard !completions.isEmpty else { return }
        completionPanel.dismiss()
    }

    /// Put the highlighted name in place of the word before the caret. False when no list shows.
    @discardableResult public func acceptCompletion() -> Bool {
        guard completions.indices.contains(highlightedCompletion) else { return false }
        let name = completions[highlightedCompletion].name
        let textView = editor.currentEditor() as? NSTextView
        let caret = textView?.selectedRange().location ?? (editor.stringValue as NSString).length
        let completed = Self.completing(editor.stringValue, caret: caret, with: name)
        text = completed.text
        if let textView {
            if textView.string != completed.text { textView.string = completed.text }
            textView.setSelectedRange(NSRange(location: completed.caret, length: 0))
        }
        return true
    }

    // A press beside the text is kept here and gives the field the keyboard.
    public override func mouseDown(with event: NSEvent) { focus() }

    // MARK: Editing

    private func textDidChange() {
        needsLayout = true
        let height = height(forWidth: bounds.width)
        guard height != lastHeight else { return }
        lastHeight = height
        invalidateIntrinsicContentSize()
        onHeightChange?()
    }

    public func controlTextDidChange(_ notification: Notification) {
        textDidChange()
        hideCompletions()
        if let completionPrefix { onCompletionQuery?(completionPrefix) }
    }

    private var completionPrefix: String? {
        guard let view = editor.currentEditor() as? NSTextView else { return nil }
        let range = view.selectedRange()
        let content = view.string as NSString
        guard !view.hasMarkedText(), range.length == 0, range.location <= content.length else { return nil }
        return content.substring(to: range.location)
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        isFocused = false
        hideCompletions()
    }

    /// Submits the text as Return does. Blank text is left alone.
    public func submit() {
        let entered = editor.stringValue
        guard isEnabled, !entered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            hideCompletions()
            return
        }
        history.record(entered)
        text = ""
        onSubmit?(entered)
    }

    /// Forget unsent text, including the draft saved while browsing submitted entries.
    public func discardDraft() {
        history.discardDraft()
        show("", in: editor.currentEditor() as? NSTextView)
    }

    private func show(_ entry: String, in textView: NSTextView?) {
        text = entry
        guard let textView else { return }
        // The field editor holds its own copy of the text while the field is being edited.
        if textView.string != entry { textView.string = entry }
        textView.setSelectedRange(NSRange(location: (entry as NSString).length, length: 0))
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let content = textView.string as NSString
        let caret = textView.selectedRange().location
        if !completions.isEmpty {
            // While the list shows, the arrows, Tab and Escape belong to it.
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                completionList.moveHighlight(by: -1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                completionList.moveHighlight(by: 1)
                return true
            case #selector(NSResponder.insertTab(_:)):
                return acceptCompletion()
            case #selector(NSResponder.cancelOperation(_:)):
                hideCompletions()
                return true
            default:
                break
            }
        }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if shiftIsDown() {
                textView.insertNewlineIgnoringFieldEditor(self)
            } else {
                submit()
            }
            return true
        case #selector(NSResponder.moveUp(_:)):
            // In text of several lines the arrow moves the caret until it is on the first one.
            let firstBreak = content.range(of: "\n").location
            guard firstBreak == NSNotFound || caret <= firstBreak else { return false }
            if let entry = history.previous(from: textView.string) { show(entry, in: textView) }
            return true
        case #selector(NSResponder.moveDown(_:)):
            let lastBreak = content.range(of: "\n", options: .backwards).location
            guard lastBreak == NSNotFound || caret > lastBreak else { return false }
            if let entry = history.next() { show(entry, in: textView) }
            return true
        default:
            return false
        }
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
