import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform
import simd

/// The geometry of the elements in one rendered SVG fragment. The outermost `svg` element has a
/// layout box. Its descendants have styles and coordinate systems but no boxes of their own.
struct SVGBounds {
    /// The coordinate system that an `svg` or `symbol` element establishes.
    struct NestedViewport {
        let style: ComputedStyle
        /// Resolves the element's own attributes, whose percentages refer to the viewport around it.
        let lengths: SVGLengthContext
        let frame: CGRect
        /// The size of 100% for the contents, in user units.
        let contentSize: CGSize
    }

    /// Every element inside a viewport refers to it, so one query resolves each viewport once.
    private final class Cache {
        var viewports: [ObjectIdentifier: NestedViewport] = [:]
        var references: [String: Node?] = [:]
    }

    /// What a `use` element shows instead of its own contents.
    struct Instance {
        let target: Node
        let width: Double?
        let height: Double?
        /// The elements of the document that led here, from the outermost one inwards.
        let uses: [Node]
        /// The element of the document that `target` is a copy of.
        let original: Node
    }

    let sheet: StyleSheet
    let fonts: FontBook
    let image: (String) -> DecodedImage?
    let viewport: CGSize
    let rootFontSize: Double
    /// The outermost `svg` element, or the parent of the elements in a separate fragment.
    let root: Node
    let rootStyle: ComputedStyle
    let rootSize: CGSize
    /// The tree in which references find their elements.
    private let scope: Node
    let instance: Instance?
    /// Percentages on the outermost `svg` element refer to its containing block.
    private let containerSize: CGSize
    /// Resolves a reference in a URL that is not only a fragment to the fragment, if the URL is
    /// that of the document.
    private let documentFragment: (String) -> String?
    /// Shared with the fragments inside this one.
    let dependencies: SVGDependencies
    private let stack = NativeStackLimit()
    private let cache = Cache()

    init(_ box: Box, size: CGSize? = nil, in container: Box?, engine: Engine) {
        var style = box.style
        style["font-size"] = "\(box.fontSize)px"
        let dependencies = SVGDependencies(owner: box.node)
        Self.resolveInheritedLengths(&style, unlike: [:], lengths: box.lengths, dependencies: dependencies)
        let size = size ?? box.contentBox(in: box.frame).size
        self.init(
            box.node,
            style: style,
            size: size,
            contentSize: size,
            container: container.map { $0.contentBox(in: $0.frame).size } ?? engine.viewport,
            sheet: engine.sheet,
            fonts: engine.fonts,
            viewport: engine.viewport,
            rootFontSize: box.rootFontSize,
            dependencies: dependencies,
            image: { engine.images[$0] }
        )
    }

    /// Without a `viewBox` the contents of the root use `contentSize`.
    init(
        _ root: Node,
        style: ComputedStyle,
        size: CGSize,
        contentSize: CGSize,
        container: CGSize? = nil,
        sheet: StyleSheet,
        fonts: FontBook,
        viewport: CGSize,
        rootFontSize: Double = 16,
        dependencies: SVGDependencies? = nil,
        image: @escaping (String) -> DecodedImage? = { _ in nil }
    ) {
        self.sheet = sheet
        self.fonts = fonts
        self.image = image
        self.viewport = viewport
        self.rootFontSize = rootFontSize
        self.root = root
        rootStyle = style
        rootSize = size
        self.dependencies = dependencies ?? SVGDependencies(owner: root)
        scope = root.root(composed: false)
        documentFragment = { [weak document = root.nodeDocument] in document?.sameDocumentFragment?($0) }
        instance = nil
        containerSize = container ?? size
        cache.viewports[ObjectIdentifier(root)] = NestedViewport(
            style: style,
            lengths: lengths(style, in: containerSize),
            frame: CGRect(origin: .zero, size: size),
            contentSize: SVGViewBox(root["viewBox"])?.size ?? contentSize
        )
    }

    /// Elements that render somewhere else than their place in the tree suggests: the contents
    /// of a paint server or of a `use` element. They inherit `style` and share the viewport there.
    init(_ root: Node, style: ComputedStyle, size: CGSize, instance: Instance? = nil, in other: SVGBounds) {
        sheet = other.sheet
        fonts = other.fonts
        image = other.image
        viewport = other.viewport
        rootFontSize = other.rootFontSize
        self.root = root
        rootStyle = style
        rootSize = size
        scope = other.scope
        dependencies = other.dependencies
        documentFragment = other.documentFragment
        self.instance = instance ?? other.instance
        containerSize = size
        cache.viewports[ObjectIdentifier(root)] = NestedViewport(
            style: style,
            lengths: lengths(style, in: size),
            frame: CGRect(origin: .zero, size: size),
            contentSize: size
        )
    }

    /// SVG 2 §16.1.4. The element that a same-document reference names.
    func element(_ reference: String?) -> Node? {
        guard let reference, !reference.isEmpty else { return nil }
        if let known = cache.references[reference] { return known }
        guard
            let name = reference.first == "#"
                ? String(reference.dropFirst()) : documentFragment(reference)
        else {
            cache.references[reference] = .some(nil)
            return nil
        }
        func find(_ id: String) -> Node? {
            scope.elementByID(.unicode(id)) ?? (scope.isElement && scope["id"] == id ? scope : nil)
        }
        let found = find(name) ?? name.removingPercentEncoding.flatMap { $0 == name ? nil : find($0) }
        if let found, found !== dependencies.owner,
            !found.elementAncestors.contains(where: { $0 === dependencies.owner })
        {
            dependencies.usesOtherElements = true
        }
        cache.references[reference] = .some(found)
        return found
    }

    /// Inherited lengths whose units refer to the font of the element that declares them.
    private static let inheritedLengths = [
        "stroke-width", "stroke-dasharray", "stroke-dashoffset", "letter-spacing", "word-spacing",
    ]

    /// Resolve the font size while descending so nested relative sizes compound once.
    func style(of node: Node, inheriting parent: ComputedStyle) -> ComputedStyle {
        var style = sheet.style(for: node, inheriting: parent)
        // A computed size is always in pixels, so an equal value is the inherited one.
        if style["font-size"] != parent["font-size"] || style["font-size"] == nil {
            let inherited = pixels(parent["font-size"]) ?? 16
            let lengths = CSSLength(fontSize: inherited, viewport: viewport, rootFontSize: rootFontSize)
            if let size = style["font-size"] { dependencies.note(size) }
            style["font-size"] =
                "\(lengths.resolve(style["font-size"] ?? "", basis: inherited) ?? inherited)px"
        }
        let own = lengths(style)
        Self.resolveInheritedLengths(&style, unlike: parent, lengths: own, dependencies: dependencies)
        return style
    }

    private static func resolveInheritedLengths(
        _ style: inout ComputedStyle,
        unlike parent: ComputedStyle,
        lengths: CSSLength,
        dependencies: SVGDependencies
    ) {
        for name in inheritedLengths {
            guard let value = style[name], value != parent[name], !value.contains("%"),
                let list = svgLengthList(value),
                list.contains(where: { $0.utf8.contains { $0 >= 0x41 } && !$0.hasSuffix("px") })
            else { continue }
            let own = SVGLengthContext(viewport: .zero, lengths: lengths, dependencies: dependencies)
            let resolved = list.compactMap { own.value($0, .other).map { "\($0)px" } }
            if resolved.count == list.count { style[name] = resolved.joined(separator: ",") }
        }
    }

    /// Returns nil when an ancestor is not rendered.
    func style(of node: Node) -> ComputedStyle? {
        var style = rootStyle
        for ancestor in node.elementAncestors.prefix(while: { $0 !== root }).reversed() {
            guard !style.displayKind.isNone else { return nil }
            style = self.style(of: ancestor, inheriting: style)
        }
        return style
    }

    /// The style of a referenced element, which can be anywhere in the tree. Returns nil when
    /// it or an ancestor is not rendered.
    func styleOfReference(_ node: Node) -> ComputedStyle? {
        let ancestors = node.elementAncestors
        guard !ancestors.contains(where: { $0 === root }) else {
            return style(of: node).flatMap { $0.displayKind.isNone ? nil : $0 }
        }
        var style: ComputedStyle = [:]
        for ancestor in ancestors.reversed() {
            style = self.style(of: ancestor, inheriting: style)
            if style.displayKind.isNone { return nil }
        }
        return style
    }

    func fontSize(_ style: ComputedStyle) -> Double { pixels(style["font-size"]) ?? 16 }

    /// CSS lengths in the element's font.
    func lengths(_ style: ComputedStyle) -> CSSLength {
        CSSLength(fontSize: fontSize(style), viewport: viewport, rootFontSize: rootFontSize)
    }

    /// SVG lengths whose percentages refer to `viewport`.
    func lengths(_ style: ComputedStyle, in viewport: CGSize) -> SVGLengthContext {
        SVGLengthContext(viewport: viewport, lengths: lengths(style), dependencies: dependencies)
    }

