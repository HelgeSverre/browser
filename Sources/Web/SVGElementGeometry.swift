import CSS
import CoreGraphics
import DOM
import Foundation
import JavaScript
import Layout
import Networking
import simd

/// The operations of SVG elements that measure, transform or create geometry.
extension SVGValues {
    private func matrix(_ transform: CGAffineTransform) throws -> JSValue {
        let bridge = try liveBridge()
        return try DOMMatrix.snapshot(transform, in: bridge.context, prototype: bridge.matrixPrototype)
    }

    private func point(_ point: CGPoint) throws -> JSValue {
        .object(try object("DOMPoint", DOMPoint.Snapshot(SIMD4(point.x, point.y, 0, 1), readOnly: false)))
    }

    /// Reads a DOMPointInit. Returns nil for a point without finite coordinates.
    private func coordinates(_ input: JSValue?) throws -> CGPoint? {
        let value = try DOMPoint.dictionary(input ?? .undefined, in: try liveBridge().context)
        return value.x.isFinite && value.y.isFinite ? CGPoint(x: value.x, y: value.y) : nil
    }

    // MARK: SVGElement

    func installAncestors(on interface: JSHostInterface) {
        // Every element that establishes an SVG viewport here is an svg element.
        for property in ["ownerSVGElement", "viewportElement"] {
            interface.getter(property) { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try element(receiver, "SVGElement")
                var ancestor = node.parent
                while let current = ancestor, current.namespace == .svg {
                    if current.tag == "svg" { return try liveBridge().wrap(current) }
                    // A foreign object starts content of its own.
                    if current.tag.asciiLowercased == "foreignobject" { return .null }
                    ancestor = current.parent
                }
                return .null
            }
        }
    }

    // MARK: SVGGraphicsElement

    func installGraphics(on interface: JSHostInterface) {
        interface.method("getBBox", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try element(receiver, "SVGGraphicsElement")
            return try liveBridge().rectangles.rectangle(
                geometry(of: node)?.svgBoundingBox(of: node) ?? .zero
            )
        }
        for (name, toScreen) in [("getCTM", false), ("getScreenCTM", true)] {
            interface.method(name, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let node = try element(receiver, "SVGGraphicsElement")
                guard let transform = geometry(of: node)?.svgTransform(of: node, toScreen: toScreen) else {
                    return .null
                }
                return try matrix(transform)
            }
        }
    }

    // MARK: SVGGeometryElement

