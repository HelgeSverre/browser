import CoreGraphics
import DOM
import Foundation
import HTML
import JavaScript

extension DOMRangeError {
    fileprivate var hostException: JSHostException {
        JSHostException(rawValue, message)
    }

    private var message: String {
        switch self {
        case .invalidNodeType: "Invalid node type for range operation"
        case .indexSize: "Offset exceeds node length"
        case .wrongDocument: "Range boundary is in a different tree"
        case .notSupported: "Unsupported boundary comparison mode"
        case .hierarchyRequest: "Cannot insert node at range boundary"
        case .notFound: "Reference node is not a child"
        case .invalidState: "Range partially contains a non-Text node"
        }
    }
}

private enum RangeHostState {
    case live(DOMRange)
    case `static`(DOMStaticRange)

    var startContainer: Node {
        switch self {
        case .live(let r): r.startContainer
        case .static(let r): r.startContainer
        }
    }

    var startOffset: Int {
        switch self {
        case .live(let r): r.startOffset
        case .static(let r): r.startOffset
        }
    }

    var endContainer: Node {
        switch self {
        case .live(let r): r.endContainer
        case .static(let r): r.endContainer
        }
    }

    var endOffset: Int {
        switch self {
        case .live(let r): r.endOffset
        case .static(let r): r.endOffset
        }
    }

    var collapsed: Bool {
        switch self {
        case .live(let r): r.collapsed
        case .static(let r): r.collapsed
        }
    }
}

private final class RangeBox {
    let state: RangeHostState
    init(_ range: DOMRange) { state = .live(range) }
    init(_ range: DOMStaticRange) { state = .static(range) }
}

/// DOM §5 Ranges: AbstractRange -> NodeRange -> { StaticRange, Range }.
final class RangeInterfaces {
    let abstractRange: JSObject
    let nodeRange: JSObject
    let staticRange: JSObject
    let range: JSObject

    static func requireAbstractRange(_ value: JSValue?) throws -> JSObject {
        guard case .object(let object) = value, object.hostState is RangeBox else {
            throw JSError.type("Expected an AbstractRange")
        }
        return object
    }

    static func endpoints(
        of object: JSObject
    ) -> (startContainer: Node, startOffset: Int, endContainer: Node, endOffset: Int)? {
        guard let box = object.hostState as? RangeBox else { return nil }
        let state = box.state
        return (state.startContainer, state.startOffset, state.endContainer, state.endOffset)
    }

    init(_ bridge: ScriptBridge) {
        let context = bridge.context

        func requireAbstract(_ receiver: JSValue) throws -> RangeHostState {
            guard case .object(let object) = receiver, let box = object.hostState as? RangeBox else {
                throw JSError.type("Expected an AbstractRange")
            }
            return box.state
        }

        func requireLive(_ receiver: JSValue) throws -> DOMRange {
            guard case .live(let range) = try requireAbstract(receiver) else {
                throw JSError.type("Expected a Range")
            }
            return range
        }

        func unsignedLong(_ value: JSValue, in context: JSContext) throws -> Int {
            Int(UInt32(bitPattern: try context.int32(value)))
        }

        func requireRangeNode(_ value: JSValue?, in bridge: ScriptBridge) throws -> Node {
            guard let value else { throw JSError.type("Expected a Node") }
            guard let node = try bridge.treeNode(from: value) else {
                // Attr implements Node in Web IDL, but DOM §5 rejects Attr with InvalidNodeTypeError.
                throw DOMRangeError.invalidNodeType.hostException
            }
            return node
        }

        func translateRangeError<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch let error as DOMRangeError {
                throw error.hostException
            } catch Node.CloneError.shadowRoot {
                throw JSHostException("NotSupportedError", "Cannot clone a shadow root")
            } catch Node.CloneError.limitExceeded {
                throw JSError.range("Cannot clone a tree deeper than the available stack")
            }
        }

        abstractRange = context.installHostInterface("AbstractRange") { interface in
            interface.getter("startOffset") { .number(Double(try requireAbstract($0).startOffset)) }
            interface.getter("endOffset") { .number(Double(try requireAbstract($0).endOffset)) }
            interface.getter("collapsed") { .boolean(try requireAbstract($0).collapsed) }
        }

        nodeRange = context.installHostInterface("NodeRange", inheriting: abstractRange) { interface in
            interface.getter("startContainer") { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                return bridge.wrap(try requireAbstract(receiver).startContainer)
            }
            interface.getter("endContainer") { [weak bridge] receiver in
                guard let bridge else { return .undefined }
                return bridge.wrap(try requireAbstract(receiver).endContainer)
            }
        }

