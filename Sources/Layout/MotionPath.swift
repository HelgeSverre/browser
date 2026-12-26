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
        case .ray(let degrees, let size, _, let position):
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
            let rayLength = Self.rayExtent(from: origin, direction: dir, size: size, in: extentSize)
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
