import CoreGraphics
import simd

/// A CSS transform in page coordinates, applied to column vectors (x, y, z, 1).
/// Subscripts are column, row. Painting flattens it onto the z = 0 plane.
public struct Transform3D: Sendable, Equatable {
    package var matrix: simd_double4x4

    package static let identity = Transform3D(matrix_identity_double4x4)

    package init(_ matrix: simd_double4x4) { self.matrix = matrix }

    package init(_ affine: CGAffineTransform) {
        var matrix = matrix_identity_double4x4
        matrix[0] = SIMD4(affine.a, affine.b, 0, 0)
        matrix[1] = SIMD4(affine.c, affine.d, 0, 0)
        matrix[3] = SIMD4(affine.tx, affine.ty, 0, 1)
        self.matrix = matrix
    }

    package static func translation(_ x: Double, _ y: Double, _ z: Double = 0) -> Self {
        var matrix = matrix_identity_double4x4
        matrix[3] = SIMD4(x, y, z, 1)
        return Transform3D(matrix)
    }

    /// Apply `matrix` about `origin`, as CSS does with transform-origin and perspective-origin.
    package static func about(_ origin: CGPoint, _ matrix: simd_double4x4) -> Self {
        Transform3D(
            translation(origin.x, origin.y).matrix * matrix * translation(-origin.x, -origin.y).matrix
        )
    }

    package var isIdentity: Bool { matrix == matrix_identity_double4x4 }

    /// Self applied after `other`.
    package func concatenating(_ other: Transform3D) -> Transform3D { Transform3D(matrix * other.matrix) }

    /// The 3×3 projective map of the z = 0 plane: columns x, y and translation.
    package var homography: simd_double3x3 {
        func pick(_ column: SIMD4<Double>) -> SIMD3<Double> { SIMD3(column.x, column.y, column.w) }
        return simd_double3x3(pick(matrix[0]), pick(matrix[1]), pick(matrix[3]))
    }

    /// The flattened map when it is affine, which Core Graphics can apply directly.
    package var affine: CGAffineTransform? {
        let h = homography
        guard h[0].z == 0, h[1].z == 0, h[2].z == 1 else { return nil }
        return CGAffineTransform(a: h[0].x, b: h[0].y, c: h[1].x, d: h[1].y, tx: h[2].x, ty: h[2].y)
    }

    /// The plane shows its back when the flattened map reverses orientation
    /// where it is in front of the viewer.
    package var facesBackward: Bool { homography.determinant < 0 }

    /// True when the flattened projective map collapses the z = 0 plane.
    package var isSingular: Bool { abs(homography.determinant) <= 1e-12 }

    /// The point in the plane's parent space, or nil behind the viewer.
    package func project(_ point: CGPoint) -> CGPoint? {
        let mapped = homography * SIMD3(point.x, point.y, 1)
        guard mapped.z > Self.nearPlane else { return nil }
        return CGPoint(x: mapped.x / mapped.z, y: mapped.y / mapped.z)
    }

    /// Map a point in the plane's parent space back to the z = 0 plane, or nil
    /// when the transform is singular or the preimage lies behind the viewer.
    package func unproject(_ point: CGPoint) -> CGPoint? {
        if isIdentity { return point }
        if let affine {
            guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else { return nil }
            let local = point.applying(affine.inverted())
            return local.x.isFinite && local.y.isFinite ? local : nil
        }
        let h = homography
        guard abs(h.determinant) > 1e-12 else { return nil }
        let mapped = h.inverse * SIMD3(point.x, point.y, 1)
        guard abs(mapped.z) > 1e-12 else { return nil }
        let local = CGPoint(x: mapped.x / mapped.z, y: mapped.y / mapped.z)
        guard local.x.isFinite && local.y.isFinite else { return nil }
        let forward = h * SIMD3(local.x, local.y, 1)
        guard forward.z > Self.nearPlane else { return nil }
        return local
    }

    /// The depth of a point after the transform, larger toward the viewer.
    package func depth(of point: CGPoint) -> Double {
        let mapped = matrix * SIMD4(point.x, point.y, 0, 1)
        return mapped.w > Self.nearPlane ? mapped.z / mapped.w : -.infinity
    }

    /// Bounds of the projected corners, or nil when part of the rectangle
    /// crosses behind the viewer.
    package func projectedBounds(of rect: CGRect) -> CGRect? {
        if let affine { return rect.applying(affine) }
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
        ].compactMap(project)
        guard corners.count == 4 else { return nil }
        let xs = corners.map(\.x)
        let ys = corners.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    /// How much the transform enlarges lengths around a point, on average over all directions.
    package func scale(at point: CGPoint) -> Double {
        let h = homography
        let depth = abs(h[0].z * point.x + h[1].z * point.y + h[2].z)
        return depth > Self.nearPlane ? (abs(h.determinant) / (depth * depth * depth)).squareRoot() : 1
    }

    /// The part of the plane that can reach `area` in the parent space. A
    /// projective map that cannot be inverted keeps the whole plane.
    package func preimage(of area: CGRect) -> CGRect {
        if let affine {
            guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else { return .null }
            return area.applying(affine.inverted())
        }
        let h = homography
        guard abs(h.determinant) > 1e-12 else { return .infinite }
        return Transform3D(planar: h.inverse).projectedBounds(of: area) ?? .infinite
    }

    /// Bounds of a rectangle in another plane, seen in this one, or nil when either is out of view.
    package func converting(_ rect: CGRect, from other: Transform3D) -> CGRect? {
        guard !isSingular else { return nil }
        return Transform3D(planar: homography.inverse * other.homography).projectedBounds(of: rect)
    }

    /// Self applied after `other`, which flattens onto the plane of self.
    package func concatenating(flattened other: Transform3D) -> Transform3D {
        Transform3D(planar: homography * other.homography)
    }

    /// The transform for the contents of a box that does not preserve their depth.
    package var flatteningContents: Transform3D {
        var result = self
        result.matrix[2] = .zero
        return result
    }

    private init(planar h: simd_double3x3) {
        var matrix = matrix_identity_double4x4
        matrix[0] = SIMD4(h[0].x, h[0].y, 0, h[0].z)
        matrix[1] = SIMD4(h[1].x, h[1].y, 0, h[1].z)
        matrix[3] = SIMD4(h[2].x, h[2].y, 0, h[2].z)
        self.matrix = matrix
    }

    /// Points closer than this to the viewer's plane are clipped.
    private static let nearPlane = 1e-6
}
