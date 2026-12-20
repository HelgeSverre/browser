import Foundation
import JavaScript

private enum MediaConstraintNumericKind {
    case unsignedLong
    case double
}

/// Web IDL conversion and snapshotting for the constrained members that the
/// capture implementation exposes. Constraint solving stays with the capture
/// layer, so this type only records what the document requested.
extension MediaConstraints {
    init(_ value: JSValue, in context: JSContext) throws {
        switch value {
        case .undefined, .null:
            self.init()
            return
        case .object:
            break
        default:
            throw JSError.type("MediaTrackConstraints must be an object")
        }

        self.init(basic: try MediaConstraintSet(value, in: context))
        let advancedValue = try context.property("advanced", of: value)
        switch advancedValue {
        case .undefined:
            break
        default:
            var sets: [MediaConstraintSet] = []
            guard
                try context.forEachIterable(
                    advancedValue,
                    { member in
                        sets.append(try MediaConstraintSet(member, in: context))
                    }
                )
            else {
                throw JSError.type("MediaTrackConstraints.advanced must be iterable")
            }
            advanced = sets
        }
    }

    /// Returns a new object every time. Callers may freely mutate this value
    /// without changing the constraint state retained by the track.
    func snapshot(in context: JSContext) throws -> JSValue {
        let object = try basic.snapshot(in: context)
        guard let advanced else { return .object(object) }
        let values = try advanced.map { JSValue.object(try $0.snapshot(in: context)) }
        object["advanced"] = try context.makeArray(values)
        return .object(object)
    }
}

extension MediaConstraintSet {
    init(_ value: JSValue, in context: JSContext) throws {
        self.init()
        switch value {
        case .undefined, .null:
            return
        case .object:
            break
        default:
            throw JSError.type("MediaTrackConstraintSet must be an object")
        }
        // Dictionary members are read in Web IDL's lexicographic order. Apart
        // from matching conversion semantics, this matters for accessors.
        aspectRatio = try NumericConstraint("aspectRatio", kind: .double, from: value, in: context)
        audio.autoGainControl = try BoolConstraint("autoGainControl", from: value, in: context)
        audio.channelCount = try NumericConstraint(
            "channelCount",
            kind: .unsignedLong,
            from: value,
            in: context
        )
        deviceID = try StringConstraint("deviceId", from: value, in: context)
        audio.echoCancellation = try BooleanOrStringConstraint("echoCancellation", from: value, in: context)
        facingMode = try StringConstraint("facingMode", from: value, in: context)
        frameRate = try NumericConstraint("frameRate", kind: .double, from: value, in: context)
        groupID = try StringConstraint("groupId", from: value, in: context)
        height = try NumericConstraint("height", kind: .unsignedLong, from: value, in: context)
        audio.latency = try NumericConstraint("latency", kind: .double, from: value, in: context)
        audio.noiseSuppression = try BoolConstraint("noiseSuppression", from: value, in: context)
        resizeMode = try StringConstraint("resizeMode", from: value, in: context)
        audio.sampleRate = try NumericConstraint("sampleRate", kind: .unsignedLong, from: value, in: context)
        audio.sampleSize = try NumericConstraint("sampleSize", kind: .unsignedLong, from: value, in: context)
        audio.voiceIsolation = try BoolConstraint("voiceIsolation", from: value, in: context)
        width = try NumericConstraint("width", kind: .unsignedLong, from: value, in: context)
    }

    fileprivate func snapshot(in context: JSContext) throws -> JSObject {
        let object = try context.makeObject()
        if let aspectRatio { object["aspectRatio"] = try aspectRatio.snapshot(in: context) }
        if let autoGain = audio.autoGainControl {
            object["autoGainControl"] = try autoGain.snapshot(in: context)
        }
        if let channels = audio.channelCount { object["channelCount"] = try channels.snapshot(in: context) }
        if let deviceID { object["deviceId"] = try deviceID.snapshot(in: context) }
        if let echo = audio.echoCancellation { object["echoCancellation"] = try echo.snapshot(in: context) }
        if let facingMode { object["facingMode"] = try facingMode.snapshot(in: context) }
        if let frameRate { object["frameRate"] = try frameRate.snapshot(in: context) }
        if let groupID { object["groupId"] = try groupID.snapshot(in: context) }
        if let height { object["height"] = try height.snapshot(in: context) }
        if let latency = audio.latency { object["latency"] = try latency.snapshot(in: context) }
        if let noise = audio.noiseSuppression { object["noiseSuppression"] = try noise.snapshot(in: context) }
        if let resizeMode { object["resizeMode"] = try resizeMode.snapshot(in: context) }
        if let rate = audio.sampleRate { object["sampleRate"] = try rate.snapshot(in: context) }
        if let size = audio.sampleSize { object["sampleSize"] = try size.snapshot(in: context) }
        if let voice = audio.voiceIsolation { object["voiceIsolation"] = try voice.snapshot(in: context) }
        if let width { object["width"] = try width.snapshot(in: context) }
        return object
    }

}

extension ConstraintStrings {
    fileprivate static func sequenceIfIterable(_ value: JSValue, in context: JSContext) throws
        -> ConstraintStrings?
    {
        guard case .object = value else { return nil }
        var strings: [String] = []
        guard try context.forEachIterable(value, { strings.append(try context.string($0)) }) else {
            return nil
        }
        return .sequence(strings)
    }