    /// SVG attribute lengths, whose percentages refer to the element's nearest viewport.
    func lengths(of node: Node, style: ComputedStyle) -> SVGLengthContext {
        let size = node === root ? containerSize : nearestViewport(from: node.parent)?.contentSize
        return lengths(style, in: size ?? rootSize)
    }

    /// A `symbol` establishes a viewport where a `use` element shows it.
    private func establishesViewport(_ node: Node) -> Bool {
        node.namespace == .svg && (node.tag == "svg" || node.tag == "symbol")
    }

    /// The viewport of an `svg` or `symbol` element, given the size of 100% around it. Browsers
    /// read its frame from the attributes alone, so a rule for every `svg` element that sizes the
    /// outermost one does not reach the elements inside.
    func viewport(of element: Node, style: ComputedStyle, in outer: CGSize) -> NestedViewport {
        if let known = cache.viewports[ObjectIdentifier(element)] { return known }
        let lengths = lengths(style, in: outer)
        // SVG 2 §5.5. The size on a `use` element replaces that of the viewport it shows.
        let shown = instance.flatMap { $0.target === element ? $0 : nil }
        func number(_ name: String, _ axis: SVGAxis) -> Double? {
            element[name].flatMap { lengths.value($0, axis) }
        }
        let size = CGSize(
            width: max(0, shown?.width ?? number("width", .horizontal) ?? outer.width),
            height: max(0, shown?.height ?? number("height", .vertical) ?? outer.height)
        )
        let refOffset =
            element.tag == "symbol"
            ? symbolReferenceOffset(of: element, in: size, style: style)
            : .zero
        let frame = CGRect(
            x: (number("x", .horizontal) ?? 0) - refOffset.x,
            y: (number("y", .vertical) ?? 0) - refOffset.y,
            width: size.width,
            height: size.height
        )
        let resolved = NestedViewport(
            style: style,
            lengths: lengths,
            frame: frame,
            contentSize: SVGViewBox(element["viewBox"])?.size ?? frame.size
        )
        cache.viewports[ObjectIdentifier(element)] = resolved
        return resolved
    }

    /// SVG 2 §5.5.2. Resolves `<symbol refX refY>` (lengths, percentages, or
    /// `left|center|right`/`top|center|bottom`) in the symbol's content coordinate system
    /// and maps that reference point into the symbol's viewport space.
    private func symbolReferenceOffset(
        of element: Node,
        in viewportSize: CGSize,
        style: ComputedStyle
    ) -> CGPoint {
        let rawX = svgAttribute(element, "refX")
        let rawY = svgAttribute(element, "refY")
        guard rawX != nil || rawY != nil else { return .zero }

        let viewBox = SVGViewBox(element["viewBox"])
        let contents =
            viewBox.map {
                SVGImage.viewportTransform(
                    $0,
                    to: viewportSize,
                    preserveAspectRatio: element["preserveAspectRatio"]
                )
            } ?? .identity
        let contentOrigin = viewBox.map { CGPoint(x: $0.x, y: $0.y) } ?? .zero
        let contentExtent = viewBox?.size ?? viewportSize
        let contentLengths = lengths(style, in: contentExtent)

        let refX = Self.resolveSymbolReferenceCoordinate(
            rawX,
            axis: .horizontal,
            origin: contentOrigin.x,
            extent: contentExtent.width,
            lengths: contentLengths
        )
        let refY = Self.resolveSymbolReferenceCoordinate(
            rawY,
            axis: .vertical,
            origin: contentOrigin.y,
            extent: contentExtent.height,
            lengths: contentLengths
        )
        guard refX != nil || refY != nil else { return .zero }
        let mapped = CGPoint(x: refX ?? 0, y: refY ?? 0).applying(contents)
        return CGPoint(
            x: (refX != nil && mapped.x.isFinite) ? mapped.x : 0,
            y: (refY != nil && mapped.y.isFinite) ? mapped.y : 0
        )
    }

    private enum SymbolRefKeyword: String, CaseIterable {
        case left
        case center
        case right
        case top
        case bottom

        init?(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard
                let match = Self.allCases.first(where: {
                    trimmed.caseInsensitiveCompare($0.rawValue) == .orderedSame
                })
            else { return nil }
            self = match
        }
    }

