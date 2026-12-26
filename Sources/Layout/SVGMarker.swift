import CSS
import CoreGraphics
import DOM
import Foundation

/// SVG 2 §11.7. A `<marker>` element positioned at the vertices of a markable shape.
struct SVGMarker {
    enum Units {
        case strokeWidth
        case userSpaceOnUse
    }

    enum Orient {
        case auto
        case autoStartReverse
        case angle(Double)
    }

    enum Position {
        case start
        case mid
        case end
    }

    struct Vertex {
        let point: CGPoint
        let angle: Double
        let position: Position
    }

    /// SVG 2 §11.7.1. Marker properties apply to these shapes.
    static let markableShapes: Set<String> = ["path", "line", "polyline", "polygon"]

    let element: Node
    let style: ComputedStyle
    let size: CGSize
    let refPoint: CGPoint
    let contentsTransform: CGAffineTransform
    let contentViewport: CGSize
    let units: Units
    let orient: Orient
    let clipsOverflow: Bool

    /// Returns nil when the element is not a `<marker>`, is not rendered, or has zero size.
    init?(_ element: Node, in fragment: SVGBounds) {
        guard element.namespace == .svg, element.tag == "marker",
            let style = fragment.styleOfReference(element),
            !SVGViewBox.disablesRendering(element["viewBox"])
        else { return nil }
        self.element = element
        self.style = style
        units = element["markerUnits"] == "userSpaceOnUse" ? .userSpaceOnUse : .strokeWidth

        let viewportLengths = fragment.lengths(of: element, style: style)
        let width = element["markerWidth"].flatMap { viewportLengths.value($0, .horizontal) } ?? 3
        let height = element["markerHeight"].flatMap { viewportLengths.value($0, .vertical) } ?? 3
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        size = CGSize(width: width, height: height)

        let contentOrigin: CGPoint
        if let viewBox = SVGViewBox(element["viewBox"]) {
            contentOrigin = CGPoint(x: viewBox.x, y: viewBox.y)
            contentViewport = viewBox.size
            contentsTransform = SVGImage.viewportTransform(
                viewBox,
                to: size,
                preserveAspectRatio: element["preserveAspectRatio"]
            )
        } else {
            contentOrigin = .zero
            contentViewport = size
            contentsTransform = .identity
        }

        let contentLengths = fragment.lengths(style, in: contentViewport)
        let refX = Self.referenceCoordinate(
            element["refX"],
            axis: .horizontal,
            origin: contentOrigin.x,
            extent: contentViewport.width,
            lengths: contentLengths
        )
        let refY = Self.referenceCoordinate(
            element["refY"],
            axis: .vertical,
            origin: contentOrigin.y,
            extent: contentViewport.height,
            lengths: contentLengths
        )
        refPoint = CGPoint(x: refX, y: refY).applying(contentsTransform)

        let orientText = element["orient"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch orientText {
        case "auto":
            orient = .auto
        case "auto-start-reverse":
            orient = .autoStartReverse
        default:
            orient = cssAngle(orientText, allowingUnitless: true).map { .angle($0 * .pi / 180) } ?? .angle(0)
        }

        let overflow =
            style["overflow-x"].map { OverflowMode($0, default: .hidden) }
            ?? OverflowMode(element["overflow"] ?? "hidden", default: .hidden)
        clipsOverflow = overflow != .visible && overflow != .auto
    }

    /// Maps the marker viewport (origin at `0,0`, size `markerWidth x markerHeight`) onto `vertex`.
    func placement(at vertex: Vertex, strokeWidth: Double) -> CGAffineTransform? {
        let scale: Double
        switch units {
        case .strokeWidth:
            guard strokeWidth > 0, strokeWidth.isFinite else { return nil }
            scale = strokeWidth
        case .userSpaceOnUse:
            scale = 1
        }
        let angle: Double
        switch orient {
        case .auto: angle = vertex.angle
        case .autoStartReverse: angle = vertex.position == .start ? vertex.angle + .pi : vertex.angle
        case .angle(let radians): angle = radians
        }
        return CGAffineTransform(translationX: vertex.point.x, y: vertex.point.y)
            .rotated(by: angle)
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: -refPoint.x, y: -refPoint.y)
    }

    private static func referenceCoordinate(
        _ raw: String?,
        axis: SVGAxis,
        origin: Double,
        extent: Double,
        lengths: SVGLengthContext
    ) -> Double {
        guard let raw else { return 0 }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch (axis, lower) {
        case (.horizontal, "left"), (.vertical, "top"): return origin
        case (_, "center"): return origin + extent / 2
        case (.horizontal, "right"), (.vertical, "bottom"): return origin + extent
        default: return lengths.value(raw, axis) ?? 0
        }
    }

