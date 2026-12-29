import CSS
import CoreGraphics
import Foundation
import Graphics
import simd

extension Box {
    /// CSS Motion Path 1 §4.1: computes the local motion-path matrix relative to
    /// `transform-origin`, composed after individual `translate`/`rotate`/`scale`
    /// and before `transform`. Returns `nil` for `offset-path: none`.
    func motionPathMatrix(in bounds: CGRect) -> matrix_double4x4? {
        let rawPath = self["offset-path"]
        guard !rawPath.isEmpty,
            let parsedPath = CSSMotionPath.Path.parse(rawPath)
        else { return nil }

        let distanceText = self["offset-distance"].isEmpty ? "0px" : self["offset-distance"]

        func samplePath(_ path: CGPath, closed: Bool, declaredLength: Double? = nil) -> (
            point: CGPoint, angle: Double
        )? {
            let measure = SVGPathMeasure(path)
            guard measure.length.isFinite, measure.length > 0 else { return measure.point(at: 0) }
            // Resolve percentages in the author's units before scaling mixed lengths to the measured contour.
            let basis = declaredLength.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? measure.length
            var distance = lengths.resolve(distanceText, basis: basis) ?? 0
            if closed {
                distance = distance.truncatingRemainder(dividingBy: basis)
                if distance < 0 { distance += basis }
            }
            return measure.point(at: distance * (measure.length / basis))
        }

        let sample: (point: CGPoint, angle: Double)?
        switch parsedPath {
        case .none:
            return nil
        case .path(let segments):
            guard let cgPath = svgPathData(segments.text) else { return nil }
            let isClosed = segments.segments.last.map { $0.command == "Z" || $0.command == "z" } ?? false
            sample = samplePath(cgPath, closed: isClosed)
        case .url(let reference):
            guard let shape = svgFragmentElement(reference, tag: nil, from: node), shape.namespace == .svg,
                let path = SVGImage.measurablePath(
                    for: shape,
                    lengths: SVGLengthContext(withoutLayout: shape)
                )
            else { return nil }
            var transform = SVGImage.transform(of: shape)
            guard let contour = path.copy(using: &transform) else { return nil }
            var closed = false
            contour.applyWithBlock { closed = $0.pointee.type == .closeSubpath }
            sample = samplePath(
                contour,
                closed: closed,
                declaredLength: svgAttribute(shape, "pathLength").flatMap(Double.init)
            )
        case .shape(let clip):
            let (reference, boxRadii) = motionPathReferenceBox(for: clip.reference)
            guard
                let cgPath = Self.basicShapeMotionPath(
                    clip,
                    in: reference,
                    boxRadii: boxRadii,
                    lengths: lengths
                )
            else {
                return nil
            }
            let isClosed: Bool
            switch clip.shape {
            case .commands(let commands, _, _):
                isClosed = commands.last == .close
            case .path(let segments, _):
                isClosed = segments.segments.last.map { $0.command == "Z" || $0.command == "z" } ?? false
            case .box, .inset, .ellipse, .polygon:
                isClosed = true
            case .url:
                isClosed = false
            }
            sample = samplePath(cgPath, closed: isClosed)
        case .ray(let degrees, let size, let contain, let position):
            let boxSize = bounds.size
            let containingSize = CGSize(
                width: ancestorContainerWidth ?? viewport.width,
                height: ancestorContainerHeight ?? viewport.height
            )
            let resolvedOffsetPosition: CGPoint?
            let rawOffsetPosition = self["offset-position"].trimmingCharacters(in: .whitespacesAndNewlines)
            let offsetPositionLower = rawOffsetPosition.asciiLowercased
            if !offsetPositionLower.isEmpty, offsetPositionLower != "normal",
                offsetPositionLower != "auto",
                let parsedPosition = CSSPosition(splitWhitespace(rawOffsetPosition))
            {
                resolvedOffsetPosition = parsedPosition.resolve(in: containingSize, lengths: lengths)
            } else {
                resolvedOffsetPosition = nil
            }
            let origin: CGPoint
            let extentSize: CGSize
            if let explicitOrigin = position?.resolve(in: containingSize, lengths: lengths) {
                origin = explicitOrigin
                extentSize = containingSize
            } else if let offsetOrigin = resolvedOffsetPosition {
                origin = offsetOrigin
                extentSize = containingSize
            } else {
                origin = CGPoint(x: boxSize.width / 2, y: boxSize.height / 2)
                extentSize = boxSize
            }
            let radians = degrees * .pi / 180
            // CSS Motion Path 1 §2.1.2: 0deg points up (0, -1), rotating clockwise.
            let dir = SIMD2(sin(radians), -cos(radians))
            var rayLength = Self.rayExtent(from: origin, direction: dir, size: size, in: extentSize)
            if contain {
                // CSS Motion Path 1 §2.1.2: reduce ray length by half the largest dimension of
                // the element's border box, floored at zero.
                rayLength = max(0, rayLength - max(boxSize.width, boxSize.height) / 2)
            }
            let distance = lengths.resolve(distanceText, basis: rayLength) ?? 0
            sample = (
                CGPoint(x: origin.x + dir.x * distance, y: origin.y + dir.y * distance),
                atan2(dir.y, dir.x)
            )
        }

        guard let (point, tangentRadians) = sample else { return nil }

        let rotateValue = self["offset-rotate"]
        let rotation =
            rotateValue.isEmpty
            ? CSSMotionPath.Rotate.auto(offsetDegrees: 0)
            : (CSSMotionPath.Rotate.parse(rotateValue) ?? .auto(offsetDegrees: 0))
        let degrees: Double
        switch rotation {
        case .auto(let offsetDegrees):
            degrees = tangentRadians * 180 / .pi + offsetDegrees
        case .fixed(let fixedDegrees):
            degrees = fixedDegrees
        }

        let originXY = position(Array(splitWhitespace(self["transform-origin"]).prefix(2)), in: bounds.size)
        let anchorText = self["offset-anchor"]
        let anchorXY: CGPoint
        if anchorText.isEmpty || anchorText.asciiLowercased == "auto" {
            anchorXY = originXY
        } else {
            anchorXY = position(splitWhitespace(anchorText), in: bounds.size)
        }

        // In transform-origin-relative space, translate anchor to path point and rotate about anchor.
        let toPoint = AbsoluteTransformList.Operation.translate(
            SIMD3(point.x - originXY.x, point.y - originXY.y, 0)
        ).matrix
        let turn =
            degrees == 0
            ? matrix_identity_double4x4
            : AbsoluteTransformList.Operation.rotate(SIMD3(0, 0, 1), degrees: degrees).matrix
        let fromAnchor = AbsoluteTransformList.Operation.translate(
            SIMD3(originXY.x - anchorXY.x, originXY.y - anchorXY.y, 0)
        ).matrix
        return toPoint * turn * fromAnchor
    }

