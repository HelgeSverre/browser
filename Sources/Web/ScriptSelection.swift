import DOM
import Foundation
import JavaScript

/// W3C Selection API state for a single document browsing context.
final class DocumentSelection: JSReferenceHolder {
    enum Direction: String {
        case none
        case forward
        case backward
    }

    private(set) weak var bridge: ScriptBridge?
    private(set) var range: DOMRange?
    private var rangeObject: JSObject?
    private var storedDirection: Direction = .none
    weak var jsObject: JSObject?

    init(bridge: ScriptBridge) {
        self.bridge = bridge
        bridge.focus.textEditing.selectionProvider = { [weak self] in
            guard let self else { return (nil, { _ in }) }
            return (
                self.range,
                { [weak self] updated in
                    self?.replace(with: updated, direction: .none)
                }
            )
        }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let rangeObject { graph.visit(.object(rangeObject)) }
    }

    var direction: Direction {
        guard let range, !range.collapsed else { return .none }
        return storedDirection
    }

    var anchorNode: Node? {
        guard let range else { return nil }
        return storedDirection == .backward ? range.endContainer : range.startContainer
    }

    var anchorOffset: Int {
        guard let range else { return 0 }
        return storedDirection == .backward ? range.endOffset : range.startOffset
    }

    var focusNode: Node? {
        guard let range else { return nil }
        return storedDirection == .backward ? range.startContainer : range.endContainer
    }

    var focusOffset: Int {
        guard let range else { return 0 }
        return storedDirection == .backward ? range.startOffset : range.endOffset
    }

    var isCollapsed: Bool { range?.collapsed ?? true }
    var rangeCount: Int { range == nil ? 0 : 1 }

    var type: String {
        guard let range else { return "None" }
        return range.collapsed ? "Caret" : "Range"
    }

    var stringValue: String {
        range?.stringValue ?? ""
    }

    var domStringValue: DOMString {
        range?.domString() ?? ""
    }

    func clear() {
        guard range != nil else { return }
        range = nil
        rangeObject = nil
        storedDirection = .none
        bridge?.queueDocumentSelectionChange()
    }

    func associate(_ range: DOMRange, object: JSObject, direction: Direction) {
        self.range = range
        self.rangeObject = object
        self.storedDirection = range.collapsed ? .none : direction
        bridge?.queueDocumentSelectionChange()
    }

    func replace(with range: DOMRange, direction: Direction) {
        guard let bridge else { return }
        guard case .object(let object) = bridge.ranges.wrap(range, in: bridge.context) else { return }
        associate(range, object: object, direction: direction)
    }

    func selectAllChildren(of node: Node) throws {
        guard let bridge else { return }
        if node.tag == "#doctype" {
            throw JSHostException("InvalidNodeTypeError", "Cannot select children of a DocumentType")
        }
        guard node.root(composed: false) === bridge.document else { return }
        let fresh = DOMRange(document: bridge.document)
        do {
            try fresh.setStart(node, 0)
            try fresh.setEnd(node, node.children.count)
        } catch {
            throw JSHostException(error.rawValue, "Invalid selection boundary")
        }
        replace(with: fresh, direction: .forward)
    }

