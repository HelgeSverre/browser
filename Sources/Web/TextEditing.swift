import DOM
import Foundation
import Layout

/// The value at the first user edit is the comparison point for a commit.
/// Merely focusing a control or setting its value from a script never starts one.
final class TextEditing {
    weak var geometry: ClientGeometry?
    weak var scrollOffsets: ElementScrollOffsets?
    var onHostEdit: (() -> Void)?
    private var uncommittedValue: DOMString?
    private var preferredX: Double?
    private var dragAnchor: Range<Int>?
    private var granularity = TextGranularity.character

    /// Resolve once against the next layout of the edited value, before a
    /// synchronous geometry read or paint. Script selections preserve scroll.
    func revealCaret(in field: Node) {
        scrollOffsets?.caretToReveal = field
    }

    private struct HostSnapshot: Equatable {
        struct Item: Equatable {
            enum Kind {
                case text(String)
                case comment(String)
                case element(
                    tag: String,
                    namespace: NodeNamespace,
                    attributes: AttributeList,
                    children: [Item]
                )
            }
            let kind: Kind

            static func == (lhs: Item, rhs: Item) -> Bool {
                switch (lhs.kind, rhs.kind) {
                case (.text(let a), .text(let b)):
                    return a == b
                case (.comment(let a), .comment(let b)):
                    return a == b
                case (.element(let t1, let n1, let a1, let c1), .element(let t2, let n2, let a2, let c2)):
                    return t1 == t2 && n1 == n2 && c1 == c2 && attributesEqual(a1, a2)
                default:
                    return false
                }
            }
        }

        let items: [Item]

        static func capture(_ host: Node) -> HostSnapshot {
            HostSnapshot(items: host.children.map(captureNode))
        }

        func restore(into host: Node) {
            Self.reconcile(children: host.children, with: items, parent: host)
        }

        private static func captureNode(_ node: Node) -> Item {
            if node.isText { return Item(kind: .text(node.data)) }
            if node.tag == "#comment" { return Item(kind: .comment(node.data)) }
            return Item(
                kind: .element(
                    tag: node.tag,
                    namespace: node.namespace,
                    attributes: node.attributeList,
                    children: node.children.map(captureNode)
                )
            )
        }

        private static func buildNode(_ item: Item) -> Node {
            switch item.kind {
            case .text(let text):
                return Node(tag: "#text", data: text)
            case .comment(let data):
                return Node(tag: "#comment", data: data)
            case .element(let tag, let namespace, let attributes, let children):
                let node = Node(tag: tag, namespace: namespace, attributes: attributes)
                for child in children { _ = node.append(buildNode(child)) }
                return node
            }
        }

        private static func attributesEqual(_ lhs: AttributeList, _ rhs: AttributeList) -> Bool {
            lhs.entries.count == rhs.entries.count
                && zip(lhs.entries, rhs.entries).allSatisfy {
                    $0.name == $1.name && $0.domValue == $1.domValue
                }
        }

        private static func matches(_ node: Node, _ item: Item) -> Bool {
            switch item.kind {
            case .text: return node.isText
            case .comment: return node.tag == "#comment"
            case .element(let tag, let namespace, let attributes, _):
                return node.tag == tag && node.namespace == namespace
                    && attributesEqual(node.attributeList, attributes)
            }
        }

        private static func reconcile(children: [Node], with target: [Item], parent: Node) {
            if children.count == target.count,
                zip(children, target).allSatisfy({ matches($0, $1) })
            {
                for (node, item) in zip(children, target) {
                    switch item.kind {
                    case .text(let text), .comment(let text):
                        if node.data != text { node.data = text }
                    case .element(_, _, _, let subitems):
                        reconcile(children: node.children, with: subitems, parent: node)
                    }
                }
                return
            }
            for child in children { _ = parent.remove(child) }
            for item in target { _ = parent.append(buildNode(item)) }
        }
    }

    private final class HostHistory {
        weak var host: Node?
        var undo: [HostSnapshot] = []
        var redo: [HostSnapshot] = []
        init(host: Node) { self.host = host }
    }

    private var hostHistories: [ObjectIdentifier: HostHistory] = [:]

    private func history(for host: Node) -> HostHistory {
        let id = ObjectIdentifier(host)
        if let existing = hostHistories[id], existing.host === host {
            return existing
        }
        // Reap detached hosts opportunistically without imposing a cap on live hosts.
        if hostHistories.count > 16 {
            hostHistories = hostHistories.filter { $0.value.host != nil }
        }
        let created = HostHistory(host: host)
        hostHistories[id] = created
        return created
    }

