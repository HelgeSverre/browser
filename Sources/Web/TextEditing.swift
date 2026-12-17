import DOM
import Foundation
import Layout

/// The value at the first user edit is the comparison point for a commit.
/// Merely focusing a control or setting its value from a script never starts one.
final class TextEditing {
    weak var geometry: ClientGeometry?
    weak var scrollOffsets: ElementScrollOffsets?
    private var uncommittedValue: String?
    private var preferredX: Double?
    private var dragAnchor: Range<Int>?
    private var granularity = TextGranularity.character

    /// Resolve once against the next layout of the edited value, before a
    /// synchronous geometry read or paint. Script selections preserve scroll.
    func revealCaret(in field: Node) {
        scrollOffsets?.caretToReveal = field
    }

    func commit(_ field: Node) {
        preferredX = nil
        granularity = .character
        dragAnchor = nil
        guard let original = uncommittedValue else { return }
        uncommittedValue = nil
        guard !original.utf8.elementsEqual(field.controlValue.utf8) else { return }
        _ = try? field.dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }

    func point(_ mouse: MouseEventDetails, in field: Node, dragging: Bool) {
        guard let current = field.textSelection, !dragging || dragAnchor != nil else { return }
        let point = CGPoint(x: mouse.clientX, y: mouse.clientY)
        guard let offset = geometry?.measureText({ $0.textControlPosition(in: field, at: point, scroll: $1) })
        else { return }
        preferredX = nil
        if !dragging && !mouse.modifiers.shiftKey {
            switch mouse.detail {
            case 2: granularity = .word
            case 3...: granularity = .paragraph
            default: granularity = .character
            }
        }
        let hit: Range<Int>
        if granularity == .character {
            hit = offset..<offset
        } else if field.isPasswordField {
            // The mask is one uninterrupted run regardless of the underlying separators.
            hit = 0..<field.controlValue.utf16.count
        } else {
            hit = granularity.range(containing: offset, in: field.controlValue)
        }
        if !dragging {
            if mouse.modifiers.shiftKey {
                // Extend the nearer edge, keeping the unit from the preceding click.
                let range = current.range
                let anchor =
                    offset - range.lowerBound < range.upperBound - offset
                    ? range.upperBound : range.lowerBound
                dragAnchor = anchor..<anchor
            } else {
                dragAnchor = hit
            }
        }
        guard let anchor = dragAnchor else { return }
        if hit.lowerBound < anchor.lowerBound {
            select(field, from: anchor.upperBound, to: hit.lowerBound)
        } else {
            select(field, from: anchor.lowerBound, to: hit.upperBound)
        }
    }

    func endDrag() {
        dragAnchor = nil
    }

    /// Commands originate at the focused editor. Copy and cut return plain
    /// text to the native caller only for the lifetime of this one action.
    func perform(
        _ command: DocumentInput.EditingCommand,
        in field: Node,
        focused: () -> Bool
    ) throws -> String? {
        guard focused(), field.isTextEntryControl else { return nil }
        preferredX = nil
        switch command {
        case .selectAll:
            granularity = .character
            field.setTextSelection(start: 0, end: Int.max, userInitiated: true)
            return nil
        case .clipboard(let action):
            guard field.allows(action) else { return nil }
            let result = try field.dispatchClipboardEvent(action)
            guard result.allowed else { return result.text }
            guard focused(), field.allows(action), let range = field.textSelection?.range else { return nil }
            switch action {
            case .paste(let text):
                let insertion = field.normalizedLineBreaks(in: text)
                guard !insertion.isEmpty else { return nil }
                try apply(.paste(insertion), to: field, focused: focused)
                return nil
            case .copy, .cut:
                guard !range.isEmpty else { return nil }
                let value = field.controlValue as NSString
                let text = value.substring(with: NSRange(location: range.lowerBound, length: range.count))
                if case .cut = action { try apply(.cut, to: field, focused: focused) }
                return text
            }
        }
    }

