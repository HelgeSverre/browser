import DOM
import Foundation

/// The value at the first user edit is the comparison point for a commit.
/// Merely focusing a control or setting its value from a script never starts one.
final class TextEditing {
    private var uncommittedValue: String?

    func commit(_ field: Node) {
        guard let original = uncommittedValue else { return }
        uncommittedValue = nil
        guard !original.utf8.elementsEqual(field.controlValue.utf8) else { return }
        _ = try? field.dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }

    func handle(
        _ key: KeyboardEventDetails,
        in field: Node,
        focused: () -> Bool
    ) throws -> Bool {
        guard let selection = field.textSelection, focused() else { return false }
        let modifiers = key.modifiers
        if let movement = Movement(key, multiline: field.tag == "textarea") {
            move(movement, in: field, from: selection, extending: modifiers.shiftKey)
            return true
        }
        if modifiers.metaKey && key.key.lowercased() == "a" && !modifiers.ctrlKey && !modifiers.altKey {
            field.setTextSelection(start: 0, end: field.controlValue.utf16.count)
            return true
        }
        guard !modifiers.ctrlKey, !modifiers.metaKey else { return false }
        let edit: Edit
        switch key.key {
        case "Enter":
            guard field.tag == "textarea" else {
                commit(field)
                return true
            }
            edit = .lineBreak
        case "Backspace": edit = .delete(backward: true)
        case "Delete": edit = .delete(backward: false)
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
        case lineBreak
        case delete(backward: Bool)

        var event: InputEventDetails {
            switch self {
            case .insert(let text): InputEventDetails(data: text, inputType: "insertText")
            case .lineBreak: InputEventDetails(data: nil, inputType: "insertLineBreak")
            case .delete(let backward):
                InputEventDetails(
                    data: nil,
                    inputType: backward ? "deleteContentBackward" : "deleteContentForward"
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
        let replacement: String
        switch edit {
        case .delete(let backward):
            replacement = ""
            if range.isEmpty {
                let offset = range.lowerBound
                let other = Self.adjacentOffset(to: offset, in: value, backward: backward)
                guard offset != other else { return }
                range = min(offset, other)..<max(offset, other)
            }
        case .lineBreak: replacement = "\n"
        case .insert(let text): replacement = text
        }

        if !replacement.isEmpty, let attribute = field["maxlength"],
            let limit = Int(attribute), limit >= 0,
            value.utf16.count - range.count + replacement.utf16.count > limit
        {
            return
        }
        let result = (value as NSString).replacingCharacters(in: NSRange(range), with: replacement)
        field.setControlValue(result)
        let end = range.lowerBound + replacement.utf16.count
        field.setTextSelection(start: end, end: end)
        guard !value.utf8.elementsEqual(field.controlValue.utf8) else { return }
        if uncommittedValue == nil { uncommittedValue = value }
        try field.dispatchInput(details)
    }

    private enum Movement {
        case left, right, start, end, lineStart, lineEnd

        init?(_ key: KeyboardEventDetails, multiline: Bool) {
            guard !key.modifiers.ctrlKey else { return nil }
            switch key.key {
            case "ArrowLeft": self = key.modifiers.metaKey ? .lineStart : .left
            case "ArrowRight": self = key.modifiers.metaKey ? .lineEnd : .right
            case "Home": self = key.modifiers.metaKey ? .start : .lineStart
            case "End": self = key.modifiers.metaKey ? .end : .lineEnd
            case "ArrowUp" where !multiline || key.modifiers.metaKey: self = .start
            case "ArrowDown" where !multiline || key.modifiers.metaKey: self = .end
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
        let value = field.controlValue
        let range = selection.range
        let active = selection.direction == .backward ? range.lowerBound : range.upperBound
        let anchor = selection.direction == .backward ? range.upperBound : range.lowerBound
        let target: Int
        switch movement {
        case .left, .right:
            let backward = movement == .left
            if !extending && !range.isEmpty {
                target = backward ? range.lowerBound : range.upperBound
            } else {
                target = Self.adjacentOffset(to: active, in: value, backward: backward)
            }
        case .start: target = 0
        case .end: target = value.utf16.count
        case .lineStart:
            let prefix = value.utf16.prefix(active)
            target = active - prefix.reversed().prefix { $0 != 10 }.count
        case .lineEnd:
            target = active + value.utf16.dropFirst(active).prefix { $0 != 10 }.count
        }
        guard extending, target != anchor else {
            field.setTextSelection(start: target, end: target)
            return
        }
        field.setTextSelection(
            start: min(anchor, target),
            end: max(anchor, target),
            direction: target < anchor ? .backward : .forward
        )
    }

    /// Arrow keys and deletion cross one user-perceived character, while the
    /// DOM selection API and AppKit both report UTF-16 positions.
    private static func adjacentOffset(to offset: Int, in value: String, backward: Bool) -> Int {
        let text = value as NSString
        let index = backward ? offset - 1 : offset
        guard index >= 0, index < text.length else { return offset }
        let cluster = text.rangeOfComposedCharacterSequence(at: index)
        return backward ? cluster.location : NSMaxRange(cluster)
    }
}
