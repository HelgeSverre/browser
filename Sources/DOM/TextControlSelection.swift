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

    package init(range: Range<Int>, direction: Direction = .none) {
        self.range = range
        self.direction = direction
    }

    package static func == (lhs: TextControlSelection, rhs: TextControlSelection) -> Bool {
        lhs.range == rhs.range && lhs.direction == rhs.direction
    }

    static let initial = TextControlSelection(range: 0..<0)
}

extension Node {
    private var supportsTextSelection: Bool {
        guard namespace == .html else { return false }
        if tag == "textarea" { return true }
        guard tag == "input" else { return false }
        switch inputType {
        case "text", "search", "tel", "url", "password": return true
        default: return false
        }
    }

    package var textSelection: TextControlSelection? {
        get { supportsTextSelection ? selectionState ?? .initial : nil }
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
        direction: TextControlSelection.Direction = .none
    ) {
        guard supportsTextSelection else { return }
        let upper = min(max(0, end), controlValue.utf16.count)
        let lower = min(max(0, start), upper)
        updateSelection(TextControlSelection(range: lower..<upper, direction: direction), explicit: true)
    }

    /// HTML setRangeText operates on the normalized API value, even if a
    /// textarea's raw value contains carriage returns.
    package func replaceControlText(
        _ replacement: String,
        in range: Range<Int>,
        mode: TextControlSelection.Mode
    ) {
        guard let current = textSelection else { return }
        var units = Array(controlValue.utf16)
        let replaced = range.clamped(to: units.indices)
        units.replaceSubrange(replaced, with: replacement.utf16)
        writeControlText(String(decoding: units, as: UTF16.self), moveCursor: false)

        let start = replaced.lowerBound
        let newEnd = start + replacement.utf16.count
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
    }

    /// A changed value assigned via the IDL setter moves the caret to the end.
    func moveTextCursorToEnd() {
        guard supportsTextSelection else { return }
        let end = controlValue.utf16.count
        updateSelection(TextControlSelection(range: end..<end), explicit: false)
    }

    /// Changes to markup defaults or input type only constrain existing offsets.
    package func clampTextSelection() {
        guard let selectionState else { return }
        guard supportsTextSelection else {
            self.selectionState = nil
            return
        }
        let length = controlValue.utf16.count
        guard selectionState.range.upperBound > length else { return }
        let range = min(selectionState.range.lowerBound, length)..<length
        updateSelection(
            TextControlSelection(range: range, direction: selectionState.direction),
            explicit: false
        )
    }

    private func updateSelection(_ selection: TextControlSelection, explicit: Bool) {
        guard selection != (selectionState ?? .initial) else { return }
        selectionState = selection == .initial ? nil : selection
        if explicit { formControlStateChanged() }
        nodeDocument?.textSelectionDidChange?(self, explicit)
    }
}
