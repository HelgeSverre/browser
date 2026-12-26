import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// The used shape of a `clip-path`. Rounded rectangles and ellipses clip without an isolated surface.
struct BoxClip {
    enum Outline {
        case rounded(CornerRadii, isEllipse: Bool)
        case path(CGPath, evenOdd: Bool)
    }

    let bounds: CGRect
    let outline: Outline

    /// The path and fill rule of a shape that needs an isolated surface.
    var path: (path: CGPath, evenOdd: Bool)? {
        if case .path(let path, let evenOdd) = outline { return (path, evenOdd) }
        return nil
    }

    /// The clip as a shape for the surface of a group.
    var shape: ClipShape {
        switch outline {
        case .rounded(let radii, _): ClipShape(path: radii.path(in: bounds), evenOdd: false)
        case .path(let path, let evenOdd): ClipShape(path: path, evenOdd: evenOdd)
        }
    }

    func offset(by point: CGPoint) -> Self {
        let bounds = bounds.offsetBy(dx: point.x, dy: point.y)
        guard case .path(let path, let evenOdd) = outline else {
            return Self(bounds: bounds, outline: outline)
        }
        var transform = CGAffineTransform(translationX: point.x, y: point.y)
        return Self(bounds: bounds, outline: .path(path.copy(using: &transform) ?? path, evenOdd: evenOdd))
    }
}

extension HitClip {
    func intersecting(_ clip: BoxClip?) -> HitClip {
        guard let clip else { return self }
        switch clip.outline {
        case .rounded(let radii, _): return intersecting(clip.bounds, radii: radii)
        case .path(let path, let evenOdd): return intersecting(path, evenOdd: evenOdd)
        }
    }
}

extension Box {
    var hasClipPath: Bool {
        guard let value = style["clip-path"] else { return false }
        return value.lowercased() != "none"
    }

    /// The shape of the `clip-path` in the coordinate system of the frame.
    func clipPath(in frame: CGRect) -> BoxClip? {
        guard hasClipPath, let value = style["clip-path"].flatMap(CSSClipPath.init) else { return nil }
        var frame = frame
        if isInlineContainer, frame.size == .zero {
            // The first fragment is the reference box of an inline box.
            guard let first = inlineFragments?.first else { return nil }
            frame = first.offsetBy(dx: frame.minX, dy: frame.minY)
        }
        let reference = referenceBox(value.reference, in: frame)
        let geometry = ShapeGeometry(reference: reference, lengths: lengths)
        switch value.shape {
        case .box:
            // CSS Masking 1 §5.1. A lone box includes the shape of its corners.
            let radii = cornerRadii(in: frame.size).inset(from: frame, to: reference)
            return BoxClip(bounds: reference, outline: .rounded(radii, isEllipse: false))
        case .inset(let inset): return geometry.clip(inset)
        case .ellipse(let ellipse): return geometry.clip(ellipse)
        case .polygon(let points, let evenOdd):
            let vertices = points.compactMap { geometry.point($0) }
            guard vertices.count == points.count else { return nil }
            let path = CGMutablePath()
            path.addLines(between: vertices)
            path.closeSubpath()
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .path(let segments, let evenOdd):
            var origin = CGAffineTransform(translationX: reference.minX, y: reference.minY)
            guard let path = svgPathData(segments.text)?.copy(using: &origin) else { return nil }
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .commands(let commands, let from, let evenOdd):
            guard let path = geometry.path(commands, from: from) else { return nil }
            return BoxClip(bounds: path.boundingBoxOfPath, outline: .path(path, evenOdd: evenOdd))
        case .url(let url):
            return svgClipPath(url, in: reference)
        }
    }

    private func svgClipPath(_ url: String, in reference: CGRect) -> BoxClip? {
        var visitedClipPaths: Set<ObjectIdentifier> = []
        guard
            let resolved = resolveSVGClipPath(
                url,
                from: node,
                in: reference,
                visitedClipPaths: &visitedClipPaths
            )
        else { return nil }
        guard !resolved.path.isEmpty else {
            return BoxClip(bounds: .zero, outline: .path(resolved.path, evenOdd: false))
        }
        return BoxClip(
            bounds: resolved.path.boundingBoxOfPath,
            outline: .path(resolved.path, evenOdd: resolved.evenOdd)
        )
    }