        staticRange =
            context.installHostInterface("StaticRange", length: 1, inheriting: nodeRange) {
                [weak bridge] object, arguments in
                guard let bridge else { throw JSError.host("Realm closed") }
                guard let initValue = arguments.first, case .object = initValue else {
                    throw JSError.type("StaticRange requires a StaticRangeInit dictionary")
                }
                let ctx = bridge.context
                // Web IDL dictionary members are converted in lexicographical key order.
                let endContainerVal = try ctx.property("endContainer", of: initValue)
                if case .undefined = endContainerVal {
                    throw JSError.type("StaticRangeInit.endContainer is required")
                }
                let endContainer = try bridge.treeNode(from: endContainerVal)
                let endOffsetVal = try ctx.property("endOffset", of: initValue)
                if case .undefined = endOffsetVal {
                    throw JSError.type("StaticRangeInit.endOffset is required")
                }
                let endOffset = try unsignedLong(endOffsetVal, in: ctx)
                let startContainerVal = try ctx.property("startContainer", of: initValue)
                if case .undefined = startContainerVal {
                    throw JSError.type("StaticRangeInit.startContainer is required")
                }
                let startContainer = try bridge.treeNode(from: startContainerVal)
                let startOffsetVal = try ctx.property("startOffset", of: initValue)
                if case .undefined = startOffsetVal {
                    throw JSError.type("StaticRangeInit.startOffset is required")
                }
                let startOffset = try unsignedLong(startOffsetVal, in: ctx)
                guard let startContainer, let endContainer else {
                    throw DOMRangeError.invalidNodeType.hostException
                }
                let range = try translateRangeError {
                    try DOMStaticRange(
                        startContainer: startContainer,
                        startOffset: startOffset,
                        endContainer: endContainer,
                        endOffset: endOffset
                    )
                }
                object.hostState = RangeBox(range)
            }.prototype

        let rangeInterface = context.installHostInterface("Range", length: 0, inheriting: nodeRange) {
            [weak bridge] object, _ in
            guard let bridge else { throw JSError.host("Realm closed") }
            object.hostState = RangeBox(DOMRange(document: bridge.document))
        }
        range = rangeInterface.prototype

        rangeInterface.defineConstants([
            ("START_TO_START", .number(0)),
            ("START_TO_END", .number(1)),
            ("END_TO_END", .number(2)),
            ("END_TO_START", .number(3)),
        ])

        rangeInterface.getter("commonAncestorContainer") { [weak bridge] receiver in
            guard let bridge else { return .undefined }
            return bridge.wrap(try requireLive(receiver).commonAncestorContainer)
        }

        rangeInterface.method("setStart", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard arguments.count >= 2 else { throw JSError.type("setStart requires node and offset") }
            let node = try requireRangeNode(arguments[0], in: bridge)
            let offset = try unsignedLong(arguments[1], in: bridge.context)
            try translateRangeError { try range.setStart(node, offset) }
            return .undefined
        }

        rangeInterface.method("setEnd", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard arguments.count >= 2 else { throw JSError.type("setEnd requires node and offset") }
            let node = try requireRangeNode(arguments[0], in: bridge)
            let offset = try unsignedLong(arguments[1], in: bridge.context)
            try translateRangeError { try range.setEnd(node, offset) }
            return .undefined
        }

