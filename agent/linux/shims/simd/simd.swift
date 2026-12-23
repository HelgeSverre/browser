import Foundation

public func simd_dot<V: SIMD>(_ a: V, _ b: V) -> Double where V.Scalar == Double { (a * b).sum() }
public func simd_length<V: SIMD>(_ a: V) -> Double where V.Scalar == Double { simd_dot(a, a).squareRoot() }
public func simd_normalize<V: SIMD>(_ a: V) -> V where V.Scalar == Double { a / simd_length(a) }
public func simd_distance<V: SIMD>(_ a: V, _ b: V) -> Double where V.Scalar == Double { simd_length(a - b) }
public func simd_cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}
public struct simd_double3x3: Equatable, Sendable {
    public var columns: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)
    public init(columns: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) { self.columns = columns }
    public static func == (a: Self, b: Self) -> Bool { a.columns == b.columns }
}
public struct simd_double4x4: Equatable, Sendable {
    public typealias Column = SIMD4<Double>
    public var columns: (Column, Column, Column, Column)
    public init(columns: (Column, Column, Column, Column)) { self.columns = columns }
    public init(_ a: Column, _ b: Column, _ c: Column, _ d: Column) { columns = (a, b, c, d) }
    public init(_ c: [Column]) { columns = (c[0], c[1], c[2], c[3]) }
    public init() { self.init(diagonal: .zero) }
    public init(_ scalar: Double) { self.init(diagonal: Column(repeating: scalar)) }
    public init(diagonal d: Column) {
        columns = (Column(d.x, 0, 0, 0), Column(0, d.y, 0, 0), Column(0, 0, d.z, 0), Column(0, 0, 0, d.w))
    }
    public init(rows r: [Column]) {
        self.init(r)
        self = transpose
    }
    public init(_ q: simd_quatd) {
        let (x, y, z, w) = (q.vector.x, q.vector.y, q.vector.z, q.vector.w)
        columns = (
            Column(1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w), 0),
            Column(2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w), 0),
            Column(2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y), 0),
            Column(0, 0, 0, 1)
        )
    }
    public subscript(i: Int) -> Column {
        get { [columns.0, columns.1, columns.2, columns.3][i] }
        set {
            switch i {
            case 0: columns.0 = newValue
            case 1: columns.1 = newValue
            case 2: columns.2 = newValue
            default: columns.3 = newValue
            }
        }
    }
    public subscript(c: Int, r: Int) -> Double {
        get { self[c][r] }
        set { self[c][r] = newValue }
    }
    public var transpose: Self {
        Self((0..<4).map { r in Column(self[0][r], self[1][r], self[2][r], self[3][r]) })
    }
    public var determinant: Double {
        var m = (0..<4).map { self[$0] }
        var result = 1.0
        for i in 0..<4 {
            let p = (i..<4).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            if m[p][i] == 0 { return 0 }
            if p != i {
                m.swapAt(p, i)
                result = -result
            }
            result *= m[i][i]
            for r in (i + 1)..<4 where i < 3 { m[r] -= m[i] * (m[r][i] / m[i][i]) }
        }
        return result
    }
    public var inverse: Self {
        var a = (0..<4).map { transpose[$0] }
        var b = (0..<4).map { Self(1)[$0] }
        for i in 0..<4 {
            let p = (i..<4).max { abs(a[$0][i]) < abs(a[$1][i]) }!
            a.swapAt(p, i)
            b.swapAt(p, i)
            let d = a[i][i]
            a[i] /= d
            b[i] /= d
            for r in 0..<4 where r != i {
                let f = a[r][i]
                a[r] -= a[i] * f
                b[r] -= b[i] * f
            }
        }
        return Self(b).transpose
    }
    public static func == (a: Self, b: Self) -> Bool { a.columns == b.columns }
    public static func * (a: Self, v: Column) -> Column {
        a.columns.0 * v.x + a.columns.1 * v.y + a.columns.2 * v.z + a.columns.3 * v.w
    }
    public static func * (a: Self, b: Self) -> Self {
        Self(a * b.columns.0, a * b.columns.1, a * b.columns.2, a * b.columns.3)
    }
    public static func *= (a: inout Self, b: Self) { a = a * b }
}
public typealias double4x4 = simd_double4x4
public let matrix_identity_double4x4 = simd_double4x4(1)
public func simd_determinant(_ m: simd_double4x4) -> Double { m.determinant }
public struct simd_quatd: Equatable, Sendable {
    public var vector: SIMD4<Double>
    public init(vector: SIMD4<Double>) { self.vector = vector }
    public init(ix: Double, iy: Double, iz: Double, r: Double) { vector = SIMD4(ix, iy, iz, r) }
    public init(angle: Double, axis: SIMD3<Double>) { vector = SIMD4(axis * sin(angle / 2), cos(angle / 2)) }
    public init(_ m: simd_double3x3) {
        let (a, b, c) = m.columns
        let t = a.x + b.y + c.z
        if t > 0 {
            let s = (t + 1).squareRoot() * 2
            vector = SIMD4((b.z - c.y) / s, (c.x - a.z) / s, (a.y - b.x) / s, s / 4)
        } else if a.x > b.y && a.x > c.z {
            let s = (1 + a.x - b.y - c.z).squareRoot() * 2
            vector = SIMD4(s / 4, (b.x + a.y) / s, (c.x + a.z) / s, (b.z - c.y) / s)
        } else if b.y > c.z {
            let s = (1 + b.y - a.x - c.z).squareRoot() * 2
            vector = SIMD4((b.x + a.y) / s, s / 4, (c.y + b.z) / s, (c.x - a.z) / s)
        } else {
            let s = (1 + c.z - a.x - b.y).squareRoot() * 2
            vector = SIMD4((c.x + a.z) / s, (c.y + b.z) / s, s / 4, (a.y - b.x) / s)
        }
    }
    public var imag: SIMD3<Double> { SIMD3(vector.x, vector.y, vector.z) }
    public var real: Double { vector.w }
    public static prefix func - (q: Self) -> Self { Self(vector: -q.vector) }
}
public func simd_normalize(_ q: simd_quatd) -> simd_quatd { simd_quatd(vector: simd_normalize(q.vector)) }
public func simd_dot(_ a: simd_quatd, _ b: simd_quatd) -> Double { simd_dot(a.vector, b.vector) }