    /// The containing-block box providing `<coord-box>` edges and corner radii,
    /// when this box is inside a non-root layout container.
    private var motionPathContainingBlock: Box? {
        var current = decorationParent
        while let box = current, box.displayKind.isContents {
            current = box.decorationParent
        }
        guard let box = current else { return nil }
        if box.node.tag == "html" { return nil }
        if box.node.tag == "body" {
            let hasExplicitHeight =
                box.style["height"].flatMap { box.lengths.resolve($0, basis: viewport.height) } != nil
            guard hasExplicitHeight else { return nil }
        }
        return box
    }

    /// Resolves the `<coord-box>` reference rectangle and corner radii in this
    /// box's local border-box coordinate space.
    private func motionPathReferenceBox(
        for referenceBox: CSSClipPath.ReferenceBox
    ) -> (rect: CGRect, radii: CornerRadii) {
        if let container = motionPathContainingBlock {
            let borderOrigin = CGPoint(
                x: -(container.border.left + container.padding.left + frame.minX) + container.scrollOffset.x,
                y: -(container.border.top + container.padding.top + frame.minY) + container.scrollOffset.y
            )
            let borderBox = CGRect(origin: borderOrigin, size: container.frame.size)
            let borderRadii = container.cornerRadii(in: borderBox.size)
            switch referenceBox {
            case .border, .halfBorder:
                return (borderBox, borderRadii.fitted(to: borderBox.size))
            case .padding:
                let rect = borderBox.inset(by: container.border)
                return (rect, borderRadii.inset(from: borderBox, to: rect).fitted(to: rect.size))
            case .content:
                let rect = container.contentBox(in: borderBox)
                return (rect, borderRadii.inset(from: borderBox, to: rect).fitted(to: rect.size))
            case .margin:
                let rect = borderBox.inset(
                    by: Edges(
                        top: -container.margin.top,
                        right: -container.margin.right,
                        bottom: -container.margin.bottom,
                        left: -container.margin.left
                    )
                )
                return (
                    rect,
                    Self.expandBorderRadiiToMarginBox(borderRadii, margin: container.margin)
                        .fitted(to: rect.size)
                )
            }
        }
        let containingSize = CGSize(
            width: ancestorContainerWidth ?? viewport.width,
            height: ancestorContainerHeight ?? viewport.height
        )
        return (CGRect(origin: .zero, size: containingSize), .zero)
    }

