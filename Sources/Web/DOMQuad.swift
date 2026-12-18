import Foundation
import JavaScript

/// Geometry Interfaces §5. The four points are live objects, including when
/// another reference to one of them appears in the same structured clone.
final class DOMQuad: JSHostCloneSource {
    private static let names = ["p1", "p2", "p3", "p4"]
    private final class Metadata: JSHostCloneMetadata {
        let structuredCloneByteCount = 0

        func restore(references: [JSValue], in context: JSContext) throws -> AnyObject {
            guard references.count == names.count else { throw JSStructuredCloneError.invalidGraph }
            for reference in references {
                guard case .object(let point) = reference,
                    let snapshot = point.hostState as? DOMPoint.Snapshot, !snapshot.readOnly
                else { throw JSStructuredCloneError.invalidGraph }
            }
            return DOMQuad(references)
        }
    }

    private let points: [JSValue]
    var structuredCloneReferences: [JSValue] { points }
    var structuredCloneMetadata: any JSHostCloneMetadata { Metadata() }

    private init(_ points: [JSValue]) { self.points = points }

    private static func from(_ receiver: JSValue) throws -> DOMQuad {
        guard case .object(let object) = receiver, let quad = object.hostState as? DOMQuad else {
            throw JSError.type("Expected a DOMQuad")
        }
        return quad
    }

    static func install(in context: JSContext, pointPrototype: JSObject, rectanglePrototype: JSObject) {
        func quad(_ values: [SIMD4<Double>], in context: JSContext) -> DOMQuad {
            let points = values.map { value -> JSValue in
                let object = context.makeHostObject(prototype: pointPrototype)
                object.hostState = DOMPoint.Snapshot(value, readOnly: false)
                return .object(object)
            }
            return DOMQuad(points)
        }
        let interface = context.installHostInterface("DOMQuad", length: 0) {
            [weak context] object, arguments in
            guard let context else { return }
            let values = try names.indices.map { index in
                let input = index < arguments.count ? arguments[index] : .undefined
                return try DOMPoint.dictionary(input, in: context)
            }
            object.hostState = quad(values, in: context)
        }
        let prototype = interface.prototype
        context.registerClonePrototype(for: Metadata.self) { _ in prototype }
        if case .object(let constructor) = prototype["constructor"] {
            func factory(_ name: String, convert: @escaping (JSValue, JSContext) throws -> [SIMD4<Double>]) {
                constructor[name] = .object(
                    context.makeHostFunction(name, length: 0) {
                        [weak context, weak prototype] arguments in
                        guard let context, let prototype else { return .undefined }
                        let values = try convert(arguments.first ?? .undefined, context)
                        let object = context.makeHostObject(prototype: prototype)
                        object.hostState = quad(values, in: context)
                        return .object(object)
                    }
                )
            }
            factory("fromRect") { input, context in
                let rect = try Rectangle.dictionary(input, in: context)
                let endX = rect.x + rect.width
                let endY = rect.y + rect.height
                return [
                    SIMD4(rect.x, rect.y, 0, 1), SIMD4(endX, rect.y, 0, 1),
                    SIMD4(endX, endY, 0, 1), SIMD4(rect.x, endY, 0, 1),
                ]
            }
            factory("fromQuad") { input, context in
                try names.map { key in
                    let member: JSValue
                    switch input {
                    case .undefined, .null: member = .undefined
                    case .object: member = try context.property(key, of: input)
                    default: throw JSError.type("Expected a quad dictionary")
                    }
                    return try DOMPoint.dictionary(member, in: context)
                }
            }
        }
        for (index, name) in names.enumerated() {
            interface.getter(name) { try from($0).points[index] }
        }
        interface.method("toJSON", length: 0) { [weak context] receiver, _ in
            let quad = try from(receiver)
            guard let object = try context?.makeObject() else { return .undefined }
            for (name, point) in zip(names, quad.points) { object[name] = point }
            return .object(object)
        }
        interface.method("getBounds", length: 0) { [weak context] receiver, _ in
            let bounds = try from(receiver).bounds()
            guard let context else { return .undefined }
            let object = context.makeHostObject(prototype: rectanglePrototype)
            object.hostState = GeometrySnapshot(bounds, readOnly: false)
            return .object(object)
        }
    }

    private func bounds() throws -> Rectangle {
        let coordinates = try points.map { try DOMPoint.Snapshot.from($0) }
        func span(_ values: [Double]) -> (Double, Double) {
            guard !values.contains(where: \.isNaN), let start = values.min(), let end = values.max()
            else { return (.nan, .nan) }
            return (start, end - start)
        }
        let (x, width) = span(coordinates.map(\.x))
        let (y, height) = span(coordinates.map(\.y))
        return Rectangle(CGRect(x: x, y: y, width: width, height: height))
    }
}