    func install(in bridge: ScriptBridge) {
        let context = bridge.context
        let interface = context.installHostInterface("Selection") { interface in
            func require(_ receiver: JSValue) throws -> DocumentSelection {
                guard case .object(let object) = receiver,
                    let selection = object.hostState as? DocumentSelection
                else {
                    throw JSError.type("Expected a Selection")
                }
                return selection
            }

            func unsignedLong(_ value: JSValue, in context: JSContext) throws -> Int {
                Int(UInt32(bitPattern: try context.int32(value)))
            }

            func validateBoundary(_ value: JSValue, offset: Int, in bridge: ScriptBridge) throws -> Node {
                guard let node = try bridge.treeNode(from: value), node.tag != "#doctype" else {
                    throw JSHostException("InvalidNodeTypeError", "Invalid node type for selection")
                }
                guard offset >= 0 && offset <= node.domLength else {
                    throw JSHostException("IndexSizeError", "Selection offset exceeds node length")
                }
                return node
            }

            interface.getter("anchorNode") { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                return bridge.wrap(try require(receiver).anchorNode)
            }
            interface.getter("anchorOffset") { .number(Double(try require($0).anchorOffset)) }
            interface.getter("focusNode") { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                return bridge.wrap(try require(receiver).focusNode)
            }
            interface.getter("focusOffset") { .number(Double(try require($0).focusOffset)) }
            interface.getter("isCollapsed") { .boolean(try require($0).isCollapsed) }
            interface.getter("rangeCount") { .number(Double(try require($0).rangeCount)) }
            interface.getter("type") { .string(try require($0).type) }
            interface.getter("direction") { .string(try require($0).direction.rawValue) }

            interface.method("getRangeAt", length: 1) { [weak context] receiver, arguments in
                let selection = try require(receiver)
                guard let context, let arg = arguments.first else {
                    throw JSError.type("getRangeAt requires an index")
                }
                let index = try unsignedLong(arg, in: context)
                guard index == 0, let object = selection.rangeObject else {
                    throw JSHostException("IndexSizeError", "Range index out of bounds")
                }
                return .object(object)
            }

            interface.method("addRange", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                let range = try bridge.ranges.unwrap(arguments.first)
                guard case .object(let object) = arguments.first else {
                    throw JSError.type("Expected a Range")
                }
                guard selection.range == nil, range.root === bridge.document else { return .undefined }
                selection.associate(range, object: object, direction: .forward)
                return .undefined
            }

            interface.method("removeRange", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                let range = try bridge.ranges.unwrap(arguments.first)
                guard selection.range === range else {
                    throw JSHostException("NotFoundError", "Range is not associated with this selection")
                }
                selection.clear()
                return .undefined
            }

            for name in ["removeAllRanges", "empty"] {
                interface.method(name, length: 0) { receiver, _ in
                    try require(receiver).clear()
                    return .undefined
                }
            }

            for name in ["collapse", "setPosition"] {
                interface.method(name, length: 1) { [weak bridge] receiver, arguments in
                    guard let bridge else { return .undefined }
                    let selection = try require(receiver)
                    guard let nodeArg = arguments.first else {
                        throw JSError.type("\(name) requires a node")
                    }
                    switch nodeArg {
                    case .null:
                        selection.clear()
                        return .undefined
                    default: break
                    }
                    let offset: Int
                    switch arguments.dropFirst().first {
                    case nil, .undefined?: offset = 0
                    case let value?: offset = try unsignedLong(value, in: bridge.context)
                    }
                    let node = try validateBoundary(nodeArg, offset: offset, in: bridge)
                    guard node.root(composed: false) === bridge.document else { return .undefined }
                    let fresh = DOMRange(document: bridge.document)
                    do {
                        try fresh.setStart(node, offset)
                        try fresh.setEnd(node, offset)
                    } catch let error as DOMRangeError {
                        throw JSHostException(error.rawValue, "Invalid selection boundary")
                    }
                    selection.replace(with: fresh, direction: .none)
                    return .undefined
                }
            }

            interface.method("collapseToStart", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let existing = selection.range else {
                    throw JSHostException("InvalidStateError", "Selection has no range")
                }
                let fresh = DOMRange(document: bridge.document)
                do {
                    try fresh.setStart(existing.startContainer, existing.startOffset)
                    try fresh.setEnd(existing.startContainer, existing.startOffset)
                } catch let error as DOMRangeError {
                    throw JSHostException(error.rawValue, "Invalid selection boundary")
                }
                selection.replace(with: fresh, direction: .none)
                return .undefined
            }

            interface.method("collapseToEnd", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let existing = selection.range else {
                    throw JSHostException("InvalidStateError", "Selection has no range")
                }
                let fresh = DOMRange(document: bridge.document)
                do {
                    try fresh.setStart(existing.endContainer, existing.endOffset)
                    try fresh.setEnd(existing.endContainer, existing.endOffset)
                } catch let error as DOMRangeError {
                    throw JSHostException(error.rawValue, "Invalid selection boundary")
                }
                selection.replace(with: fresh, direction: .none)
                return .undefined
            }

            interface.method("extend", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let nodeArg = arguments.first else {
                    throw JSError.type("extend requires a node")
                }
                let offset: Int
                switch arguments.dropFirst().first {
                case nil, .undefined?: offset = 0
                case let value?: offset = try unsignedLong(value, in: bridge.context)
                }
                let node = try validateBoundary(nodeArg, offset: offset, in: bridge)
                guard let oldAnchorNode = selection.anchorNode else {
                    throw JSHostException("InvalidStateError", "Selection is empty")
                }
                let oldAnchorOffset = selection.anchorOffset
                guard node.root(composed: false) === bridge.document else { return .undefined }
                let fresh = DOMRange(document: bridge.document)
                let newFocus = DOMRange.BoundaryPoint(node: node, offset: offset)
                let dir: Direction
                do {
                    if oldAnchorNode.root(composed: false) !== bridge.document {
                        try fresh.setStart(node, offset)
                        try fresh.setEnd(node, offset)
                        dir = .none
                    } else {
                        let oldAnchor = DOMRange.BoundaryPoint(
                            node: oldAnchorNode,
                            offset: oldAnchorOffset
                        )
                        let cmp = DOMRange.comparePoints(oldAnchor, newFocus)
                        if cmp <= 0 {
                            try fresh.setStart(oldAnchor.node, oldAnchor.offset)
                            try fresh.setEnd(newFocus.node, newFocus.offset)
                            dir = cmp == 0 ? .none : .forward
                        } else {
                            try fresh.setStart(newFocus.node, newFocus.offset)
                            try fresh.setEnd(oldAnchor.node, oldAnchor.offset)
                            dir = .backward
                        }
                    }
                } catch let error as DOMRangeError {
                    throw JSHostException(error.rawValue, "Invalid selection boundary")
                }
                selection.replace(with: fresh, direction: dir)
                return .undefined
            }

            interface.method("setBaseAndExtent", length: 4) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard arguments.count >= 4 else {
                    throw JSError.type("setBaseAndExtent requires 4 arguments")
                }
                let anchorOffset = try unsignedLong(arguments[1], in: bridge.context)
                let anchorNode = try validateBoundary(arguments[0], offset: anchorOffset, in: bridge)
                let focusOffset = try unsignedLong(arguments[3], in: bridge.context)
                let focusNode = try validateBoundary(arguments[2], offset: focusOffset, in: bridge)
                guard anchorNode.root(composed: false) === bridge.document,
                    focusNode.root(composed: false) === bridge.document
                else { return .undefined }
                let anchor = DOMRange.BoundaryPoint(node: anchorNode, offset: anchorOffset)
                let focus = DOMRange.BoundaryPoint(node: focusNode, offset: focusOffset)
                let cmp = DOMRange.comparePoints(anchor, focus)
                let fresh = DOMRange(document: bridge.document)
                let dir: Direction
                do {
                    if cmp <= 0 {
                        try fresh.setStart(anchorNode, anchorOffset)
                        try fresh.setEnd(focusNode, focusOffset)
                        dir = cmp == 0 ? .none : .forward
                    } else {
                        try fresh.setStart(focusNode, focusOffset)
                        try fresh.setEnd(anchorNode, anchorOffset)
                        dir = .backward
                    }
                } catch let error as DOMRangeError {
                    throw JSHostException(error.rawValue, "Invalid selection boundary")
                }
                selection.replace(with: fresh, direction: dir)
                return .undefined
            }

            interface.method("selectAllChildren", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let arg = arguments.first else {
                    throw JSError.type("selectAllChildren requires a node")
                }
                guard let node = try bridge.treeNode(from: arg) else {
                    throw JSHostException("InvalidNodeTypeError", "Invalid node type for selection")
                }
                try selection.selectAllChildren(of: node)
                return .undefined
            }

            interface.method("deleteFromDocument", length: 0) { [weak bridge] receiver, _ in
                let selection = try require(receiver)
                if let range = selection.range, !range.collapsed {
                    range.deleteContents()
                    bridge?.needsLayout = true
                }
                return .undefined
            }

            interface.method("containsNode", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let arg = arguments.first else {
                    throw JSError.type("containsNode requires a node")
                }
                let allowPartial = arguments.dropFirst().first?.isTruthy ?? false
                guard let node = try bridge.treeNode(from: arg) else { return .boolean(false) }
                guard let range = selection.range, node.root(composed: false) === range.root else {
                    return .boolean(false)
                }
                if allowPartial { return .boolean(range.intersectsNode(node)) }
                guard let parent = node.parent, let index = node.childIndex() else {
                    return .boolean(false)
                }
                let before = DOMRange.BoundaryPoint(node: parent, offset: index)
                let after = DOMRange.BoundaryPoint(node: parent, offset: index + 1)
                return .boolean(
                    DOMRange.comparePoints(before, range.start) >= 0
                        && DOMRange.comparePoints(after, range.end) <= 0
                )
            }

            interface.method("modify", length: 0) { [weak context] receiver, arguments in
                let selection = try require(receiver)
                guard let context else { return .undefined }
                // Every argument is converted, an absent one as the string "undefined".
                let names = try (0..<3).map {
                    try context.string($0 < arguments.count ? arguments[$0] : .undefined)
                }
                selection.modify(alter: names[0], direction: names[1], granularity: names[2])
                return .undefined
            }

            interface.method("toString", length: 0) { receiver, _ in
                .domString(try require(receiver).domStringValue)
            }
        }