    private func recordHostMutation(for host: Node, before: HostSnapshot) {
        let stack = history(for: host)
        stack.undo.append(before)
        stack.redo.removeAll()
    }

    private struct Composition {
        let isEditingHost: Bool
        let value: DOMString
        let hostSnapshot: HostSnapshot?
        let preCompositionSnapshot: HostSnapshot?
        let text: String
        let markedRange: Range<Int>?

        init(value: DOMString, text: String) {
            self.isEditingHost = false
            self.value = value
            self.hostSnapshot = nil
            self.preCompositionSnapshot = nil
            self.text = text
            self.markedRange = nil
        }

        init(
            hostSnapshot: HostSnapshot,
            preCompositionSnapshot: HostSnapshot,
            text: String,
            markedRange: Range<Int>?
        ) {
            self.isEditingHost = true
            self.value = .unicode("")
            self.hostSnapshot = hostSnapshot
            self.preCompositionSnapshot = preCompositionSnapshot
            self.text = text
            self.markedRange = markedRange
        }
    }

    private var composition: Composition?

    func reconcileComposition(in field: Node) {
        guard let composition else { return }
        if composition.isEditingHost {
            guard field.isEditable, field.markedTextRange != nil,
                composition.hostSnapshot == HostSnapshot.capture(field)
            else {
                finishComposition(in: field)
                return
            }
            return
        }
        guard let selection = field.textSelection?.range, field["readonly"] == nil,
            let marked = field.markedTextRange, selection.clamped(to: marked) == selection,
            composition.value == field.domControlValue
        else {
            finishComposition(in: field)
            return
        }
    }

    private func finishComposition(in field: Node) {
        guard let result = composition else { return }
        composition = nil
        field.markedTextRange = nil
        if result.isEditingHost, let before = result.preCompositionSnapshot,
            HostSnapshot.capture(field) != before
        {
            recordHostMutation(for: field, before: before)
        }
        _ = try? field.dispatchComposition(.end, data: result.text)
    }

    /// AppKit's selection is relative to the new text. A replacement, when
    /// supplied, is an absolute UTF-16 range in the focused editing host.
    private func compose(
        _ string: String,
        selected: Range<Int>?,
        replacing replacement: Range<Int>?,
        in field: Node,
        focused: () -> Bool
    ) throws {
        guard let selection = field.textSelection, field["readonly"] == nil else { return }
        let text = field.normalizedLineBreaks(in: string)
        let value = field.domControlValue
        let range = replacement ?? field.markedTextRange ?? selection.range
        guard range.lowerBound >= 0, range.upperBound <= value.utf16Count else { return }
        if composition == nil {
            guard !text.isEmpty else { return }
            let original =
                field.isPasswordField ? "" : (value.text as NSString).substring(with: NSRange(range))
            composition = Composition(value: value, text: "")
            guard try field.dispatchComposition(.start, data: original) else {
                finishComposition(in: field)
                return
            }
        }
        func canContinue() -> Bool {
            guard composition != nil, focused(), field.isTextEntryControl, field["readonly"] == nil,
                field.domControlValue == value
            else {
                finishComposition(in: field)
                return false
            }
            return true
        }
        guard canContinue() else { return }
        let count = text.utf16.count
        if count > 0, let available = field.availableLength(replacing: range), count > available {
            finishComposition(in: field)
            return
        }
        // Input Events Level 2 §7. Every update has an uncancelable pair
        // around the mutation. Unmarking alone never inserts a second copy.
        let details = InputEventDetails(data: text, inputType: "insertCompositionText", isComposing: true)
        try field.dispatchComposition(.update, data: text)
        guard canContinue(), try field.dispatchBeforeInput(details), canContinue() else { return }
        field.replaceControlText(.unicode(text), in: range)
        let start = min(range.lowerBound, field.domControlValue.utf16Count)
        let end = min(start + count, field.domControlValue.utf16Count)
        field.markedTextRange = start..<end
        if let selected {
            let selection = selected.clamped(to: 0..<(end - start))
            field.setTextSelection(
                start: start + selection.lowerBound,
                end: start + selection.upperBound,
                userInitiated: true
            )
        }
        composition = Composition(value: field.domControlValue, text: text)
        granularity = .character
        revealCaret(in: field)
        if uncommittedValue == nil { uncommittedValue = value }
        field.userActionState.insert(.edited)
        try field.dispatchInput(details)
        if selected == nil || text.isEmpty || !focused() {
            finishComposition(in: field)
        } else {
            reconcileComposition(in: field)
        }
    }