    private func resolveSVGClipPath(
        _ url: String,
        from originNode: Node,
        in reference: CGRect,
        visitedClipPaths: inout Set<ObjectIdentifier>
    ) -> (path: CGPath, evenOdd: Bool)? {
        guard let clipElement = svgFragmentElement(url, tag: "clippath", from: originNode) else {
            return nil
        }
        let clipID = ObjectIdentifier(clipElement)
        guard visitedClipPaths.insert(clipID).inserted else { return nil }
        defer { visitedClipPaths.remove(clipID) }

        let units = SVGClipPathUnits(svgAttribute(clipElement, "clipPathUnits"))
        let isObjectBBox = units == .objectBoundingBox
        if isObjectBBox, reference.width <= 0 || reference.height <= 0 {
            return (CGMutablePath(), false)
        }
        let viewport = isObjectBBox ? CGSize(width: 1, height: 1) : reference.size
        var referenceTransform = CGAffineTransform(translationX: reference.minX, y: reference.minY)
        if isObjectBBox {
            referenceTransform = referenceTransform.scaledBy(x: reference.width, y: reference.height)
        }
        let clipTransform = SVGImage.transform(of: clipElement)
        let rootTransform = clipTransform.concatenating(referenceTransform)
        guard rootTransform.isFinite else { return (CGMutablePath(), false) }

        let combined = CGMutablePath()
        var visitedElements: Set<ObjectIdentifier> = [clipID]
        var evenOdd = false
        let baseLengths = SVGLengthContext(viewport: viewport, lengths: lengths)

        func collectChildren(of parent: Node, transform: CGAffineTransform) {
            for child in parent.renderedSVGChildren {
                let childTransform = SVGImage.transform(of: child).concatenating(transform)
                guard childTransform.isFinite else { continue }
                collectElement(child, transform: childTransform)
            }
        }

        func collectElement(_ element: Node, transform: CGAffineTransform) {
            guard element.passesSVGConditions, !svgClipChildIsHidden(element) else { return }
            let tag = SVGClipChildTag(element.tag)
            switch tag {
            case .group, .switchContainer:
                let id = ObjectIdentifier(element)
                guard visitedElements.insert(id).inserted else { return }
                defer { visitedElements.remove(id) }
                collectChildren(of: element, transform: transform)
            case .use:
                guard let href = element.svgReference ?? element["xlink:href"],
                    let target = svgFragmentElement(href, tag: nil, from: element)
                else { return }
                let id = ObjectIdentifier(target)
                guard visitedElements.insert(id).inserted else { return }
                defer { visitedElements.remove(id) }
                let dx = element["x"].flatMap { baseLengths.value($0, .horizontal) } ?? 0
                let dy = element["y"].flatMap { baseLengths.value($0, .vertical) } ?? 0
                let offsetTransform = CGAffineTransform(translationX: dx, y: dy).concatenating(transform)
                let targetTransform = SVGImage.transform(of: target).concatenating(offsetTransform)
                guard targetTransform.isFinite else { return }
                collectElement(target, transform: targetTransform)
            case .shape:
                appendShape(element, transform: transform)
            }
        }

        func appendShape(_ element: Node, transform: CGAffineTransform) {
            guard
                let rawPath = SVGImage.path(
                    for: element,
                    number: { attr, axis in
                        element[attr].flatMap { baseLengths.value($0, axis) }
                    }
                ), !rawPath.isEmpty
            else { return }
            var t = transform
            guard let transformed = rawPath.copy(using: &t), !transformed.isEmpty else { return }
            let shapeEvenOdd = svgClipRuleIsEvenOdd(element)
            if let nestedURL = nestedClipPathURL(on: element),
                let nested = resolveSVGClipPath(
                    nestedURL,
                    from: element,
                    in: reference,
                    visitedClipPaths: &visitedClipPaths
                )
            {
                let clipped = intersectClipPaths(
                    transformed,
                    evenOdd: shapeEvenOdd,
                    with: nested.path,
                    evenOdd: nested.evenOdd
                )
                if !clipped.isEmpty {
                    combined.addPath(clipped)
                }
                return
            }
            if shapeEvenOdd { evenOdd = true }
            combined.addPath(transformed)
        }

        collectChildren(of: clipElement, transform: rootTransform)

        // CSS Masking 1 §7.1: a `<clipPath>`'s own `clip-path="url(#...)"` intersects its clip region.
        if !combined.isEmpty, let nestedURL = nestedClipPathURL(on: clipElement),
            let nested = resolveSVGClipPath(
                nestedURL,
                from: clipElement,
                in: reference,
                visitedClipPaths: &visitedClipPaths
            )
        {
            let intersected = intersectClipPaths(
                combined,
                evenOdd: evenOdd,
                with: nested.path,
                evenOdd: nested.evenOdd
            )
            return (intersected, false)
        }

        return (combined, evenOdd)
    }

