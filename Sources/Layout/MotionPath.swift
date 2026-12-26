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
        guard !rawPath.isEmpty, rawPath.asciiLowercased != "none",
            let parsedPath = CSSMotionPath.Path.parse(rawPath)
        else { return nil }

        let distanceText = self["offset-distance"].isEmpty ? "0px" : self["offset-distance"]
        let sample: (point: CGPoint, angle: Double)?
        switch parsedPath {
        case .none:
            return nil
        case .path(let segments):
            guard let cgPath = svgPathData(segments.text) else { return nil }
            let measure = SVGPathMeasure(cgPath)
            let isClosed = segments.segments.last.map { $0.command == "Z" || $0.command == "z" } ?? false
            let distance = lengths.resolve(distanceText, basis: measure.length) ?? 0
            let effectiveDistance: Double
            if measure.length > 0 {
                if isClosed {
                    let wrapped = distance.truncatingRemainder(dividingBy: measure.length)
                    effectiveDistance = wrapped < 0 ? wrapped + measure.length : wrapped
                } else {
                    effectiveDistance = min(max(distance, 0), measure.length)
                }
            } else {
                effectiveDistance = 0
            }
            sample = measure.point(at: effectiveDistance)
        case .shape(let clip):
            let containingSize = CGSize(
                width: ancestorContainerWidth ?? viewport.width,
                height: ancestorContainerHeight ?? viewport.height
            )
            let reference = CGRect(origin: .zero, size: containingSize)
            guard let cgPath = Self.basicShapeMotionPath(clip, in: reference, lengths: lengths) else {
                return nil
            }
            let measure = SVGPathMeasure(cgPath)
            let distance = lengths.resolve(distanceText, basis: measure.length) ?? 0
            let effectiveDistance: Double
            if measure.length > 0, measure.length.isFinite {
                let wrapped = distance.truncatingRemainder(dividingBy: measure.length)
                effectiveDistance = wrapped < 0 ? wrapped + measure.length : wrapped
            } else {
                effectiveDistance = 0
            }
            sample = measure.point(at: effectiveDistance)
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

    /// CSS Motion Path 1 §2.1.3: builds closed paths for basic shapes with exact
    /// starting points and clockwise winding in CSS Y-down coordinates.
    private static func basicShapeMotionPath(
        _ clip: CSSClipPath,
        in reference: CGRect,
        lengths: CSSLength
    ) -> CGPath? {
        let diagonal = hypot(reference.width, reference.height) / 2.0.squareRoot()

        func resolvePoint(_ point: CSSClipPath.Point) -> CGPoint? {
            guard let x = lengths.resolve(point.x, basis: reference.width),
                let y = lengths.resolve(point.y, basis: reference.height),
                x.isFinite, y.isFinite
            else { return nil }
            return CGPoint(x: reference.minX + x, y: reference.minY + y)
        }

        switch clip.shape {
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
            guard bounds.minX.isFinite, bounds.minY.isFinite,
                bounds.width.isFinite, bounds.height.isFinite
            else { return nil }
            if bounds.width <= 0 && bounds.height <= 0 {
                let point = CGMutablePath()
                point.move(to: bounds.origin)
                return point
            }
            let path = CGMutablePath()
            guard let radii = inset.radii else {
                path.move(to: CGPoint(x: bounds.minX, y: bounds.minY))
                path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.minY))
                path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY))
                path.addLine(to: CGPoint(x: bounds.minX, y: bounds.maxY))
                path.closeSubpath()
                return path
            }
            let horizontal = radii.x.compactMap {
                lengths.resolve($0, basis: bounds.width).map { max(0, $0) }
            }
            let vertical = radii.y.compactMap { lengths.resolve($0, basis: bounds.height).map { max(0, $0) } }
            guard horizontal.count == 4, vertical.count == 4 else { return nil }
            let fitted = CornerRadii(
                topLeft: CGSize(width: horizontal[0], height: vertical[0]),
                topRight: CGSize(width: horizontal[1], height: vertical[1]),
                bottomRight: CGSize(width: horizontal[2], height: vertical[2]),
                bottomLeft: CGSize(width: horizontal[3], height: vertical[3])
            ).fitted(to: bounds.size)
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

        case .box, .path, .commands, .url:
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