    private static func resolveSymbolReferenceCoordinate(
        _ raw: String?,
        axis: SVGAxis,
        origin: Double,
        extent: Double,
        lengths: SVGLengthContext
    ) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let keyword = SymbolRefKeyword(trimmed) {
            switch (axis, keyword) {
            case (.horizontal, .left), (.vertical, .top): return origin
            case (_, .center): return origin + extent / 2
            case (.horizontal, .right), (.vertical, .bottom): return origin + extent
            default: return nil
            }
        }
        guard let resolved = lengths.value(trimmed, axis), resolved.isFinite else { return nil }
        return resolved
    }

    /// The viewport that an element or its nearest `svg` ancestor establishes. Returns nil
    /// without such an element. A viewport can depend on every viewport around it, so this
    /// resolves them from the outermost one inwards.
    private func nearestViewport(from node: Node?) -> NestedViewport? {
        var path: [Node] = []
        var viewport: NestedViewport?
        var next = node
        while let element = next {
            if establishesViewport(element) || element === root {
                viewport = cache.viewports[ObjectIdentifier(element)]
            }
            if viewport != nil { break }
            if element.isElement { path.append(element) }
            next = element.parent
        }
        var style = viewport?.style ?? rootStyle
        for element in path.drop(while: { !establishesViewport($0) }).reversed() {
            style = self.style(of: element, inheriting: style)
            guard establishesViewport(element) else { continue }
            viewport = self.viewport(of: element, style: style, in: viewport?.contentSize ?? rootSize)
        }
        return viewport
    }

    /// The position of a nested viewport and the mapping of its contents to that position.
    func contentTransform(of node: Node, in viewport: NestedViewport) -> CGAffineTransform {
        let contents =
            SVGViewBox(node["viewBox"]).map {
                SVGImage.viewportTransform(
                    $0,
                    to: viewport.frame.size,
                    preserveAspectRatio: node["preserveAspectRatio"]
                )
            } ?? .identity
        return contents.concatenating(
            CGAffineTransform(translationX: viewport.frame.minX, y: viewport.frame.minY)
        )
    }

    /// The translation of `x` and `y`.
    func offset(_ style: ComputedStyle, _ lengths: SVGLengthContext) -> CGAffineTransform {
        CGAffineTransform(
            translationX: style["x"].flatMap { lengths.value($0, .horizontal) } ?? 0,
            y: style["y"].flatMap { lengths.value($0, .vertical) } ?? 0
        )
    }

    /// The element's CSS or presentation-attribute transform in its parent's user space.
    /// The outermost `svg` element's CSS transform is already applied to its layout box.
    func elementTransform(
        of node: Node,
        style: ComputedStyle,
        viewport: CGSize? = nil
    ) -> CGAffineTransform {
        guard node !== root else { return SVGImage.transform(of: node) }
        let cssTransform = style["transform"]
        let cssTranslate = style["translate"]
        let cssRotate = style["rotate"]
        let cssScale = style["scale"]
        let cssOrigin = style["transform-origin"]
        let boxKind = style["transform-box"]?.lowercased()
        let shiftsOrigin = boxKind == "fill-box" || boxKind == "content-box" || boxKind == "stroke-box"
        let hasCSSTransform =
            cssTransform != nil
            || (cssTranslate.map { !$0.isEmpty && $0 != "none" } ?? false)
            || (cssRotate.map { !$0.isEmpty && $0 != "none" } ?? false)
            || (cssScale.map { !$0.isEmpty && $0 != "none" } ?? false)
        guard hasCSSTransform || cssOrigin != nil || (shiftsOrigin && node["transform"] != nil) else {
            return SVGImage.transform(of: node)
        }

        let cssLengths = lengths(style)
        let viewportSize = viewport ?? nearestViewport(from: node.parent)?.contentSize ?? rootSize
        var cachedRefBox: CGRect?
        func referenceBox() -> CGRect {
            if let cachedRefBox { return cachedRefBox }
            let resolved: CGRect
            switch boxKind {
            case "fill-box", "content-box":
                resolved = box(of: node, style: style) ?? .zero
            case "stroke-box":
                resolved = strokeBox(of: node, style: style) ?? .zero
            default:
                // "view-box" (initial for SVG) and "border-box".
                resolved = CGRect(origin: .zero, size: viewportSize)
            }
            cachedRefBox = resolved
            return resolved
        }

        var matrix = matrix_identity_double4x4
        // CSS Transforms 2 §7: translate, then rotate, then scale, then transform.
        if let cssTranslate, !cssTranslate.isEmpty, cssTranslate != "none",
            let offset = TransformInterpolation.resolveTranslateProperty(
                cssTranslate,
                lengths: cssLengths,
                size: referenceBox().size
            )
        {
            matrix = matrix * AbsoluteTransformList.Operation.translate(offset).matrix
        }
        if let cssRotate, !cssRotate.isEmpty, cssRotate != "none",
            let parsed = TransformInterpolation.parseRotateProperty(cssRotate), !parsed.isNone
        {
            matrix =
                matrix * AbsoluteTransformList.Operation.rotate(parsed.axis, degrees: parsed.degrees).matrix
        }
        if let cssScale, !cssScale.isEmpty, cssScale != "none",
            let factors = TransformInterpolation.parseScaleProperty(cssScale)
        {
            matrix = matrix * AbsoluteTransformList.Operation.scale(factors).matrix
        }
        if let cssTransform {
            if !cssTransform.isEmpty, cssTransform.lowercased() != "none",
                let list = AbsoluteTransformList(
                    cssTransform,
                    length: { text, axis in
                        switch axis {
                        case .x: cssLengths.resolve(text, basis: referenceBox().width)
                        case .y: cssLengths.resolve(text, basis: referenceBox().height)
                        case .z: text.contains("%") ? nil : cssLengths.resolve(text, basis: 0)
                        }
                    }
                )
            {
                matrix = matrix * list.matrix
            }
        } else if node["transform"] != nil {
            let base = SVGImage.transform(of: node)
            var baseMatrix = matrix_identity_double4x4
            baseMatrix[0] = SIMD4(base.a, base.b, 0, 0)
            baseMatrix[1] = SIMD4(base.c, base.d, 0, 0)
            baseMatrix[3] = SIMD4(base.tx, base.ty, 0, 1)
            matrix = matrix * baseMatrix
        }

        guard matrix != matrix_identity_double4x4 else { return .identity }
        let affine = CGAffineTransform(
            a: matrix[0][0],
            b: matrix[0][1],
            c: matrix[1][0],
            d: matrix[1][1],
            tx: matrix[3][0],
            ty: matrix[3][1]
        )
        // CSS Transforms 1 §7.1: transform-origin defaults to 0 0 relative to the reference box for SVG.
        let origin: CGPoint
        if let cssOrigin, !cssOrigin.isEmpty {
            let refBox = referenceBox()
            let tokens = Array(splitWhitespace(cssOrigin).prefix(2))
            let local = CSSPosition(tokens)?.resolve(in: refBox.size, lengths: cssLengths) ?? .zero
            origin = CGPoint(x: refBox.minX + local.x, y: refBox.minY + local.y)
        } else if shiftsOrigin {
            origin = referenceBox().origin
        } else {
            return affine
        }
        guard origin != .zero else { return affine }
        return CGAffineTransform(translationX: -origin.x, y: -origin.y)
            .concatenating(affine)
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y))
    }

    /// Maps the coordinate system for the contents of an element to that of its parent.
    private func transform(of node: Node, style: ComputedStyle? = nil) -> CGAffineTransform {
        let resolvedStyle = style ?? self.style(of: node)
        let own =
            resolvedStyle.map { elementTransform(of: node, style: $0) } ?? SVGImage.transform(of: node)
        guard establishesViewport(node), let viewport = nearestViewport(from: node) else {
            return own
        }
        let contents = contentTransform(of: node, in: viewport)
        return node === root ? contents : contents.concatenating(own)
    }

    /// Union of painted geometry (fills, strokes, markers, `<use>`, images, and text)
    /// in the outermost SVG viewport's CSS coordinate system.
    func paintedBounds(in viewportTransform: CGAffineTransform, viewport: CGSize) -> CGRect? {
        paintedBounds(
            of: root,
            style: rootStyle,
            transform: viewportTransform,
            outerViewport: viewport,
            isRoot: true,
            activeMarkers: []
        )
    }

    private func paintedBounds(
        of node: Node,
        style: ComputedStyle,
        transform: CGAffineTransform,
        outerViewport: CGSize,
        isRoot: Bool,
        activeMarkers: Set<ObjectIdentifier>
    ) -> CGRect? {
        guard stack.hasSpace, node.passesSVGConditions, !style.displayKind.isNone,
            svgOpacity(style["opacity"]) > 0
        else {
            return nil
        }
        let currentTransform: CGAffineTransform
        if isRoot {
            currentTransform = SVGImage.transform(of: node).concatenating(transform)
        } else {
            let own = elementTransform(of: node, style: style, viewport: outerViewport)
            currentTransform = own.concatenating(transform)
        }
        func union(_ lhs: CGRect?, _ rhs: CGRect?) -> CGRect? {
            guard let rhs, !rhs.isNull, !rhs.isEmpty,
                rhs.minX.isFinite, rhs.minY.isFinite, rhs.maxX.isFinite, rhs.maxY.isFinite
            else { return lhs }
            return lhs?.union(rhs) ?? rhs
        }
        switch node.tag {
        case "svg" where !isRoot,
            "symbol" where instance?.target === node:
            guard !SVGViewBox.disablesRendering(node["viewBox"]) else { return nil }
            let nested = viewport(of: node, style: style, in: outerViewport)
            guard nested.frame.width > 0, nested.frame.height > 0 else { return nil }
            let innerTransform = contentTransform(of: node, in: nested).concatenating(currentTransform)
            var result: CGRect?
            for child in node.renderedSVGChildren {
                result = union(
                    result,
                    paintedBounds(
                        of: child,
                        style: self.style(of: child, inheriting: style),
                        transform: innerTransform,
                        outerViewport: nested.contentSize,
                        isRoot: false,
                        activeMarkers: activeMarkers
                    )
                )
            }
            guard var bounds = result else { return nil }
            let overflow = SVGRenderer.overflowVisibility(of: node, style: style)
            if !overflow.x || !overflow.y {
                let frameBounds = nested.frame.applying(currentTransform)
                let minX = overflow.x ? bounds.minX : max(bounds.minX, frameBounds.minX)
                let maxX = overflow.x ? bounds.maxX : min(bounds.maxX, frameBounds.maxX)
                let minY = overflow.y ? bounds.minY : max(bounds.minY, frameBounds.minY)
                let maxY = overflow.y ? bounds.maxY : min(bounds.maxY, frameBounds.maxY)
                guard maxX > minX, maxY > minY else { return nil }
                bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            return bounds
        case "svg", "g", "a", "switch":
            var result: CGRect?
            for child in node.renderedSVGChildren {
                result = union(
                    result,
                    paintedBounds(
                        of: child,
                        style: self.style(of: child, inheriting: style),
                        transform: currentTransform,
                        outerViewport: outerViewport,
                        isRoot: false,
                        activeMarkers: activeMarkers
                    )
                )
            }
            return result
        case "use":
            let lengths = self.lengths(style, in: outerViewport)
            guard let shown = instance(of: node, style: style, lengths: lengths),
                let target = shown.instance?.target,
                !activeMarkers.contains(ObjectIdentifier(target))
            else { return nil }
            let useTransform = offset(style, lengths).concatenating(currentTransform)
            return shown.paintedBounds(
                of: target,
                style: shown.style(of: target, inheriting: style),
                transform: useTransform,
                outerViewport: outerViewport,
                isRoot: false,
                activeMarkers: activeMarkers
            )
        case "image":
            guard style.visibilityKind == .visible,
                node.svgImageSource != nil,
                let frame = imageFrame(of: node, style: style, lengths: lengths(style, in: outerViewport)),
                frame.width > 0, frame.height > 0
            else { return nil }
            return frame.applying(currentTransform)
        case "text":
            guard style.visibilityKind == .visible,
                let textBounds = textLayout(of: node)?.bounds(of: node),
                !textBounds.isNull, !textBounds.isEmpty
            else { return nil }
            return textBounds.applying(currentTransform)
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            guard style.visibilityKind == .visible else { return nil }
            let lengths = self.lengths(style, in: outerViewport)
            let isDashed = (style["stroke-dasharray"] ?? "none") != "none"
            guard
                let path =
                    isDashed
                    ? SVGImage.measurablePath(for: node, style: style, lengths: lengths)
                    : SVGImage.path(for: node, style: style, lengths: lengths),
                !path.isEmpty
            else { return nil }
            let localBounds = path.boundingBoxOfPath
            if ["rect", "circle", "ellipse"].contains(node.tag),
                localBounds.width == 0 || localBounds.height == 0
            {
                return nil
            }
            var result: CGRect?
            var matrix = currentTransform
            if (style["fill"] ?? "black") != "none" {
                let fillBounds = path.copy(using: &matrix)?.boundingBoxOfPath ?? localBounds.applying(matrix)
                result = union(result, fillBounds)
            }
            if let paint = style["stroke"], paint != "none",
                let stroke = SVGStroke(style, lengths: lengths)
            {
                let strokeBounds: CGRect?
                if style.vectorEffectKind == .nonScalingStroke {
                    strokeBounds = path.copy(using: &matrix).map {
                        stroke.outline(of: $0, node: node).boundingBoxOfPath
                    }
                } else {
                    let outline = stroke.outline(of: path, node: node)
                    strokeBounds =
                        outline.copy(using: &matrix)?.boundingBoxOfPath
                        ?? outline.boundingBoxOfPath.applying(matrix)
                }
                result = union(result, strokeBounds)
            }
            if SVGMarker.markableShapes.contains(node.tag) {
                let startMarker = SVGMarker.reference(from: style["marker-start"]).flatMap {
                    element($0).flatMap { SVGMarker($0, in: self) }
                }
                let midMarker = SVGMarker.reference(from: style["marker-mid"]).flatMap {
                    element($0).flatMap { SVGMarker($0, in: self) }
                }
                let endMarker = SVGMarker.reference(from: style["marker-end"]).flatMap {
                    element($0).flatMap { SVGMarker($0, in: self) }
                }
                if startMarker != nil || midMarker != nil || endMarker != nil {
                    let strokeWidth =
                        style["stroke-width"].flatMap { svgUserUnits($0) ?? lengths.value($0, .other) } ?? 1
                    for vertex in SVGMarker.vertices(of: path) {
                        let marker: SVGMarker?
                        switch vertex.position {
                        case .start: marker = startMarker
                        case .mid: marker = midMarker
                        case .end: marker = endMarker
                        }
                        guard let marker,
                            !activeMarkers.contains(ObjectIdentifier(marker.element)),
                            let placement = marker.placement(at: vertex, strokeWidth: strokeWidth)
                        else { continue }
                        let placed = placement.concatenating(currentTransform)
                        let markerTransform = marker.contentsTransform.concatenating(placed)
                        let markerFragment = SVGBounds(
                            marker.element,
                            style: marker.style,
                            size: marker.contentViewport,
                            in: self
                        )
                        var nextActive = activeMarkers
                        nextActive.insert(ObjectIdentifier(marker.element))
                        var markerBounds: CGRect?
                        for child in marker.element.renderedSVGChildren {
                            markerBounds = union(
                                markerBounds,
                                markerFragment.paintedBounds(
                                    of: child,
                                    style: markerFragment.style(of: child, inheriting: marker.style),
                                    transform: markerTransform,
                                    outerViewport: marker.contentViewport,
                                    isRoot: false,
                                    activeMarkers: nextActive
                                )
                            )
                        }
                        if marker.clipsOverflow, let bounds = markerBounds {
                            markerBounds = bounds.intersection(
                                CGRect(origin: .zero, size: marker.size).applying(placed)
                            )
                        }
                        result = union(result, markerBounds)
                    }
                }
            }
            return result
        default:
            return nil
        }
    }

    /// SVG stroke bounding box in the element's own user space (CSS Transforms 1 §7.2).
    private func strokeBox(of node: Node, style: ComputedStyle) -> CGRect? {
        guard stack.hasSpace, node.passesSVGConditions, !style.displayKind.isNone else { return nil }
        switch node.tag {
        case "svg", "g", "a", "switch",
            "symbol" where instance?.target === node:
            return node.renderedSVGChildren.reduce(nil as CGRect?) { bounds, child in
                let childStyle = self.style(of: child, inheriting: style)
                guard let box = strokeBox(of: child, style: childStyle) else { return bounds }
                let mapped = box.applying(transform(of: child, style: childStyle))
                return bounds?.union(mapped) ?? mapped
            }
        case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
            let lengths = self.lengths(of: node, style: style)
            let path =
                (style["stroke-dasharray"] ?? "none") != "none"
                ? SVGImage.measurablePath(for: node, style: style, lengths: lengths)
                : SVGImage.path(for: node, style: style, lengths: lengths)
            guard let path, !path.isEmpty else { return nil }
            var bounds = path.boundingBoxOfPath
            if let paint = style["stroke"], paint != "none",
                let stroke = SVGStroke(style, lengths: lengths)
            {
                let outline = stroke.outline(of: path, node: node).boundingBoxOfPath
                if !outline.isNull, !outline.isEmpty { bounds = bounds.union(outline) }
            }
            return bounds
        default:
            return box(of: node, style: style)
        }
    }

    /// SVG 2 §4.6.3. Maps the element's coordinate system to its nearest ancestor viewport,
    /// or to the content box of the outermost `svg` element.
    func transform(from node: Node, toOutermost: Bool) -> CGAffineTransform {
        var matrix = CGAffineTransform.identity
        for ancestor in node.elementAncestors {
            matrix = matrix.concatenating(transform(of: ancestor))
            if ancestor === root || (!toOutermost && ancestor !== node && ancestor.tag == "svg") { break }
        }
        return matrix
    }

    /// SVG 2 §8.10. An object bounding box covers the fill geometry of an element and its
    /// descendants in the element's own user space. Strokes and clipping do not affect it.
    /// Returns nil when nothing in the subtree is rendered.
    func box(of node: Node, style: ComputedStyle) -> CGRect? {
        guard stack.hasSpace, node.passesSVGConditions, !style.displayKind.isNone else { return nil }
        switch node.tag {
        case "svg", "g", "a", "switch",
            "symbol" where instance?.target === node:
            if let text = node.svgTextRoot { return textLayout(of: text)?.bounds(of: node) }
            return node.renderedSVGChildren.reduce(nil as CGRect?) { bounds, child in
                let childStyle = self.style(of: child, inheriting: style)
                guard let box = box(of: child, style: childStyle) else { return bounds }
                let mapped = box.applying(transform(of: child, style: childStyle))
                return bounds?.union(mapped) ?? mapped
            }
        case "use":
            let lengths = lengths(of: node, style: style)
            guard let shown = instance(of: node, style: style, lengths: lengths),
                let instance = shown.instance
            else { return nil }
            let targetStyle = shown.style(of: instance.target, inheriting: style)
            guard let box = shown.box(of: instance.target, style: targetStyle) else { return nil }
            return box.applying(shown.transform(of: instance.target, style: targetStyle)).applying(
                offset(style, lengths)
            )
        case "image":
            return imageFrame(of: node, style: style, lengths: lengths(of: node, style: style))
        case "foreignobject", "foreignObject":
            let lengths = lengths(of: node, style: style)
            func number(_ name: String, _ axis: SVGAxis) -> Double? {
                (style[name] ?? node[name]).flatMap { lengths.value($0, axis) }
            }
            guard let width = number("width", .horizontal), let height = number("height", .vertical) else {
                return nil
            }
            return CGRect(
                x: number("x", .horizontal) ?? 0,
                y: number("y", .vertical) ?? 0,
                width: max(0, width),
                height: max(0, height)
            )
        case "text", "tspan", "textpath", "textPath":
            return node.svgTextRoot.flatMap(textLayout)?.bounds(of: node)
        default:
            let path = SVGImage.path(for: node, style: style, lengths: lengths(of: node, style: style))
            guard let path, !path.isEmpty else { return nil }
            return path.boundingBoxOfPath
        }
    }

    /// SVG 2 §12.3. A missing dimension comes from the image. Returns nil for an empty frame.
    func imageFrame(of node: Node, style: ComputedStyle, lengths: SVGLengthContext) -> CGRect? {
        func side(_ name: String, _ axis: SVGAxis) -> Double? {
            style[name].flatMap { lengths.value($0, axis) }
        }
        var width = side("width", .horizontal)
        var height = side("height", .vertical)
        if width == nil || height == nil {
            guard let image = node.svgImageSource.flatMap(image) else { return nil }
            let natural = image.naturalSize
            let ratio = image.hasNaturalRatio && natural.height > 0 ? natural.width / natural.height : 0
            let fromHeight = ratio > 0 ? height.map { $0 * ratio } : nil
            let fromWidth = ratio > 0 ? width.map { $0 / ratio } : nil
            width = width ?? fromHeight ?? natural.width
            height = height ?? fromWidth ?? natural.height
        }
        guard let width, let height, width >= 0, height >= 0 else { return nil }
        return CGRect(x: 0, y: 0, width: width, height: height).applying(offset(style, lengths))
    }

    /// SVG 2 §5.6. The fragment that a `use` element shows. Style sheets match a copy of the
    /// referenced element, which has no ancestors. A reference to an element around any of the
    /// `use` elements that led here would never end, so it shows nothing.
    func instance(of use: Node, style: ComputedStyle, lengths: SVGLengthContext) -> SVGBounds? {
        guard let target = element(use.svgReference), target.namespace == .svg else { return nil }
        let uses = (instance?.uses ?? []) + [original(of: use)]
        guard !uses.contains(where: { $0.elementAncestors.contains { $0 === target } }) else { return nil }
        func side(_ name: String, _ axis: SVGAxis) -> Double? {
            use[name].flatMap { lengths.value($0, axis) }
        }
        // The style sheets of a shadow tree find only the elements inside it.
        var shown = target
        if scope.shadowOptions == nil, let copy = try? target.clone(in: nil, subtree: true, step: {}) {
            shown = copy
        }
        let parent: Node
        if shown === target {
            guard let own = target.parent else { return nil }
            parent = own
        } else {
            parent = Node.documentFragment()
            parent.append(shown)
        }
        return SVGBounds(
            parent,
            style: style,
            size: CGSize(width: lengths.basis(.horizontal), height: lengths.basis(.vertical)),
            instance: Instance(
                target: shown,
                width: side("width", .horizontal),
                height: side("height", .vertical),
                uses: uses,
                original: target
            ),
            in: self
        )
    }

    /// The element of the document that an element inside a copy stands for.
    private func original(of node: Node) -> Node {
        guard let instance, instance.target !== instance.original else { return node }
        var path: [Int] = []
        var next = node
        while next !== instance.target {
            guard let parent = next.parent, let index = parent.children.firstIndex(where: { $0 === next })
            else {
                return node
            }
            path.append(index)
            next = parent
        }
        return path.reversed().reduce(instance.original) { $0.children[$1] }
    }

    /// Returns nil when the text element is not rendered.
    func textLayout(of text: Node) -> SVGTextLayout? {
        guard let style = style(of: text), !style.displayKind.isNone else { return nil }
        return SVGTextLayout(text, style: style, in: self)
    }

    /// Requests the fonts for text that has no layout yet.
    func requestFonts() {
        for text in root.descendants where text.namespace == .svg && text.tag == "text" {
            _ = textLayout(of: text)
        }
    }

    private func pixels(_ value: String?) -> Double? {
        value.flatMap { $0.hasSuffix("px") ? Double($0.dropLast(2)) : nil }
    }
}