        rangeInterface.method("setStartBefore", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.setStartBefore(node) }
            return .undefined
        }

        rangeInterface.method("setStartAfter", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.setStartAfter(node) }
            return .undefined
        }

        rangeInterface.method("setEndBefore", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.setEndBefore(node) }
            return .undefined
        }

        rangeInterface.method("setEndAfter", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.setEndAfter(node) }
            return .undefined
        }

        rangeInterface.method("collapse", length: 0) { receiver, arguments in
            let range = try requireLive(receiver)
            let toStart = arguments.first?.isTruthy ?? false
            range.collapse(toStart: toStart)
            return .undefined
        }

        rangeInterface.method("selectNode", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.selectNode(node) }
            return .undefined
        }

        rangeInterface.method("selectNodeContents", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let node = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError { try range.selectNodeContents(node) }
            return .undefined
        }

        rangeInterface.method("compareBoundaryPoints", length: 2) { [weak context] receiver, arguments in
            let range = try requireLive(receiver)
            guard let context, arguments.count >= 2 else {
                throw JSError.type("compareBoundaryPoints requires how and sourceRange")
            }
            let raw = UInt16(truncatingIfNeeded: try context.int32(arguments[0]))
            let other = try requireLive(arguments[1])
            guard let how = DOMRange.CompareHow(rawValue: raw) else {
                throw DOMRangeError.notSupported.hostException
            }
            let result = try translateRangeError { try range.compareBoundaryPoints(how, to: other) }
            return .number(Double(result))
        }

        rangeInterface.method("deleteContents", length: 0) { [weak bridge] receiver, _ in
            let range = try requireLive(receiver)
            let wasCollapsed = range.collapsed
            range.deleteContents()
            if !wasCollapsed {
                bridge?.authorSheets.invalidate()
                bridge?.needsLayout = true
            }
            return .undefined
        }

        rangeInterface.method("extractContents", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let wasCollapsed = range.collapsed
            let fragment = try translateRangeError {
                try range.extractContents(step: bridge.context.hostIterationStep)
            }
            if !wasCollapsed {
                bridge.authorSheets.invalidate()
                bridge.needsLayout = true
            }
            return bridge.wrapNewNode(fragment)
        }

        rangeInterface.method("cloneContents", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let fragment = try translateRangeError {
                try range.cloneContents(step: bridge.context.hostIterationStep)
            }
            bridge.customElements.upgradeSubtree(fragment)
            return bridge.wrapNewNode(fragment)
        }

        rangeInterface.method("insertNode", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard let value = arguments.first else { throw JSError.type("Expected a Node") }
            guard let node = try bridge.treeNode(from: value) else {
                throw DOMRangeError.hierarchyRequest.hostException
            }
            try translateRangeError {
                try range.insertNode(node) { inserted, parent, reference in
                    try bridge.insertChildren([inserted], into: parent, at: .before(reference))
                }
            }
            bridge.needsLayout = true
            return .undefined
        }

        rangeInterface.method("surroundContents", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            let newParent = try requireRangeNode(arguments.first, in: bridge)
            try translateRangeError {
                try range.surroundContents(
                    newParent,
                    step: bridge.context.hostIterationStep
                ) { inserted, parent, reference in
                    try bridge.insertChildren([inserted], into: parent, at: .before(reference))
                }
            }
            bridge.needsLayout = true
            return .undefined
        }

        rangeInterface.method("cloneRange", length: 0) { [weak bridge] receiver, _ in
            guard let bridge else { return .undefined }
            let cloned = try requireLive(receiver).cloneRange()
            return bridge.ranges.wrap(cloned, in: bridge.context)
        }

        rangeInterface.method("detach", length: 0) { receiver, _ in
            _ = try requireLive(receiver)
            return .undefined
        }

        rangeInterface.method("isPointInRange", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard arguments.count >= 2 else {
                throw JSError.type("isPointInRange requires node and offset")
            }
            let node = try requireRangeNode(arguments[0], in: bridge)
            let offset = try unsignedLong(arguments[1], in: bridge.context)
            return .boolean(try translateRangeError { try range.isPointInRange(node, offset) })
        }

        rangeInterface.method("comparePoint", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard arguments.count >= 2 else {
                throw JSError.type("comparePoint requires node and offset")
            }
            let node = try requireRangeNode(arguments[0], in: bridge)
            let offset = try unsignedLong(arguments[1], in: bridge.context)
            return .number(Double(try translateRangeError { try range.comparePoint(node, offset) }))
        }

        rangeInterface.method("intersectsNode", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard let value = arguments.first else { throw JSError.type("Expected a Node") }
            guard let node = try bridge.treeNode(from: value) else {
                // Attr is always in a different tree from a Range's root.
                return .boolean(false)
            }
            return .boolean(range.intersectsNode(node))
        }

        rangeInterface.method("toString", length: 0) { receiver, _ in
            .domString(try requireLive(receiver).domString())
        }

        // HTML §8.4.4 createContextualFragment.
        rangeInterface.method("createContextualFragment", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let range = try requireLive(receiver)
            guard let value = arguments.first else {
                throw JSError.type("createContextualFragment requires a markup string")
            }
            let source = try bridge.trustedTypes.enforce(
                .html,
                sink: "Range createContextualFragment",
                value: value
            )
            let node = range.startContainer
            let ownerDoc = node.nodeDocument ?? bridge.document
            let contextElement: Node
            if node.isElement, !(node.namespace == .html && node.tag == "html") {
                contextElement = node
            } else if !node.isElement, node.tag != "#document", !node.isDocumentFragment,
                let parent = node.parent, parent.isElement,
                !(parent.namespace == .html && parent.tag == "html")
            {
                contextElement = parent
            } else {
                contextElement = Node(tag: "body", namespace: .html)
                contextElement.ownerDocument = ownerDoc
            }
            let fragment = bridge.parseInertHTML(source, fragmentContext: contextElement)
            fragment.ownerDocument = ownerDoc
            Node.forEachShadowIncluding([fragment]) { descendant in
                if descendant.namespace == .html && descendant.tag == "script" {
                    descendant.scriptState = .unprepared
                    descendant.forceAsync = false
                }
            }
            bridge.customElements.upgradeSubtree(fragment)
            return bridge.wrapNewNode(fragment)
        }

        // CSSOM View §10 Range client rects.
        for method in ["getClientRects", "getBoundingClientRect"] {
            rangeInterface.method(method, length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let range = try requireLive(receiver)
                let frames = bridge.rangeClientRects(for: range)
                if method == "getClientRects" { return bridge.rectangles.snapshot(frames) }
                let bounds = frames.reduce(CGRect.null) { $1.isEmpty ? $0 : $0.union($1) }
                return bridge.rectangles.rectangle(bounds.isNull ? frames.first ?? .zero : bounds)
            }
        }
    }

    func wrap(_ range: DOMRange, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: self.range)
        object.hostState = RangeBox(range)
        return .object(object)
    }

    func wrap(_ staticRange: DOMStaticRange, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: self.staticRange)
        object.hostState = RangeBox(staticRange)
        return .object(object)
    }

    func unwrap(_ value: JSValue?) throws -> DOMRange {
        guard case .object(let object) = value, let box = object.hostState as? RangeBox,
            case .live(let range) = box.state
        else {
            throw JSError.type("Expected a Range")
        }
        return range
    }
}