    func handle(
        _ key: KeyboardEventDetails,
        in field: Node,
        focused: () -> Bool
    ) throws -> Bool {
        guard let selection = field.textSelection, focused() else { return false }
        let modifiers = key.modifiers
        if let movement = Movement(key, multiline: field.tag == "textarea") {
            granularity = .character
            move(movement, in: field, from: selection, extending: modifiers.shiftKey)
            return true
        }
        preferredX = nil
        if modifiers.metaKey && key.key.lowercased() == "a" && !modifiers.ctrlKey && !modifiers.altKey {
            _ = try perform(.selectAll, in: field, focused: focused)
            return true
        }
        guard !modifiers.ctrlKey, !modifiers.metaKey || key.key == "Backspace" else { return false }
        let edit: Edit
        switch key.key {
        case "Enter":
            guard field.tag == "textarea" else {
                commit(field)
                return true
            }
            edit = .lineBreak
        case "Backspace", "Delete":
            let unit = selection.range.isEmpty ? HorizontalUnit(modifiers) : .character
            edit = .delete(unit, backward: key.key == "Backspace")
        default:
            guard key.key.count == 1,
                let scalar = key.key.unicodeScalars.first,
                !CharacterSet.controlCharacters.contains(scalar),
                !(0xF700...0xF8FF).contains(scalar.value)
            else { return false }
            edit = .insert(key.key)
        }
        try apply(edit, to: field, focused: focused)
        return true
    }

    private enum Edit {
        case insert(String)
        case paste(String)
        case cut
        case lineBreak
        case delete(HorizontalUnit, backward: Bool)

        var event: InputEventDetails {
            switch self {
            case .insert(let text): InputEventDetails(data: text, inputType: "insertText")
            case .paste(let text): InputEventDetails(data: text, inputType: "insertFromPaste")
            case .cut: InputEventDetails(data: nil, inputType: "deleteByCut")
            case .lineBreak: InputEventDetails(data: nil, inputType: "insertLineBreak")
            case .delete(let unit, let backward):
                InputEventDetails(
                    data: nil,
                    inputType: "delete" + unit.rawValue + (backward ? "Backward" : "Forward")
                )
            }
        }
    }

    private func apply(_ edit: Edit, to field: Node, focused: () -> Bool) throws {
        guard field["readonly"] == nil else { return }
        let details = edit.event
        // A listener can move focus, disable the control, replace its value,
        // change its type or move the selection before the default action runs.
        guard try field.dispatchBeforeInput(details), focused(), field["readonly"] == nil,
            let selection = field.textSelection
        else { return }
        let value = field.controlValue
        var range = selection.range
        var replacement: String
        switch edit {
        case .cut:
            guard !range.isEmpty else { return }
            replacement = ""
        case .delete(let unit, let backward):
            replacement = ""
            if range.isEmpty {
                let offset = range.lowerBound
                let other = destination(unit, from: offset, in: field, backward: backward)
                guard offset != other else { return }
                range = min(offset, other)..<max(offset, other)
            }
        case .lineBreak: replacement = "\n"
        case .insert(let text), .paste(let text): replacement = text
        }

        if !replacement.isEmpty, let attribute = field["maxlength"],
            let limit = Int(attribute), limit >= 0
        {
            let available = limit - (value.utf16.count - range.count)
            if replacement.utf16.count > available {
                guard case .paste = edit, available > 0 else { return }
                var prefix = replacement.utf16.prefix(available)
                if let last = prefix.last, (0xD800...0xDBFF).contains(last) { prefix = prefix.dropLast() }
                guard !prefix.isEmpty else { return }
                replacement = String(decoding: prefix, as: UTF16.self)
            }
        }
        granularity = .character
        field.replaceControlText(replacement, in: range)
        revealCaret(in: field)
        guard !value.utf8.elementsEqual(field.controlValue.utf8) else { return }
        if uncommittedValue == nil { uncommittedValue = value }
        let applied =
            details.data == nil ? details : InputEventDetails(data: replacement, inputType: details.inputType)
        try field.dispatchInput(applied)
    }

    /// Arrow motion and deletion use the same boundary. The raw values name
    /// the corresponding Input Events deletion units.
    private enum HorizontalUnit: String {
        case character = "Content"
        case word = "Word"
        case line = "SoftLine"

        init(_ modifiers: DOMEventModifiers) {
            self = modifiers.metaKey ? .line : modifiers.altKey ? .word : .character
        }
    }