extension Node {
    /// Non-renderable SVG descriptive, definition, and animation elements bypassed by `<switch>` selection.
    private static let nonSwitchCandidateTags: Set<String> = [
        "title", "desc", "metadata", "defs", "style", "script",
        "clippath", "mask", "pattern", "marker", "symbol",
        "lineargradient", "radialgradient", "filter",
        "animate", "animatemotion", "animatetransform", "set", "mpath",
    ]

    /// SVG 2 §5.9.1. A `switch` element renders only the first renderable direct child
    /// whose conditional processing attributes evaluate to true. `display` and `visibility`
    /// do not affect `<switch>` selection.
    var renderedSVGChildren: [Node] {
        if tag.caseInsensitiveCompare("switch") == .orderedSame {
            guard
                let match = children.first(where: { child in
                    child.isElement
                        && child.namespace == .svg
                        && !Self.nonSwitchCandidateTags.contains(child.tag.lowercased())
                        && child.passesSVGConditions
                })
            else { return [] }
            return [match]
        }
        return children.filter { $0.isElement && $0.namespace == .svg && $0.passesSVGConditions }
    }

    /// SVG 2 §5.9. Whether `requiredExtensions` and `systemLanguage` allow this element to render.
    var passesSVGConditions: Bool {
        // SVG 2 §5.9.2: an absent `requiredExtensions` passes; an empty or unrecognized list fails.
        if svgAttribute(self, "requiredExtensions") != nil { return false }
        guard let languages = svgAttribute(self, "systemLanguage") else { return true }
        return Self.matchesSVGSystemLanguage(languages, preferredLanguages: Locale.preferredLanguages)
    }