extension ScriptBridge {
    fileprivate func rangeClientRects(for range: DOMRange) -> [CGRect] {
        let targetDocument: Node
        let geometry: ClientGeometry?
        if let page = frames?.owner(of: range.startContainer) {
            targetDocument = page.document
            geometry = page.clientGeometry
        } else {
            targetDocument = document
            geometry = clientGeometry
        }
        guard range.root === targetDocument, let geometry else { return [] }
        if range.collapsed {
            // For a collapsed range on a laid-out element, report a zero-width caret rect when available.
            if let element = range.startContainer.isElement
                ? range.startContainer : range.startContainer.parent,
                let rect = geometry.box(for: element)?.rects.first
            {
                return [CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height)]
            }
            return []
        }

        // A text-node range maps directly onto shaped glyph runs, including
        // line fragments and scroll offsets. Mixed content retains the
        // element-box traversal below because it can include replaced nodes.
        if range.startContainer === range.endContainer, range.startContainer.isText,
            let textRects: [CGRect] = geometry.measureText({ layout, scroll in
                guard
                    let selection = layout.textSelection(
                        startContainer: range.startContainer,
                        startOffset: range.startOffset,
                        endContainer: range.endContainer,
                        endOffset: range.endOffset,
                        scroll: scroll
                    )
                else { return nil }
                return layout.selectionRects(for: selection, scroll: scroll)
            })
        {
            return textRects
        }

        var rects: [CGRect] = []
        var visitedElements = Set<ObjectIdentifier>()

        func appendRects(for element: Node) {
            guard visitedElements.insert(ObjectIdentifier(element)).inserted else { return }
            if let box = geometry.box(for: element) {
                rects.append(contentsOf: box.rects)
            }
        }

        if range.startContainer === range.endContainer, range.startContainer.isText {
            if let parent = range.startContainer.parent, parent.isElement {
                appendRects(for: parent)
            }
            return rects
        }

        if range.startContainer.isText, let parent = range.startContainer.parent, parent.isElement {
            appendRects(for: parent)
        }
        let ancestor = range.commonAncestorContainer
        var pending = Array(ancestor.children.reversed())
        while let node = pending.popLast() {
            if range.contains(node) {
                if node.isElement {
                    appendRects(for: node)
                } else if node.isText, let parent = node.parent, parent.isElement {
                    appendRects(for: parent)
                }
            } else if range.partiallyContains(node) {
                pending.append(contentsOf: node.children.reversed())
            }
        }
        if range.endContainer.isText, let parent = range.endContainer.parent, parent.isElement {
            appendRects(for: parent)
        }
        return rects
    }
}