    private func destination(_ unit: HorizontalUnit, from offset: Int, in field: Node, backward: Bool) -> Int
    {
        let value = field.controlValue
        switch unit {
        case .character:
            return TextGranularity.character.destination(from: offset, in: value, backward: backward)
        case .word:
            if field.isPasswordField { return backward ? 0 : value.utf16.count }
            return TextGranularity.word.destination(from: offset, in: value, backward: backward)
        case .line:
            guard field.tag == "textarea" else { return backward ? 0 : value.utf16.count }
            if let caret = geometry?.measureText({ layout, scroll in
                layout.textControlPosition(in: field, from: offset, movingByLines: 0, scroll: scroll)
            }) {
                return backward ? caret.lineRange.lowerBound : caret.lineRange.upperBound
            }
            // Without a presentation there are only hard line breaks.
            let range = TextGranularity.paragraph.range(containing: offset, in: value)
            if backward { return range.lowerBound }
            let end = range.upperBound
            if end > offset && (value as NSString).character(at: end - 1) == 10 { return end - 1 }
            return end
        }
    }

    private enum Movement {
        case horizontal(HorizontalUnit, backward: Bool)
        case vertical(Int)
        case paragraph(backward: Bool)
        case document(backward: Bool)

        init?(_ key: KeyboardEventDetails, multiline: Bool) {
            let modifiers = key.modifiers
            guard !modifiers.ctrlKey else { return nil }
            switch key.key {
            case "ArrowLeft", "ArrowRight":
                self = .horizontal(HorizontalUnit(modifiers), backward: key.key == "ArrowLeft")
            case "Home", "End":
                let backward = key.key == "Home"
                self =
                    modifiers.metaKey ? .document(backward: backward) : .horizontal(.line, backward: backward)
            case "ArrowUp", "ArrowDown":
                let backward = key.key == "ArrowUp"
                if !multiline || modifiers.metaKey {
                    self = .document(backward: backward)
                } else if modifiers.altKey {
                    self = .paragraph(backward: backward)
                } else {
                    self = .vertical(backward ? -1 : 1)
                }
            default: return nil
            }
        }
    }

    private func move(
        _ movement: Movement,
        in field: Node,
        from selection: TextControlSelection,
        extending: Bool
    ) {
        let active = selection.extent
        let target: Int
        var goal: Double?
        switch movement {
        case .horizontal(let unit, let backward):
            if unit == .character, !extending, !selection.range.isEmpty {
                target = backward ? selection.range.lowerBound : selection.range.upperBound
            } else {
                target = destination(unit, from: active, in: field, backward: backward)
            }
        case .document(let backward):
            target = backward ? 0 : field.controlValue.utf16.count
        case .paragraph(let backward):
            target = TextGranularity.paragraph.destination(
                from: active,
                in: field.controlValue,
                backward: backward
            )
        case .vertical(let step):
            guard
                let caret = geometry?.measureText({ layout, scroll in
                    layout.textControlPosition(
                        in: field,
                        from: active,
                        movingByLines: step,
                        preferredX: preferredX,
                        scroll: scroll
                    )
                })
            else { return }
            target = caret.offset
            goal = caret.preferredX
        }
        preferredX = goal
        select(field, from: extending ? selection.anchor : target, to: target)
    }

    private func select(_ field: Node, from anchor: Int, to target: Int) {
        let previous = field.textSelection
        let direction: TextControlSelection.Direction =
            target == anchor ? .none : target < anchor ? .backward : .forward
        field.setTextSelection(
            start: min(anchor, target),
            end: max(anchor, target),
            direction: direction,
            userInitiated: true
        )
        if field.textSelection != previous { revealCaret(in: field) }
    }
}

extension Node {
    fileprivate func allows(_ action: ClipboardAction) -> Bool {
        guard isTextEntryControl, !isDisabledFormControl else { return false }
        switch action {
        case .copy: return !isPasswordField
        case .cut: return self["readonly"] == nil && !isPasswordField
        case .paste: return self["readonly"] == nil
        }
    }
}

extension TextControlSelection {
    var anchor: Int { direction == .backward ? range.upperBound : range.lowerBound }
    var extent: Int { direction == .backward ? range.lowerBound : range.upperBound }
}
