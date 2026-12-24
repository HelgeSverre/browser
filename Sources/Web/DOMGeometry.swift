import JavaScript

protocol GeometryValue: Sendable {
    var serializedGeometry: Self { get }
}

extension GeometryValue {
    var serializedGeometry: Self { self }
}

/// Some geometry objects are live views of another object, such as a reflected attribute.
protocol GeometrySource: AnyObject {
    /// Brings the coordinates up to date before a read.
    func refresh(_ object: JSObject)
    /// Throws when the represented value is read-only.
    func prepareChange() throws
    func changed(_ object: JSObject)
}

private let geometrySourceSlot = JSHostSlot("geometry source")

extension JSObject {
    var geometrySource: (any GeometrySource)? {
        guard case .object(let holder)? = geometrySourceSlot[self] else { return nil }
        return holder.hostState as? any GeometrySource
    }

    func setGeometrySource(_ source: any GeometrySource) {
        let holder = JSObject(prototype: nil)
        holder.hostState = source
        geometrySourceSlot[self] = .object(holder)
    }
}

/// Geometry interfaces pair a read-only interface with a mutable subclass.
/// Each setter replaces the snapshot on one wrapper. Serialized values and
/// wrappers in other realms keep their original coordinates.
final class GeometrySnapshot<Value: GeometryValue>: JSImmutableClone {
    let value: Value
    let readOnly: Bool
    var structuredCloneByteCount: Int { MemoryLayout<Value>.size }
    var structuredCloneSnapshot: Self { Self(value.serializedGeometry, readOnly: readOnly) }

    init(_ value: Value, readOnly: Bool) {
        self.value = value
        self.readOnly = readOnly
    }

    static func from(_ receiver: JSValue, mutable: Bool = false) throws -> Value {
        if case .object(let object) = receiver { object.geometrySource?.refresh(object) }
        guard case .object(let object) = receiver, let snapshot = object.hostState as? GeometrySnapshot,
            !mutable || !snapshot.readOnly
        else { throw JSError.type("Incompatible geometry receiver") }
        return snapshot.value
    }

    /// Replaces the coordinates of a mutable object, and of the object it represents.
    static func store(_ value: Value, in object: JSObject) throws {
        let source = object.geometrySource
        try source?.prepareChange()
        object.hostState = Self(value, readOnly: false)
        source?.changed(object)
    }

    static func dictionary(
        _ input: JSValue,
        in context: JSContext,
        defaults: Value,
        members: [(String, WritableKeyPath<Value, Double>)]
    ) throws -> Value {
        var value = defaults
        switch input {
        case .undefined, .null: return value
        case .object:
            for (name, field) in members {
                let member = try context.property(name, of: input)
                if case .undefined = member { continue }
                value[keyPath: field] = try context.number(member)
            }
        default: throw JSError.type("Expected a geometry dictionary")
        }
        return value
    }

    static func install(
        in context: JSContext,
        name: String,
        factory: String,
        defaults: Value,
        fields: [(String, WritableKeyPath<Value, Double>)],
        derivedProperties: [(String, KeyPath<Value, Double>)] = []
    ) -> (base: JSHostInterface, mutable: JSObject) {
        let properties: [(String, KeyPath<Value, Double>)] = fields.map { ($0.0, $0.1) } + derivedProperties
        func install(_ name: String, parent: JSObject? = nil) -> JSHostInterface {
            let readOnly = parent == nil
            let interface = context.installHostInterface(name, length: 0, inheriting: parent) {
                [weak context] object, arguments in
                guard let context else { return }
                var value = defaults
                for ((_, field), argument) in zip(fields, arguments) {
                    if case .undefined = argument { continue }
                    value[keyPath: field] = try context.number(argument)
                }
                object.hostState = Self(value, readOnly: readOnly)
            }
            let prototype = interface.prototype
            if case .object(let constructor) = prototype["constructor"] {
                // Web IDL converts dictionary members in lexicographic order.
                let members = fields.sorted { $0.0 < $1.0 }
                constructor[factory] = .object(
                    context.makeHostFunction(factory, length: 0) {
                        [weak context, weak prototype] arguments in
                        guard let context, let prototype else { return .undefined }
                        let value = try Self.dictionary(
                            arguments.first ?? .undefined,
                            in: context,
                            defaults: defaults,
                            members: members
                        )
                        let object = context.makeHostObject(prototype: prototype)
                        object.hostState = Self(value, readOnly: readOnly)
                        return .object(object)
                    }
                )
            }
            return interface
        }
        let base = install(name + "ReadOnly")
        let immutable = base.prototype
        for (name, property) in properties {
            base.getter(name) { .number(try Self.from($0)[keyPath: property]) }
        }
        base.method("toJSON", length: 0) { [weak context] receiver, _ in
            let value = try Self.from(receiver)
            guard let object = try context?.makeObject() else { return .undefined }
            for (name, property) in properties { object[name] = .number(value[keyPath: property]) }
            return .object(object)
        }
        let derived = install(name, parent: immutable)
        let mutable = derived.prototype
        context.registerClonePrototype(for: Self.self) {
            $0.readOnly ? immutable : mutable
        }
        for (name, field) in fields {
            derived.accessor(
                name,
                get: { .number(try Self.from($0, mutable: true)[keyPath: field]) },
                set: { [weak context] receiver, value in
                    _ = try Self.from(receiver, mutable: true)
                    guard let context, case .object(let object) = receiver else { return }
                    // Converting a value may run script that edits another coordinate.
                    let number = try context.number(value)
                    var updated = try Self.from(receiver)
                    updated[keyPath: field] = number
                    try Self.store(updated, in: object)
                }
            )
        }
        return (base, mutable)
    }
}