    func installGeometry(on interface: JSHostInterface) {
        interface.method("getTotalLength", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            return .number(svgFloat(measure(of: try element(receiver, "SVGGeometryElement"))?.length ?? 0))
        }
        interface.method("getPointAtLength", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, "SVGGeometryElement")
            let distance = try float(arguments)
            guard let position = measure(of: node)?.point(at: distance)?.point else {
                throw JSHostException("InvalidStateError", "The element has no path")
            }
            return try point(position)
        }
        interface.method("isPointInFill", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, "SVGGeometryElement")
            guard let point = try coordinates(arguments.first), let path = path(of: node) else {
                return .boolean(false)
            }
            let rule = try liveBridge().computedStyle(node, nil)["fill-rule"]
            return .boolean(path.contains(point, using: rule == "evenodd" ? .evenOdd : .winding))
        }
        interface.method("isPointInStroke", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, "SVGGeometryElement")
            guard let point = try coordinates(arguments.first), let path = path(of: node) else {
                return .boolean(false)
            }
            let style = try liveBridge().computedStyle(node, nil)
            let width = style["stroke-width"].flatMap { self.lengths(of: node).value($0, .other) } ?? 1
            guard width > 0 else { return .boolean(false) }
            let outline = path.copy(
                strokingWithWidth: width,
                lineCap: ["round": .round, "square": .square][style["stroke-linecap"] ?? ""] ?? .butt,
                lineJoin: ["round": .round, "bevel": .bevel][style["stroke-linejoin"] ?? ""] ?? .miter,
                miterLimit: style["stroke-miterlimit"].flatMap(Double.init) ?? 4
            )
            return .boolean(outline.contains(point))
        }
    }

    // MARK: SVGTextContentElement

    private func textLayout(of node: Node) -> SVGTextLayout? {
        node.svgTextRoot.flatMap { geometry(of: $0)?.svgTextLayout(of: $0) }
    }

    /// Characters count without a layout, for example in an element that is not in a document.
    private func content(of node: Node) -> SVGTextContent {
        textLayout(of: node)?.content ?? SVGTextContent(node.svgTextRoot ?? node)
    }

    private func unsignedLong(_ arguments: [JSValue], _ index: Int) throws -> Int {
        guard arguments.indices.contains(index) else { throw JSError.type("Missing character index") }
        return Int(UInt32(bitPattern: try liveBridge().context.int32(arguments[index])))
    }

    /// The characters from an index, which must exist, as a range of the whole text.
    private func characters(_ node: Node, from arguments: [JSValue]) throws -> Range<Int> {
        let start = try unsignedLong(arguments, 0)
        let count = arguments.count > 1 ? try unsignedLong(arguments, 1) : 1
        let range = content(of: node).range(of: node)
        guard start < range.count else {
            throw JSHostException("IndexSizeError", "The character index is outside the text")
        }
        let first = range.lowerBound + start
        return first..<min(range.upperBound, first + count)
    }

    private func advance(_ characters: ArraySlice<SVGTextLayout.Character>) -> Double {
        characters.reduce(0) { $1.startsCluster ? $0 + $1.advance : $0 }
    }

    func installTextContent(on interface: JSHostInterface) {
        let name = "SVGTextContentElement"
        interface.method("getNumberOfChars", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            return .number(Double(content(of: node).range(of: node).count))
        }
        interface.method("getComputedTextLength", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            return .number(svgFloat(textLayout(of: node).map { self.advance($0.characters(of: node)) } ?? 0))
        }
        interface.method("getSubStringLength", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            guard arguments.count >= 2 else { throw JSError.type("Expected an index and a count") }
            let range = try characters(node, from: arguments)
            return .number(svgFloat(textLayout(of: node).map { self.advance($0.characters[range]) } ?? 0))
        }
        func measure(
            _ method: String,
            _ read: @escaping (SVGValues, SVGTextLayout.Character) throws -> JSValue
        ) {
            interface.method(method, length: 1) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                let node = try element(receiver, name)
                let index = try characters(node, from: Array(arguments.prefix(1))).lowerBound
                guard let layout = textLayout(of: node) else {
                    throw JSHostException("InvalidStateError", "The text is not rendered")
                }
                return try read(self, layout.characters[index])
            }
        }
        measure("getStartPositionOfChar") { try $0.point($1.start) }
        measure("getEndPositionOfChar") { try $0.point($1.end) }
        measure("getExtentOfChar") { try $0.liveBridge().rectangles.rectangle($1.extent) }
        measure("getRotationOfChar") { .number(svgFloat($1.rotation)) }
        interface.method("getCharNumAtPosition", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            guard let point = try coordinates(arguments.first), let layout = textLayout(of: node) else {
                return .number(-1)
            }
            let characters = layout.characters(of: node)
            // Later characters paint on top of earlier ones.
            let index = characters.lastIndex { $0.startsCluster && $0.isRendered && $0.contains(point) }
            return .number(index.map { Double($0 - characters.startIndex) } ?? -1)
        }
        interface.method("selectSubString", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            guard arguments.count >= 2 else { throw JSError.type("Expected an index and a count") }
            let indices = try characters(node, from: arguments)
            let bridge = try liveBridge()
            guard node.root(composed: false) === bridge.document else { return .undefined }
            let sources = content(of: node).sources
            let start = sources[indices.lowerBound]
            let range = DOMRange(document: bridge.document)
            try? range.setStart(start.node, start.offset)
            if let last = indices.last {
                try? range.setEnd(sources[last].node, sources[last].offset + 1)
            } else {
                range.collapse(toStart: true)
            }
            bridge.selection.replace(with: range, direction: .forward)
            return .undefined
        }
    }

    // MARK: SVGSVGElement

    func installFragment(on interface: JSHostInterface) {
        let name = "SVGSVGElement"
        func create(_ type: String, _ make: @escaping (SVGValues, [JSValue]) throws -> JSValue) {
            interface.method("createSVG\(type)", length: 0) { [weak self] receiver, arguments in
                guard let self else { return .undefined }
                _ = try element(receiver, name)
                return try make(self, arguments)
            }
        }
        create("Number") { values, _ in .object(try values.object("SVGNumber", SVGNumberItem(0))) }
        create("Length") { values, _ in
            .object(try values.object("SVGLength", SVGLengthItem(SVGLengthText(0))))
        }
        create("Angle") { values, _ in .object(try values.object("SVGAngle", SVGAngleItem())) }
        create("Point") { values, _ in try values.point(.zero) }
        create("Matrix") { values, _ in try values.matrix(.identity) }
        create("Rect") { values, _ in try values.liveBridge().rectangles.rectangle(.zero) }
        create("Transform") { values, _ in .object(try values.transform(from: [])) }
        create("TransformFromMatrix") { .object(try $0.transform(from: $1)) }
        interface.method("getElementById", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            guard let id = arguments.first else { throw JSError.type("Missing element ID") }
            let bridge = try liveBridge()
            return bridge.wrap(node.elementByID(try bridge.context.domString(id)))
        }
        interface.method("deselectAll", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            _ = try element(receiver, name)
            bridge?.selection.clear()
            return .undefined
        }
        // SVG 2 §5.13.2 keeps the redraw methods for old scripts and gives them no effect.
        interface.method("suspendRedraw", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try element(receiver, name)
            _ = try unsignedLong(arguments, 0)
            return .number(1)
        }
        interface.method("unsuspendRedraw", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            _ = try element(receiver, name)
            _ = try unsignedLong(arguments, 0)
            return .undefined
        }
        for method in ["unsuspendRedrawAll", "forceRedraw"] {
            interface.method(method, length: 0) { [weak self] receiver, _ in
                _ = try self?.element(receiver, name)
                return .undefined
            }
        }
    }

    // MARK: Other elements

    func installMarker(on interface: JSHostInterface) {
        let name = "SVGMarkerElement"
        interface.method("setOrientToAuto", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            write("auto", to: "orient", on: try element(receiver, name))
            return .undefined
        }
        interface.method("setOrientToAngle", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(receiver, name)
            guard case .object(let object)? = arguments.first, let angle = object.hostState as? SVGAngleItem
            else { throw JSError.type("Expected an SVGAngle") }
            write(angle.text, to: "orient", on: node)
            return .undefined
        }
    }

    func installAnchor(on interface: JSHostInterface) {
        interface.accessor(
            "text",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(try element(receiver, "SVGAElement").domTextContent)
            },
            set: { [weak self] receiver, input in
                guard let self else { return }
                let node = try element(receiver, "SVGAElement")
                let bridge = try liveBridge()
                bridge.setTextContent(try bridge.context.domString(input), on: node)
            }
        )
        interface.accessor(
            "referrerPolicy",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let raw = try element(receiver, "SVGAElement")["referrerpolicy"]?.asciiLowercased ?? ""
                return .string(ReferrerPolicy(rawValue: raw)?.rawValue ?? "")
            },
            set: { [weak self] receiver, input in
                guard let self else { return }
                let node = try element(receiver, "SVGAElement")
                write(try liveBridge().context.string(input), to: "referrerpolicy", on: node)
            }
        )
    }

    /// The CORS settings attribute. Any unknown value means anonymous.
    func installCrossOrigin(on interface: JSHostInterface, _ name: String) {
        interface.accessor(
            "crossOrigin",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                guard let value = try element(receiver, name)["crossorigin"] else { return .null }
                let credentials = "use-credentials"
                return .string(value.asciiLowercased == credentials ? credentials : "anonymous")
            },
            set: { [weak self] receiver, input in
                guard let self else { return }
                let node = try element(receiver, name)
                let bridge = try liveBridge()
                if case .null = input {
                    bridge.changeAttribute(QualifiedName("crossorigin"), on: node, to: nil)
                } else {
                    write(try bridge.context.string(input), to: "crossorigin", on: node)
                }
            }
        )
    }
}
