import CoreGraphics
import JavaScript
import Layout

/// The current path records commands in bitmap coordinates. Path2D instead
/// retains its local coordinates until it is painted, clipped or queried.
protocol CanvasPathOwner: AnyObject {
    var path: CGMutablePath { get }
    var pathTransform: CGAffineTransform { get }
}

final class CanvasPath2D: CanvasPathOwner {
    let path: CGMutablePath
    let pathTransform = CGAffineTransform.identity

    private init(_ value: JSValue, in context: JSContext) throws {
        if let source = Self.unwrap(value) {
            path = source.path.mutableCopy() ?? CGMutablePath()
            return
        }
        path = CGMutablePath()
        if case .undefined = value { return }
        if let parsed = svgPathData(try context.string(value)), !parsed.isEmpty {
            path.addPath(parsed)
            path.move(to: parsed.currentPoint)
        }
    }

    static func unwrap(_ value: JSValue) -> CanvasPath2D? {
        guard case .object(let object) = value else { return nil }
        return object.hostState as? CanvasPath2D
    }

    static func require(_ value: JSValue) throws -> CanvasPath2D {
        guard let state = unwrap(value) else { throw JSError.type("Expected a Path2D") }
        return state
    }

    static func install(in context: JSContext) {
        let interface = context.installHostInterface("Path2D", length: 0) {
            [weak context] object, arguments in
            guard let context else { return }
            object.hostState = try CanvasPath2D(arguments.first ?? .undefined, in: context)
        }
        installCanvasPath(on: interface, in: context, receiver: require)
        interface.method("addPath", length: 1) { [weak context] receiver, arguments in
            guard let context else { return .undefined }
            let target = try require(receiver)
            let source = try require(arguments.first ?? .undefined)
            guard
                var transform = try DOMMatrixValue.affineTransform(
                    arguments.dropFirst().first ?? .undefined,
                    in: context
                ),
                !source.path.isEmpty, let copy = source.path.copy(using: &transform)
            else { return .undefined }
            // Copy before mutation: the source may be the destination itself.
            target.path.addPath(copy)
            target.path.move(to: copy.currentPoint)
            return .undefined
        }
    }
}

/// Install the same CanvasPath operations with the owning interface's brand check.
func installCanvasPath(
    on interface: JSHostInterface,
    in context: JSContext,
    receiver: @escaping (JSValue) throws -> any CanvasPathOwner
) {
    func command(
        _ name: String,
        _ count: Int,
        _ append: @escaping (CGMutablePath, CGAffineTransform, [Double], Bool) throws -> Void
    ) {
        interface.method(name, length: count) { [weak context] value, arguments in
            guard let context else { return .undefined }
            let target = try receiver(value)
            guard arguments.count >= count else { throw JSError.type("\(name) requires \(count) arguments") }
            let numbers = try arguments.prefix(count).map { try context.number($0) }
            guard numbers.allSatisfy(\.isFinite) else { return .undefined }
            let counterclockwise = arguments.dropFirst(count).first?.isTruthy ?? false
            try append(target.path, target.pathTransform, numbers, counterclockwise)
            return .undefined
        }
    }
    interface.method("closePath", length: 0) { value, _ in
        let path = try receiver(value).path
        if !path.isEmpty { path.closeSubpath() }
        return .undefined
    }
    command("moveTo", 2) { path, transform, v, _ in
        path.move(to: CGPoint(x: v[0], y: v[1]), transform: transform)
    }
    command("lineTo", 2) { path, transform, v, _ in
        let point = CGPoint(x: v[0], y: v[1])
        if path.isEmpty {
            path.move(to: point, transform: transform)
        } else {
            path.addLine(to: point, transform: transform)
        }
    }
    command("quadraticCurveTo", 4) { path, transform, v, _ in
        let control = CGPoint(x: v[0], y: v[1])
        if path.isEmpty { path.move(to: control, transform: transform) }
        path.addQuadCurve(to: CGPoint(x: v[2], y: v[3]), control: control, transform: transform)
    }
    command("bezierCurveTo", 6) { path, transform, v, _ in
        let control = CGPoint(x: v[0], y: v[1])
        if path.isEmpty { path.move(to: control, transform: transform) }
        path.addCurve(
            to: CGPoint(x: v[4], y: v[5]),
            control1: control,
            control2: CGPoint(x: v[2], y: v[3]),
            transform: transform
        )
    }
    command("rect", 4) { path, transform, v, _ in
        let rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        path.addPath(canvasRectPath(rect, transform: transform))
    }
    interface.method("roundRect", length: 4) { [weak context] value, arguments in
        guard let context else { return .undefined }
        try appendCanvasRoundRect(arguments, in: context, target: receiver(value))
        return .undefined
    }
    command("arcTo", 5) { path, transform, v, _ in
        guard v[4] >= 0 else {
            throw JSHostException("IndexSizeError", "Canvas arc radius must be non-negative")
        }
        let first = CGPoint(x: v[0], y: v[1])
        let second = CGPoint(x: v[2], y: v[3])
        if path.isEmpty {
            path.move(to: first, transform: transform)
        } else if v[4] == 0 || first == second || path.currentPoint == first.applying(transform) {
            path.addLine(to: first, transform: transform)
        } else {
            path.addArc(tangent1End: first, tangent2End: second, radius: v[4], transform: transform)
        }
    }
    command("arc", 5) { path, transform, v, ccw in
        try appendEllipse(
            to: path,
            center: CGPoint(x: v[0], y: v[1]),
            radiusX: v[2],
            radiusY: v[2],
            rotation: 0,
            startAngle: v[3],
            endAngle: v[4],
            counterclockwise: ccw,
            transform: transform
        )
    }
    command("ellipse", 7) { path, transform, v, ccw in
        try appendEllipse(
            to: path,
            center: CGPoint(x: v[0], y: v[1]),
            radiusX: v[2],
            radiusY: v[3],
            rotation: v[4],
            startAngle: v[5],
            endAngle: v[6],
            counterclockwise: ccw,
            transform: transform
        )
    }
}

