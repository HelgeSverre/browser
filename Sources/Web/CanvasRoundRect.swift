import CoreGraphics
import JavaScript

private typealias Radius = SIMD2<Double>

/// Appends a `roundRect()` subpath once all Web IDL conversion has completed.
/// This ordering is observable because dictionary and iterator accessors can
/// modify a context's current path or transform.
func appendCanvasRoundRect(
    _ arguments: [JSValue],
    in context: JSContext,
    target: any CanvasPathOwner
) throws {
    guard arguments.count >= 4 else { throw JSError.type("roundRect requires x, y, width and height") }
    let values = try arguments.prefix(4).map { try context.number($0) }
    var input = arguments.dropFirst(4).first ?? .undefined
    if case .undefined = input { input = .number(0) }
    let radii = try canvasRoundRectRadii(input, in: context)
    guard values.allSatisfy(\.isFinite), radii.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
    guard (1...4).contains(radii.count) else {
        throw JSError.range("roundRect radii must contain between one and four values")
    }
    guard radii.allSatisfy({ $0.x >= 0 && $0.y >= 0 }) else {
        throw JSError.range("roundRect radii cannot be negative")
    }

    // Expand the CSS shorthand clockwise, then fit both axes with one scale.
    let width = abs(values[2])
    let height = abs(values[3])
    let topLeft = radii[0]
    let topRight = radii.count > 1 ? radii[1] : topLeft
    let bottomRight = radii.count > 2 ? radii[2] : topLeft
    let bottomLeft = radii.count > 3 ? radii[3] : topRight
    let horizontal = max(topLeft.x + topRight.x, bottomLeft.x + bottomRight.x)
    let vertical = max(topLeft.y + bottomLeft.y, topRight.y + bottomRight.y)
    let scale = min(1, horizontal > 0 ? width / horizontal : 1, vertical > 0 ? height / vertical : 1)

    let path = target.path
    let transform = target.pathTransform
        .translatedBy(x: values[0], y: values[1])
        .scaledBy(x: values[2] < 0 ? -1 : 1, y: values[3] < 0 ? -1 : 1)

    // The incoming and outgoing unit vectors give exact tangent points
    // even when one radius vanishes and the ellipse becomes a line.
    func corner(_ position: Radius, _ radius: Radius, from direction: Radius, angle: Double) {
        let size = radius * scale
        let next = Radius(-direction.y, direction.x)
        let center = position - size * (direction + next)
        let start = position - size * next
        path.addLine(to: CGPoint(x: start.x, y: start.y), transform: transform)
        if size.x == 0 || size.y == 0 {
            let end = position - size * direction
            path.addLine(to: CGPoint(x: end.x, y: end.y), transform: transform)
        } else {
            let ellipse = transform.translatedBy(x: center.x, y: center.y).scaledBy(x: size.x, y: size.y)
            path.addRelativeArc(
                center: .zero,
                radius: 1,
                startAngle: angle,
                delta: .pi / 2,
                transform: ellipse
            )
        }
    }

    path.move(to: CGPoint(x: topLeft.x * scale, y: 0), transform: transform)
    corner([width, 0], topRight, from: [0, -1], angle: -.pi / 2)
    corner([width, height], bottomRight, from: [1, 0], angle: 0)
    corner([0, height], bottomLeft, from: [0, 1], angle: .pi / 2)
    corner([0, 0], topLeft, from: [-1, 0], angle: .pi)
    path.closeSubpath()
    path.move(to: .zero, transform: transform)
}

private func canvasRoundRectRadii(_ value: JSValue, in context: JSContext) throws -> [Radius] {
    func radius(_ input: JSValue) throws -> Radius {
        if case .object = input {
            let point = try DOMPoint.dictionary(input, in: context)
            return Radius(point.x, point.y)
        }
        return Radius(repeating: try context.number(input))
    }
    if case .object = value {
        var sequence: [Radius] = []
        if try context.forEachIterable(value, { sequence.append(try radius($0)) }) {
            return sequence
        }
    }
    return [try radius(value)]
}