    /// SVG 2 §5.9.3 / RFC 4647 basic language-range matching for `systemLanguage`.
    static func matchesSVGSystemLanguage(_ raw: String, preferredLanguages: [String]) -> Bool {
        let preferred = preferredLanguages.compactMap { entry -> String? in
            let normalized = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()
            return normalized.isEmpty ? nil : normalized
        }
        guard !preferred.isEmpty else { return false }
        return raw.split(separator: ",").contains { entry in
            let tag = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()
            guard !tag.isEmpty else { return false }
            return preferred.contains { pref in
                pref == tag || pref.hasPrefix(tag + "-") || tag.hasPrefix(pref + "-")
            }
        }
    }

    /// The `text` element that lays out this element's characters, including the element itself.
    package var svgTextRoot: Node? {
        guard namespace == .svg else { return nil }
        for element in elementAncestors {
            guard element.namespace == .svg else { return nil }
            if element.tag == "text" { return element }
            guard ["tspan", "textPath", "textpath", "a"].contains(element.tag) else { return nil }
        }
        return nil
    }
}

extension LayoutEngine {
    /// Finds the outermost `svg` element around a node. Returns nil when it is not rendered.
    private func svgFragment(of node: Node) -> SVGBounds? {
        let ancestors = node.elementAncestors.prefix { $0.namespace == .svg }
        guard let outermost = ancestors.last(where: { $0.tag == "svg" }) else { return nil }
        var pending: [(box: Box, container: Box?)] = [(root, nil)]
        while let (box, container) = pending.popLast() {
            guard box.node === outermost, !box.isGenerated else {
                pending.append(contentsOf: box.children.map { ($0, box) })
                continue
            }
            return SVGBounds(box, in: container, engine: engine)
        }
        return nil
    }

