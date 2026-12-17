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
    private var dragAnchor: Int?

    /// Resolve once against the next layout of the edited value, before a
    /// synchronous geometry read or paint. Script selections preserve scroll.
    func revealCaret(in field: Node) {
        scrollOffsets?.caretToReveal = field
    }

    func commit(_ field: Node) {
        preferredX = nil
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
        if !dragging {
            dragAnchor = mouse.modifiers.shiftKey ? current.anchor : offset
        }
        select(field, from: dragAnchor ?? offset, to: offset)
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
            move(movement, in: field, from: selection, extending: modifiers.shiftKey)
            return true
        }
        preferredX = nil
        if modifiers.metaKey && key.key.lowercased() == "a" && !modifiers.ctrlKey && !modifiers.altKey {
            _ = try perform(.selectAll, in: field, focused: focused)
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
        case paste(String)
        case cut
        case lineBreak
        case delete(backward: Bool)

        var event: InputEventDetails {
            switch self {
            case .insert(let text): InputEventDetails(data: text, inputType: "insertText")
            case .paste(let text): InputEventDetails(data: text, inputType: "insertFromPaste")
            case .cut: InputEventDetails(data: nil, inputType: "deleteByCut")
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
        var replacement: String
        switch edit {
        case .cut:
            guard !range.isEmpty else { return }
            replacement = ""
        case .delete(let backward):
            replacement = ""
            if range.isEmpty {
                let offset = range.lowerBound
                let other = Self.adjacentOffset(to: offset, in: value, backward: backward)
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
        field.replaceControlText(replacement, in: range)
        revealCaret(in: field)
        guard !value.utf8.elementsEqual(field.controlValue.utf8) else { return }
        if uncommittedValue == nil { uncommittedValue = value }
        let applied =
            details.data == nil ? details : InputEventDetails(data: replacement, inputType: details.inputType)
        try field.dispatchInput(applied)
    }

    private enum Movement {
        case left, right, up, down, start, end, lineStart, lineEnd

        init?(_ key: KeyboardEventDetails, multiline: Bool) {
            guard !key.modifiers.ctrlKey else { return nil }
            switch key.key {
            case "ArrowLeft": self = key.modifiers.metaKey ? .lineStart : .left
            case "ArrowRight": self = key.modifiers.metaKey ? .lineEnd : .right
            case "Home": self = key.modifiers.metaKey ? .start : .lineStart
            case "End": self = key.modifiers.metaKey ? .end : .lineEnd
            case "ArrowUp": self = multiline && !key.modifiers.metaKey ? .up : .start
            case "ArrowDown": self = multiline && !key.modifiers.metaKey ? .down : .end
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
        let active = selection.extent
        if movement != .up && movement != .down { preferredX = nil }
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
        case .up, .down:
            let step = movement == .up ? -1 : 1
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
            preferredX = caret.preferredX
        case .lineStart:
            let prefix = value.utf16.prefix(active)
            target = active - prefix.reversed().prefix { $0 != 10 }.count
        case .lineEnd:
            target = active + value.utf16.dropFirst(active).prefix { $0 != 10 }.count
        }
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