    fileprivate init?(_ value: JSValue, in context: JSContext) throws {
        if case .undefined = value { return nil }
        self = try Self.sequenceIfIterable(value, in: context) ?? .single(context.string(value))
    }

    fileprivate func snapshot(in context: JSContext) throws -> JSValue {
        switch self {
        case .single(let value): return .string(value)
        case .sequence(let values): return try context.makeArray(values.map(JSValue.string))
        }
    }
}

extension StringConstraint {
    init?(_ key: String, from dictionary: JSValue, in context: JSContext) throws {
        let value = try context.property(key, of: dictionary)
        switch value {
        case .undefined: return nil
        case .object:
            if let ids = try ConstraintStrings.sequenceIfIterable(value, in: context) {
                self.init(ideal: ids, bare: true)
            } else {
                self.init(
                    exact: try ConstraintStrings(context.property("exact", of: value), in: context),
                    ideal: try ConstraintStrings(context.property("ideal", of: value), in: context)
                )
            }
        default: self.init(ideal: .single(try context.string(value)), bare: true)
        }
    }

    fileprivate func snapshot(in context: JSContext) throws -> JSValue {
        if bare, let ideal { return try ideal.snapshot(in: context) }
        let object = try context.makeObject()
        if let exact { object["exact"] = try exact.snapshot(in: context) }
        if let ideal { object["ideal"] = try ideal.snapshot(in: context) }
        return .object(object)
    }
}

private protocol MediaConstraintValue {
    static func convert(_ value: JSValue, in context: JSContext) throws -> Self
    var snapshotValue: JSValue { get }
}

extension Bool: MediaConstraintValue {
    fileprivate static func convert(_ value: JSValue, in context: JSContext) -> Bool { value.isTruthy }
    fileprivate var snapshotValue: JSValue { .boolean(self) }
}

extension BooleanOrStringConstraintValue: MediaConstraintValue {
    fileprivate static func convert(_ value: JSValue, in context: JSContext) throws -> Self {
        if case .boolean(let flag) = value { return .boolean(flag) }
        return .string(try context.string(value))
    }

    fileprivate var snapshotValue: JSValue {
        switch self {
        case .boolean(let flag): .boolean(flag)
        case .string(let mode): .string(mode)
        }
    }
}

extension DiscreteConstraint where Value: MediaConstraintValue {
    fileprivate init?(_ key: String, from dictionary: JSValue, in context: JSContext) throws {
        let value = try context.property(key, of: dictionary)
        switch value {
        case .undefined: return nil
        case .object:
            func member(_ name: String) throws -> Value? {
                let item = try context.property(name, of: value)
                if case .undefined = item { return nil }
                return try Value.convert(item, in: context)
            }
            self.init(exact: try member("exact"), ideal: try member("ideal"))
        default:
            self.init(ideal: try Value.convert(value, in: context), bare: true)
        }
    }

    fileprivate func snapshot(in context: JSContext) throws -> JSValue {
        if bare, let ideal { return ideal.snapshotValue }
        let object = try context.makeObject()
        if let exact { object["exact"] = exact.snapshotValue }
        if let ideal { object["ideal"] = ideal.snapshotValue }
        return .object(object)
    }
}

extension NumericConstraint {
    fileprivate init?(
        _ key: String,
        kind: MediaConstraintNumericKind,
        from dictionary: JSValue,
        in context: JSContext
    ) throws {
        let value = try context.property(key, of: dictionary)
        switch value {
        case .undefined:
            return nil
        case .object:
            self.init(exact: nil, ideal: nil, min: nil, max: nil, bare: false)
            // ULongRange and DoubleRange declare max/min before the derived
            // exact/ideal members.
            max = try Self.number("max", kind: kind, from: value, in: context)
            min = try Self.number("min", kind: kind, from: value, in: context)
            exact = try Self.number("exact", kind: kind, from: value, in: context)
            ideal = try Self.number("ideal", kind: kind, from: value, in: context)
        default:
            self.init(exact: nil, ideal: nil, min: nil, max: nil, bare: false)
            ideal = try Self.number(value, kind: kind, in: context)
            bare = true
        }
    }

    fileprivate func snapshot(in context: JSContext) throws -> JSValue {
        if bare, let ideal { return .number(ideal) }
        let object = try context.makeObject()
        if let max { object["max"] = .number(max) }
        if let min { object["min"] = .number(min) }
        if let exact { object["exact"] = .number(exact) }
        if let ideal { object["ideal"] = .number(ideal) }
        return .object(object)
    }

    private static func number(
        _ key: String,
        kind: MediaConstraintNumericKind,
        from dictionary: JSValue,
        in context: JSContext
    ) throws -> Double? {
        let value = try context.property(key, of: dictionary)
        switch value {
        case .undefined:
            return nil
        default:
            return try number(value, kind: kind, in: context)
        }
    }

    private static func number(
        _ value: JSValue,
        kind: MediaConstraintNumericKind,
        in context: JSContext
    ) throws -> Double {
        let number = try context.number(value)
        switch kind {
        case .double:
            guard number.isFinite else {
                throw JSError.type("MediaTrackConstraints values must be finite")
            }
            return number
        case .unsignedLong:
            // Web IDL [Clamp] unsigned long.
            if number.isNaN { return 0 }
            return Swift.min(Swift.max(number, 0), Double(UInt32.max)).rounded(.toNearestOrEven)
        }
    }
}
