import AppKit
import Layout
import Web

/// The input manager may query the new selection or send another replacement
/// inside the same key interpretation, before the document actor can reply.
struct PendingTextInput {
    let id = UUID()
    let target: ObjectIdentifier
    let selection: Range<Int>
    let marked: Range<Int>?
    let value: String?
}

extension Viewport: @MainActor NSTextInputClient {
    private var editor: FocusTarget.TextInput? {
        guard acceptsNativeInput, let editor = focusedTextControl?.textInput, editor.editable else {
            return nil
        }
        return editor
    }

    private var pendingEdit: PendingTextInput? {
        pendingText?.target == focusedTargetID ? pendingText : nil
    }

    private var surroundingText: String? {
        guard let editor, !editor.secure else { return nil }
        return pendingEdit?.value ?? editor.value
    }

    func selectedRange() -> NSRange {
        guard let editor else { return .missing }
        return NSRange(pendingEdit?.selection ?? editor.selection)
    }

    func markedRange() -> NSRange {
        guard let editor else { return .missing }
        let range = pendingEdit.map { $0.marked } ?? editor.marked
        return range.map(NSRange.init) ?? .missing
    }

    func hasMarkedText() -> Bool { markedRange().location != NSNotFound }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        replace(string, selected: selectedRange, replacing: replacementRange)
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        replace(string, selected: nil, replacing: replacementRange)
    }

    private func replace(_ string: Any, selected: NSRange?, replacing replacement: NSRange) {
        guard let target = focusedTargetID, editor != nil,
            let text = (string as? NSAttributedString)?.string ?? (string as? String)
        else { return }
        let composing = hasMarkedText()
        let range =
            replacement.location == NSNotFound ? (composing ? markedRange() : selectedRange()) : replacement
        let count = text.utf16.count
        guard range.location >= 0, range.location != NSNotFound, range.length >= 0,
            max(range.length, count) <= Int.max - range.location
        else { return }
        let start = range.location
        let original = surroundingText as NSString?
        if let original, NSMaxRange(range) > original.length { return }
        let value = original?.replacingCharacters(in: range, with: text)
        let end = start + count
        let explicit = replacement.location == NSNotFound ? nil : Range(range)
        if let selected {
            guard composing || !text.isEmpty else { return }
            let local = selected.clipped(to: count) ?? (count..<count)
            let update = PendingTextInput(
                target: target,
                selection: (start + local.lowerBound)..<(start + local.upperBound),
                marked: text.isEmpty ? nil : start..<end,
                value: value
            )
            sendText(.mark(text, selected: local, replacing: explicit, continuing: composing), update: update)
        } else {
            let update = PendingTextInput(target: target, selection: end..<end, marked: nil, value: value)
            sendText(.insert(text, replacing: explicit, composing: composing), update: update)
        }
    }

    func unmarkText() {
        guard hasMarkedText(), let target = focusedTargetID, let selection = Range(selectedRange()) else {
            return
        }
        sendText(
            .unmark,
            update: PendingTextInput(
                target: target,
                selection: selection,
                marked: nil,
                value: surroundingText
            )
        )
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
        -> NSAttributedString?
    {
        actualRange?.pointee = .missing
        guard let value = surroundingText as NSString?, let clipped = range.clipped(to: value.length)
        else { return nil }
        let actual =
            clipped.isEmpty
            ? NSRange(clipped) : value.rangeOfComposedCharacterSequences(for: NSRange(clipped))
        actualRange?.pointee = actual
        return NSAttributedString(string: value.substring(with: actual))
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = .missing
        guard let window, let editor, let zoom = frameData?.request.zoom,
            let line = editor.lines.last(where: { ($0.stops.first?.offset ?? 0) <= range.location }),
            let first = line.stops.last(where: { $0.offset <= range.location }),
            let last = line.stops.last,
            let clipped = range.clipped(to: last.offset),
            let end = line.stops.first(where: {
                $0.offset >= (clipped.isEmpty ? first.offset : clipped.upperBound)
            })
        else { return .zero }
        actualRange?.pointee = NSRange(first.offset..<end.offset)
        let rect = CGRect(
            x: editor.origin.x + min(first.x, end.x),
            y: editor.origin.y + line.top,
            width: abs(end.x - first.x),
            height: line.height
        )
        return window.convertToScreen(convert(zoom.viewRect(for: rect), to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let window, let editor, let zoom = frameData?.request.zoom else { return NSNotFound }
        let css = zoom.cssPoint(for: convert(window.convertPoint(fromScreen: point), from: nil))
        let x = css.x - editor.origin.x
        let y = css.y - editor.origin.y
        guard let line = editor.lines.first(where: { y >= $0.top && y < $0.top + $0.height }) else {
            return NSNotFound
        }
        for (start, end) in zip(line.stops, line.stops.dropFirst()) {
            if start.x <= x && x < end.x || start.x >= x && x > end.x { return start.offset }
        }
        return NSNotFound
    }
}

extension NSRange {
    fileprivate static let missing = NSRange(location: NSNotFound, length: 0)

    fileprivate func clipped(to count: Int) -> Range<Int>? {
        guard location != NSNotFound, location >= 0, length >= 0, location <= count else { return nil }
        return location..<(location + min(length, count - location))
    }
}
