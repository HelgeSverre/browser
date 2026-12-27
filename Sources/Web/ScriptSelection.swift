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
    private var composedStart: DOMRange.BoundaryPoint?
    private var composedEnd: DOMRange.BoundaryPoint?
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

    private var activeComposedBounds: (start: DOMRange.BoundaryPoint, end: DOMRange.BoundaryPoint)? {
        if let composedStart, let composedEnd {
            return (composedStart, composedEnd)
        }
        guard let range else { return nil }
        return (range.start, range.end)
    }

    private var activeComposedAnchor: DOMRange.BoundaryPoint? {
        guard let bounds = activeComposedBounds else { return nil }
        return storedDirection == .backward ? bounds.end : bounds.start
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
        guard range != nil || composedStart != nil else { return }
        range = nil
        rangeObject = nil
        composedStart = nil
        composedEnd = nil
        storedDirection = .none
        bridge?.queueDocumentSelectionChange()
    }

    func associate(_ range: DOMRange, object: JSObject, direction: Direction) {
        self.range = range
        self.rangeObject = object
        self.composedStart = nil
        self.composedEnd = nil
        self.storedDirection = range.collapsed ? .none : direction
        bridge?.queueDocumentSelectionChange()
    }

    func replace(with range: DOMRange, direction: Direction) {
        guard let bridge else { return }
        guard case .object(let object) = bridge.ranges.wrap(range, in: bridge.context) else { return }
        associate(range, object: object, direction: direction)
    }

    func setComposed(
        start: DOMRange.BoundaryPoint,
        end: DOMRange.BoundaryPoint,
        direction: Direction
    ) throws {
        guard let bridge else { return }
        if start.node.root(composed: false) === bridge.document,
            end.node.root(composed: false) === bridge.document
        {
            let fresh = DOMRange(document: bridge.document)
            do {
                try fresh.setStart(start.node, start.offset)
                try fresh.setEnd(end.node, end.offset)
            } catch let error as DOMRangeError {
                throw JSHostException(error.rawValue, "Invalid selection boundary")
            }
            replace(with: fresh, direction: direction)
            return
        }
        let rescopedStart = Self.rescopeStart(start, allowedShadowRoots: [])
        let rescopedEnd = Self.rescopeEnd(end, allowedShadowRoots: [])
        let lightRange = DOMRange(document: bridge.document)
        do {
            try lightRange.setStart(rescopedStart.node, rescopedStart.offset)
            try lightRange.setEnd(rescopedEnd.node, rescopedEnd.offset)
        } catch let error as DOMRangeError {
            throw JSHostException(error.rawValue, "Invalid selection boundary")
        }
        guard case .object(let object) = bridge.ranges.wrap(lightRange, in: bridge.context) else { return }
        self.range = lightRange
        self.rangeObject = object
        self.composedStart = start
        self.composedEnd = end
        let isComposedCollapsed = start.node === end.node && start.offset == end.offset
        self.storedDirection = isComposedCollapsed ? .none : direction
        bridge.queueDocumentSelectionChange()
    }

    private static func rescopeStart(
        _ point: DOMRange.BoundaryPoint,
        allowedShadowRoots: Set<ObjectIdentifier>
    ) -> DOMRange.BoundaryPoint {
        var node = point.node
        var offset = point.offset
        while true {
            let root = node.root(composed: false)
            guard root.shadowOptions != nil,
                !allowedShadowRoots.contains(ObjectIdentifier(root)),
                let host = root.documentFragmentHost,
                let parent = host.parent,
                let index = host.childIndex()
            else { break }
            node = parent
            offset = index
        }
        return DOMRange.BoundaryPoint(node: node, offset: offset)
    }

    private static func rescopeEnd(
        _ point: DOMRange.BoundaryPoint,
        allowedShadowRoots: Set<ObjectIdentifier>
    ) -> DOMRange.BoundaryPoint {
        var node = point.node
        var offset = point.offset
        while true {
            let root = node.root(composed: false)
            guard root.shadowOptions != nil,
                !allowedShadowRoots.contains(ObjectIdentifier(root)),
                let host = root.documentFragmentHost,
                let parent = host.parent,
                let index = host.childIndex()
            else { break }
            node = parent
            offset = index + 1
        }
        return DOMRange.BoundaryPoint(node: node, offset: offset)
    }

    /// Iterative shadow-including ancestor chain from the composed root down to `node`.
    private static func composedAncestors(of node: Node) -> [Node] {
        var reversed: [Node] = []
        var current: Node? = node
        while let item = current {
            reversed.append(item)
            current = item.parent ?? (item.shadowOptions != nil ? item.documentFragmentHost : nil)
        }
        return reversed.reversed()
    }

    /// Compares two boundary points in shadow-including tree order (DOM §4.2.2).
    /// Returns -1 if `a` precedes `b`, 0 if equal, 1 if `a` follows `b`.
    private static func compareComposedPoints(
        _ a: DOMRange.BoundaryPoint,
        _ b: DOMRange.BoundaryPoint
    ) -> Int {
        if a.node === b.node {
            if a.offset < b.offset { return -1 }
            if a.offset > b.offset { return 1 }
            return 0
        }
        if a.node.root(composed: false) === b.node.root(composed: false) {
            return DOMRange.comparePoints(a, b)
        }
        let chainA = composedAncestors(of: a.node)
        let chainB = composedAncestors(of: b.node)
        var common = 0
        while common < chainA.count, common < chainB.count, chainA[common] === chainB[common] {
            common += 1
        }
        guard common > 0 else { return 0 }
        if common == chainA.count {
            // `a.node` is a shadow-including ancestor of `b.node`.
            let nextB = chainB[common]
            if nextB.shadowOptions != nil {
                return a.offset == 0 ? -1 : 1
            }
            if let index = nextB.childIndex(), index < a.offset { return 1 }
            return -1
        }
        if common == chainB.count {
            return -compareComposedPoints(b, a)
        }
        let branchA = chainA[common]
        let branchB = chainB[common]
        // In shadow-including tree order, a shadow root precedes the host's light children.
        if branchA.shadowOptions != nil { return -1 }
        if branchB.shadowOptions != nil { return 1 }
        let idxA = branchA.childIndex() ?? 0
        let idxB = branchB.childIndex() ?? 0
        return idxA < idxB ? -1 : 1
    }

    func selectAllChildren(of node: Node) throws {
        guard let bridge else { return }
        if node.tag == "#doctype" {
            throw JSHostException("InvalidNodeTypeError", "Cannot select children of a DocumentType")
        }
        guard node.root(composed: true) === bridge.document else { return }
        try setComposed(
            start: DOMRange.BoundaryPoint(node: node, offset: 0),
            end: DOMRange.BoundaryPoint(node: node, offset: node.children.count),
            direction: .forward
        )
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

            interface.method("getComposedRanges", length: 0) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                let ctx = bridge.context
                var allowedShadowRoots = Set<ObjectIdentifier>()
                if let options = arguments.first {
                    switch options {
                    case .undefined, .null:
                        break
                    case .object:
                        let rootsValue = try ctx.property("shadowRoots", of: options)
                        if case .undefined = rootsValue {
                            break
                        }
                        let items = try ctx.iterate(rootsValue)
                        for item in items {
                            guard let root = try bridge.treeNode(from: item), root.shadowOptions != nil else {
                                throw JSError.type(
                                    "GetComposedRangesOptions.shadowRoots must contain ShadowRoot objects"
                                )
                            }
                            // Include `root` and every shadow-including ancestor shadow root (W3C Selection API).
                            var current: Node? = root
                            while let sr = current {
                                if sr.shadowOptions != nil {
                                    allowedShadowRoots.insert(ObjectIdentifier(sr))
                                    current = sr.documentFragmentHost?.root(composed: false)
                                } else {
                                    break
                                }
                            }
                        }
                    default:
                        throw JSError.type("GetComposedRangesOptions must be an object")
                    }
                }
                guard let bounds = selection.activeComposedBounds,
                    bounds.start.node.root(composed: true) === bridge.document,
                    bounds.end.node.root(composed: true) === bridge.document
                else {
                    return try ctx.makeArray([])
                }
                let start = Self.rescopeStart(bounds.start, allowedShadowRoots: allowedShadowRoots)
                let end = Self.rescopeEnd(bounds.end, allowedShadowRoots: allowedShadowRoots)
                let staticRange: DOMStaticRange
                do {
                    staticRange = try DOMStaticRange(
                        startContainer: start.node,
                        startOffset: start.offset,
                        endContainer: end.node,
                        endOffset: end.offset
                    )
                } catch let error as DOMRangeError {
                    throw JSHostException(error.rawValue, "Invalid selection boundary")
                }
                return try ctx.makeArray([bridge.ranges.wrap(staticRange, in: ctx)])
            }

            interface.method("addRange", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                let range = try bridge.ranges.unwrap(arguments.first)
                guard case .object(let object) = arguments.first else {
                    throw JSError.type("Expected a Range")
                }
                guard selection.range == nil, range.root.root(composed: true) === bridge.document else {
                    return .undefined
                }
                if range.root === bridge.document {
                    selection.associate(range, object: object, direction: .forward)
                } else {
                    try selection.setComposed(start: range.start, end: range.end, direction: .forward)
                }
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
                    guard node.root(composed: true) === bridge.document else { return .undefined }
                    let point = DOMRange.BoundaryPoint(node: node, offset: offset)
                    try selection.setComposed(start: point, end: point, direction: .none)
                    return .undefined
                }
            }

            interface.method("collapseToStart", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let bounds = selection.activeComposedBounds else {
                    throw JSHostException("InvalidStateError", "Selection has no range")
                }
                guard bounds.start.node.root(composed: true) === bridge.document else { return .undefined }
                try selection.setComposed(start: bounds.start, end: bounds.start, direction: .none)
                return .undefined
            }

            interface.method("collapseToEnd", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let selection = try require(receiver)
                guard let bounds = selection.activeComposedBounds else {
                    throw JSHostException("InvalidStateError", "Selection has no range")
                }
                guard bounds.end.node.root(composed: true) === bridge.document else { return .undefined }
                try selection.setComposed(start: bounds.end, end: bounds.end, direction: .none)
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
                guard let oldAnchor = selection.activeComposedAnchor else {
                    throw JSHostException("InvalidStateError", "Selection is empty")
                }
                guard node.root(composed: true) === bridge.document else { return .undefined }
                let newFocus = DOMRange.BoundaryPoint(node: node, offset: offset)
                if oldAnchor.node.root(composed: true) !== bridge.document {
                    try selection.setComposed(start: newFocus, end: newFocus, direction: .none)
                } else {
                    let cmp = Self.compareComposedPoints(oldAnchor, newFocus)
                    if cmp <= 0 {
                        try selection.setComposed(
                            start: oldAnchor,
                            end: newFocus,
                            direction: cmp == 0 ? .none : .forward
                        )
                    } else {
                        try selection.setComposed(start: newFocus, end: oldAnchor, direction: .backward)
                    }
                }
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
                guard anchorNode.root(composed: true) === bridge.document,
                    focusNode.root(composed: true) === bridge.document
                else { return .undefined }
                let anchor = DOMRange.BoundaryPoint(node: anchorNode, offset: anchorOffset)
                let focus = DOMRange.BoundaryPoint(node: focusNode, offset: focusOffset)
                let cmp = Self.compareComposedPoints(anchor, focus)
                if cmp <= 0 {
                    try selection.setComposed(
                        start: anchor,
                        end: focus,
                        direction: cmp == 0 ? .none : .forward
                    )
                } else {
                    try selection.setComposed(start: focus, end: anchor, direction: .backward)
                }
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
                    bridge?.authorSheets.invalidate()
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