    private func inlineStyleProperty(_ element: Node, _ property: String) -> String? {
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

    private func svgClipChildIsHidden(_ element: Node) -> Bool {
        if let displayRaw = inlineStyleProperty(element, "display") ?? svgAttribute(element, "display"),
            Display(displayRaw).isNone
        {
            return true
        }
        if let visibilityRaw = inlineStyleProperty(element, "visibility")
            ?? svgAttribute(element, "visibility"),
            Visibility(visibilityRaw).isHidden
        {
            return true
        }
        return false
    }

    private func svgClipRuleIsEvenOdd(_ element: Node) -> Bool {
        if let value = inlineStyleProperty(element, "clip-rule") ?? svgAttribute(element, "clip-rule") {
            return SVGClipRule(value) == .evenOdd
        }
        return false
    }

    private func nestedClipPathURL(on element: Node) -> String? {
        guard let raw = inlineStyleProperty(element, "clip-path") ?? svgAttribute(element, "clip-path"),
            let parsed = CSSClipPath(raw),
            case .url(let url) = parsed.shape
        else { return nil }
        return url
    }

    private func intersectClipPaths(
        _ first: CGPath,
        evenOdd firstEvenOdd: Bool,
        with second: CGPath,
        evenOdd secondEvenOdd: Bool
    ) -> CGPath {
        guard !first.isEmpty, !second.isEmpty else { return CGMutablePath() }
        let lhs = firstEvenOdd ? first.normalized(using: .evenOdd) : first.normalized(using: .winding)
        let rhs = secondEvenOdd ? second.normalized(using: .evenOdd) : second.normalized(using: .winding)
        return lhs.intersection(rhs, using: .winding)
    }

    private func referenceBox(_ box: CSSClipPath.ReferenceBox, in frame: CGRect) -> CGRect {
        switch box {
        case .margin:
            return frame.inset(
                by: Edges(top: -margin.top, right: -margin.right, bottom: -margin.bottom, left: -margin.left)
            )
        case .border: return frame
        case .halfBorder:
            return frame.inset(
                by: Edges(
                    top: border.top / 2,
                    right: border.right / 2,
                    bottom: border.bottom / 2,
                    left: border.left / 2
                )
            )
        case .padding: return frame.inset(by: border)
        case .content: return contentBox(in: frame)
        }
    }
}

/// Resolves the coordinates of a basic shape against its reference box.
private struct ShapeGeometry {
    let reference: CGRect
    let lengths: CSSLength

    /// CSS Shapes 1 §3.1. The basis of a percentage that applies to both axes.
    private var diagonal: Double { hypot(reference.width, reference.height) / 2.0.squareRoot() }

