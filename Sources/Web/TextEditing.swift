import CSS
import DOM
import Foundation
import HTML
import Layout

/// The value at the first user edit is the comparison point for a commit.
/// Merely focusing a control or setting its value from a script never starts one.
final class TextEditing {
    weak var geometry: ClientGeometry?
    weak var scrollOffsets: ElementScrollOffsets?
    let spelling = DocumentSpelling()
    var onHostEdit: (() -> Void)?
    var selectionProvider: (() -> (range: DOMRange?, update: (DOMRange) -> Void))?
    private var uncommittedValue: DOMString?
    private var preferredX: Double?
    private var dragAnchor: Range<Int>?
    private var hostSelectionAnchor: DOMRange.BoundaryPoint?
    private var hostClipboardText = ""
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
            case .element(let tag, let namespace, _, _):
                return node.tag == tag && node.namespace == namespace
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
                    case .element(_, _, let attributes, let subitems):
                        if !attributesEqual(node.attributeList, attributes) {
                            node.attributeList = attributes
                        }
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
        spelling.committedEdit(in: host)
    }

    private func restoreHistory(_ stack: HostHistory, in host: Node, undo: Bool) -> Bool {
        guard let snapshot = undo ? stack.undo.popLast() : stack.redo.popLast() else { return false }
        let current = HostSnapshot.capture(host)
        if undo {
            stack.redo.append(current)
        } else {
            stack.undo.append(current)
        }
        snapshot.restore(into: host)
        spelling.committedEdit(in: host)
        return true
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
            composition.value == field.editingValue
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
        let value = field.editingValue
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
                field.editingValue == value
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
        let previous = uncommittedValue ?? field.domControlValue
        guard field.replaceControlText(.unicode(text), in: range) else {
            finishComposition(in: field)
            return
        }
        let start = min(range.lowerBound, field.editingValue.utf16Count)
        let end = min(start + count, field.editingValue.utf16Count)
        field.markedTextRange = start..<end
        if let selected {
            let selection = selected.clamped(to: 0..<(end - start))
            field.setTextSelection(
                start: start + selection.lowerBound,
                end: start + selection.upperBound,
                userInitiated: true
            )
        }
        composition = Composition(value: field.editingValue, text: text)
        granularity = .character
        revealCaret(in: field)
        uncommittedValue = previous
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
            hit = 0..<field.editingValue.utf16Count
        } else {
            hit = granularity.range(containing: offset, in: field.editingValue.text)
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
        spelling.reset()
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

    enum FormatCommand: String {
        case bold, italic, underline, strikethrough
        case `subscript`, superscript

        var tag: String {
            switch self {
            case .bold: "b"
            case .italic: "i"
            case .underline: "u"
            case .strikethrough: "s"
            case .subscript: "sub"
            case .superscript: "sup"
            }
        }

        var inputType: String {
            switch self {
            case .bold: "formatBold"
            case .italic: "formatItalic"
            case .underline: "formatUnderline"
            case .strikethrough: "formatStrikeThrough"
            case .subscript: "formatSubscript"
            case .superscript: "formatSuperscript"
            }
        }

        var opposite: FormatCommand? {
            switch self {
            case .subscript: .superscript
            case .superscript: .subscript
            default: nil
            }
        }

        func matches(_ node: Node) -> Bool {
            guard node.isElement, node.namespace == .html else { return false }
            switch self {
            case .bold:
                if node.tag == "b" || node.tag == "strong" { return true }
            case .italic:
                if node.tag == "i" || node.tag == "em" { return true }
            case .underline:
                if node.tag == "u" { return true }
            case .strikethrough:
                if node.tag == "s" || node.tag == "strike" || node.tag == "del" { return true }
            case .subscript:
                if node.tag == "sub" { return true }
            case .superscript:
                if node.tag == "sup" { return true }
            }
            guard let raw = node["style"], !raw.isEmpty else { return false }
            let inline = StyleSheet.inlineStyle(raw)
            switch self {
            case .bold:
                let weight = inline.value(for: "font-weight").lowercased()
                return weight == "bold" || weight == "bolder" || (Double(weight) ?? 0) >= 700
            case .italic:
                let style = inline.value(for: "font-style").lowercased()
                return style == "italic" || style == "oblique"
            case .underline:
                return inline.value(for: "text-decoration-line").lowercased().contains("underline")
                    || inline.value(for: "text-decoration").lowercased().contains("underline")
            case .strikethrough:
                return inline.value(for: "text-decoration-line").lowercased().contains("line-through")
                    || inline.value(for: "text-decoration").lowercased().contains("line-through")
            case .subscript:
                return inline.value(for: "vertical-align").lowercased() == "sub"
            case .superscript:
                return inline.value(for: "vertical-align").lowercased() == "super"
            }
        }
    }

    enum TextAlignment: String {
        case left
        case center
        case right
        case justify

        var inputType: String {
            switch self {
            case .left: "formatJustifyLeft"
            case .center: "formatJustifyCenter"
            case .right: "formatJustifyRight"
            case .justify: "formatJustifyFull"
            }
        }
    }

    enum ListKind: String {
        case ordered = "ol"
        case unordered = "ul"

        var inputType: String {
            switch self {
            case .ordered: "insertOrderedList"
            case .unordered: "insertUnorderedList"
            }
        }
    }

    enum InlineStyleCommand {
        case foreColor(String)
        case backColor(String)
        case fontName(String)
        case fontSize(String)

        var inputType: String {
            switch self {
            case .foreColor: "formatFontColor"
            case .backColor: "formatBackColor"
            case .fontName: "formatFontName"
            case .fontSize: "formatFontSize"
            }
        }

        var cssProperty: String {
            switch self {
            case .foreColor: "color"
            case .backColor: "background-color"
            case .fontName: "font-family"
            case .fontSize: "font-size"
            }
        }

        var value: String {
            switch self {
            case .foreColor(let v), .backColor(let v), .fontName(let v), .fontSize(let v):
                v
            }
        }
    }

    enum HostCommand {
        case insertText(String)
        case insertLineBreak
        case insertParagraph
        case insertHTML(String)
        case insertHorizontalRule
        case delete(backward: Bool)
        case undo
        case redo
        case format(FormatCommand)
        case removeFormat
        case createLink(String)
        case unlink
        case formatBlock(String)
        case list(ListKind)
        case indent
        case outdent
        case justify(TextAlignment)
        case inlineStyle(InlineStyleCommand)
    }

    private static let removableFormatTags: Set<String> = [
        "abbr", "acronym", "b", "bdi", "bdo", "big", "cite", "code", "del", "dfn", "em", "font",
        "i", "ins", "kbd", "mark", "nobr", "q", "s", "samp", "small", "span", "strike", "strong",
        "sub", "sup", "tt", "u", "var",
    ]

    private static let blockContainerTags: Set<String> = [
        "address", "article", "aside", "blockquote", "dd", "div", "dl", "dt", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "li", "main", "nav", "p", "pre",
        "section",
    ]

    private static let formattableBlockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "dd", "div", "dl", "dt", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "main", "nav", "p", "pre",
        "section",
    ]

    private static let legacyFontSizes: Set<String> = ["1", "2", "3", "4", "5", "6", "7"]

    private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]

    func queryFormatState(_ format: FormatCommand, in host: Node, selection: DOMRange?) -> Bool {
        let start = selection.flatMap { Self.isInside($0.startContainer, of: host) ? $0.startContainer : nil }
        guard let start else { return false }
        return Self.matchingFormatAncestor(format, from: start, within: host) != nil
    }

    func queryCommandState(_ command: String, in host: Node, selection: DOMRange?) -> Bool {
        if let format = FormatCommand(rawValue: command) {
            return queryFormatState(format, in: host, selection: selection)
        }
        guard
            let start = selection.flatMap({
                Self.isInside($0.startContainer, of: host) ? $0.startContainer : nil
            })
        else { return false }
        switch command {
        case "insertorderedlist":
            return Self.nearestListAncestor(from: start, within: host)?.tag == "ol"
        case "insertunorderedlist":
            return Self.nearestListAncestor(from: start, within: host)?.tag == "ul"
        case "justifyleft":
            return Self.effectiveAlignment(from: start, within: host) == .left
        case "justifycenter":
            return Self.effectiveAlignment(from: start, within: host) == .center
        case "justifyright":
            return Self.effectiveAlignment(from: start, within: host) == .right
        case "justifyfull":
            return Self.effectiveAlignment(from: start, within: host) == .justify
        default:
            return false
        }
    }

    func queryCommandValue(_ command: String, in host: Node, selection: DOMRange?) -> String {
        guard
            let start = selection.flatMap({
                Self.isInside($0.startContainer, of: host) ? $0.startContainer : nil
            })
        else { return "" }
        switch command {
        case "formatblock":
            return Self.nearestFormattableBlockAncestor(from: start, within: host)?.tag ?? ""
        case "forecolor":
            return Self.queryInlineStyleValue(
                property: "color",
                legacyFontAttr: "color",
                from: start,
                within: host
            )
        case "backcolor", "hilitecolor":
            return Self.queryInlineStyleValue(
                property: "background-color",
                legacyFontAttr: nil,
                from: start,
                within: host
            )
        case "fontname":
            return Self.queryInlineStyleValue(
                property: "font-family",
                legacyFontAttr: "face",
                from: start,
                within: host
            )
        case "fontsize":
            return Self.queryInlineStyleValue(
                property: "font-size",
                legacyFontAttr: "size",
                from: start,
                within: host
            )
        case "bold", "italic", "underline", "strikethrough", "subscript", "superscript",
            "insertorderedlist", "insertunorderedlist",
            "justifyleft", "justifycenter", "justifyright", "justifyfull":
            return queryCommandState(command, in: host, selection: selection) ? "true" : "false"
        default:
            return ""
        }
    }

    /// Executes a `document.execCommand` command against a text control.
    /// Returns `false` if unsupported, readonly, or canceled by `beforeinput`.
    func executeControlCommand(_ command: HostCommand, in field: Node) throws -> Bool {
        guard field.isTextEntryControl, field["readonly"] == nil else { return false }
        finishComposition(in: field)
        switch command {
        case .insertText(let text):
            let insertion = field.normalizedLineBreaks(in: text)
            guard !insertion.isEmpty else { return true }
            return try apply(.insert(insertion), to: field, focused: { true })
        case .insertLineBreak:
            guard field.tag == "textarea" else { return false }
            return try apply(.lineBreak, to: field, focused: { true })
        case .delete(let backward):
            return try apply(.delete(.character, backward: backward), to: field, focused: { true })
        case .undo, .redo, .format, .removeFormat, .createLink, .unlink,
            .insertParagraph, .insertHTML, .insertHorizontalRule,
            .formatBlock, .list, .indent, .outdent, .justify, .inlineStyle:
            return false
        }
    }

    /// Executes a `document.execCommand` command against an editing host,
    /// dispatching cancelable `beforeinput`/`input` and recording undo history.
    func executeHostCommand(
        _ command: HostCommand,
        in host: Node,
        selection: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) throws -> Bool {
        guard host.isEditable else { return false }
        finishComposition(in: host)
        let activeRange = selection.flatMap {
            Self.isInside($0.startContainer, of: host) && Self.isInside($0.endContainer, of: host)
                ? $0 : nil
        }

        switch command {
        case .undo, .redo:
            let isUndo = if case .undo = command { true } else { false }
            let stack = history(for: host)
            guard isUndo ? !stack.undo.isEmpty : !stack.redo.isEmpty else { return false }
            let details = InputEventDetails(data: nil, inputType: isUndo ? "historyUndo" : "historyRedo")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            guard restoreHistory(stack, in: host, undo: isUndo) else { return false }
            if let existing = activeRange, !Self.isInside(existing.startContainer, of: host),
                let document = host.nodeDocument
            {
                let collapsed = DOMRange(document: document)
                try? collapsed.setStart(host, host.children.count)
                try? collapsed.setEnd(host, host.children.count)
                updateSelection(collapsed)
            }
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .insertText(let text):
            let details = InputEventDetails(data: text, inputType: "insertText")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            Self.insertTextInHost(
                text,
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .insertLineBreak:
            let details = InputEventDetails(data: nil, inputType: "insertLineBreak")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            Self.insertLineBreakInHost(in: host, range: activeRange, updateSelection: updateSelection)
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .insertParagraph:
            let details = InputEventDetails(data: nil, inputType: "insertParagraph")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.insertParagraphInHost(
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
            guard changed else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .insertHTML(let html):
            let details = InputEventDetails(data: nil, inputType: "insertHTML")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.insertHTMLInHost(
                html,
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .delete(let backward):
            let details = InputEventDetails(
                data: nil,
                inputType: backward ? "deleteContentBackward" : "deleteContentForward"
            )
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.deleteInHost(
                backward: backward,
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
            if changed {
                recordHostMutation(for: host, before: before)
                onHostEdit?()
                try host.dispatchInput(details)
            }
            return true

        case .format(let format):
            let details = InputEventDetails(data: nil, inputType: format.inputType)
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            guard let range = activeRange, let document = host.nodeDocument else { return false }
            let existing = Self.matchingFormatAncestor(format, from: range.startContainer, within: host)
            var changed = false
            if let existing, existing !== host, let parent = existing.parent {
                changed =
                    Self.unwrapOrSplit(
                        existing,
                        in: parent,
                        range: range,
                        document: document,
                        updateSelection: updateSelection
                    ) != nil
            } else if !range.collapsed {
                var currentRange = range
                if let opposite = format.opposite,
                    let opposing = Self.matchingFormatAncestor(
                        opposite,
                        from: currentRange.startContainer,
                        within: host
                    ),
                    opposing !== host,
                    let parent = opposing.parent,
                    Self.isInside(currentRange.endContainer, of: opposing),
                    let splitRange = Self.unwrapOrSplit(
                        opposing,
                        in: parent,
                        range: currentRange,
                        document: document,
                        updateSelection: updateSelection
                    )
                {
                    currentRange = splitRange
                }
                if let fragment = try? currentRange.extractContents() {
                    if let opposite = format.opposite {
                        Self.unwrapMatchingDescendants(in: fragment) { opposite.matches($0) }
                    }
                    let wrapper = Node(tag: format.tag, namespace: .html)
                    for child in Array(fragment.children) { _ = wrapper.append(child) }
                    try? currentRange.insertNode(wrapper)
                    let updated = DOMRange(document: document)
                    try? updated.selectNodeContents(wrapper)
                    updateSelection(updated)
                    changed = true
                }
            }
            guard changed else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .removeFormat:
            guard let range = activeRange, !range.collapsed, let document = host.nodeDocument else {
                return false
            }
            let details = InputEventDetails(data: nil, inputType: "formatRemove")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.removeFormatting(
                in: host,
                range: range,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .createLink(let url):
            guard !url.isEmpty, let range = activeRange, let document = host.nodeDocument else {
                return false
            }
            let startAnchor = Self.matchingAnchorAncestor(from: range.startContainer, within: host)
            if range.collapsed {
                guard let anchor = startAnchor, anchor !== host, anchor["href"] != url else { return false }
            }
            let details = InputEventDetails(data: url, inputType: "insertLink")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.createLink(
                url: url,
                in: host,
                range: range,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .unlink:
            guard let range = activeRange, let document = host.nodeDocument else { return false }
            let links = Self.linksIntersecting(range, within: host)
            guard !links.isEmpty else { return false }
            let details = InputEventDetails(data: nil, inputType: "formatRemove")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let currentLinks = Self.linksIntersecting(range, within: host)
            guard !currentLinks.isEmpty else { return false }
            Self.unlinkElements(
                currentLinks,
                range: range,
                document: document,
                updateSelection: updateSelection
            )
            guard HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .formatBlock(let rawTag):
            guard let tag = Self.normalizedFormatBlockTag(rawTag), let document = host.nodeDocument else {
                return false
            }
            let details = InputEventDetails(data: tag, inputType: "formatBlock")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyFormatBlock(
                tag: tag,
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .list(let kind):
            guard let document = host.nodeDocument else { return false }
            let details = InputEventDetails(data: nil, inputType: kind.inputType)
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyList(
                kind,
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .indent:
            guard let document = host.nodeDocument else { return false }
            let details = InputEventDetails(data: nil, inputType: "formatIndent")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyIndent(
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .outdent:
            guard let document = host.nodeDocument else { return false }
            let details = InputEventDetails(data: nil, inputType: "formatOutdent")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyOutdent(
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .justify(let alignment):
            guard let document = host.nodeDocument else { return false }
            let details = InputEventDetails(data: nil, inputType: alignment.inputType)
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyJustify(
                alignment,
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .inlineStyle(let styleCommand):
            let trimmed = styleCommand.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let range = activeRange, let document = host.nodeDocument else {
                return false
            }
            let details = InputEventDetails(data: trimmed, inputType: styleCommand.inputType)
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.applyInlineStyle(
                styleCommand,
                trimmedValue: trimmed,
                in: host,
                range: range,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true

        case .insertHorizontalRule:
            guard let document = host.nodeDocument else { return false }
            let details = InputEventDetails(data: nil, inputType: "insertHorizontalRule")
            guard try host.dispatchBeforeInput(details), host.isEditable else { return false }
            let before = HostSnapshot.capture(host)
            let changed = Self.insertHorizontalRuleInHost(
                in: host,
                range: activeRange,
                document: document,
                updateSelection: updateSelection
            )
            guard changed, HostSnapshot.capture(host) != before else { return false }
            recordHostMutation(for: host, before: before)
            onHostEdit?()
            try host.dispatchInput(details)
            return true
        }
    }

    private static func isInside(_ node: Node, of ancestor: Node) -> Bool {
        var current: Node? = node
        while let candidate = current {
            if candidate === ancestor { return true }
            current = candidate.parent
        }
        return false
    }

    private static func matchingFormatAncestor(_ format: FormatCommand, from node: Node, within host: Node)
        -> Node?
    {
        var current: Node? = node
        while let candidate = current {
            if format.matches(candidate) { return candidate }
            if candidate === host { break }
            current = candidate.parent
        }
        return nil
    }

    private static func matchingAnchorAncestor(from node: Node, within host: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if candidate.isElement, candidate.namespace == .html, candidate.tag == "a" {
                return candidate
            }
            if candidate === host { break }
            current = candidate.parent
        }
        return nil
    }

    private static func nearestBlockAncestor(from node: Node, within host: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if candidate === host { break }
            if candidate.isElement, candidate.namespace == .html,
                blockContainerTags.contains(candidate.tag)
            {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }

    private static func nearestFormattableBlockAncestor(from node: Node, within host: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if candidate === host { break }
            if candidate.isElement, candidate.namespace == .html,
                formattableBlockTags.contains(candidate.tag)
            {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }

    private static func nearestListAncestor(from node: Node, within host: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if candidate === host { break }
            if candidate.isElement, candidate.namespace == .html,
                candidate.tag == "ol" || candidate.tag == "ul"
            {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }

    private static func nearestListItemAncestor(from node: Node, within host: Node) -> Node? {
        var current: Node? = node
        while let candidate = current {
            if candidate === host { break }
            if candidate.isElement, candidate.namespace == .html, candidate.tag == "li" {
                return candidate
            }
            current = candidate.parent
        }
        return nil
    }

    private static func effectiveAlignment(from node: Node, within host: Node) -> TextAlignment {
        var current: Node? = node
        while let candidate = current {
            if candidate.isElement, candidate.namespace == .html, let raw = candidate["style"], !raw.isEmpty {
                let align = StyleSheet.inlineStyle(raw).value(for: "text-align").lowercased()
                switch align {
                case "left", "start": return .left
                case "center": return .center
                case "right", "end": return .right
                case "justify": return .justify
                default: break
                }
            }
            if candidate === host { break }
            current = candidate.parent
        }
        return .left
    }

    private static func queryInlineStyleValue(
        property: String,
        legacyFontAttr: String?,
        from node: Node,
        within host: Node
    ) -> String {
        var current: Node? = node
        while let candidate = current {
            if candidate.isElement, candidate.namespace == .html {
                if let raw = candidate["style"], !raw.isEmpty {
                    let value = StyleSheet.inlineStyle(raw).value(for: property)
                    if !value.isEmpty { return value }
                }
                if let attr = legacyFontAttr, candidate.tag == "font",
                    let value = candidate[attr], !value.isEmpty
                {
                    return value
                }
            }
            if candidate === host { break }
            current = candidate.parent
        }
        return ""
    }

    private static func normalizedFormatBlockTag(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<"), trimmed.hasSuffix(">"), trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = trimmed.lowercased()
        return formattableBlockTags.contains(lower) ? lower : nil
    }

    private static func isBlockOrListElement(_ node: Node) -> Bool {
        guard node.isElement, node.namespace == .html else { return false }
        return blockContainerTags.contains(node.tag) || node.tag == "ol" || node.tag == "ul"
            || node.tag == "hr"
    }

    private static func setInlineStyleProperty(_ property: String, value: String, on element: Node) {
        let existing = StyleSheet.inlineStyle(element["style"] ?? "")
        let updated = existing.setting(property: property, value: value, important: false).cssText
        if updated.isEmpty {
            _ = element.removeAttribute("style")
        } else {
            _ = element.setAttribute("style", value: updated)
        }
    }

    private static func removeInlineStyleProperty(_ property: String, on element: Node) -> Bool {
        guard let raw = element["style"], !raw.isEmpty else { return false }
        let existing = StyleSheet.inlineStyle(raw)
        guard !existing.value(for: property).isEmpty else { return false }
        let updated = existing.removing(property: property).cssText
        if updated.isEmpty {
            _ = element.removeAttribute("style")
        } else {
            _ = element.setAttribute("style", value: updated)
        }
        return true
    }

    /// Collects leaf block elements inside `host` intersecting `range`. If none exist and
    /// `wrapBareInlineTag` is provided, wraps the enclosing inline run in `host` with that tag.
    private static func collectAffectedBlocks(
        in host: Node,
        range: DOMRange?,
        wrapBareInlineTag: String?
    ) -> [Node] {
        guard let range else {
            if let wrapTag = wrapBareInlineTag {
                let block = Node(tag: wrapTag, namespace: .html)
                for child in Array(host.children) { _ = block.append(child) }
                _ = host.append(block)
                return [block]
            }
            return []
        }
        if range.collapsed {
            if let block = nearestBlockAncestor(from: range.startContainer, within: host) {
                return [block]
            }
        } else {
            // Iterative pre-order walk to collect innermost block containers intersecting `range`.
            var leafBlocks: [Node] = []
            var stack = Array(host.children.reversed())
            while let node = stack.popLast() {
                guard node.isElement, node.namespace == .html else { continue }
                let intersects =
                    isInside(range.startContainer, of: node)
                    || isInside(range.endContainer, of: node)
                    || range.intersectsNode(node)
                guard intersects else { continue }
                let hasChildBlock = node.children.contains { isBlockOrListElement($0) }
                if blockContainerTags.contains(node.tag) && !hasChildBlock {
                    leafBlocks.append(node)
                } else {
                    for child in node.children.reversed() { stack.append(child) }
                }
            }
            if !leafBlocks.isEmpty { return leafBlocks }
            if let block = nearestBlockAncestor(from: range.startContainer, within: host) {
                return [block]
            }
        }
        guard let wrapTag = wrapBareInlineTag else { return [] }
        return [wrapInlineRun(in: host, at: range, tag: wrapTag)]
    }

    private static func wrapInlineRun(in host: Node, at range: DOMRange, tag: String) -> Node {
        let startIndex: Int
        if range.startContainer === host {
            startIndex = max(0, min(range.startOffset, host.children.count))
        } else {
            var direct = range.startContainer
            while let parent = direct.parent, parent !== host { direct = parent }
            startIndex = host.children.firstIndex(where: { $0 === direct }) ?? host.children.count
        }
        var runStart = startIndex
        while runStart > 0 && !isBlockOrListElement(host.children[runStart - 1]) { runStart -= 1 }
        var runEnd = startIndex
        while runEnd < host.children.count && !isBlockOrListElement(host.children[runEnd]) { runEnd += 1 }
        let block = Node(tag: tag, namespace: .html)
        if runStart == runEnd {
            let ref = runEnd < host.children.count ? host.children[runEnd] : nil
            try? host.insertChildren([block], at: .before(ref))
            return block
        }
        let refAfter = runEnd < host.children.count ? host.children[runEnd] : nil
        let runNodes = Array(host.children[runStart..<runEnd])
        for node in runNodes { _ = block.append(node) }
        try? host.insertChildren([block], at: .before(refAfter))
        return block
    }

    private static func restoreSelection(
        savedStart: (Node, Int)?,
        savedEnd: (Node, Int)?,
        fallbackBlocks: [Node],
        in host: Node,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) {
        if let (startNode, startOffset) = savedStart, let (endNode, endOffset) = savedEnd,
            isInside(startNode, of: host), isInside(endNode, of: host)
        {
            let restored = DOMRange(document: document)
            let clampedStart =
                startNode.isText
                ? min(startOffset, startNode.data.utf16.count)
                : min(startOffset, startNode.children.count)
            let clampedEnd =
                endNode.isText
                ? min(endOffset, endNode.data.utf16.count)
                : min(endOffset, endNode.children.count)
            if (try? restored.setStart(startNode, clampedStart)) != nil,
                (try? restored.setEnd(endNode, clampedEnd)) != nil
            {
                updateSelection(restored)
                return
            }
        }
        guard let first = fallbackBlocks.first, let last = fallbackBlocks.last else { return }
        let fallback = DOMRange(document: document)
        if first === last {
            try? fallback.selectNodeContents(first)
        } else {
            try? fallback.setStart(first, 0)
            try? fallback.setEnd(last, last.children.count)
        }
        updateSelection(fallback)
    }

    private static func applyFormatBlock(
        tag: String,
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let savedStart = range.map { ($0.startContainer, $0.startOffset) }
        let savedEnd = range.map { ($0.endContainer, $0.endOffset) }
        let blocks = collectAffectedBlocks(in: host, range: range, wrapBareInlineTag: tag)
        guard !blocks.isEmpty else { return false }
        var resulting: [Node] = []
        for block in blocks {
            if block.tag == tag {
                resulting.append(block)
                continue
            }
            if block.tag == "li" {
                let inner = Node(tag: tag, namespace: .html)
                for child in Array(block.children) { _ = inner.append(child) }
                _ = block.append(inner)
                resulting.append(inner)
                continue
            }
            guard let parent = block.parent else { continue }
            let replacement = Node(tag: tag, namespace: .html)
            if let style = block["style"], !style.isEmpty {
                _ = replacement.setAttribute("style", value: style)
            }
            for child in Array(block.children) { _ = replacement.append(child) }
            try? parent.insertChildren([replacement], at: .before(block))
            _ = parent.remove(block)
            resulting.append(replacement)
        }
        restoreSelection(
            savedStart: savedStart,
            savedEnd: savedEnd,
            fallbackBlocks: resulting,
            in: host,
            document: document,
            updateSelection: updateSelection
        )
        return true
    }

    private static func listItemsIntersecting(
        _ range: DOMRange?,
        in list: Node,
        fallback: Node
    ) -> [Node] {
        guard let range, !range.collapsed else { return [fallback] }
        let items = list.children.filter { child in
            child.isElement && child.namespace == .html && child.tag == "li"
                && (isInside(range.startContainer, of: child)
                    || isInside(range.endContainer, of: child)
                    || range.intersectsNode(child))
        }
        return items.isEmpty ? [fallback] : items
    }

    private static func unwrapListItems(
        _ selectedItems: [Node],
        from list: Node
    ) -> [Node] {
        guard let parent = list.parent else { return [] }
        let selectedSet = Set(selectedItems.map(ObjectIdentifier.init))
        var beforeItems: [Node] = []
        var middleItems: [Node] = []
        var afterItems: [Node] = []
        var seenSelected = false
        for child in Array(list.children) {
            if selectedSet.contains(ObjectIdentifier(child)) {
                seenSelected = true
                middleItems.append(child)
            } else if !seenSelected {
                beforeItems.append(child)
            } else {
                afterItems.append(child)
            }
        }
        var inserted: [Node] = []
        if !beforeItems.isEmpty {
            let beforeList = Node(tag: list.tag, namespace: .html)
            for item in beforeItems { _ = beforeList.append(item) }
            inserted.append(beforeList)
        }
        var converted: [Node] = []
        for item in middleItems {
            let children = Array(item.children)
            if children.count == 1, let only = children.first, isBlockOrListElement(only) {
                inserted.append(only)
                converted.append(only)
            } else {
                let p = Node(tag: "p", namespace: .html)
                for child in children { _ = p.append(child) }
                inserted.append(p)
                converted.append(p)
            }
        }
        if !afterItems.isEmpty {
            let afterList = Node(tag: list.tag, namespace: .html)
            for item in afterItems { _ = afterList.append(item) }
            inserted.append(afterList)
        }
        try? parent.insertChildren(inserted, at: .before(list))
        _ = parent.remove(list)
        return converted
    }

    private static func convertListItems(
        _ selectedItems: [Node],
        in list: Node,
        to targetTag: String
    ) -> [Node] {
        guard let parent = list.parent else { return [] }
        let selectedSet = Set(selectedItems.map(ObjectIdentifier.init))
        var beforeItems: [Node] = []
        var middleItems: [Node] = []
        var afterItems: [Node] = []
        var seenSelected = false
        for child in Array(list.children) {
            if selectedSet.contains(ObjectIdentifier(child)) {
                seenSelected = true
                middleItems.append(child)
            } else if !seenSelected {
                beforeItems.append(child)
            } else {
                afterItems.append(child)
            }
        }
        var inserted: [Node] = []
        if !beforeItems.isEmpty {
            let beforeList = Node(tag: list.tag, namespace: .html)
            for item in beforeItems { _ = beforeList.append(item) }
            inserted.append(beforeList)
        }
        let targetList = Node(tag: targetTag, namespace: .html)
        for item in middleItems { _ = targetList.append(item) }
        inserted.append(targetList)
        if !afterItems.isEmpty {
            let afterList = Node(tag: list.tag, namespace: .html)
            for item in afterItems { _ = afterList.append(item) }
            inserted.append(afterList)
        }
        try? parent.insertChildren(inserted, at: .before(list))
        _ = parent.remove(list)
        return middleItems
    }

    private static func applyList(
        _ kind: ListKind,
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let savedStart = range.map { ($0.startContainer, $0.startOffset) }
        let savedEnd = range.map { ($0.endContainer, $0.endOffset) }

        if let range,
            let li = nearestListItemAncestor(from: range.startContainer, within: host),
            let list = li.parent, list.isElement, list.namespace == .html,
            list.tag == "ol" || list.tag == "ul"
        {
            let items = listItemsIntersecting(range, in: list, fallback: li)
            let fallback: [Node]
            if list.tag == kind.rawValue {
                fallback = unwrapListItems(items, from: list)
            } else {
                fallback = convertListItems(items, in: list, to: kind.rawValue)
            }
            restoreSelection(
                savedStart: savedStart,
                savedEnd: savedEnd,
                fallbackBlocks: fallback,
                in: host,
                document: document,
                updateSelection: updateSelection
            )
            return true
        }

        let blocks = collectAffectedBlocks(in: host, range: range, wrapBareInlineTag: "p")
        guard !blocks.isEmpty, let first = blocks.first, let parent = first.parent else { return false }
        let list = Node(tag: kind.rawValue, namespace: .html)
        var createdItems: [Node] = []
        for block in blocks {
            let li = Node(tag: "li", namespace: .html)
            for child in Array(block.children) { _ = li.append(child) }
            _ = list.append(li)
            createdItems.append(li)
        }
        try? parent.insertChildren([list], at: .before(first))
        for block in blocks { _ = block.parent?.remove(block) }
        restoreSelection(
            savedStart: savedStart,
            savedEnd: savedEnd,
            fallbackBlocks: createdItems,
            in: host,
            document: document,
            updateSelection: updateSelection
        )
        return true
    }

    private static func applyIndent(
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let savedStart = range.map { ($0.startContainer, $0.startOffset) }
        let savedEnd = range.map { ($0.endContainer, $0.endOffset) }

        if let range,
            let li = nearestListItemAncestor(from: range.startContainer, within: host),
            let list = li.parent, list.isElement, list.namespace == .html,
            list.tag == "ol" || list.tag == "ul"
        {
            let items = listItemsIntersecting(range, in: list, fallback: li)
            guard let firstItem = items.first,
                let firstIdx = list.children.firstIndex(where: { $0 === firstItem })
            else { return false }
            if firstIdx > 0,
                list.children[firstIdx - 1].isElement,
                list.children[firstIdx - 1].tag == "li"
            {
                let prevLI = list.children[firstIdx - 1]
                let subList: Node
                if let lastChild = prevLI.children.last, lastChild.isElement, lastChild.tag == list.tag {
                    subList = lastChild
                } else {
                    subList = Node(tag: list.tag, namespace: .html)
                    _ = prevLI.append(subList)
                }
                for item in items { _ = subList.append(item) }
            } else {
                let subList = Node(tag: list.tag, namespace: .html)
                try? list.insertChildren([subList], at: .before(firstItem))
                for item in items { _ = subList.append(item) }
            }
            restoreSelection(
                savedStart: savedStart,
                savedEnd: savedEnd,
                fallbackBlocks: items,
                in: host,
                document: document,
                updateSelection: updateSelection
            )
            return true
        }

        let blocks = collectAffectedBlocks(in: host, range: range, wrapBareInlineTag: "div")
        guard !blocks.isEmpty, let first = blocks.first, let parent = first.parent else { return false }
        let quote = Node(tag: "blockquote", namespace: .html)
        try? parent.insertChildren([quote], at: .before(first))
        for block in blocks { _ = quote.append(block) }
        restoreSelection(
            savedStart: savedStart,
            savedEnd: savedEnd,
            fallbackBlocks: blocks,
            in: host,
            document: document,
            updateSelection: updateSelection
        )
        return true
    }

    private static func applyOutdent(
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        guard let range else { return false }
        let savedStart = (range.startContainer, range.startOffset)
        let savedEnd = (range.endContainer, range.endOffset)

        if let li = nearestListItemAncestor(from: range.startContainer, within: host),
            let list = li.parent, list.isElement, list.namespace == .html,
            list.tag == "ol" || list.tag == "ul"
        {
            let items = listItemsIntersecting(range, in: list, fallback: li)
            if let listParent = list.parent, listParent !== host, listParent.isElement,
                listParent.namespace == .html
            {
                if listParent.tag == "li", let outerList = listParent.parent,
                    outerList.isElement, outerList.tag == "ol" || outerList.tag == "ul"
                {
                    let selectedSet = Set(items.map(ObjectIdentifier.init))
                    var afterItems: [Node] = []
                    var seenSelected = false
                    for child in Array(list.children) {
                        if selectedSet.contains(ObjectIdentifier(child)) {
                            seenSelected = true
                        } else if seenSelected {
                            afterItems.append(child)
                        }
                    }
                    let refAfter = listParent.nextSibling
                    try? outerList.insertChildren(items, at: .before(refAfter))
                    if !afterItems.isEmpty, let lastMoved = items.last {
                        let trailing = Node(tag: list.tag, namespace: .html)
                        for item in afterItems { _ = trailing.append(item) }
                        _ = lastMoved.append(trailing)
                    }
                    if list.children.isEmpty { _ = listParent.remove(list) }
                    restoreSelection(
                        savedStart: savedStart,
                        savedEnd: savedEnd,
                        fallbackBlocks: items,
                        in: host,
                        document: document,
                        updateSelection: updateSelection
                    )
                    return true
                }
                if listParent.tag == "ol" || listParent.tag == "ul" {
                    let selectedSet = Set(items.map(ObjectIdentifier.init))
                    var afterItems: [Node] = []
                    var seenSelected = false
                    for child in Array(list.children) {
                        if selectedSet.contains(ObjectIdentifier(child)) {
                            seenSelected = true
                        } else if seenSelected {
                            afterItems.append(child)
                        }
                    }
                    let refAfter = list.nextSibling
                    var moved: [Node] = items
                    if !afterItems.isEmpty {
                        let trailing = Node(tag: list.tag, namespace: .html)
                        for item in afterItems { _ = trailing.append(item) }
                        moved.append(trailing)
                    }
                    try? listParent.insertChildren(moved, at: .before(refAfter))
                    if list.children.isEmpty { _ = listParent.remove(list) }
                    restoreSelection(
                        savedStart: savedStart,
                        savedEnd: savedEnd,
                        fallbackBlocks: items,
                        in: host,
                        document: document,
                        updateSelection: updateSelection
                    )
                    return true
                }
            }
            let converted = unwrapListItems(items, from: list)
            restoreSelection(
                savedStart: savedStart,
                savedEnd: savedEnd,
                fallbackBlocks: converted,
                in: host,
                document: document,
                updateSelection: updateSelection
            )
            return !converted.isEmpty
        }

        // Outdent nearest blockquote ancestor inside host.
        var candidate: Node? = range.startContainer
        var quote: Node?
        while let current = candidate {
            if current === host { break }
            if current.isElement, current.namespace == .html, current.tag == "blockquote" {
                quote = current
                break
            }
            candidate = current.parent
        }
        guard let blockquote = quote, let parent = blockquote.parent else { return false }
        let directChildren = Array(blockquote.children)
        let affected = directChildren.filter { child in
            isInside(range.startContainer, of: child)
                || isInside(range.endContainer, of: child)
                || (!range.collapsed && range.intersectsNode(child))
        }
        let targetNodes = affected.isEmpty ? directChildren : affected
        let targetSet = Set(targetNodes.map(ObjectIdentifier.init))
        var beforeNodes: [Node] = []
        var middleNodes: [Node] = []
        var afterNodes: [Node] = []
        var seenTarget = false
        for child in directChildren {
            if targetSet.contains(ObjectIdentifier(child)) {
                seenTarget = true
                middleNodes.append(child)
            } else if !seenTarget {
                beforeNodes.append(child)
            } else {
                afterNodes.append(child)
            }
        }
        var inserted: [Node] = []
        if !beforeNodes.isEmpty {
            let bq = Node(tag: "blockquote", namespace: .html)
            for node in beforeNodes { _ = bq.append(node) }
            inserted.append(bq)
        }
        inserted.append(contentsOf: middleNodes)
        if !afterNodes.isEmpty {
            let bq = Node(tag: "blockquote", namespace: .html)
            for node in afterNodes { _ = bq.append(node) }
            inserted.append(bq)
        }
        try? parent.insertChildren(inserted, at: .before(blockquote))
        _ = parent.remove(blockquote)
        restoreSelection(
            savedStart: savedStart,
            savedEnd: savedEnd,
            fallbackBlocks: middleNodes,
            in: host,
            document: document,
            updateSelection: updateSelection
        )
        return true
    }

    private static func applyJustify(
        _ alignment: TextAlignment,
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let savedStart = range.map { ($0.startContainer, $0.startOffset) }
        let savedEnd = range.map { ($0.endContainer, $0.endOffset) }
        let blocks = collectAffectedBlocks(in: host, range: range, wrapBareInlineTag: "div")
        guard !blocks.isEmpty else { return false }
        for block in blocks {
            setInlineStyleProperty("text-align", value: alignment.rawValue, on: block)
        }
        restoreSelection(
            savedStart: savedStart,
            savedEnd: savedEnd,
            fallbackBlocks: blocks,
            in: host,
            document: document,
            updateSelection: updateSelection
        )
        return true
    }

    private static func applyInlineStyle(
        _ command: InlineStyleCommand,
        trimmedValue: String,
        in host: Node,
        range: DOMRange,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let cssProp = command.cssProperty
        let legacyAttr: String? =
            switch command {
            case .foreColor: "color"
            case .backColor: nil
            case .fontName: "face"
            case .fontSize: "size"
            }

        if range.collapsed {
            var current: Node? = range.startContainer
            while let candidate = current {
                if candidate === host { break }
                if candidate.isElement, candidate.namespace == .html {
                    let hasCSS =
                        candidate["style"].map { !StyleSheet.inlineStyle($0).value(for: cssProp).isEmpty }
                        ?? false
                    let hasLegacy =
                        legacyAttr.flatMap { candidate.tag == "font" ? candidate[$0] : nil } != nil
                    if hasCSS || hasLegacy {
                        if case .fontSize = command, legacyFontSizes.contains(trimmedValue),
                            candidate.tag == "font"
                        {
                            _ = removeInlineStyleProperty(cssProp, on: candidate)
                            _ = candidate.setAttribute("size", value: trimmedValue)
                        } else {
                            if let attr = legacyAttr, candidate.tag == "font" {
                                _ = candidate.removeAttribute(attr)
                            }
                            setInlineStyleProperty(cssProp, value: trimmedValue, on: candidate)
                        }
                        return true
                    }
                }
                current = candidate.parent
            }
            return false
        }

        guard let fragment = try? range.extractContents() else { return false }
        // Iteratively strip conflicting style/font attributes from descendants in the fragment.
        var stack: [Node] = Array(fragment.children)
        var order: [Node] = []
        while let node = stack.popLast() {
            order.append(node)
            for child in node.children { stack.append(child) }
        }
        for node in order.reversed() {
            guard node.isElement, node.namespace == .html else { continue }
            _ = removeInlineStyleProperty(cssProp, on: node)
            if let attr = legacyAttr, node.tag == "font" {
                _ = node.removeAttribute(attr)
            }
            if node.tag == "span" || node.tag == "font", node.attributeList.entries.isEmpty,
                let parent = node.parent
            {
                try? parent.insertChildren(Array(node.children), at: .before(node))
                _ = parent.remove(node)
            }
        }

        let wrapper: Node
        if case .fontSize = command, legacyFontSizes.contains(trimmedValue) {
            wrapper = Node(tag: "font", namespace: .html)
            _ = wrapper.setAttribute("size", value: trimmedValue)
        } else {
            wrapper = Node(tag: "span", namespace: .html)
            setInlineStyleProperty(cssProp, value: trimmedValue, on: wrapper)
        }
        for child in Array(fragment.children) { _ = wrapper.append(child) }
        try? range.insertNode(wrapper)
        let updated = DOMRange(document: document)
        try? updated.selectNodeContents(wrapper)
        updateSelection(updated)
        return true
    }

    private static func insertHorizontalRuleInHost(
        in host: Node,
        range: DOMRange?,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let hr = Node(tag: "hr", namespace: .html)
        guard let range else {
            _ = host.append(hr)
            return true
        }
        if !range.collapsed {
            range.deleteContents()
            collapseCaret(
                to: range.startContainer,
                offset: range.startOffset,
                in: document,
                updateSelection: updateSelection
            )
        }
        if let block = nearestBlockAncestor(from: range.startContainer, within: host),
            let parent = block.parent,
            let blockIdx = parent.children.firstIndex(where: { $0 === block })
        {
            let tailRange = DOMRange(document: document)
            try? tailRange.setStart(range.startContainer, range.startOffset)
            try? tailRange.setEnd(block, block.children.count)
            let tailFrag = try? tailRange.extractContents()
            let tailChildren = tailFrag.map { $0.children.filter(isNonEmptyFragmentChild) } ?? []
            let blockHasContent = hasVisibleContent(block)
            var toInsert: [Node] = [hr]
            var tailBlock: Node?
            if !tailChildren.isEmpty {
                let next = Node(tag: block.tag, namespace: .html)
                for child in tailChildren { _ = next.append(child) }
                toInsert.append(next)
                tailBlock = next
            }
            if blockHasContent {
                let ref = blockIdx + 1 < parent.children.count ? parent.children[blockIdx + 1] : nil
                try? parent.insertChildren(toInsert, at: .before(ref))
            } else {
                try? parent.insertChildren(toInsert, at: .before(block))
                _ = parent.remove(block)
            }
            if let tailBlock {
                collapseCaretToStart(of: tailBlock, in: document, updateSelection: updateSelection)
            } else if let hrParent = hr.parent,
                let hrIdx = hrParent.children.firstIndex(where: { $0 === hr })
            {
                collapseCaret(to: hrParent, offset: hrIdx + 1, in: document, updateSelection: updateSelection)
            }
            return true
        }
        try? range.insertNode(hr)
        if let parent = hr.parent, let pos = parent.children.firstIndex(where: { $0 === hr }) {
            collapseCaret(to: parent, offset: pos + 1, in: document, updateSelection: updateSelection)
        }
        return true
    }

    private static func isRemovableFormatElement(_ node: Node) -> Bool {
        node.isElement && node.namespace == .html && removableFormatTags.contains(node.tag)
    }

    private static func hasVisibleContent(_ node: Node) -> Bool {
        node.textContent.isEmpty == false || node.children.contains { !$0.isText }
    }

    private static func unwrapOrSplit(
        _ element: Node,
        in parent: Node,
        range: DOMRange,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> DOMRange? {
        if range.collapsed
            || (range.startContainer === element && range.endContainer === element
                && range.startOffset == 0 && range.endOffset == element.children.count)
        {
            return unwrap(
                element,
                in: parent,
                document: document,
                updateSelection: updateSelection
            )
        }
        guard isInside(range.endContainer, of: element) else { return nil }
        let beforeRange = DOMRange(document: document)
        try? beforeRange.setStart(element, 0)
        try? beforeRange.setEnd(range.startContainer, range.startOffset)
        let afterRange = DOMRange(document: document)
        try? afterRange.setStart(range.endContainer, range.endOffset)
        try? afterRange.setEnd(element, element.children.count)
        let beforeFrag = try? beforeRange.cloneContents()
        let afterFrag = try? afterRange.cloneContents()
        let hasBefore = beforeFrag.map(hasVisibleContent) ?? false
        let hasAfter = afterFrag.map(hasVisibleContent) ?? false
        if !hasBefore && !hasAfter {
            return unwrap(
                element,
                in: parent,
                document: document,
                updateSelection: updateSelection
            )
        }
        guard let index = parent.children.firstIndex(where: { $0 === element }) else { return nil }
        // Extract from back to front so earlier offsets stay valid.
        let tailRange = DOMRange(document: document)
        try? tailRange.setStart(range.endContainer, range.endOffset)
        try? tailRange.setEnd(element, element.children.count)
        let tailFrag = try? tailRange.extractContents()

        guard let selectedFrag = try? range.extractContents() else { return nil }

        var insertAt = index
        if hasVisibleContent(element) {
            insertAt += 1
        } else {
            _ = parent.remove(element)
        }
        let movedNodes = Array(selectedFrag.children)
        let ref = insertAt < parent.children.count ? parent.children[insertAt] : nil
        try? parent.insertChildren(movedNodes, at: .before(ref))
        let currentPos = insertAt + movedNodes.count
        if let tailFrag, hasVisibleContent(tailFrag) {
            let tailWrapper = Node(
                tag: element.tag,
                namespace: element.namespace,
                attributes: element.attributeList
            )
            for child in Array(tailFrag.children) { _ = tailWrapper.append(child) }
            let tailRef = currentPos < parent.children.count ? parent.children[currentPos] : nil
            try? parent.insertChildren([tailWrapper], at: .before(tailRef))
        }
        guard let first = movedNodes.first, let last = movedNodes.last,
            let firstIdx = parent.children.firstIndex(where: { $0 === first }),
            let lastIdx = parent.children.firstIndex(where: { $0 === last })
        else {
            return nil
        }
        let updated = DOMRange(document: document)
        try? updated.setStart(parent, firstIdx)
        try? updated.setEnd(parent, lastIdx + 1)
        updateSelection(updated)
        return updated
    }

    @discardableResult
    private static func unwrap(
        _ element: Node,
        in parent: Node,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> DOMRange? {
        guard let startIndex = parent.children.firstIndex(where: { $0 === element }) else { return nil }
        let moved = Array(element.children)
        try? parent.insertChildren(moved, at: .before(element))
        _ = parent.remove(element)
        let updated = DOMRange(document: document)
        if !moved.isEmpty {
            try? updated.setStart(parent, startIndex)
            try? updated.setEnd(parent, startIndex + moved.count)
        } else {
            try? updated.setStart(parent, startIndex)
            try? updated.setEnd(parent, startIndex)
        }
        updateSelection(updated)
        return updated
    }

    private static func unwrapMatchingDescendants(
        in root: Node,
        stripInlineStyles: Bool = false,
        matching predicate: (Node) -> Bool
    ) {
        for child in Array(root.children) {
            unwrapMatchingDescendants(in: child, stripInlineStyles: stripInlineStyles, matching: predicate)
            if predicate(child), let parent = child.parent {
                try? parent.insertChildren(Array(child.children), at: .before(child))
                _ = parent.remove(child)
            } else if stripInlineStyles, child.isElement, child.namespace == .html, child["style"] != nil {
                _ = child.removeAttribute("style")
            }
        }
    }

    private static func removeFormatting(
        in host: Node,
        range: DOMRange,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        var currentRange = range
        // Split any removable inline format ancestors enclosing the entire selection.
        while true {
            var ancestor: Node? = currentRange.startContainer
            var splitTarget: Node?
            while let candidate = ancestor {
                if candidate === host { break }
                if isRemovableFormatElement(candidate),
                    isInside(currentRange.endContainer, of: candidate)
                {
                    splitTarget = candidate
                    break
                }
                ancestor = candidate.parent
            }
            guard let target = splitTarget, let parent = target.parent,
                let nextRange = unwrapOrSplit(
                    target,
                    in: parent,
                    range: currentRange,
                    document: document,
                    updateSelection: updateSelection
                )
            else { break }
            currentRange = nextRange
        }
        guard let fragment = try? currentRange.extractContents() else { return false }
        unwrapMatchingDescendants(in: fragment, stripInlineStyles: true) { isRemovableFormatElement($0) }
        let inserted = Array(fragment.children)
        if !inserted.isEmpty {
            try? currentRange.insertNode(fragment)
            if let first = inserted.first, let last = inserted.last,
                let parent = first.parent, last.parent === parent,
                let firstIdx = parent.children.firstIndex(where: { $0 === first }),
                let lastIdx = parent.children.firstIndex(where: { $0 === last })
            {
                let updated = DOMRange(document: document)
                try? updated.setStart(parent, firstIdx)
                try? updated.setEnd(parent, lastIdx + 1)
                updateSelection(updated)
            }
        }
        return true
    }

    private static func createLink(
        url: String,
        in host: Node,
        range: DOMRange,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let startAnchor = matchingAnchorAncestor(from: range.startContainer, within: host)
        if range.collapsed {
            guard let anchor = startAnchor, anchor !== host else { return false }
            if anchor["href"] == url { return false }
            _ = anchor.setAttribute("href", value: url)
            return true
        }
        let endAnchor = matchingAnchorAncestor(from: range.endContainer, within: host)
        var currentRange = range
        if let anchor = startAnchor, anchor !== host, anchor === endAnchor, let parent = anchor.parent {
            let beforeRange = DOMRange(document: document)
            try? beforeRange.setStart(anchor, 0)
            try? beforeRange.setEnd(range.startContainer, range.startOffset)
            let afterRange = DOMRange(document: document)
            try? afterRange.setStart(range.endContainer, range.endOffset)
            try? afterRange.setEnd(anchor, anchor.children.count)
            let hasBefore = (try? beforeRange.cloneContents()).map(hasVisibleContent) ?? false
            let hasAfter = (try? afterRange.cloneContents()).map(hasVisibleContent) ?? false
            if !hasBefore && !hasAfter {
                if anchor["href"] == url { return false }
                _ = anchor.setAttribute("href", value: url)
                return true
            }
            guard
                let splitRange = unwrapOrSplit(
                    anchor,
                    in: parent,
                    range: currentRange,
                    document: document,
                    updateSelection: updateSelection
                )
            else { return false }
            currentRange = splitRange
        }
        guard let fragment = try? currentRange.extractContents() else { return false }
        unwrapMatchingDescendants(in: fragment) { $0.isElement && $0.namespace == .html && $0.tag == "a" }
        let link = Node(tag: "a", namespace: .html)
        _ = link.setAttribute("href", value: url)
        for child in Array(fragment.children) { _ = link.append(child) }
        try? currentRange.insertNode(link)
        let updated = DOMRange(document: document)
        try? updated.selectNodeContents(link)
        updateSelection(updated)
        return true
    }

    private static func linksIntersecting(_ range: DOMRange, within host: Node) -> [Node] {
        var found: [Node] = []
        func visit(_ node: Node) {
            for child in node.children {
                visit(child)
                guard child !== host, child.isElement, child.namespace == .html, child.tag == "a" else {
                    continue
                }
                if isInside(range.startContainer, of: child)
                    || isInside(range.endContainer, of: child)
                    || (!range.collapsed && range.intersectsNode(child))
                {
                    found.append(child)
                }
            }
        }
        visit(host)
        return found
    }

    private static func unlinkElements(
        _ links: [Node],
        range: DOMRange,
        document: Node,
        updateSelection: (DOMRange) -> Void
    ) {
        var startNode = range.startContainer
        var startOffset = range.startOffset
        var endNode = range.endContainer
        var endOffset = range.endOffset

        for link in links {
            guard let parent = link.parent,
                let anchorIndex = parent.children.firstIndex(where: { $0 === link })
            else { continue }
            let movedCount = link.children.count
            if startNode === link {
                startNode = parent
                startOffset = anchorIndex + startOffset
            } else if startNode === parent && startOffset > anchorIndex {
                startOffset += movedCount - 1
            }
            if endNode === link {
                endNode = parent
                endOffset = anchorIndex + endOffset
            } else if endNode === parent && endOffset > anchorIndex {
                endOffset += movedCount - 1
            }
            let moved = Array(link.children)
            try? parent.insertChildren(moved, at: .before(link))
            _ = parent.remove(link)
        }

        let updated = DOMRange(document: document)
        if (try? updated.setStart(startNode, startOffset)) != nil,
            (try? updated.setEnd(endNode, endOffset)) != nil
        {
            updateSelection(updated)
        }
    }

    private static func isNonEmptyFragmentChild(_ node: Node) -> Bool {
        !(node.isText && node.data.isEmpty)
    }

    private static func collapseCaretToStart(
        of block: Node,
        in document: Node,
        updateSelection: (DOMRange) -> Void
    ) {
        if let first = block.children.first, first.isText {
            collapseCaret(to: first, offset: 0, in: document, updateSelection: updateSelection)
        } else {
            collapseCaret(to: block, offset: 0, in: document, updateSelection: updateSelection)
        }
    }

    private static func insertParagraphInHost(
        in host: Node,
        range: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        guard let document = host.nodeDocument else { return false }
        guard let range else {
            let paragraph = Node(tag: "p", namespace: .html)
            _ = host.append(paragraph)
            return true
        }
        if !range.collapsed {
            range.deleteContents()
            collapseCaret(
                to: range.startContainer,
                offset: range.startOffset,
                in: document,
                updateSelection: updateSelection
            )
        }
        if let block = nearestBlockAncestor(from: range.startContainer, within: host),
            let parent = block.parent,
            let blockIndex = parent.children.firstIndex(where: { $0 === block })
        {
            let tailRange = DOMRange(document: document)
            try? tailRange.setStart(range.startContainer, range.startOffset)
            try? tailRange.setEnd(block, block.children.count)
            let tailFrag = try? tailRange.extractContents()
            let tailChildren = tailFrag.map { $0.children.filter(isNonEmptyFragmentChild) } ?? []
            let newTag =
                headingTags.contains(block.tag) && tailChildren.isEmpty ? "p" : block.tag
            let newBlock = Node(tag: newTag, namespace: .html)
            for child in tailChildren { _ = newBlock.append(child) }
            let ref = blockIndex + 1 < parent.children.count ? parent.children[blockIndex + 1] : nil
            try? parent.insertChildren([newBlock], at: .before(ref))
            collapseCaretToStart(of: newBlock, in: document, updateSelection: updateSelection)
            return true
        }

        // Caret is directly inside host (not within a block element).
        let caretChildIndex: Int
        if range.startContainer === host {
            caretChildIndex = max(0, min(range.startOffset, host.children.count))
        } else {
            var direct = range.startContainer
            while let parent = direct.parent, parent !== host { direct = parent }
            guard let idx = host.children.firstIndex(where: { $0 === direct }) else { return false }
            caretChildIndex = idx
        }
        func isBlock(_ node: Node) -> Bool {
            node.isElement && node.namespace == .html && blockContainerTags.contains(node.tag)
        }
        var runStart = caretChildIndex
        while runStart > 0 && !isBlock(host.children[runStart - 1]) { runStart -= 1 }
        var runEnd = caretChildIndex
        while runEnd < host.children.count && !isBlock(host.children[runEnd]) { runEnd += 1 }
        if runStart == runEnd {
            let paragraph = Node(tag: "p", namespace: .html)
            let ref = runEnd < host.children.count ? host.children[runEnd] : nil
            try? host.insertChildren([paragraph], at: .before(ref))
            collapseCaretToStart(of: paragraph, in: document, updateSelection: updateSelection)
            return true
        }
        let refAfter = runEnd < host.children.count ? host.children[runEnd] : nil
        let tailRange = DOMRange(document: document)
        try? tailRange.setStart(range.startContainer, range.startOffset)
        try? tailRange.setEnd(host, runEnd)
        let tailFrag = try? tailRange.extractContents()
        let insertEnd =
            refAfter.flatMap { r in host.children.firstIndex(where: { $0 === r }) } ?? host.children.count
        let headNodes = Array(host.children[runStart..<insertEnd])
        let headParagraph = Node(tag: "p", namespace: .html)
        for node in headNodes where isNonEmptyFragmentChild(node) {
            _ = headParagraph.append(node)
        }
        // Remove any remaining empty head text nodes before inserting the wrapped paragraphs.
        for node in headNodes where node.parent === host { _ = host.remove(node) }
        let newParagraph = Node(tag: "p", namespace: .html)
        if let tailFrag {
            for child in Array(tailFrag.children) where isNonEmptyFragmentChild(child) {
                _ = newParagraph.append(child)
            }
        }
        try? host.insertChildren([headParagraph, newParagraph], at: .before(refAfter))
        collapseCaretToStart(of: newParagraph, in: document, updateSelection: updateSelection)
        return true
    }

    private static func insertHTMLInHost(
        _ html: String,
        in host: Node,
        range: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        let contextElement: Node
        if let range {
            if range.startContainer.isElement, isInside(range.startContainer, of: host) {
                contextElement = range.startContainer
            } else if let parent = range.startContainer.parent, parent.isElement,
                isInside(parent, of: host)
            {
                contextElement = parent
            } else {
                contextElement = host
            }
        } else {
            contextElement = host
        }
        let fragment = HTMLParser.parseInert(html, fragmentContext: contextElement)
        let inserted = Array(fragment.children)
        if let range, let document = host.nodeDocument {
            var deleted = false
            if !range.collapsed {
                range.deleteContents()
                deleted = true
                collapseCaret(
                    to: range.startContainer,
                    offset: range.startOffset,
                    in: document,
                    updateSelection: updateSelection
                )
            }
            guard !inserted.isEmpty else { return deleted }
            try? range.insertNode(fragment)
            if let last = inserted.last, let parent = last.parent,
                let idx = parent.children.firstIndex(where: { $0 === last })
            {
                collapseCaret(to: parent, offset: idx + 1, in: document, updateSelection: updateSelection)
            }
            return true
        }
        guard !inserted.isEmpty else { return false }
        for node in inserted { _ = host.append(node) }
        return true
    }

    private func activeHostSelection(in host: Node) -> (range: DOMRange?, update: (DOMRange) -> Void) {
        guard let provided = selectionProvider?() else { return (nil, { _ in }) }
        let active = provided.range.flatMap {
            Self.isInside($0.startContainer, of: host) && Self.isInside($0.endContainer, of: host)
                ? $0 : nil
        }
        return (active, provided.update)
    }

    private static func collapseCaret(
        to node: Node,
        offset: Int,
        in document: Node,
        updateSelection: (DOMRange) -> Void
    ) {
        let collapsed = DOMRange(document: document)
        try? collapsed.setStart(node, offset)
        try? collapsed.setEnd(node, offset)
        updateSelection(collapsed)
    }

    private static func insertTextInHost(
        _ text: String,
        in host: Node,
        range: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) {
        if let range, let document = host.nodeDocument {
            if !range.collapsed {
                range.deleteContents()
                collapseCaret(
                    to: range.startContainer,
                    offset: range.startOffset,
                    in: document,
                    updateSelection: updateSelection
                )
            }
            if !text.isEmpty {
                if range.startContainer.isText {
                    let target = range.startContainer
                    let offset = max(0, min(range.startOffset, target.data.utf16.count))
                    let idx = String.Index(utf16Offset: offset, in: target.data)
                    target.data.insert(contentsOf: text, at: idx)
                    collapseCaret(
                        to: target,
                        offset: offset + text.utf16.count,
                        in: document,
                        updateSelection: updateSelection
                    )
                } else {
                    let node = Node(tag: "#text", data: text)
                    try? range.insertNode(node)
                    collapseCaret(
                        to: node,
                        offset: text.utf16.count,
                        in: document,
                        updateSelection: updateSelection
                    )
                }
            }
        } else if !text.isEmpty {
            if let last = host.children.last, last.isText {
                last.data += text
            } else {
                _ = host.append(Node(tag: "#text", data: text))
            }
        }
    }

    private static func insertLineBreakInHost(
        in host: Node,
        range: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) {
        let br = Node(tag: "br", namespace: .html)
        if let range, let document = host.nodeDocument {
            if !range.collapsed { range.deleteContents() }
            try? range.insertNode(br)
            if let parent = br.parent, let pos = parent.children.firstIndex(where: { $0 === br }) {
                collapseCaret(to: parent, offset: pos + 1, in: document, updateSelection: updateSelection)
            }
        } else {
            _ = host.append(br)
        }
    }

    private static func deleteInHost(
        unit: HorizontalUnit = .character,
        backward: Bool,
        in host: Node,
        range: DOMRange?,
        updateSelection: (DOMRange) -> Void
    ) -> Bool {
        guard let document = host.nodeDocument else {
            return deleteBoundaryChild(in: host, backward: backward)
        }
        if let range, !range.collapsed {
            range.deleteContents()
            collapseCaret(
                to: range.startContainer,
                offset: range.startOffset,
                in: document,
                updateSelection: updateSelection
            )
            return true
        }
        if unit != .character {
            let origin: DOMRange.BoundaryPoint
            if let range {
                origin = DOMRange.BoundaryPoint(node: range.startContainer, offset: range.startOffset)
            } else {
                origin = hostBoundary(
                    from: DOMRange.BoundaryPoint(node: host, offset: backward ? host.children.count : 0),
                    moving: backward ? .end : .start,
                    within: host
                )
            }
            let move: HostMove =
                switch (unit, backward) {
                case (.word, true): .wordBackward
                case (.word, false): .wordForward
                case (.line, true): .lineStart
                case (.line, false): .lineEnd
                case (.character, true): .backward
                case (.character, false): .forward
                }
            let target = hostBoundary(from: origin, moving: move, within: host)
            let comparison = DOMRange.comparePoints(origin, target)
            guard comparison != 0 else { return false }
            let lower = comparison < 0 ? origin : target
            let upper = comparison < 0 ? target : origin
            if lower.node === upper.node, lower.node.isText {
                let textNode = lower.node
                let startOffset = max(0, min(lower.offset, textNode.data.utf16.count))
                let endOffset = max(startOffset, min(upper.offset, textNode.data.utf16.count))
                guard startOffset < endOffset else { return false }
                let startIdx = String.Index(utf16Offset: startOffset, in: textNode.data)
                let endIdx = String.Index(utf16Offset: endOffset, in: textNode.data)
                textNode.data.removeSubrange(startIdx..<endIdx)
                if textNode.data.isEmpty, let parent = textNode.parent,
                    let pos = parent.children.firstIndex(where: { $0 === textNode })
                {
                    _ = parent.remove(textNode)
                    collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
                } else {
                    collapseCaret(
                        to: textNode,
                        offset: startOffset,
                        in: document,
                        updateSelection: updateSelection
                    )
                }
                return true
            }
            let deletion = DOMRange(document: document)
            try? deletion.setStart(lower.node, lower.offset)
            try? deletion.setEnd(upper.node, upper.offset)
            guard !deletion.collapsed else { return false }
            deletion.deleteContents()
            if deletion.startContainer.isText, deletion.startContainer.data.isEmpty,
                let parent = deletion.startContainer.parent,
                let pos = parent.children.firstIndex(where: { $0 === deletion.startContainer })
            {
                _ = parent.remove(deletion.startContainer)
                collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
            } else {
                collapseCaret(
                    to: deletion.startContainer,
                    offset: deletion.startOffset,
                    in: document,
                    updateSelection: updateSelection
                )
            }
            return true
        }
        guard let range else {
            return deleteBoundaryChild(in: host, backward: backward)
        }
        if range.startContainer.isText {
            let target = range.startContainer
            let offset = max(0, min(range.startOffset, target.data.utf16.count))
            if backward && offset > 0 {
                let cursor = String.Index(utf16Offset: offset, in: target.data)
                let prev = target.data.index(before: cursor)
                let newOffset = target.data.utf16.distance(from: target.data.startIndex, to: prev)
                target.data.removeSubrange(prev..<cursor)
                if target.data.isEmpty, let parent = target.parent,
                    let pos = parent.children.firstIndex(where: { $0 === target })
                {
                    _ = parent.remove(target)
                    collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
                } else {
                    collapseCaret(
                        to: target,
                        offset: newOffset,
                        in: document,
                        updateSelection: updateSelection
                    )
                }
                return true
            }
            if !backward && offset < target.data.utf16.count {
                let cursor = String.Index(utf16Offset: offset, in: target.data)
                let next = target.data.index(after: cursor)
                target.data.removeSubrange(cursor..<next)
                if target.data.isEmpty, let parent = target.parent,
                    let pos = parent.children.firstIndex(where: { $0 === target })
                {
                    _ = parent.remove(target)
                    collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
                } else {
                    collapseCaret(to: target, offset: offset, in: document, updateSelection: updateSelection)
                }
                return true
            }
        }
        guard
            let leaf = adjacentEditableLeaf(
                from: range.startContainer,
                offset: range.startOffset,
                backward: backward,
                within: host
            )
        else {
            return false
        }
        if leaf.tag == "br" {
            if let parent = leaf.parent, let pos = parent.children.firstIndex(where: { $0 === leaf }) {
                _ = parent.remove(leaf)
                collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
                return true
            }
            return false
        }
        guard leaf.isText, !leaf.data.isEmpty else { return false }
        if backward {
            leaf.data.removeLast()
            if leaf.data.isEmpty, let parent = leaf.parent,
                let pos = parent.children.firstIndex(where: { $0 === leaf })
            {
                _ = parent.remove(leaf)
                collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
            } else {
                collapseCaret(
                    to: leaf,
                    offset: leaf.data.utf16.count,
                    in: document,
                    updateSelection: updateSelection
                )
            }
        } else {
            leaf.data.removeFirst()
            if leaf.data.isEmpty, let parent = leaf.parent,
                let pos = parent.children.firstIndex(where: { $0 === leaf })
            {
                _ = parent.remove(leaf)
                collapseCaret(to: parent, offset: pos, in: document, updateSelection: updateSelection)
            } else {
                collapseCaret(to: leaf, offset: 0, in: document, updateSelection: updateSelection)
            }
        }
        return true
    }

    private static func editableLeaves(in host: Node) -> [Node] {
        var leaves: [Node] = []
        var stack: [Node] = Array(host.children.reversed())
        while let current = stack.popLast() {
            if current.isText {
                if !current.data.isEmpty { leaves.append(current) }
            } else if current.tag == "br" {
                leaves.append(current)
            } else if !current.children.isEmpty {
                for child in current.children.reversed() {
                    stack.append(child)
                }
            }
        }
        return leaves
    }

    private static let hostBlockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "dd", "details", "dialog", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hgroup", "hr", "li", "main", "nav", "ol", "p", "pre", "section", "table", "tr", "ul",
    ]

    /// Flattened UTF-16 view of an editing host for word and soft-line boundary queries.
    struct HostTextMap {
        enum Kind {
            case text(Node)
            case lineBreak(Node)
            case blockBreak
        }

        struct Segment {
            let kind: Kind
            let start: Int
            let length: Int
            var end: Int { start + length }
        }

        let host: Node
        let text: String
        let segments: [Segment]

        init(host: Node, forSpelling: Bool = false) {
            self.host = host
            var flat = ""
            var segments: [Segment] = []
            var offset = 0
            var lastBlock: Node?
            var stack: [Node] = Array(host.children.reversed())

            func nearestBlock(of node: Node) -> Node {
                var current = node.parent
                while let parent = current, parent !== host {
                    if parent.namespace == .html, TextEditing.hostBlockTags.contains(parent.tag) {
                        return parent
                    }
                    current = parent.parent
                }
                return host
            }

            while let current = stack.popLast() {
                if forSpelling, current.isElement,
                    !current.isEditable || !current.spellingEnabled || current["hidden"] != nil
                        || ["script", "style", "textarea", "select", "input"].contains(current.tag)
                {
                    // Omit excluded subtrees without joining the words on either side.
                    segments.append(Segment(kind: .blockBreak, start: offset, length: 1))
                    flat.append("\n")
                    offset += 1
                    continue
                }
                if current.isText {
                    guard !current.data.isEmpty else { continue }
                    let block = nearestBlock(of: current)
                    if let prev = lastBlock, prev !== block, flat.last != "\n" {
                        segments.append(Segment(kind: .blockBreak, start: offset, length: 1))
                        flat.append("\n")
                        offset += 1
                    }
                    let count = current.data.utf16.count
                    segments.append(Segment(kind: .text(current), start: offset, length: count))
                    flat.append(current.data)
                    offset += count
                    lastBlock = block
                } else if current.tag == "br" {
                    let block = nearestBlock(of: current)
                    if let prev = lastBlock, prev !== block, flat.last != "\n" {
                        segments.append(Segment(kind: .blockBreak, start: offset, length: 1))
                        flat.append("\n")
                        offset += 1
                    }
                    segments.append(Segment(kind: .lineBreak(current), start: offset, length: 1))
                    flat.append("\n")
                    offset += 1
                    lastBlock = block
                } else if !current.children.isEmpty {
                    for child in current.children.reversed() {
                        stack.append(child)
                    }
                }
            }
            self.text = flat
            self.segments = segments
        }

        func offset(for point: DOMRange.BoundaryPoint) -> Int {
            if point.node.isText {
                for segment in segments {
                    if case .text(let node) = segment.kind, node === point.node {
                        return segment.start + max(0, min(point.offset, segment.length))
                    }
                }
            }
            var result = 0
            for segment in segments {
                switch segment.kind {
                case .text(let node):
                    let start = TextEditing.hostLeafBoundary(node, atEnd: false, within: host)
                    if DOMRange.comparePoints(point, start) <= 0 { return result }
                    let end = TextEditing.hostLeafBoundary(node, atEnd: true, within: host)
                    if DOMRange.comparePoints(point, end) < 0 { return segment.start }
                    result = segment.end
                case .lineBreak(let node):
                    let start = TextEditing.hostLeafBoundary(node, atEnd: false, within: host)
                    if DOMRange.comparePoints(point, start) <= 0 { return result }
                    let end = TextEditing.hostLeafBoundary(node, atEnd: true, within: host)
                    if DOMRange.comparePoints(point, end) <= 0 { return segment.end }
                    result = segment.end
                case .blockBreak:
                    result = segment.end
                }
            }
            return result
        }

        func boundaryPoint(at rawOffset: Int, preferEnd: Bool) -> DOMRange.BoundaryPoint {
            let clamped = max(0, min(rawOffset, text.utf16.count))
            guard !segments.isEmpty else {
                return DOMRange.BoundaryPoint(node: host, offset: clamped == 0 ? 0 : host.children.count)
            }
            if preferEnd {
                for segment in segments {
                    if case .text(let node) = segment.kind, clamped >= segment.start, clamped <= segment.end {
                        return DOMRange.BoundaryPoint(node: node, offset: clamped - segment.start)
                    }
                    if case .lineBreak(let node) = segment.kind, clamped == segment.end {
                        return TextEditing.hostLeafBoundary(node, atEnd: true, within: host)
                    }
                }
            }
            for segment in segments {
                switch segment.kind {
                case .text(let node):
                    if clamped >= segment.start && clamped <= segment.end {
                        return DOMRange.BoundaryPoint(node: node, offset: clamped - segment.start)
                    }
                    if clamped < segment.start {
                        return DOMRange.BoundaryPoint(node: node, offset: 0)
                    }
                case .lineBreak(let node):
                    if clamped == segment.start {
                        return TextEditing.hostLeafBoundary(node, atEnd: false, within: host)
                    }
                    if clamped == segment.end {
                        if let next = segments.first(where: { $0.start == clamped }),
                            case .text(let nextNode) = next.kind
                        {
                            return DOMRange.BoundaryPoint(node: nextNode, offset: 0)
                        }
                        return TextEditing.hostLeafBoundary(node, atEnd: true, within: host)
                    }
                case .blockBreak:
                    if clamped == segment.start {
                        if let prev = segments.last(where: { $0.end == clamped }) {
                            if case .text(let prevNode) = prev.kind {
                                return DOMRange.BoundaryPoint(node: prevNode, offset: prev.length)
                            }
                            if case .lineBreak(let prevBR) = prev.kind {
                                return TextEditing.hostLeafBoundary(prevBR, atEnd: true, within: host)
                            }
                        }
                    }
                }
            }
            if let last = segments.last {
                switch last.kind {
                case .text(let node): return DOMRange.BoundaryPoint(node: node, offset: last.length)
                case .lineBreak(let node):
                    return TextEditing.hostLeafBoundary(node, atEnd: true, within: host)
                case .blockBreak: break
                }
            }
            return DOMRange.BoundaryPoint(node: host, offset: host.children.count)
        }
    }

    private static func adjacentEditableLeaf(
        from node: Node,
        offset: Int,
        backward: Bool,
        within host: Node
    ) -> Node? {
        let leaves = editableLeaves(in: host)
        let caret = DOMRange.BoundaryPoint(node: node, offset: offset)
        if backward {
            return leaves.last { leaf in
                guard leaf !== node else { return false }
                let end = DOMRange.BoundaryPoint(
                    node: leaf,
                    offset: leaf.isText ? leaf.data.utf16.count : 0
                )
                return DOMRange.comparePoints(end, caret) < 0
            }
        } else {
            return leaves.first { leaf in
                guard leaf !== node else { return false }
                let start = DOMRange.BoundaryPoint(node: leaf, offset: 0)
                return DOMRange.comparePoints(start, caret) >= 0
            }
        }
    }

    private enum HostMove {
        case backward
        case forward
        case wordBackward
        case wordForward
        case lineStart
        case lineEnd
        case start
        case end

        var isForward: Bool {
            switch self {
            case .forward, .wordForward, .lineEnd, .end: true
            case .backward, .wordBackward, .lineStart, .start: false
            }
        }
    }

    private static func hostLeafBoundary(_ leaf: Node, atEnd: Bool, within host: Node)
        -> DOMRange.BoundaryPoint
    {
        if leaf.isText {
            return DOMRange.BoundaryPoint(node: leaf, offset: atEnd ? leaf.data.utf16.count : 0)
        }
        if let parent = leaf.parent, let index = parent.children.firstIndex(where: { $0 === leaf }) {
            return DOMRange.BoundaryPoint(node: parent, offset: atEnd ? index + 1 : index)
        }
        return DOMRange.BoundaryPoint(node: host, offset: atEnd ? host.children.count : 0)
    }

    private static func hostBoundary(
        from point: DOMRange.BoundaryPoint,
        moving move: HostMove,
        within host: Node
    ) -> DOMRange.BoundaryPoint {
        let leaves = editableLeaves(in: host)
        switch move {
        case .start:
            if let first = leaves.first { return hostLeafBoundary(first, atEnd: false, within: host) }
            return DOMRange.BoundaryPoint(node: host, offset: 0)
        case .end:
            if let last = leaves.last { return hostLeafBoundary(last, atEnd: true, within: host) }
            return DOMRange.BoundaryPoint(node: host, offset: host.children.count)
        case .wordBackward, .wordForward:
            let map = HostTextMap(host: host)
            guard !map.text.isEmpty else { return point }
            let backward = move == .wordBackward
            let flatOffset = map.offset(for: point)
            let target = TextGranularity.word.destination(from: flatOffset, in: map.text, backward: backward)
            return map.boundaryPoint(at: target, preferEnd: !backward)
        case .lineStart, .lineEnd:
            let map = HostTextMap(host: host)
            guard !map.text.isEmpty else { return point }
            let backward = move == .lineStart
            let flatOffset = map.offset(for: point)
            let range = TextGranularity.paragraph.range(containing: flatOffset, in: map.text)
            let target: Int
            if backward {
                target = range.lowerBound
            } else {
                let end = range.upperBound
                if end > flatOffset && (map.text as NSString).character(at: end - 1) == 10 {
                    target = end - 1
                } else {
                    target = end
                }
            }
            return map.boundaryPoint(at: target, preferEnd: !backward)
        case .backward:
            if point.node.isText, point.offset > 0 {
                let target = TextGranularity.character.destination(
                    from: point.offset,
                    in: point.node.data,
                    backward: true
                )
                return DOMRange.BoundaryPoint(node: point.node, offset: target)
            }
            let prev = leaves.last { leaf in
                if point.node.isText, leaf === point.node { return false }
                let end = hostLeafBoundary(leaf, atEnd: true, within: host)
                return DOMRange.comparePoints(end, point) <= 0
            }
            guard let prev else { return point }
            if prev.isText {
                let target = TextGranularity.character.destination(
                    from: prev.data.utf16.count,
                    in: prev.data,
                    backward: true
                )
                return DOMRange.BoundaryPoint(node: prev, offset: target)
            }
            return hostLeafBoundary(prev, atEnd: false, within: host)
        case .forward:
            if point.node.isText, point.offset < point.node.data.utf16.count {
                let target = TextGranularity.character.destination(
                    from: point.offset,
                    in: point.node.data,
                    backward: false
                )
                return DOMRange.BoundaryPoint(node: point.node, offset: target)
            }
            let next = leaves.first { leaf in
                if point.node.isText, leaf === point.node { return false }
                let start = hostLeafBoundary(leaf, atEnd: false, within: host)
                return DOMRange.comparePoints(start, point) >= 0
            }
            guard let next else { return point }
            if next.isText {
                let target = TextGranularity.character.destination(
                    from: 0,
                    in: next.data,
                    backward: false
                )
                return DOMRange.BoundaryPoint(node: next, offset: target)
            }
            return hostLeafBoundary(next, atEnd: true, within: host)
        }
    }

    private func moveInEditingHost(_ move: HostMove, extending: Bool, in host: Node) {
        let (activeRange, updateSelection) = activeHostSelection(in: host)
        guard let activeRange, let document = host.nodeDocument else { return }
        let start = DOMRange.BoundaryPoint(node: activeRange.startContainer, offset: activeRange.startOffset)
        let end = DOMRange.BoundaryPoint(node: activeRange.endContainer, offset: activeRange.endOffset)
        if !extending {
            hostSelectionAnchor = nil
            let destination: DOMRange.BoundaryPoint
            if !activeRange.collapsed, move == .backward || move == .forward {
                destination = move == .backward ? start : end
            } else {
                let origin = move.isForward ? end : start
                destination = Self.hostBoundary(from: origin, moving: move, within: host)
            }
            Self.collapseCaret(
                to: destination.node,
                offset: destination.offset,
                in: document,
                updateSelection: updateSelection
            )
            return
        }
        let anchor: DOMRange.BoundaryPoint
        let focus: DOMRange.BoundaryPoint
        if let saved = hostSelectionAnchor, Self.isInside(saved.node, of: host) {
            if DOMRange.comparePoints(saved, start) == 0 {
                anchor = saved
                focus = end
            } else if DOMRange.comparePoints(saved, end) == 0 {
                anchor = saved
                focus = start
            } else {
                anchor = start
                focus = end
            }
        } else {
            anchor = start
            focus = end
        }
        hostSelectionAnchor = anchor
        let nextFocus = Self.hostBoundary(from: focus, moving: move, within: host)
        let updated = DOMRange(document: document)
        if DOMRange.comparePoints(anchor, nextFocus) <= 0 {
            try? updated.setStart(anchor.node, anchor.offset)
            try? updated.setEnd(nextFocus.node, nextFocus.offset)
        } else {
            try? updated.setStart(nextFocus.node, nextFocus.offset)
            try? updated.setEnd(anchor.node, anchor.offset)
        }
        updateSelection(updated)
    }

    private func selectAllInEditingHost(in host: Node) {
        finishComposition(in: host)
        hostSelectionAnchor = nil
        guard let document = host.nodeDocument, let (_, updateSelection) = selectionProvider?() else {
            return
        }
        let start = Self.hostBoundary(
            from: DOMRange.BoundaryPoint(node: host, offset: 0),
            moving: .start,
            within: host
        )
        let end = Self.hostBoundary(
            from: DOMRange.BoundaryPoint(node: host, offset: host.children.count),
            moving: .end,
            within: host
        )
        let range = DOMRange(document: document)
        try? range.setStart(start.node, start.offset)
        try? range.setEnd(end.node, end.offset)
        hostSelectionAnchor = start
        updateSelection(range)
    }

    private static func deleteBoundaryChild(in host: Node, backward: Bool) -> Bool {
        if backward {
            guard let last = host.children.last else { return false }
            if last.isText {
                guard !last.data.isEmpty else { return false }
                last.data.removeLast()
                if last.data.isEmpty { _ = host.remove(last) }
                return true
            } else if last.tag == "br" {
                _ = host.remove(last)
                return true
            }
            return false
        } else {
            guard let first = host.children.first(where: { !$0.isText || !$0.data.isEmpty }) else {
                return false
            }
            if first.isText {
                first.data.removeFirst()
                if first.data.isEmpty { _ = host.remove(first) }
                return true
            } else if first.tag == "br" {
                _ = host.remove(first)
                return true
            }
            return false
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
                    let (activeRange, updateSelection) = activeHostSelection(in: field)
                    Self.insertTextInHost(
                        text,
                        in: field,
                        range: activeRange,
                        updateSelection: updateSelection
                    )
                    recordHostMutation(for: field, before: before)
                    onHostEdit?()
                    try field.dispatchInput(details)
                }
                return nil
            case .unmark:
                finishComposition(in: field)
                return nil
            case .selectAll:
                selectAllInEditingHost(in: field)
                return nil
            case .clipboard:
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
        if !field.isTextEntryControl {
            guard focused(), field.isEditable else { return (false, []) }
            let result = try field.dispatchClipboardTransfer(action)
            guard result.allowed else {
                if let custom = result.entries.first(where: {
                    if case .string("text/plain", _) = $0 { return true }
                    return false
                }), case .string(_, let value) = custom {
                    hostClipboardText = value
                }
                return (true, result.entries)
            }
            guard focused(), field.isEditable else { return (false, []) }
            switch action {
            case .paste, .pasteRich:
                guard let text = action.pasteText, !text.isEmpty else { return (false, []) }
                let details = InputEventDetails(data: text, inputType: "insertFromPaste")
                guard try field.dispatchBeforeInput(details), focused(), field.isEditable else {
                    return (true, [])
                }
                let before = HostSnapshot.capture(field)
                let (activeRange, updateSelection) = activeHostSelection(in: field)
                Self.insertTextInHost(
                    text,
                    in: field,
                    range: activeRange,
                    updateSelection: updateSelection
                )
                hostSelectionAnchor = nil
                recordHostMutation(for: field, before: before)
                onHostEdit?()
                try field.dispatchInput(details)
                return (true, [])
            case .copy, .cut:
                let (activeRange, _) = activeHostSelection(in: field)
                guard let activeRange, !activeRange.collapsed else { return (false, []) }
                let text = activeRange.domString().text
                hostClipboardText = text
                if case .cut = action {
                    let details = InputEventDetails(data: nil, inputType: "deleteByCut")
                    guard try field.dispatchBeforeInput(details), focused(), field.isEditable else {
                        return (true, [.string(type: "text/plain", value: text)])
                    }
                    let (currentRange, currentUpdate) = activeHostSelection(in: field)
                    if let currentRange, !currentRange.collapsed {
                        let before = HostSnapshot.capture(field)
                        _ = Self.deleteInHost(
                            backward: true,
                            in: field,
                            range: currentRange,
                            updateSelection: currentUpdate
                        )
                        hostSelectionAnchor = nil
                        recordHostMutation(for: field, before: before)
                        onHostEdit?()
                        try field.dispatchInput(details)
                    }
                }
                return (true, [.string(type: "text/plain", value: text)])
            }
        }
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
            let value = field.editingValue.text as NSString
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
                hostSelectionAnchor = nil
                guard focused(), host.isEditable else { return true }
                let details = InputEventDetails(
                    data: nil,
                    inputType: isUndo ? "historyUndo" : "historyRedo"
                )
                guard try host.dispatchBeforeInput(details), focused(), host.isEditable else { return true }
                let stack = history(for: host)
                guard restoreHistory(stack, in: host, undo: isUndo) else { return true }
                let (activeRange, updateSelection) = activeHostSelection(in: host)
                if activeRange == nil, let document = host.nodeDocument {
                    let (provided, _) = selectionProvider?() ?? (nil, { _ in })
                    if provided != nil {
                        Self.collapseCaret(
                            to: host,
                            offset: host.children.count,
                            in: document,
                            updateSelection: updateSelection
                        )
                    }
                }
                onHostEdit?()
                try host.dispatchInput(details)
                return true
            }
            if !modifiers.shiftKey, lower == "c" || lower == "x" || lower == "v" {
                let action: ClipboardAction =
                    switch lower {
                    case "c": .copy
                    case "x": .cut
                    default: .paste(hostClipboardText)
                    }
                _ = try performClipboard(action, in: host, focused: focused)
                return true
            }
            if modifiers.metaKey && !modifiers.ctrlKey {
                if !modifiers.shiftKey && lower == "a" {
                    selectAllInEditingHost(in: host)
                    return true
                }
                switch key.key {
                case "ArrowLeft":
                    finishComposition(in: host)
                    moveInEditingHost(.lineStart, extending: modifiers.shiftKey, in: host)
                    return true
                case "ArrowRight":
                    finishComposition(in: host)
                    moveInEditingHost(.lineEnd, extending: modifiers.shiftKey, in: host)
                    return true
                case "Backspace", "Delete":
                    break
                default:
                    return false
                }
            } else {
                return false
            }
        }
        guard !modifiers.ctrlKey,
            !modifiers.metaKey || (!modifiers.altKey && (key.key == "Backspace" || key.key == "Delete"))
        else { return false }
        if !modifiers.metaKey {
            let move: HostMove? =
                switch key.key {
                case "ArrowLeft": modifiers.altKey ? .wordBackward : .backward
                case "ArrowRight": modifiers.altKey ? .wordForward : .forward
                case "Home": modifiers.altKey ? nil : .lineStart
                case "End": modifiers.altKey ? nil : .lineEnd
                default: nil
                }
            if let move {
                finishComposition(in: host)
                moveInEditingHost(move, extending: modifiers.shiftKey, in: host)
                return true
            }
        }
        let edit: Edit
        switch key.key {
        case "Enter":
            guard !modifiers.metaKey else { return false }
            edit = .lineBreak
        case "Backspace", "Delete":
            let (activeRange, _) = activeHostSelection(in: host)
            let isCollapsed = activeRange?.collapsed ?? true
            let unit = isCollapsed ? HorizontalUnit(modifiers) : .character
            edit = .delete(unit, backward: key.key == "Backspace")
        default:
            guard !modifiers.metaKey, key.key.count == 1,
                let scalar = key.key.unicodeScalars.first,
                !CharacterSet.controlCharacters.contains(scalar),
                !(0xF700...0xF8FF).contains(scalar.value)
            else { return false }
            edit = .insert(key.key)
        }
        finishComposition(in: host)
        hostSelectionAnchor = nil
        guard focused(), host.isEditable else { return true }
        let details = edit.event
        guard try host.dispatchBeforeInput(details), focused(), host.isEditable else { return true }
        let before = HostSnapshot.capture(host)
        let (activeRange, updateSelection) = activeHostSelection(in: host)
        var changed = false
        switch edit {
        case .insert(let text):
            Self.insertTextInHost(
                text,
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
            changed = true
        case .lineBreak:
            Self.insertLineBreakInHost(in: host, range: activeRange, updateSelection: updateSelection)
            changed = true
        case .delete(let unit, let backward):
            changed = Self.deleteInHost(
                unit: unit,
                backward: backward,
                in: host,
                range: activeRange,
                updateSelection: updateSelection
            )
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

    @discardableResult
    private func apply(
        _ edit: Edit,
        to field: Node,
        replacing explicitRange: Range<Int>? = nil,
        focused: () -> Bool
    ) throws -> Bool {
        guard field["readonly"] == nil else { return false }
        let details = edit.event
        // A listener can move focus, disable the control, replace its value,
        // change its type or move the selection before the default action runs.
        guard try field.dispatchBeforeInput(details), focused(), field["readonly"] == nil,
            let selection = field.textSelection
        else { return false }
        let value = field.editingValue
        var range = explicitRange ?? selection.range
        guard range.lowerBound >= 0, range.upperBound <= value.utf16Count else { return false }
        var replacement: String
        switch edit {
        case .cut:
            guard !range.isEmpty else { return false }
            replacement = ""
        case .delete(let unit, let backward):
            replacement = ""
            if range.isEmpty {
                let offset = range.lowerBound
                let other = destination(unit, from: offset, in: field, backward: backward)
                guard offset != other else { return false }
                range = min(offset, other)..<max(offset, other)
            }
        case .lineBreak: replacement = "\n"
        case .insert(let text), .paste(let text): replacement = text
        }

        if !replacement.isEmpty, let available = field.availableLength(replacing: range) {
            if replacement.utf16.count > available {
                guard case .paste = edit, available > 0 else { return false }
                var prefix = replacement.utf16.prefix(available)
                if let last = prefix.last, (0xD800...0xDBFF).contains(last) { prefix = prefix.dropLast() }
                guard !prefix.isEmpty else { return false }
                replacement = String(decoding: prefix, as: UTF16.self)
            }
        }
        granularity = .character
        let previous = uncommittedValue ?? field.domControlValue
        guard field.replaceControlText(.unicode(replacement), in: range) else { return false }
        revealCaret(in: field)
        guard value != field.editingValue else { return false }
        uncommittedValue = previous
        field.userActionState.insert(.edited)
        let applied =
            details.data == nil ? details : InputEventDetails(data: replacement, inputType: details.inputType)
        try field.dispatchInput(applied)
        return true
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
        let value = field.editingValue.text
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
            target = backward ? 0 : field.editingValue.utf16Count
        case .paragraph(let backward):
            target = TextGranularity.paragraph.destination(
                from: active,
                in: field.editingValue.text,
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
        guard tag != "input" || inputType != "number" else { return nil }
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