    /// Extracts the fragment reference from a `marker-start`/`marker-mid`/`marker-end` value.
    static func reference(from value: String?) -> String? {
        guard let value, case .url(let reference, nil)? = CSSPaintValue(value) else { return nil }
        return reference
    }

    /// SVG 2 §11.7.4. Vertices and tangent bisector angles along a `CGPath`.
    static func vertices(of path: CGPath) -> [Vertex] {
        struct Segment {
            let end: CGPoint
            let startTangent: CGVector?
            let endTangent: CGVector?
        }

        struct Subpath {
            let start: CGPoint
            var segments: [Segment] = []
            var isClosed = false
        }

        func unit(_ dx: Double, _ dy: Double) -> CGVector? {
            let length = hypot(dx, dy)
            guard length > 1e-12, length.isFinite else { return nil }
            return CGVector(dx: dx / length, dy: dy / length)
        }

        func unit(_ a: CGPoint, to b: CGPoint) -> CGVector? {
            unit(b.x - a.x, b.y - a.y)
        }

        var subpaths: [Subpath] = []
        var current = CGPoint.zero
        var hasSubpath = false

        func appendSegment(to end: CGPoint, startTangent: CGVector?, endTangent: CGVector?) {
            guard hasSubpath else {
                subpaths.append(Subpath(start: end))
                hasSubpath = true
                current = end
                return
            }
            subpaths[subpaths.count - 1].segments.append(
                Segment(end: end, startTangent: startTangent, endTangent: endTangent)
            )
            current = end
        }

        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let points = element.points
            switch element.type {
            case .moveToPoint:
                subpaths.append(Subpath(start: points[0]))
                hasSubpath = true
                current = points[0]
            case .addLineToPoint:
                let tangent = unit(current, to: points[0])
                appendSegment(to: points[0], startTangent: tangent, endTangent: tangent)
            case .addQuadCurveToPoint:
                let cp = points[0]
                let end = points[1]
                let startTangent = unit(current, to: cp) ?? unit(current, to: end)
                let endTangent = unit(cp, to: end) ?? unit(current, to: end)
                appendSegment(to: end, startTangent: startTangent, endTangent: endTangent)
            case .addCurveToPoint:
                let cp1 = points[0]
                let cp2 = points[1]
                let end = points[2]
                let startTangent = unit(current, to: cp1) ?? unit(current, to: cp2) ?? unit(current, to: end)
                let endTangent = unit(cp2, to: end) ?? unit(cp1, to: end) ?? unit(current, to: end)
                appendSegment(to: end, startTangent: startTangent, endTangent: endTangent)
            case .closeSubpath:
                guard hasSubpath else { return }
                let start = subpaths[subpaths.count - 1].start
                let tangent = unit(current, to: start)
                appendSegment(to: start, startTangent: tangent, endTangent: tangent)
                subpaths[subpaths.count - 1].isClosed = true
            @unknown default:
                break
            }
        }

        var raw: [(point: CGPoint, angle: Double)] = []
        for subpath in subpaths {
            let count = subpath.segments.count
            for index in 0...count {
                let point = index == 0 ? subpath.start : subpath.segments[index - 1].end
                let incoming: CGVector?
                if index > 0 {
                    incoming = subpath.segments[..<index].last(where: { $0.endTangent != nil })?.endTangent
                } else if subpath.isClosed {
                    incoming = subpath.segments.last(where: { $0.endTangent != nil })?.endTangent
                } else {
                    incoming = nil
                }
                let outgoing: CGVector?
                if index < count {
                    outgoing =
                        subpath.segments[index...].first(where: { $0.startTangent != nil })?.startTangent
                } else if subpath.isClosed {
                    outgoing = subpath.segments.first(where: { $0.startTangent != nil })?.startTangent
                } else {
                    outgoing = nil
                }
                raw.append((point, bisectorAngle(incoming: incoming, outgoing: outgoing)))
            }
        }

        guard !raw.isEmpty else { return [] }
        return raw.enumerated().map { index, entry in
            let position: Position
            if index == 0 {
                position = .start
            } else if index == raw.count - 1 {
                position = .end
            } else {
                position = .mid
            }
            return Vertex(point: entry.point, angle: entry.angle, position: position)
        }
    }

    private static func bisectorAngle(incoming: CGVector?, outgoing: CGVector?) -> Double {
        switch (incoming, outgoing) {
        case (let inc?, let out?):
            let sx = inc.dx + out.dx
            let sy = inc.dy + out.dy
            if hypot(sx, sy) > 1e-9 { return atan2(sy, sx) }
            // SVG 2 §11.7.4: an exact 180° reversal orients perpendicular to the incoming direction.
            return atan2(inc.dx, -inc.dy)
        case (let inc?, nil):
            return atan2(inc.dy, inc.dx)
        case (nil, let out?):
            return atan2(out.dy, out.dx)
        case (nil, nil):
            return 0
        }
    }
}