    private func offset(_ point: CSSClipPath.Point) -> CGPoint? {
        guard let x = lengths.resolve(point.x, basis: reference.width),
            let y = lengths.resolve(point.y, basis: reference.height)
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    func point(_ point: CSSClipPath.Point) -> CGPoint? {
        offset(point).map { CGPoint(x: reference.minX + $0.x, y: reference.minY + $0.y) }
    }

    func clip(_ inset: CSSClipPath.Inset) -> BoxClip? {
        let edges = inset.edges.enumerated().compactMap { index, edge in
            lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
        }
        guard edges.count == 4 else { return nil }
        // CSS Shapes proportionally reduces opposing offsets when their sum
        // exceeds the corresponding dimension, leaving a zero-width or zero-height clip.
        func axis(_ size: Double, _ start: Double, _ end: Double) -> (offset: Double, size: Double) {
            let extent = start + end
            if extent > size { return (start * size / extent, 0) }
            return (start, size - extent)
        }
        let x = axis(reference.width, edges[3], edges[1])
        let y = axis(reference.height, edges[0], edges[2])
        let bounds = CGRect(
            x: reference.minX + x.offset,
            y: reference.minY + y.offset,
            width: x.size,
            height: y.size
        )
        guard let radii = inset.radii else {
            return BoxClip(bounds: bounds, outline: .rounded(.zero, isEllipse: false))
        }
        let horizontal = radii.x.compactMap { lengths.resolve($0, basis: bounds.width).map { max(0, $0) } }
        let vertical = radii.y.compactMap { lengths.resolve($0, basis: bounds.height).map { max(0, $0) } }
        guard horizontal.count == 4, vertical.count == 4 else { return nil }
        let corners = zip(horizontal, vertical).map { CGSize(width: $0, height: $1) }
        let fitted = CornerRadii(
            topLeft: corners[0],
            topRight: corners[1],
            bottomRight: corners[2],
            bottomLeft: corners[3]
        ).fitted(to: bounds.size)
        return BoxClip(bounds: bounds, outline: .rounded(fitted, isEllipse: false))
    }

    func clip(_ ellipse: CSSClipPath.Ellipse) -> BoxClip? {
        guard let center = offset(ellipse.center) else { return nil }
        let horizontal: [Double] = [abs(center.x), abs(reference.width - center.x)]
        let vertical: [Double] = [abs(center.y), abs(reference.height - center.y)]
        func radius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
            switch value {
            case "closest-side": distances.min()
            case "farthest-side": distances.max()
            default: lengths.resolve(value, basis: basis).map { max(0, $0) }
            }
        }
        let size: CGSize
        if ellipse.isCircle {
            guard let radius = radius(ellipse.radii[0], horizontal + vertical, basis: diagonal) else {
                return nil
            }
            size = CGSize(width: radius, height: radius)
        } else {
            guard let x = radius(ellipse.radii[0], horizontal, basis: reference.width),
                let y = radius(ellipse.radii[1], vertical, basis: reference.height)
            else { return nil }
            size = CGSize(width: x, height: y)
        }
        let bounds = CGRect(
            x: reference.minX + center.x - size.width,
            y: reference.minY + center.y - size.height,
            width: 2 * size.width,
            height: 2 * size.height
        )
        let radii = CornerRadii(topLeft: size, topRight: size, bottomRight: size, bottomLeft: size)
        return BoxClip(bounds: bounds, outline: .rounded(radii, isEllipse: true))
    }