    /// The object bounding box of an SVG element, or nil when it is not rendered.
    package func svgBoundingBox(of node: Node) -> CGRect? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node) else { return nil }
        return fragment.box(of: node, style: style)
    }

    /// Maps an element's coordinates to its nearest viewport, or to the content box of the
    /// outermost `svg` element. Returns nil when the element is not rendered.
    package func svgTransform(of node: Node, toOutermost: Bool) -> CGAffineTransform? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node),
            !style.displayKind.isNone
        else { return nil }
        return fragment.transform(from: node, toOutermost: toOutermost)
    }

    package func svgLengths(of node: Node) -> SVGLengthContext? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node) else { return nil }
        return fragment.lengths(of: node, style: style)
    }

    /// The outline of a shape. Style sheets can set its geometry.
    package func svgPath(of node: Node) -> CGPath? {
        guard let fragment = svgFragment(of: node), let style = fragment.style(of: node) else { return nil }
        return SVGImage.measurablePath(
            for: node,
            style: style,
            lengths: fragment.lengths(of: node, style: style)
        )
    }

    /// The laid out characters of a `text` element, or nil when it is not rendered.
    package func svgTextLayout(of text: Node) -> SVGTextLayout? {
        svgFragment(of: text)?.textLayout(of: text)
    }

    private static let nonRenderedSVGContainers: Set<String> = [
        "defs", "clippath", "mask", "pattern", "marker", "symbol",
        "lineargradient", "radialgradient", "filter", "title", "desc",
        "metadata", "style", "script",
    ]

    /// Transformed axis-aligned client rects in viewport CSS pixels for an inline SVG descendant.
    /// Returns empty when the element is unrendered (e.g. `display: none` or inside `<defs>`).
    package func svgClientRects(of node: Node, contentTransform: CGAffineTransform) -> [CGRect] {
        guard node.namespace == .svg, let fragment = svgFragment(of: node),
            !SVGViewBox.disablesRendering(fragment.root["viewBox"])
        else { return [] }
        for ancestor in node.elementAncestors {
            if !ancestor.passesSVGConditions { return [] }
            if let parent = ancestor.parent,
                parent.isElement,
                parent.tag.caseInsensitiveCompare("switch") == .orderedSame,
                parent.renderedSVGChildren.first !== ancestor
            {
                return []
            }
            if ancestor === fragment.root { break }
            if Self.nonRenderedSVGContainers.contains(ancestor.tag.lowercased()) { return [] }
        }
        guard let style = fragment.style(of: node), !style.displayKind.isNone,
            let localBox = fragment.box(of: node, style: style), !localBox.isNull
        else { return [] }
        let toViewport = fragment.transform(from: node, toOutermost: true).concatenating(contentTransform)
        return [localBox.applying(toViewport)]
    }

    /// Hit-tests rendered inline SVG descendants inside `outermost` at a viewport CSS point,
    /// returning matches topmost-first while respecting `pointer-events`, `visibility`, and transforms.
    package func svgHitTargets(
        at point: CGPoint,
        outermost: Node,
        contentTransform: CGAffineTransform
    ) -> [Node] {
        guard outermost.namespace == .svg, let fragment = svgFragment(of: outermost),
            !SVGViewBox.disablesRendering(fragment.root["viewBox"]),
            abs(contentTransform.a * contentTransform.d - contentTransform.b * contentTransform.c) > 1e-12
        else { return [] }
        let svgPoint = point.applying(contentTransform.inverted())
        var hits: [Node] = []

        func hitTest(
            _ node: Node,
            style: ComputedStyle,
            parentTransform: CGAffineTransform,
            outerViewport: CGSize,
            in fragment: SVGBounds,
            targetNode: Node?,
            inheritedPointerEvents: PointerEvents
        ) {
            let isInstancedSymbol = node.tag == "symbol" && fragment.instance?.target === node
            guard node.passesSVGConditions, !style.displayKind.isNone,
                isInstancedSymbol || !Self.nonRenderedSVGContainers.contains(node.tag.lowercased())
            else { return }
            let pointerEvents =
                style["pointer-events"].map(PointerEvents.init)
                ?? node["pointer-events"].map(PointerEvents.init)
                ?? inheritedPointerEvents
            let isRoot = node === fragment.root && targetNode == nil
            let isNestedViewport = node.tag == "svg" && !isRoot
            let ownTransform = fragment.elementTransform(of: node, style: style, viewport: outerViewport)
            let clipTransform: CGAffineTransform
            let clipViewport: CGSize
            let nodeToParent: CGAffineTransform
            let nextViewport: CGSize
            if isRoot {
                let nested = fragment.viewport(of: node, style: style, in: outerViewport)
                nodeToParent = fragment.contentTransform(of: node, in: nested)
                nextViewport = nested.contentSize
                clipTransform = nodeToParent.concatenating(parentTransform)
                clipViewport = nextViewport
            } else if isNestedViewport {
                if SVGViewBox.disablesRendering(node["viewBox"]) { return }
                let nested = fragment.viewport(of: node, style: style, in: outerViewport)
                guard nested.frame.width > 0, nested.frame.height > 0 else { return }
                let frameTransform = ownTransform.concatenating(parentTransform)
                clipTransform = frameTransform
                clipViewport = outerViewport
                let overflow =
                    style["overflow-x"].map { OverflowMode($0, default: .hidden) }
                    ?? OverflowMode(node["overflow"] ?? "hidden", default: .hidden)
                let clips = overflow != .visible && overflow != .auto
                if clips {
                    if abs(frameTransform.a * frameTransform.d - frameTransform.b * frameTransform.c) > 1e-12
                    {
                        let local = svgPoint.applying(frameTransform.inverted())
                        if !nested.frame.contains(local) { return }
                    }
                }
                nodeToParent = fragment.contentTransform(of: node, in: nested).concatenating(ownTransform)
                nextViewport = nested.contentSize
            } else {
                nodeToParent = ownTransform
                nextViewport = outerViewport
                clipTransform = nodeToParent.concatenating(parentTransform)
                clipViewport = outerViewport
            }
            let currentTransform = nodeToParent.concatenating(parentTransform)
            let emitTarget = targetNode ?? node

            // SVG 2 / CSS Masking 1 §7.1: clipped-out regions cannot receive pointer events.
            var activeClips: Set<ObjectIdentifier> = []
            if !Self.passesSVGClipPath(
                node,
                style: style,
                at: svgPoint,
                elementTransform: clipTransform,
                viewport: clipViewport,
                in: fragment,
                activeClips: &activeClips
            ) {
                return
            }

            switch node.tag {
            case "svg", "g", "a", "switch":
                for child in node.renderedSVGChildren {
                    hitTest(
                        child,
                        style: fragment.style(of: child, inheriting: style),
                        parentTransform: currentTransform,
                        outerViewport: nextViewport,
                        in: fragment,
                        targetNode: targetNode,
                        inheritedPointerEvents: pointerEvents
                    )
                }
            case "symbol" where fragment.instance?.target === node:
                if SVGViewBox.disablesRendering(node["viewBox"]) { return }
                let nested = fragment.viewport(of: node, style: style, in: outerViewport)
                guard nested.frame.width > 0, nested.frame.height > 0 else { return }
                let frameTransform = ownTransform.concatenating(parentTransform)
                let overflow =
                    style["overflow-x"].map { OverflowMode($0, default: .hidden) }
                    ?? OverflowMode(node["overflow"] ?? "hidden", default: .hidden)
                if overflow != .visible && overflow != .auto,
                    abs(frameTransform.a * frameTransform.d - frameTransform.b * frameTransform.c) > 1e-12
                {
                    let local = svgPoint.applying(frameTransform.inverted())
                    if !nested.frame.contains(local) { return }
                }
                let symbolTransform = fragment.contentTransform(of: node, in: nested)
                    .concatenating(ownTransform)
                    .concatenating(parentTransform)
                for child in node.renderedSVGChildren {
                    hitTest(
                        child,
                        style: fragment.style(of: child, inheriting: style),
                        parentTransform: symbolTransform,
                        outerViewport: nested.contentSize,
                        in: fragment,
                        targetNode: targetNode,
                        inheritedPointerEvents: pointerEvents
                    )
                }
            case "use":
                let lengths = fragment.lengths(style, in: nextViewport)
                guard let shown = fragment.instance(of: node, style: style, lengths: lengths),
                    let target = shown.instance?.target
                else { return }
                let useTransform = fragment.offset(style, lengths).concatenating(currentTransform)
                hitTest(
                    target,
                    style: shown.style(of: target, inheriting: style),
                    parentTransform: useTransform,
                    outerViewport: nextViewport,
                    in: shown,
                    targetNode: emitTarget,
                    inheritedPointerEvents: pointerEvents
                )
            case "path", "rect", "circle", "ellipse", "line", "polyline", "polygon":
                guard !pointerEvents.isNone else { return }
                let visible = style.visibilityKind == .visible
                let checksVisibility =
                    pointerEvents == .visiblePainted || pointerEvents == .visibleFill
                    || pointerEvents == .visibleStroke || pointerEvents == .visible
                if checksVisibility, !visible { return }
                guard
                    abs(currentTransform.a * currentTransform.d - currentTransform.b * currentTransform.c)
                        > 1e-12
                else { return }
                let localPoint = svgPoint.applying(currentTransform.inverted())
                let lengths = fragment.lengths(style, in: nextViewport)
                let isDashed = (style["stroke-dasharray"] ?? "none") != "none"
                guard
                    let path =
                        isDashed
                        ? SVGImage.measurablePath(for: node, style: style, lengths: lengths)
                        : SVGImage.path(for: node, style: style, lengths: lengths),
                    !path.isEmpty
                else { return }
                let hasFill = (style["fill"] ?? "black") != "none"
                let hasStroke = (style["stroke"] ?? "none") != "none"
                let testFill: Bool
                let testStroke: Bool
                switch pointerEvents {
                case .all, .visible:
                    testFill = true
                    testStroke = true
                case .fill, .visibleFill:
                    testFill = true
                    testStroke = false
                case .stroke, .visibleStroke:
                    testFill = false
                    testStroke = true
                case .boundingBox:
                    if path.boundingBoxOfPath.contains(localPoint) { hits.append(emitTarget) }
                    return
                default:
                    testFill = hasFill
                    testStroke = hasStroke
                }
                let rule: CGPathFillRule = style.fillRuleKind == .evenodd ? .evenOdd : .winding
                let hitFill = testFill && path.contains(localPoint, using: rule)
                let hitStroke: Bool
                if testStroke, let stroke = SVGStroke(style, lengths: lengths) {
                    if style.vectorEffectKind == .nonScalingStroke {
                        // SVG 2 §8.11: non-scaling strokes are outlined in the outermost SVG host space.
                        var matrix = currentTransform
                        hitStroke =
                            path.copy(using: &matrix).map {
                                stroke.outline(of: $0, node: node).contains(svgPoint)
                            } ?? false
                    } else {
                        hitStroke = stroke.outline(of: path, node: node).contains(localPoint)
                    }
                } else {
                    hitStroke = false
                }
                if hitFill || hitStroke { hits.append(emitTarget) }
            case "image", "foreignobject", "foreignObject", "text":
                guard !pointerEvents.isNone else { return }
                let checksVisibility =
                    pointerEvents == .visiblePainted || pointerEvents == .visibleFill
                    || pointerEvents == .visibleStroke || pointerEvents == .visible
                if checksVisibility, style.visibilityKind != .visible {
                    return
                }
                guard
                    abs(currentTransform.a * currentTransform.d - currentTransform.b * currentTransform.c)
                        > 1e-12,
                    let localBox = fragment.box(of: node, style: style), !localBox.isNull
                else { return }
                if localBox.contains(svgPoint.applying(currentTransform.inverted())) {
                    hits.append(emitTarget)
                }
            default:
                break
            }
        }

        hitTest(
            fragment.root,
            style: fragment.rootStyle,
            parentTransform: .identity,
            outerViewport: fragment.rootSize,
            in: fragment,
            targetNode: nil,
            inheritedPointerEvents: .visiblePainted
        )
        return hits.reversed()
    }

    // MARK: - Inline SVG clip-path hit-testing

    private enum SVGHitClipUnits: String, CaseIterable {
        case userSpaceOnUse
        case objectBoundingBox

        init(_ raw: String?) {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self =
                Self.allCases.first { trimmed.caseInsensitiveCompare($0.rawValue) == .orderedSame }
                ?? .userSpaceOnUse
        }
    }

    private enum SVGHitClipRule: String, CaseIterable {
        case nonzero
        case evenodd

        init(_ raw: String?) {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self =
                Self.allCases.first { trimmed.caseInsensitiveCompare($0.rawValue) == .orderedSame }
                ?? .nonzero
        }
    }

    private enum SVGHitRadiusKeyword: String, CaseIterable {
        case closestSide = "closest-side"
        case farthestSide = "farthest-side"

        init?(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard
                let match = Self.allCases.first(where: {
                    trimmed.caseInsensitiveCompare($0.rawValue) == .orderedSame
                })
            else { return nil }
            self = match
        }
    }

    private static func passesSVGClipPath(
        _ node: Node,
        style: ComputedStyle,
        at svgPoint: CGPoint,
        elementTransform: CGAffineTransform,
        viewport: CGSize,
        in fragment: SVGBounds,
        activeClips: inout Set<ObjectIdentifier>
    ) -> Bool {
        guard let raw = style["clip-path"] ?? svgAttribute(node, "clip-path") else { return true }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("none") != .orderedSame,
            let parsed = CSSClipPath(trimmed)
        else { return true }
        guard elementTransform.isFinite,
            abs(elementTransform.a * elementTransform.d - elementTransform.b * elementTransform.c) > 1e-12
        else { return false }
        let localPoint = svgPoint.applying(elementTransform.inverted())
        guard localPoint.x.isFinite, localPoint.y.isFinite else { return false }

        switch parsed.shape {
        case .url(let reference):
            return pointInSVGClipPathElement(
                reference: reference,
                for: node,
                style: style,
                at: localPoint,
                viewport: viewport,
                in: fragment,
                activeClips: &activeClips
            )
        default:
            let reference = fragment.box(of: node, style: style) ?? CGRect(origin: .zero, size: viewport)
            guard
                let (path, evenOdd) = svgBasicClipShapePath(
                    parsed.shape,
                    reference: reference,
                    lengths: fragment.lengths(style)
                )
            else { return true }
            guard !path.isEmpty else { return false }
            return path.contains(localPoint, using: evenOdd ? .evenOdd : .winding)
        }
    }

    private static func pointInSVGClipPathElement(
        reference: String,
        for node: Node,
        style: ComputedStyle,
        at localPoint: CGPoint,
        viewport: CGSize,
        in fragment: SVGBounds,
        activeClips: inout Set<ObjectIdentifier>
    ) -> Bool {
        guard
            let clipElement = fragment.element(reference)
                ?? svgFragmentElement(reference, tag: "clippath", from: node),
            clipElement.tag.caseInsensitiveCompare("clippath") == .orderedSame
        else { return true }
        let clipID = ObjectIdentifier(clipElement)
        guard activeClips.insert(clipID).inserted else { return true }
        defer { activeClips.remove(clipID) }

        let units = SVGHitClipUnits(svgAttribute(clipElement, "clipPathUnits"))
        let isObjectBBox = units == .objectBoundingBox
        let clipStyle = fragment.styleOfReference(clipElement) ?? style
        let lengthViewport: CGSize
        var rootTransform: CGAffineTransform
        if isObjectBBox {
            guard let bbox = fragment.box(of: node, style: style),
                bbox.width > 0, bbox.height > 0,
                bbox.minX.isFinite, bbox.minY.isFinite, bbox.width.isFinite, bbox.height.isFinite
            else { return false }
            lengthViewport = CGSize(width: 1, height: 1)
            let clipOwn = fragment.elementTransform(
                of: clipElement,
                style: clipStyle,
                viewport: lengthViewport
            )
            rootTransform = clipOwn.concatenating(
                CGAffineTransform(translationX: bbox.minX, y: bbox.minY)
                    .scaledBy(x: bbox.width, y: bbox.height)
            )
        } else {
            lengthViewport = viewport
            rootTransform = fragment.elementTransform(
                of: clipElement,
                style: clipStyle,
                viewport: lengthViewport
            )
        }
        guard rootTransform.isFinite else { return false }

        // CSS Masking 1 §7.2: if the `<clipPath>` itself has a `clip-path`, intersect with it.
        if let nestedRaw = clipStyle["clip-path"] ?? svgAttribute(clipElement, "clip-path"),
            let nestedParsed = CSSClipPath(nestedRaw),
            case .url(let nestedRef) = nestedParsed.shape,
            !pointInSVGClipPathElement(
                reference: nestedRef,
                for: node,
                style: style,
                at: localPoint,
                viewport: viewport,
                in: fragment,
                activeClips: &activeClips
            )
        {
            return false
        }

        let baseLengths = SVGLengthContext(viewport: lengthViewport, lengths: fragment.lengths(style))

        func clipRule(of element: Node, style elStyle: ComputedStyle?) -> CGPathFillRule {
            let value =
                elStyle?["clip-rule"]
                ?? inlineStyleProperty(element, "clip-rule")
                ?? svgAttribute(element, "clip-rule")
            return SVGHitClipRule(value) == .evenodd ? .evenOdd : .winding
        }

        func containsInShape(_ element: Node, transform: CGAffineTransform) -> Bool {
            let elStyle = fragment.styleOfReference(element) ?? style
            guard !elStyle.displayKind.isNone, elStyle.visibilityKind == .visible else { return false }
            guard transform.isFinite,
                abs(transform.a * transform.d - transform.b * transform.c) > 1e-12
            else { return false }
            let shapePoint = localPoint.applying(transform.inverted())
            guard shapePoint.x.isFinite, shapePoint.y.isFinite else { return false }
            let rule = clipRule(of: element, style: elStyle)

            let inside: Bool
            if element.tag.caseInsensitiveCompare("text") == .orderedSame {
                let textLayout = SVGTextLayout(element, style: elStyle, in: fragment)
                let content = textLayout.content
                var visibleUnits = [Bool](repeating: false, count: content.units.count)
                for run in content.runs where run.style.visibilityKind == .visible {
                    for index in run.range where index < visibleUnits.count {
                        visibleUnits[index] = true
                    }
                }
                let renderedGlyphs = textLayout.glyphs.filter { glyph in
                    let index = glyph.character
                    return index < visibleUnits.count && visibleUnits[index]
                        && textLayout.characters[index].isRendered
                }
                guard !renderedGlyphs.isEmpty else { return false }
                let outline = textLayout.outline(of: renderedGlyphs)
                inside = !outline.isEmpty && outline.contains(shapePoint, using: rule)
            } else {
                guard
                    let path = SVGImage.path(
                        for: element,
                        number: { attr, axis in
                            element[attr].flatMap { baseLengths.value($0, axis) }
                        }
                    ), !path.isEmpty
                else { return false }
                inside = path.contains(shapePoint, using: rule)
            }
            guard inside else { return false }

            // CSS Masking 1 §7.2: clip-path on a clipPath child restricts that child.
            if let childClipRaw = elStyle["clip-path"] ?? svgAttribute(element, "clip-path"),
                let childParsed = CSSClipPath(childClipRaw),
                case .url(let childRef) = childParsed.shape
            {
                return pointInSVGClipPathElement(
                    reference: childRef,
                    for: node,
                    style: style,
                    at: localPoint,
                    viewport: viewport,
                    in: fragment,
                    activeClips: &activeClips
                )
            }
            return true
        }

        func containsInChildren(of parent: Node, transform: CGAffineTransform) -> Bool {
            for child in parent.renderedSVGChildren {
                let childStyle = fragment.styleOfReference(child) ?? style
                let childOwn = fragment.elementTransform(
                    of: child,
                    style: childStyle,
                    viewport: lengthViewport
                )
                let childTransform = childOwn.concatenating(transform)
                guard childTransform.isFinite else { continue }
                if child.tag.caseInsensitiveCompare("g") == .orderedSame
                    || child.tag.caseInsensitiveCompare("switch") == .orderedSame
                {
                    let id = ObjectIdentifier(child)
                    guard activeClips.insert(id).inserted else { continue }
                    let hit = containsInChildren(of: child, transform: childTransform)
                    activeClips.remove(id)
                    if hit { return true }
                } else if child.tag.caseInsensitiveCompare("use") == .orderedSame {
                    guard let href = child.svgReference ?? child["xlink:href"],
                        let target = fragment.element(href)
                            ?? svgFragmentElement(href, tag: nil, from: child),
                        target.passesSVGConditions
                    else { continue }
                    let id = ObjectIdentifier(target)
                    guard activeClips.insert(id).inserted else { continue }
                    let dx = child["x"].flatMap { baseLengths.value($0, .horizontal) } ?? 0
                    let dy = child["y"].flatMap { baseLengths.value($0, .vertical) } ?? 0
                    let offsetTransform = CGAffineTransform(translationX: dx, y: dy)
                        .concatenating(childTransform)
                    let targetStyle = fragment.styleOfReference(target) ?? style
                    let targetOwn = fragment.elementTransform(
                        of: target,
                        style: targetStyle,
                        viewport: lengthViewport
                    )
                    let useTransform = targetOwn.concatenating(offsetTransform)
                    let hit: Bool
                    if !useTransform.isFinite {
                        hit = false
                    } else if target.tag.caseInsensitiveCompare("g") == .orderedSame
                        || target.tag.caseInsensitiveCompare("switch") == .orderedSame
                    {
                        hit = containsInChildren(of: target, transform: useTransform)
                    } else {
                        hit = containsInShape(target, transform: useTransform)
                    }
                    activeClips.remove(id)
                    if hit { return true }
                } else if containsInShape(child, transform: childTransform) {
                    return true
                }
            }
            return false
        }

        return containsInChildren(of: clipElement, transform: rootTransform)
    }

    private static func inlineStyleProperty(_ element: Node, _ property: String) -> String? {
        guard let inline = element["style"] else { return nil }
        var matched: String?
        for part in inline.split(separator: ";") {
            let pair = part.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if name.caseInsensitiveCompare(property) == .orderedSame {
                matched = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return matched
    }

    private static func svgBasicClipShapePath(
        _ shape: CSSClipPath.Shape,
        reference: CGRect,
        lengths: CSSLength
    ) -> (path: CGPath, evenOdd: Bool)? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()
        func point(_ p: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(p.x, basis: reference.width),
                let y = lengths.resolve(p.y, basis: reference.height),
                x.isFinite, y.isFinite
            else { return nil }
            return CGPoint(x: reference.minX + x, y: reference.minY + y)
        }
        func radius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
            switch SVGHitRadiusKeyword(value) {
            case .closestSide: distances.min()
            case .farthestSide: distances.max()
            case nil: lengths.resolve(value, basis: basis).map { max(0, $0) }
            }
        }
        switch shape {
        case .box:
            return (CGPath(rect: reference, transform: nil), false)
        case .inset(let inset):
            let edges = inset.edges.enumerated().compactMap { index, edge in
                lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
            }
            guard edges.count == 4 else { return nil }
            let extentX = edges[3] + edges[1]
            let extentY = edges[0] + edges[2]
            let x = extentX > reference.width ? edges[3] * reference.width / extentX : edges[3]
            let y = extentY > reference.height ? edges[0] * reference.height / extentY : edges[0]
            let w = max(0, reference.width - extentX)
            let h = max(0, reference.height - extentY)
            let rect = CGRect(x: reference.minX + x, y: reference.minY + y, width: w, height: h)
            guard let radii = inset.radii else {
                return (CGPath(rect: rect, transform: nil), false)
            }
            let horizontal = radii.x.compactMap { lengths.resolve($0, basis: w).map { max(0, $0) } }
            let vertical = radii.y.compactMap { lengths.resolve($0, basis: h).map { max(0, $0) } }
            guard horizontal.count == 4, vertical.count == 4 else { return nil }
            let corners = zip(horizontal, vertical).map { CGSize(width: $0, height: $1) }
            let fitted = CornerRadii(
                topLeft: corners[0],
                topRight: corners[1],
                bottomRight: corners[2],
                bottomLeft: corners[3]
            ).fitted(to: rect.size)
            return (fitted.path(in: rect), false)
        case .ellipse(let ellipse):
            guard let center = point(ellipse.center) else { return nil }
            let horizontal: [Double] = [abs(center.x - reference.minX), abs(reference.maxX - center.x)]
            let vertical: [Double] = [abs(center.y - reference.minY), abs(reference.maxY - center.y)]
            let rx: Double
            let ry: Double
            if ellipse.isCircle {
                guard let r = radius(ellipse.radii[0], horizontal + vertical, basis: diagonal), r.isFinite
                else { return nil }
                rx = r
                ry = r
            } else {
                guard let x = radius(ellipse.radii[0], horizontal, basis: reference.width),
                    let y = radius(ellipse.radii[1], vertical, basis: reference.height),
                    x.isFinite, y.isFinite
                else { return nil }
                rx = x
                ry = y
            }
            let rect = CGRect(x: center.x - rx, y: center.y - ry, width: rx * 2, height: ry * 2)
            return (CGPath(ellipseIn: rect, transform: nil), false)
        case .polygon(let points, let evenOdd):
            let vertices = points.compactMap(point)
            guard vertices.count == points.count else { return nil }
            let path = CGMutablePath()
            path.addLines(between: vertices)
            path.closeSubpath()
            return (path, evenOdd)
        case .path(let segments, let evenOdd):
            var origin = CGAffineTransform(translationX: reference.minX, y: reference.minY)
            guard let path = svgPathData(segments.text)?.copy(using: &origin) else { return nil }
            return (path, evenOdd)
        case .commands(let commands, let start, let evenOdd):
            guard
                let path = svgShapeCommandPath(
                    from: start,
                    commands: commands,
                    reference: reference,
                    lengths: lengths
                )
            else { return nil }
            return (path, evenOdd)
        case .url:
            return nil
        }
    }

    private static func svgShapeCommandPath(
        from start: CSSClipPath.Point,
        commands: [CSSClipPath.Command],
        reference: CGRect,
        lengths: CSSLength
    ) -> CGPath? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()
        func offset(_ p: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(p.x, basis: reference.width),
                let y = lengths.resolve(p.y, basis: reference.height),
                x.isFinite, y.isFinite
            else { return nil }
            return CGPoint(x: x, y: y)
        }
        func point(_ p: CSSClipPath.Point) -> CGPoint? {
            offset(p).map { CGPoint(x: reference.minX + $0.x, y: reference.minY + $0.y) }
        }
        guard var current = point(start) else { return nil }
        let path = CGMutablePath()
        path.move(to: current)
        var subpath = current
        var quadratic: CGPoint?
        var cubic: CGPoint?

        func end(_ target: CSSClipPath.Command.Target) -> CGPoint? {
            if target.isAbsolute { return point(target.point) }
            return offset(target.point).map { CGPoint(x: current.x + $0.x, y: current.y + $0.y) }
        }
        func control(_ control: CSSClipPath.Command.Control, end: CGPoint) -> CGPoint? {
            let origin =
                switch control.from {
                case .origin: reference.origin
                case .start: current
                case .end: end
                }
            return offset(control.point).map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
        }
        func reflected(_ p: CGPoint?) -> CGPoint {
            p.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        }

        for command in commands {
            var next = current
            var nextQuadratic: CGPoint?
            var nextCubic: CGPoint?
            switch command {
            case .move(let target):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                subpath = targetPoint
                path.move(to: targetPoint)
            case .line(let target):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                path.addLine(to: targetPoint)
            case .horizontal(let value, let isAbsolute, _):
                guard let x = lengths.resolve(value, basis: reference.width), x.isFinite else { return nil }
                next.x = (isAbsolute ? reference.minX : current.x) + x
                path.addLine(to: next)
            case .vertical(let value, let isAbsolute, _):
                guard let y = lengths.resolve(value, basis: reference.height), y.isFinite else { return nil }
                next.y = (isAbsolute ? reference.minY : current.y) + y
                path.addLine(to: next)
            case .curve(let target, let first, let second):
                guard let targetPoint = end(target), let startCtrl = control(first, end: targetPoint) else {
                    return nil
                }
                next = targetPoint
                if let second {
                    guard let lastCtrl = control(second, end: targetPoint) else { return nil }
                    path.addCurve(to: targetPoint, control1: startCtrl, control2: lastCtrl)
                    nextCubic = lastCtrl
                } else {
                    path.addQuadCurve(to: targetPoint, control: startCtrl)
                    nextQuadratic = startCtrl
                }
            case .smooth(let target, let last):
                guard let targetPoint = end(target) else { return nil }
                next = targetPoint
                if let last {
                    guard let lastCtrl = control(last, end: targetPoint) else { return nil }
                    path.addCurve(to: targetPoint, control1: reflected(cubic), control2: lastCtrl)
                    nextCubic = lastCtrl
                } else {
                    let middle = reflected(quadratic)
                    path.addQuadCurve(to: targetPoint, control: middle)
                    nextQuadratic = middle
                }
            case .arc(let target, let arc):
                let isUniform = arc.radii.count == 1
                guard let targetPoint = end(target),
                    let rx = lengths.resolve(arc.radii[0], basis: isUniform ? diagonal : reference.width),
                    let ry = isUniform ? rx : lengths.resolve(arc.radii[1], basis: reference.height),
                    rx.isFinite, ry.isFinite
                else { return nil }
                next = targetPoint
                addSVGArc(
                    from: current,
                    to: targetPoint,
                    rx: rx,
                    ry: ry,
                    rotation: arc.rotation,
                    large: arc.isLarge,
                    sweep: arc.isClockwise,
                    path: path
                )
            case .close:
                path.closeSubpath()
                next = subpath
            }
            current = next
            quadratic = nextQuadratic
            cubic = nextCubic
        }
        return path
    }
}

extension CGAffineTransform {
    fileprivate var isFinite: Bool {
        a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite
    }
}