    func commit(_ field: Node) {
        finishComposition(in: field)
        preferredX = nil
        granularity = .character
        dragAnchor = nil
        guard let original = uncommittedValue else { return }
        uncommittedValue = nil
        // A reset since the last edit leaves nothing for the user to commit.
        if field.userActionState.remove(.edited) != nil { field.userActionState.insert(.interacted) }
        guard original != field.domControlValue else { return }
        _ = try? field.dispatchEvent(DOMEvent(type: "change", bubbles: true))
    }

    func point(_ mouse: MouseEventDetails, in field: Node, dragging: Bool) {
        if !dragging { finishComposition(in: field) }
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
            hit = 0..<field.domControlValue.utf16Count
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

    private func composeInEditingHost(
        _ string: String,
        selected: Range<Int>?,
        replacing replacement: Range<Int>?,
        in host: Node,
        focused: () -> Bool
    ) throws {
        guard host.isEditable else { return }
        let text = string.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let preSnapshot: HostSnapshot
        if let current = composition, current.isEditingHost, let initial = current.preCompositionSnapshot {
            preSnapshot = initial
        } else {
            guard !text.isEmpty else { return }
            let before = HostSnapshot.capture(host)
            preSnapshot = before
            composition = Composition(
                hostSnapshot: before,
                preCompositionSnapshot: before,
                text: "",
                markedRange: nil
            )
            guard try host.dispatchComposition(.start, data: "") else {
                finishComposition(in: host)
                return
            }
        }
        func canContinue() -> Bool {
            guard let current = composition, current.isEditingHost,
                focused(), host.isEditable,
                current.hostSnapshot == HostSnapshot.capture(host)
            else {
                finishComposition(in: host)
                return false
            }
            return true
        }
        guard canContinue() else { return }
        let details = InputEventDetails(data: text, inputType: "insertCompositionText", isComposing: true)
        try host.dispatchComposition(.update, data: text)
        guard canContinue(), try host.dispatchBeforeInput(details), canContinue() else { return }

        let previousRange = replacement ?? composition?.markedRange ?? host.markedTextRange
        let newMarked: Range<Int>?
        if let last = host.children.last, last.isText {
            let nsData = last.data as NSString
            if let range = previousRange, range.lowerBound >= 0, range.upperBound <= nsData.length {
                let updated = nsData.replacingCharacters(in: NSRange(range), with: text)
                if updated != last.data { last.data = updated }
                if updated.isEmpty {
                    _ = host.remove(last)
                    newMarked = nil
                } else {
                    newMarked = range.lowerBound..<(range.lowerBound + text.utf16.count)
                }
            } else if !text.isEmpty {
                let start = nsData.length
                last.data += text
                newMarked = start..<(start + text.utf16.count)
            } else {
                newMarked = nil
            }
        } else if !text.isEmpty {
            _ = host.append(Node(tag: "#text", data: text))
            newMarked = 0..<text.utf16.count
        } else {
            newMarked = nil
        }
        host.markedTextRange = newMarked
        composition = Composition(
            hostSnapshot: HostSnapshot.capture(host),
            preCompositionSnapshot: preSnapshot,
            text: text,
            markedRange: newMarked
        )
        onHostEdit?()
        try host.dispatchInput(details)
        if selected == nil || text.isEmpty || !focused() {
            finishComposition(in: host)
        } else {
            reconcileComposition(in: host)
        }
    }

    /// Commands originate at the focused editor. Copy and cut return plain
    /// text to the native caller only for the lifetime of this one action.
    func perform(
        _ command: DocumentInput.EditingCommand,
        in field: Node,
        focused: () -> Bool
    ) throws -> String? {
        guard focused() else { return nil }
        if !field.isTextEntryControl {
            guard field.isEditable else { return nil }
            reconcileComposition(in: field)
            switch command {
            case .mark(let text, let selection, let replacement, let continuing):
                guard continuing == (composition != nil) else { return nil }
                try composeInEditingHost(
                    text,
                    selected: selection,
                    replacing: replacement,
                    in: field,
                    focused: focused
                )
                return nil
            case .insert(let text, let replacement, let composing):
                guard composing == (composition != nil) else { return nil }
                if composing {
                    try composeInEditingHost(
                        text,
                        selected: nil,
                        replacing: replacement,
                        in: field,
                        focused: focused
                    )
                } else if !text.isEmpty {
                    let details = InputEventDetails(data: text, inputType: "insertText")
                    guard try field.dispatchBeforeInput(details), focused(), field.isEditable else {
                        return nil
                    }
                    let before = HostSnapshot.capture(field)
                    if let last = field.children.last, last.isText {
                        last.data += text
                    } else {
                        _ = field.append(Node(tag: "#text", data: text))
                    }
                    recordHostMutation(for: field, before: before)
                    onHostEdit?()
                    try field.dispatchInput(details)
                }
                return nil
            case .unmark:
                finishComposition(in: field)
                return nil
            case .selectAll, .clipboard:
                return nil
            }
        }
        preferredX = nil
        reconcileComposition(in: field)
        switch command {
        case .mark(let text, let selection, let replacement, let continuing):
            guard continuing == (composition != nil) else { return nil }
            try compose(text, selected: selection, replacing: replacement, in: field, focused: focused)
            return nil
        case .insert(let text, let replacement, let composing):
            guard composing == (composition != nil) else { return nil }
            if composing {
                try compose(text, selected: nil, replacing: replacement, in: field, focused: focused)
            } else {
                let insertion = field.normalizedLineBreaks(in: text)
                guard !insertion.isEmpty else { return nil }
                try apply(.insert(insertion), to: field, replacing: replacement, focused: focused)
            }
            return nil
        case .unmark:
            finishComposition(in: field)
            return nil
        case .selectAll:
            finishComposition(in: field)
            guard focused() else { return nil }
            granularity = .character
            field.setTextSelection(start: 0, end: Int.max, userInitiated: true)
            return nil
        case .clipboard(let action):
            let outcome = try performClipboard(action, in: field, focused: focused)
            return outcome.entries.first(where: {
                if case .string("text/plain", _) = $0 { return true }
                return false
            }).flatMap {
                if case .string(_, let value) = $0 { return value }
                return nil
            }
        }
    }

    func performClipboard(
        _ action: ClipboardAction,
        in field: Node,
        focused: () -> Bool
    ) throws -> (handled: Bool, entries: [DataTransfer.Entry]) {
        finishComposition(in: field)
        guard focused(), field.allows(action) else { return (false, []) }
        let result = try field.dispatchClipboardTransfer(action)
        guard result.allowed else { return (true, result.entries) }
        guard focused(), field.allows(action), let range = field.textSelection?.range else {
            return (false, [])
        }
        switch action {
        case .paste, .pasteRich:
            guard let text = action.pasteText else { return (false, []) }
            let insertion = field.normalizedLineBreaks(in: text)
            guard !insertion.isEmpty else { return (false, []) }
            try apply(.paste(insertion), to: field, focused: focused)
            return (true, [])
        case .copy, .cut:
            guard !range.isEmpty else { return (false, []) }
            let value = field.controlValue as NSString
            let text = value.substring(with: NSRange(location: range.lowerBound, length: range.count))
            if case .cut = action { try apply(.cut, to: field, focused: focused) }
            return (true, [.string(type: "text/plain", value: text)])
        }
    }

    func handle(
        _ key: KeyboardEventDetails,
        in field: Node,
        focused: () -> Bool
    ) throws -> Bool {
        if !field.isTextEntryControl {
            guard field.isEditable, focused() else { return false }
            return try handleEditingHost(key, in: field, focused: focused)
        }
        finishComposition(in: field)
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

    private func handleEditingHost(
        _ key: KeyboardEventDetails,
        in host: Node,
        focused: () -> Bool
    ) throws -> Bool {
        let modifiers = key.modifiers
        if (modifiers.metaKey || modifiers.ctrlKey) && !modifiers.altKey {
            let lower = key.key.lowercased()
            let isUndo = lower == "z" && !modifiers.shiftKey
            let isRedo =
                (lower == "z" && modifiers.shiftKey)
                || (lower == "y" && modifiers.ctrlKey && !modifiers.metaKey && !modifiers.shiftKey)
            if isUndo || isRedo {
                finishComposition(in: host)
                guard focused(), host.isEditable else { return true }
                let details = InputEventDetails(
                    data: nil,
                    inputType: isUndo ? "historyUndo" : "historyRedo"
                )
                guard try host.dispatchBeforeInput(details), focused(), host.isEditable else { return true }
                let stack = history(for: host)
                let current = HostSnapshot.capture(host)
                if isUndo {
                    guard let previous = stack.undo.popLast() else { return true }
                    stack.redo.append(current)
                    previous.restore(into: host)
                } else {
                    guard let next = stack.redo.popLast() else { return true }
                    stack.undo.append(current)
                    next.restore(into: host)
                }
                onHostEdit?()
                try host.dispatchInput(details)
                return true
            }
            return false
        }
        guard !modifiers.ctrlKey, !modifiers.metaKey else { return false }
        let edit: Edit
        switch key.key {
        case "Enter":
            edit = .lineBreak
        case "Backspace", "Delete":
            edit = .delete(.character, backward: key.key == "Backspace")
        default:
            guard key.key.count == 1,
                let scalar = key.key.unicodeScalars.first,
                !CharacterSet.controlCharacters.contains(scalar),
                !(0xF700...0xF8FF).contains(scalar.value)
            else { return false }
            edit = .insert(key.key)
        }
        finishComposition(in: host)
        guard focused(), host.isEditable else { return true }
        let details = edit.event
        guard try host.dispatchBeforeInput(details), focused(), host.isEditable else { return true }
        let before = HostSnapshot.capture(host)
        var changed = false
        switch edit {
        case .insert(let text):
            if let last = host.children.last, last.isText {
                last.data += text
            } else {
                _ = host.append(Node(tag: "#text", data: text))
            }
            changed = true
        case .lineBreak:
            _ = host.append(Node(tag: "br", namespace: .html))
            changed = true
        case .delete(_, backward: true):
            if let last = host.children.last {
                if last.isText {
                    if !last.data.isEmpty {
                        last.data.removeLast()
                        if last.data.isEmpty { _ = host.remove(last) }
                        changed = true
                    }
                } else if last.tag == "br" {
                    _ = host.remove(last)
                    changed = true
                }
            }
        case .delete(_, backward: false):
            if let first = host.children.first(where: { !$0.isText || !$0.data.isEmpty }) {
                if first.isText {
                    first.data.removeFirst()
                    if first.data.isEmpty { _ = host.remove(first) }
                    changed = true
                } else if first.tag == "br" {
                    _ = host.remove(first)
                    changed = true
                }
            }
        case .paste, .cut:
            break
        }
        guard changed else { return true }
        recordHostMutation(for: host, before: before)
        onHostEdit?()
        try host.dispatchInput(details)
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

    private func apply(
        _ edit: Edit,
        to field: Node,
        replacing explicitRange: Range<Int>? = nil,
        focused: () -> Bool
    ) throws {
        guard field["readonly"] == nil else { return }
        let details = edit.event
        // A listener can move focus, disable the control, replace its value,
        // change its type or move the selection before the default action runs.
        guard try field.dispatchBeforeInput(details), focused(), field["readonly"] == nil,
            let selection = field.textSelection
        else { return }
        let value = field.domControlValue
        var range = explicitRange ?? selection.range
        guard range.lowerBound >= 0, range.upperBound <= value.utf16Count else { return }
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

        if !replacement.isEmpty, let available = field.availableLength(replacing: range) {
            if replacement.utf16.count > available {
                guard case .paste = edit, available > 0 else { return }
                var prefix = replacement.utf16.prefix(available)
                if let last = prefix.last, (0xD800...0xDBFF).contains(last) { prefix = prefix.dropLast() }
                guard !prefix.isEmpty else { return }
                replacement = String(decoding: prefix, as: UTF16.self)
            }
        }
        granularity = .character
        field.replaceControlText(.unicode(replacement), in: range)
        revealCaret(in: field)
        guard value != field.domControlValue else { return }
        if uncommittedValue == nil { uncommittedValue = value }
        field.userActionState.insert(.edited)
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
            target = backward ? 0 : field.domControlValue.utf16Count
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
    fileprivate func availableLength(replacing range: Range<Int>) -> Int? {
        guard let attribute = self["maxlength"], let limit = Int(attribute), limit >= 0 else { return nil }
        return limit - (domControlValue.utf16Count - range.count)
    }

    fileprivate func allows(_ action: ClipboardAction) -> Bool {
        guard isTextEntryControl, !isDisabledFormControl else { return false }
        switch action {
        case .copy: return !isPasswordField
        case .cut: return self["readonly"] == nil && !isPasswordField
        case .paste, .pasteRich: return self["readonly"] == nil
        }
    }
}

extension TextControlSelection {
    var anchor: Int { direction == .backward ? range.upperBound : range.lowerBound }
    var extent: Int { direction == .backward ? range.lowerBound : range.upperBound }
}