    /// CSS Shapes 1 §4.1 / CSS Motion Path 1: margin-box corner radius expansion from border-box radii.
    private static func expandBorderRadiiToMarginBox(_ radii: CornerRadii, margin: Edges) -> CornerRadii {
        func axis(_ r: Double, _ m: Double) -> Double {
            guard r > 0 else { return 0 }
            if m < 0 { return max(0, r + m) }
            if r >= m { return r + m }
            let ratio = r / m - 1
            return r + m * (1 + ratio * ratio * ratio)
        }
        return CornerRadii(
            topLeft: CGSize(
                width: axis(Double(radii.x[0]), margin.left),
                height: axis(Double(radii.y[0]), margin.top)
            ),
            topRight: CGSize(
                width: axis(Double(radii.x[1]), margin.right),
                height: axis(Double(radii.y[1]), margin.top)
            ),
            bottomRight: CGSize(
                width: axis(Double(radii.x[2]), margin.right),
                height: axis(Double(radii.y[2]), margin.bottom)
            ),
            bottomLeft: CGSize(
                width: axis(Double(radii.x[3]), margin.left),
                height: axis(Double(radii.y[3]), margin.bottom)
            )
        )
    }

    /// CSS Motion Path 1 §2.1.3: builds closed clockwise rounded-rectangle perimeter
    /// starting immediately after the top-left corner curve.
    private static func roundedRectMotionPath(in bounds: CGRect, radii: CornerRadii) -> CGPath? {
        guard bounds.minX.isFinite, bounds.minY.isFinite,
            bounds.width.isFinite, bounds.height.isFinite
        else { return nil }
        if bounds.width <= 0 && bounds.height <= 0 {
            let point = CGMutablePath()
            point.move(to: bounds.origin)
            return point
        }
        let path = CGMutablePath()
        let fitted = radii.fitted(to: bounds.size)
        if fitted == .zero {
            path.move(to: CGPoint(x: bounds.minX, y: bounds.minY))
            path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.minY))
            path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY))
            path.addLine(to: CGPoint(x: bounds.minX, y: bounds.maxY))
            path.closeSubpath()
            return path
        }
        let tl = CGSize(width: Double(fitted.x[0]), height: Double(fitted.y[0]))
        let tr = CGSize(width: Double(fitted.x[1]), height: Double(fitted.y[1]))
        let br = CGSize(width: Double(fitted.x[2]), height: Double(fitted.y[2]))
        let bl = CGSize(width: Double(fitted.x[3]), height: Double(fitted.y[3]))
        func addCorner(center: CGPoint, size: CGSize, start: Double, end: Double) {
            guard size.width > 0 && size.height > 0 else { return }
            let arc = CGMutablePath()
            arc.addArc(center: .zero, radius: 1, startAngle: start, endAngle: end, clockwise: false)
            let t = CGAffineTransform(translationX: center.x, y: center.y).scaledBy(
                x: size.width,
                y: size.height
            )
            path.addPath(arc, transform: t)
        }
        // Start on the top edge immediately after the top-left corner curve, proceeding clockwise.
        path.move(to: CGPoint(x: bounds.minX + tl.width, y: bounds.minY))
        path.addLine(to: CGPoint(x: bounds.maxX - tr.width, y: bounds.minY))
        addCorner(
            center: CGPoint(x: bounds.maxX - tr.width, y: bounds.minY + tr.height),
            size: tr,
            start: -.pi / 2,
            end: 0
        )
        path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY - br.height))
        addCorner(
            center: CGPoint(x: bounds.maxX - br.width, y: bounds.maxY - br.height),
            size: br,
            start: 0,
            end: .pi / 2
        )
        path.addLine(to: CGPoint(x: bounds.minX + bl.width, y: bounds.maxY))
        addCorner(
            center: CGPoint(x: bounds.minX + bl.width, y: bounds.maxY - bl.height),
            size: bl,
            start: .pi / 2,
            end: .pi
        )
        path.addLine(to: CGPoint(x: bounds.minX, y: bounds.minY + tl.height))
        addCorner(
            center: CGPoint(x: bounds.minX + tl.width, y: bounds.minY + tl.height),
            size: tl,
            start: .pi,
            end: 3 * .pi / 2
        )
        // The four edges and four corner arcs already close at (minX + tl.width, minY);
        // omitting closeSubpath() avoids a phantom chord back to the last addPath moveToPoint.
        return path
    }

    /// CSS Motion Path 1 §2.1.3: builds paths for basic shapes, `shape()`, and
    /// standalone `<coord-box>` perimeters in CSS Y-down coordinates.
    private static func basicShapeMotionPath(
        _ clip: CSSClipPath,
        in reference: CGRect,
        boxRadii: CornerRadii,
        lengths: CSSLength
    ) -> CGPath? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()

        func resolveOffset(_ point: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(point.x, basis: reference.width),
                let y = lengths.resolve(point.y, basis: reference.height),
                x.isFinite, y.isFinite
            else { return nil }
            return CGPoint(x: x, y: y)
        }

        func resolvePoint(_ point: CSSClipPath.Point) -> CGPoint? {
            resolveOffset(point).map { CGPoint(x: reference.minX + $0.x, y: reference.minY + $0.y) }
        }

        switch clip.shape {
        case .box:
            return roundedRectMotionPath(in: reference, radii: boxRadii)

        case .ellipse(let ellipse):
            guard let center = resolvePoint(ellipse.center) else { return nil }
            let horizontal: [Double] = [
                abs(Double(center.x - reference.minX)), abs(Double(reference.maxX - center.x)),
            ]
            let vertical: [Double] = [
                abs(Double(center.y - reference.minY)), abs(Double(reference.maxY - center.y)),
            ]
            func resolveRadius(_ value: String, _ distances: [Double], basis: Double) -> Double? {
                let r: Double? =
                    switch value {
                    case "closest-side": distances.min()
                    case "farthest-side": distances.max()
                    default: lengths.resolve(value, basis: basis).map { max(0, $0) }
                    }
                guard let r, r.isFinite else { return nil }
                return r
            }
            let rx: Double
            let ry: Double
            if ellipse.isCircle {
                guard let r = resolveRadius(ellipse.radii[0], horizontal + vertical, basis: diagonal) else {
                    return nil
                }
                rx = r
                ry = r
            } else {
                guard let x = resolveRadius(ellipse.radii[0], horizontal, basis: reference.width),
                    let y = resolveRadius(ellipse.radii[1], vertical, basis: reference.height)
                else { return nil }
                rx = x
                ry = y
            }
            if rx <= 0 && ry <= 0 {
                let point = CGMutablePath()
                point.move(to: center)
                return point
            }
            // Start at 3 o'clock (cx + rx, cy) and trace clockwise (0 -> 2π in Y-down coords).
            let unit = CGMutablePath()
            unit.move(to: CGPoint(x: 1, y: 0))
            unit.addArc(center: .zero, radius: 1, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
            unit.closeSubpath()
            var transform = CGAffineTransform(translationX: center.x, y: center.y).scaledBy(x: rx, y: ry)
            return unit.copy(using: &transform) ?? unit

        case .inset(let inset):
            let edges = inset.edges.enumerated().compactMap { index, edge in
                lengths.resolve(edge, basis: index % 2 == 0 ? reference.height : reference.width)
            }
            guard edges.count == 4, edges.allSatisfy(\.isFinite) else { return nil }
            func axis(_ size: Double, _ start: Double, _ end: Double) -> (offset: Double, size: Double) {
                let extent = start + end
                if extent > size { return (extent > 0 ? start * size / extent : 0, 0) }
                return (start, size - extent)
            }
            let ax = axis(reference.width, edges[3], edges[1])
            let ay = axis(reference.height, edges[0], edges[2])
            let bounds = CGRect(
                x: reference.minX + ax.offset,
                y: reference.minY + ay.offset,
                width: ax.size,
                height: ay.size
            )
            guard let radii = inset.radii else {
                return roundedRectMotionPath(in: bounds, radii: .zero)
            }
            let horizontal = radii.x.compactMap {
                lengths.resolve($0, basis: bounds.width).map { max(0, $0) }
            }
            let vertical = radii.y.compactMap { lengths.resolve($0, basis: bounds.height).map { max(0, $0) } }
            guard horizontal.count == 4, vertical.count == 4 else { return nil }
            let cornerRadii = CornerRadii(
                topLeft: CGSize(width: horizontal[0], height: vertical[0]),
                topRight: CGSize(width: horizontal[1], height: vertical[1]),
                bottomRight: CGSize(width: horizontal[2], height: vertical[2]),
                bottomLeft: CGSize(width: horizontal[3], height: vertical[3])
            )
            return roundedRectMotionPath(in: bounds, radii: cornerRadii)

        case .polygon(let points, _):
            let vertices = points.compactMap(resolvePoint)
            guard let first = vertices.first, vertices.count == points.count else { return nil }
            let path = CGMutablePath()
            path.move(to: first)
            for vertex in vertices.dropFirst() {
                path.addLine(to: vertex)
            }
            path.closeSubpath()
            return path

        case .path(let segments, _):
            guard let rawPath = svgPathData(segments.text) else { return nil }
            var origin = CGAffineTransform(translationX: reference.minX, y: reference.minY)
            return rawPath.copy(using: &origin) ?? rawPath

        case .commands(let commands, let from, _):
            guard var current = resolvePoint(from) else { return nil }
            let path = CGMutablePath()
            path.move(to: current)
            var subpath = current
            var quadratic: CGPoint?
            var cubic: CGPoint?

            func end(_ target: CSSClipPath.Command.Target) -> CGPoint? {
                if target.isAbsolute { return resolvePoint(target.point) }
                return resolveOffset(target.point).map { CGPoint(x: current.x + $0.x, y: current.y + $0.y) }
            }
            func control(_ control: CSSClipPath.Command.Control, end: CGPoint) -> CGPoint? {
                let origin =
                    switch control.from {
                    case .origin: reference.origin
                    case .start: current
                    case .end: end
                    }
                return resolveOffset(control.point).map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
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
                    guard let x = lengths.resolve(value, basis: reference.width), x.isFinite else {
                        return nil
                    }
                    next.x = (isAbsolute ? reference.minX : current.x) + x
                    path.addLine(to: next)
                case .vertical(let value, let isAbsolute, _):
                    guard let y = lengths.resolve(value, basis: reference.height), y.isFinite else {
                        return nil
                    }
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
                        let ry = isUniform ? rx : lengths.resolve(arc.radii[1], basis: reference.height),
                        rx.isFinite, ry.isFinite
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

        case .url:
            return nil
        }
    }

    private static func rayExtent(
        from origin: CGPoint,
        direction: SIMD2<Double>,
        size: CSSMotionPath.RaySize,
        in box: CGSize
    ) -> Double {
        let left = abs(origin.x)
        let right = abs(box.width - origin.x)
        let top = abs(origin.y)
        let bottom = abs(box.height - origin.y)
        switch size {
        case .closestSide:
            return min(left, right, top, bottom)
        case .farthestSide:
            return max(left, right, top, bottom)
        case .closestCorner:
            return min(
                hypot(left, top),
                hypot(right, top),
                hypot(left, bottom),
                hypot(right, bottom)
            )
        case .farthestCorner:
            return max(
                hypot(left, top),
                hypot(right, top),
                hypot(left, bottom),
                hypot(right, bottom)
            )
        case .sides:
            var best = Double.infinity
            if direction.x > 0 { best = min(best, (box.width - origin.x) / direction.x) }
            if direction.x < 0 { best = min(best, -origin.x / direction.x) }
            if direction.y > 0 { best = min(best, (box.height - origin.y) / direction.y) }
            if direction.y < 0 { best = min(best, -origin.y / direction.y) }
            return best.isFinite ? max(0, best) : 0
        }
    }
}