    /// CSS Shapes 2 §3.4.
    func path(_ commands: [CSSClipPath.Command], from start: CSSClipPath.Point) -> CGPath? {
        guard var current = point(start) else { return nil }
        let path = CGMutablePath()
        path.move(to: current)
        var subpath = current
        // The last control point of the previous curve, which a smooth curve reflects.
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
        func reflected(_ point: CGPoint?) -> CGPoint {
            point.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        }

        for command in commands {
            var next = current
            var nextQuadratic: CGPoint?
            var nextCubic: CGPoint?
            switch command {
            case .move(let target):
                guard let point = end(target) else { return nil }
                next = point
                subpath = point
                path.move(to: point)
            case .line(let target):
                guard let point = end(target) else { return nil }
                next = point
                path.addLine(to: point)
            case .horizontal(let value, let isAbsolute, _):
                guard let x = lengths.resolve(value, basis: reference.width) else { return nil }
                next.x = (isAbsolute ? reference.minX : current.x) + x
                path.addLine(to: next)
            case .vertical(let value, let isAbsolute, _):
                guard let y = lengths.resolve(value, basis: reference.height) else { return nil }
                next.y = (isAbsolute ? reference.minY : current.y) + y
                path.addLine(to: next)
            case .curve(let target, let first, let second):
                guard let point = end(target), let start = control(first, end: point) else { return nil }
                next = point
                if let second {
                    guard let last = control(second, end: point) else { return nil }
                    path.addCurve(to: point, control1: start, control2: last)
                    nextCubic = last
                } else {
                    path.addQuadCurve(to: point, control: start)
                    nextQuadratic = start
                }
            case .smooth(let target, let last):
                guard let point = end(target) else { return nil }
                next = point
                if let last {
                    guard let last = control(last, end: point) else { return nil }
                    path.addCurve(to: point, control1: reflected(cubic), control2: last)
                    nextCubic = last
                } else {
                    let middle = reflected(quadratic)
                    path.addQuadCurve(to: point, control: middle)
                    nextQuadratic = middle
                }
            case .arc(let target, let arc):
                let isUniform = arc.radii.count == 1
                guard let point = end(target),
                    let rx = lengths.resolve(arc.radii[0], basis: isUniform ? diagonal : reference.width),
                    let ry = isUniform ? rx : lengths.resolve(arc.radii[1], basis: reference.height)
                else { return nil }
                next = point
                addSVGArc(
                    from: current,
                    to: point,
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

/// Typed `clipPathUnits` attribute keyword for HTML `clip-path: url(#...)`.
private enum SVGClipPathUnits: String, CaseIterable {
    case userSpaceOnUse
    case objectBoundingBox

    init(_ raw: String?) {
        let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self =
            Self.allCases.first { keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame }
            ?? .userSpaceOnUse
    }
}

/// Typed `clip-rule` keyword for HTML `clip-path: url(#...)`.
private enum SVGClipRule: String, CaseIterable {
    case nonzero
    case evenOdd = "evenodd"

    init(_ raw: String?) {
        let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self =
            Self.allCases.first { keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame }
            ?? .nonzero
    }
}

/// Element category inside an SVG `<clipPath>` subtree.
private enum SVGClipChildTag {
    case group
    case switchContainer
    case use
    case shape

    init(_ rawTag: String) {
        if rawTag.caseInsensitiveCompare("g") == .orderedSame {
            self = .group
        } else if rawTag.caseInsensitiveCompare("switch") == .orderedSame {
            self = .switchContainer
        } else if rawTag.caseInsensitiveCompare("use") == .orderedSame {
            self = .use
        } else {
            self = .shape
        }
    }
}

extension CGAffineTransform {
    fileprivate var isFinite: Bool {
        a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite
    }
}

/// Resolves a same-document `#id` fragment URL to an element matching `tag`
/// (case-insensitively when `tag` is non-nil). Preserves fragment case sensitivity.
func svgFragmentElement(_ reference: String, tag: String?, from node: Node) -> Node? {
    guard reference.first == "#" else { return nil }
    let rawID = String(reference.dropFirst())
    guard !rawID.isEmpty else { return nil }
    let scope = node.root(composed: false)
    func lookup(_ id: String) -> Node? {
        scope.elementByID(.unicode(id)) ?? (scope.isElement && scope["id"] == id ? scope : nil)
    }
    guard
        let found = lookup(rawID)
            ?? rawID.removingPercentEncoding.flatMap({ $0 == rawID ? nil : lookup($0) })
    else { return nil }
    if let tag, found.tag.lowercased() != tag { return nil }
    return found
}

/// Case-insensitive attribute lookup for SVG elements parsed by either HTML or XML parsers.
func svgAttribute(_ element: Node, _ name: String) -> String? {
    if let exact = element[name] { return exact }
    return element[name.lowercased()]
}