func canvasRectPath(_ rect: CGRect, transform: CGAffineTransform) -> CGPath {
    let path = CGMutablePath()
    // A finite transform can overflow CGFloat. Core Graphics discards
    // infinite vertices, which would also discard the interior of the rect.
    func vertex(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        var point = CGPoint(x: x, y: y).applying(transform)
        if point.x.isInfinite { point.x = copysign(.greatestFiniteMagnitude, point.x) }
        if point.y.isInfinite { point.y = copysign(.greatestFiniteMagnitude, point.y) }
        return point
    }
    let x = rect.origin.x
    let y = rect.origin.y
    let right = x + rect.size.width
    let bottom = y + rect.size.height
    path.move(to: vertex(x, y))
    path.addLine(to: vertex(right, y))
    path.addLine(to: vertex(right, bottom))
    path.addLine(to: vertex(x, bottom))
    path.closeSubpath()
    return path
}

/// Appends an HTML Canvas ellipse. Canvas angles increase clockwise because
/// the canvas coordinate system has a downward-pointing y axis.
private func appendEllipse(
    to path: CGMutablePath,
    center: CGPoint,
    radiusX: Double,
    radiusY: Double,
    rotation: Double,
    startAngle: Double,
    endAngle: Double,
    counterclockwise: Bool,
    transform: CGAffineTransform
) throws {
    guard radiusX >= 0, radiusY >= 0 else {
        throw JSHostException("IndexSizeError", "Canvas radii must be non-negative")
    }
    let turn = 2 * Double.pi
    let direction = counterclockwise ? -1.0 : 1.0
    let distance = (endAngle - startAngle) * direction
    let start = atan2(sin(startAngle), cos(startAngle))
    let sweep: Double
    if distance >= turn || distance == -turn {
        sweep = direction * turn
    } else if distance >= 0 {
        sweep = direction * distance
    } else {
        // Reduce endpoints separately: finite inputs can overflow when subtracted.
        let end = atan2(sin(endAngle), cos(endAngle))
        let delta = (end - start).truncatingRemainder(dividingBy: turn)
        sweep = delta * direction < 0 ? delta + direction * turn : delta
    }

    let ellipse = transform.translatedBy(x: center.x, y: center.y)
        .rotated(by: rotation).scaledBy(x: radiusX, y: radiusY)
    if sweep == 0 {
        let point = CGPoint(x: cos(start), y: sin(start)).applying(ellipse)
        if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
    } else {
        path.addRelativeArc(center: .zero, radius: 1, startAngle: start, delta: sweep, transform: ellipse)
    }
}