        let object = context.makeHostObject(prototype: interface)
        object.hostState = self
        JSHostSlot("selection")[bridge.window] = .object(object)
        self.jsObject = object

        bridge.window["getSelection"] = .object(
            context.makeHostFunction("getSelection", length: 0) { [weak object] _ in
                object.map(JSValue.object) ?? .null
            }
        )
    }
}

extension ScriptBridge {
    func installDocumentEditing(on prototype: JSHostInterface) {
        prototype.method("getSelection", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document else { return .null }
            return selection.jsObject.map(JSValue.object) ?? .null
        }

        prototype.method("execCommand", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("execCommand requires a commandId")
            }
            let command = try context.string(first).asciiLowercased
            _ = arguments.dropFirst().first?.isTruthy
            let value: String
            if let third = arguments.dropFirst(2).first, case .undefined = third {
                value = ""
            } else if let third = arguments.dropFirst(2).first {
                value = try context.string(third)
            } else {
                value = ""
            }
            guard owner === document else { return .boolean(false) }
            return .boolean(try executeEditingCommand(command, value: value))
        }

        prototype.method("queryCommandSupported", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("queryCommandSupported requires a commandId")
            }
            let command = try context.string(first).asciiLowercased
            return .boolean(Self.supportedEditingCommands.contains(command))
        }

        prototype.method("queryCommandEnabled", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("queryCommandEnabled requires a commandId")
            }
            let command = try context.string(first).asciiLowercased
            guard owner === document else { return .boolean(false) }
            switch command {
            case "copy", "cut":
                return .boolean(canExecuteClipboardCommand())
            case "selectall":
                return .boolean(true)
            case "bold", "italic", "underline", "strikethrough",
                "subscript", "superscript", "removeformat",
                "createlink", "unlink", "insertparagraph", "inserthtml",
                "inserthorizontalrule", "formatblock",
                "insertorderedlist", "insertunorderedlist",
                "indent", "outdent",
                "justifyleft", "justifycenter", "justifyright", "justifyfull",
                "forecolor", "backcolor", "hilitecolor", "fontname", "fontsize",
                "undo", "redo":
                if case .host = activeEditingTarget() { return .boolean(true) }
                return .boolean(false)
            case "insertlinebreak":
                switch activeEditingTarget() {
                case .host:
                    return .boolean(true)
                case .control(let field):
                    return .boolean(
                        field.tag == "textarea" && field["readonly"] == nil && !field.isDisabledFormControl
                    )
                case nil:
                    return .boolean(false)
                }
            case "inserttext", "delete", "forwarddelete":
                switch activeEditingTarget() {
                case .host:
                    return .boolean(true)
                case .control(let field):
                    return .boolean(field["readonly"] == nil && !field.isDisabledFormControl)
                case nil:
                    return .boolean(false)
                }
            default:
                return .boolean(false)
            }
        }

        prototype.method("queryCommandState", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("queryCommandState requires a commandId")
            }
            let command = try context.string(first).asciiLowercased
            guard owner === document,
                case .host(let host) = activeEditingTarget()
            else { return .boolean(false) }
            return .boolean(
                focus.textEditing.queryCommandState(command, in: host, selection: selection.range)
            )
        }

        prototype.method("queryCommandIndeterm", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("queryCommandIndeterm requires a commandId")
            }
            _ = try context.string(first)
            return .boolean(false)
        }

        prototype.method("queryCommandValue", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard let first = arguments.first else {
                throw JSError.type("queryCommandValue requires a commandId")
            }
            let command = try context.string(first).asciiLowercased
            guard owner === document,
                case .host(let host) = activeEditingTarget()
            else { return .string("") }
            return .string(focus.textEditing.queryCommandValue(command, in: host, selection: selection.range))
        }
    }

    private static let supportedEditingCommands: Set<String> = [
        "copy", "cut", "selectall",
        "inserttext", "insertlinebreak", "insertparagraph", "inserthtml", "inserthorizontalrule",
        "delete", "forwarddelete",
        "undo", "redo",
        "bold", "italic", "underline", "strikethrough",
        "subscript", "superscript", "removeformat",
        "createlink", "unlink",
        "formatblock",
        "insertorderedlist", "insertunorderedlist",
        "indent", "outdent",
        "justifyleft", "justifycenter", "justifyright", "justifyfull",
        "forecolor", "backcolor", "hilitecolor", "fontname", "fontsize",
    ]

    private enum ActiveEditingTarget {
        case host(Node)
        case control(Node)
    }

    private func activeEditingTarget() -> ActiveEditingTarget? {
        focus.reconcile()
        if let field = focus.focused {
            if field.isTextEntryControl { return .control(field) }
            if field.isEditable { return .host(Self.editingHost(for: field)) }
        }
        if let range = selection.range, range.startContainer.isEditable {
            return .host(Self.editingHost(for: range.startContainer))
        }
        if document.designMode,
            let body = document.firstElementChild?.children.first(where: {
                $0.namespace == .html && $0.tag == "body"
            }) ?? document.firstElementChild
        {
            return .host(body)
        }
        return nil
    }

    private static func editingHost(for node: Node) -> Node {
        var current = node
        while let parent = current.parent, parent.isEditable {
            current = parent
        }
        return current
    }

    private func canExecuteClipboardCommand() -> Bool {
        guard windowDocument.window.active === windowDocument, !documentHidden else { return false }
        return windowDocument.activation.isActive(at: timers.now())
    }

    private func writeClipboardEntries(_ entries: [DataTransfer.Entry]) {
        let representations: [ClipboardRepresentation] = entries.map { entry in
            switch entry {
            case .string(let type, let value):
                ClipboardRepresentation(type: type, data: Data(value.utf8))
            case .file(let file):
                ClipboardRepresentation(type: file.type, data: file.data)
            }
        }
        guard !representations.isEmpty else { return }
        clipboard.write([ClipboardRecord(representations: representations)])
    }

    private func executeEditingCommand(_ command: String, value: String) throws -> Bool {
        switch command {
        case "inserttext", "insertlinebreak", "insertparagraph", "inserthtml", "inserthorizontalrule",
            "delete", "forwarddelete",
            "undo", "redo",
            "bold", "italic", "underline", "strikethrough",
            "subscript", "superscript", "removeformat",
            "createlink", "unlink",
            "formatblock",
            "insertorderedlist", "insertunorderedlist",
            "indent", "outdent",
            "justifyleft", "justifycenter", "justifyright", "justifyfull",
            "forecolor", "backcolor", "hilitecolor", "fontname", "fontsize":
            let hostCommand: TextEditing.HostCommand
            switch command {
            case "inserttext": hostCommand = .insertText(value)
            case "insertlinebreak": hostCommand = .insertLineBreak
            case "insertparagraph": hostCommand = .insertParagraph
            case "inserthtml": hostCommand = .insertHTML(value)
            case "inserthorizontalrule": hostCommand = .insertHorizontalRule
            case "delete": hostCommand = .delete(backward: true)
            case "forwarddelete": hostCommand = .delete(backward: false)
            case "undo": hostCommand = .undo
            case "redo": hostCommand = .redo
            case "bold": hostCommand = .format(.bold)
            case "italic": hostCommand = .format(.italic)
            case "underline": hostCommand = .format(.underline)
            case "strikethrough": hostCommand = .format(.strikethrough)
            case "subscript": hostCommand = .format(.subscript)
            case "superscript": hostCommand = .format(.superscript)
            case "removeformat": hostCommand = .removeFormat
            case "createlink": hostCommand = .createLink(value)
            case "unlink": hostCommand = .unlink
            case "formatblock": hostCommand = .formatBlock(value)
            case "insertorderedlist": hostCommand = .list(.ordered)
            case "insertunorderedlist": hostCommand = .list(.unordered)
            case "indent": hostCommand = .indent
            case "outdent": hostCommand = .outdent
            case "justifyleft": hostCommand = .justify(.left)
            case "justifycenter": hostCommand = .justify(.center)
            case "justifyright": hostCommand = .justify(.right)
            case "justifyfull": hostCommand = .justify(.justify)
            case "forecolor": hostCommand = .inlineStyle(.foreColor(value))
            case "backcolor", "hilitecolor": hostCommand = .inlineStyle(.backColor(value))
            case "fontname": hostCommand = .inlineStyle(.fontName(value))
            case "fontsize": hostCommand = .inlineStyle(.fontSize(value))
            default: return false
            }
            guard let target = activeEditingTarget() else { return false }
            let changed: Bool
            switch target {
            case .host(let host):
                changed = try focus.textEditing.executeHostCommand(
                    hostCommand,
                    in: host,
                    selection: selection.range
                ) { updated in
                    selection.replace(with: updated, direction: .none)
                }
            case .control(let field):
                changed = try focus.textEditing.executeControlCommand(hostCommand, in: field)
            }
            if changed { needsLayout = true }
            return changed

        case "selectall":
            focus.reconcile()
            if let field = focus.focused, field.isTextEntryControl {
                field.setTextSelection(start: 0, end: Int.max)
                return true
            }
            let root = document.firstElementChild
            let body =
                root?.children.first { $0.namespace == .html && $0.tag == "body" } ?? root
            guard let body else { return false }
            try selection.selectAllChildren(of: body)
            return true

        case "copy", "cut":
            guard canExecuteClipboardCommand() else { return false }
            let action: ClipboardAction = command == "cut" ? .cut : .copy
            focus.reconcile()

            // Focused text control selection takes precedence over document Selection.
            if let field = focus.focused, field.isTextEntryControl,
                let controlRange = field.textSelection?.range, !controlRange.isEmpty
            {
                let outcome = try focus.textEditing.performClipboard(action, in: field) {
                    self.focus.isFocusedAndEligible(field)
                }
                guard outcome.handled else { return false }
                if !outcome.entries.isEmpty {
                    writeClipboardEntries(outcome.entries)
                }
                if command == "cut" { needsLayout = true }
                return true
            }

            // Document Selection path.
            let target: Node
            if let start = selection.range?.startContainer {
                target = start.isElement ? start : (start.parent ?? start)
            } else {
                target = focus.activeElement(in: document) ?? document
            }
            let result = try target.dispatchClipboardTransfer(action)
            if !result.allowed {
                if !result.entries.isEmpty {
                    writeClipboardEntries(result.entries)
                }
                return true
            }
            let text = selection.stringValue
            guard !text.isEmpty else { return false }
            clipboard.writeText(text)
            return true

        default:
            return false
        }
    }
}
