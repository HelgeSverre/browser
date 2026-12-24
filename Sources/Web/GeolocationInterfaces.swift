import Foundation
import JavaScript

/// Geolocation §8 and §9, the interfaces of a position.
struct GeolocationInterfaces {
    private let position: JSObject
    private let coordinates: JSObject
    private let coordinateFields = [
        "accuracy", "latitude", "longitude", "altitude", "altitudeAccuracy", "heading", "speed",
    ].map(EventAttribute.init)
    private let positionFields = ["coords", "timestamp"].map(EventAttribute.init)

    init(in context: JSContext) {
        func install(_ name: String, _ fields: [EventAttribute]) -> JSObject {
            context.installHostInterface(name) { interface in
                for field in fields { field.install(on: interface) }
                interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                    guard let context else { return .undefined }
                    return .object(try Self.json(receiver, name, fields, in: context))
                }
            }
        }
        coordinates = install("GeolocationCoordinates", coordinateFields)
        position = install("GeolocationPosition", positionFields)
    }

    /// Web IDL's default toJSON for a position; its coordinates serialize through their own.
    private static func json(
        _ receiver: JSValue,
        _ name: String,
        _ fields: [EventAttribute],
        in context: JSContext
    ) throws -> JSObject {
        guard case .object(let object) = receiver, fields.allSatisfy({ $0.slot[object] != nil }) else {
            throw JSError.type("Expected a \(name)")
        }
        let result = try context.makeObject()
        for field in fields {
            var value = field.slot[object] ?? .null
            if field.name == "coords" {
                value = try context.invoke(
                    context.callback(from: context.property("toJSON", of: value)),
                    this: value
                )
            }
            result[field.name] = value
        }
        return result
    }

    func makePosition(_ geo: PageGeolocationOverride, in context: JSContext) -> JSObject {
        let coords = context.makeHostObject(prototype: coordinates)
        // The source reports only a horizontal position.
        let values: [JSValue] = [
            .number(geo.accuracy), .number(geo.latitude), .number(geo.longitude), .null, .null, .null, .null,
        ]
        for (field, value) in zip(coordinateFields, values) { field.slot[coords] = value }
        let result = context.makeHostObject(prototype: position)
        let timestamp = (Date().timeIntervalSince1970 * 1000).rounded()
        for (field, value) in zip(positionFields, [JSValue.object(coords), .number(timestamp)]) {
            field.slot[result] = value
        }
        return result
    }
}
