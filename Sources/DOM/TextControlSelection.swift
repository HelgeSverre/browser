/// HTML §4.10.18.5. Offsets are UTF-16 code units of the control's API value.
/// The immutable snapshot can be shared with the layout and input layers.
package final class TextControlSelection: Equatable, Sendable {
    package enum Direction: String, Sendable {
        case none, forward, backward
    }

    package enum Mode: String, Sendable {
        case select, start, end, preserve
    }

    package let range: Range<Int>
    package let direction: Direction

    fileprivate let marked: Range<Int>?

    package init(range: Range<Int>, direction: Direction = .none, marked: Range<Int>? = nil) {
        self.range = range
        self.direction = direction
        self.marked = marked
    }

    package static func == (lhs: TextControlSelection, rhs: TextControlSelection) -> Bool {
        lhs.range == rhs.range && lhs.direction == rhs.direction && lhs.marked == rhs.marked
    }

    static let initial = TextControlSelection(range: 0..<0)
}

extension Node {
    package var isTextEntryControl: Bool {
        guard namespace == .html else { return false }
        if tag == "textarea" { return true }
        guard tag == "input" else { return false }
        let type = inputType
        return type == "email" || type == "number" || Self.supportsTextSelection(type)
    }

    static func supportsTextSelection(_ type: String) -> Bool {
        switch type {
        case "text", "search", "tel", "url", "password": return true
        default: return false
        }
    }

    // Email and number fields have a caret but expose no selection offsets to script.
    package var exposedTextSelection: TextControlSelection? {
        tag == "input" && !Self.supportsTextSelection(inputType) ? nil : textSelection
    }

    /// Changing the marked span alone repaints the field without moving the
    /// selection or queuing a selectionchange event.
    package var markedTextRange: Range<Int>? {
        get { selectionState?.marked }
        set {
            let current = selectionState ?? .initial
            guard newValue != current.marked else { return }
            selectionState = TextControlSelection(
                range: current.range,
                direction: current.direction,
                marked: newValue
            )
            textControlChanged()
        }
    }

    package var textSelection: TextControlSelection? {
        get { isTextEntryControl ? selectionState ?? .initial : nil }
        set {
            if let newValue {
                setTextSelection(
                    start: newValue.range.lowerBound,
                    end: newValue.range.upperBound,
                    direction: newValue.direction
                )
            } else {
                updateSelection(.initial, explicit: false)
            }
        }
    }

    package func setTextSelection(
        start: Int,
        end: Int,
        direction: TextControlSelection.Direction = .none,
        userInitiated: Bool = false
    ) {
        guard isTextEntryControl else { return }
        let upper = min(max(0, end), editingValue.utf16Count)
        let lower = min(max(0, start), upper)
        updateSelection(
            TextControlSelection(range: lower..<upper, direction: direction),
            explicit: !userInitiated || lower != upper,
            repaint: true
        )
    }

    /// Native edits may include an incomplete number in the editor.
    /// Only the script API explicitly requests a new selection after replacement.
    /// Returns false if the control rejected the replacement.
    @discardableResult
    package func replaceControlText(
        _ replacement: DOMString,
        in range: Range<Int>,
        mode: TextControlSelection.Mode? = nil
    ) -> Bool {
        guard let current = textSelection else { return false }
        var units = editingValue.utf16
        let replaced = range.clamped(to: units.indices)
        let insertion = replacement.utf16
        units.replaceSubrange(replaced, with: insertion)
        guard
            let changed = writeControlText(
                DOMString(utf16: units),
                moveCursor: false,
                userEdited: mode == nil
            )
        else { return false }

        let start = replaced.lowerBound
        let newEnd = start + insertion.count
        guard let mode else {
            let caret = min(editingValue.utf16Count, newEnd)
            let collapsed = TextControlSelection(range: caret..<caret)
            updateSelection(collapsed, explicit: false, repaint: !changed)
            return true
        }
        switch mode {
        case .select: setTextSelection(start: start, end: newEnd)
        case .start: setTextSelection(start: start, end: start)
        case .end: setTextSelection(start: newEnd, end: newEnd)
        case .preserve:
            // Offsets beyond the replaced text track the length difference.
            // An endpoint inside it snaps to the corresponding inserted edge.
            func adjust(_ offset: Int, edge: Int) -> Int {
                if offset > replaced.upperBound { return offset + newEnd - replaced.upperBound }
                return offset > start ? edge : offset
            }
            setTextSelection(
                start: adjust(current.range.lowerBound, edge: start),
                end: adjust(current.range.upperBound, edge: newEnd)
            )
        }
        return true
    }

    /// A changed value assigned via the IDL setter moves the caret to the end.
    func moveTextCursorToEnd() {
        guard isTextEntryControl else { return }
        let end = editingValue.utf16Count
        updateSelection(TextControlSelection(range: end..<end), explicit: false)
    }

    /// Changes to markup defaults or input type only constrain existing offsets.
    package func clampTextSelection() {
        guard let selectionState else { return }
        guard isTextEntryControl else {
            self.selectionState = nil
            return
        }
        let length = editingValue.utf16Count
        guard selectionState.range.upperBound > length else { return }
        let range = min(selectionState.range.lowerBound, length)..<length
        updateSelection(
            TextControlSelection(range: range, direction: selectionState.direction),
            explicit: false
        )
    }

    private func updateSelection(_ selection: TextControlSelection, explicit: Bool, repaint: Bool = false) {
        let next =
            markedTextRange.map {
                TextControlSelection(range: selection.range, direction: selection.direction, marked: $0)
            } ?? selection
        guard next != (selectionState ?? .initial) else { return }
        selectionState = next == .initial ? nil : next
        if repaint { textControlChanged() }
        nodeDocument?.textSelectionDidChange?(self, explicit)
    }
}
