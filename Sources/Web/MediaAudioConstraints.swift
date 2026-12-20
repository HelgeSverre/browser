import JavaScript

/// One configuration the native audio input can produce. Values are recorded
/// from the capture pipeline instead of inferred from an output codec.
public struct ScriptAudioSettings: Sendable, Equatable, Hashable {
    public let sampleRate: Double
    public let sampleSize: Int
    public let channelCount: Int
    /// The capture-to-delivery duration in seconds, when the input reports it.
    public let latency: Double?
    public let echoCancellation: Bool?
    public let autoGainControl: Bool?
    public let noiseSuppression: Bool?
    public let voiceIsolation: Bool?

    public init(
        sampleRate: Double,
        sampleSize: Int,
        channelCount: Int,
        latency: Double? = nil,
        echoCancellation: Bool? = nil,
        autoGainControl: Bool? = nil,
        noiseSuppression: Bool? = nil,
        voiceIsolation: Bool? = nil
    ) {
        self.sampleRate = sampleRate
        self.sampleSize = sampleSize
        self.channelCount = channelCount
        self.latency = latency
        self.echoCancellation = echoCancellation
        self.autoGainControl = autoGainControl
        self.noiseSuppression = noiseSuppression
        self.voiceIsolation = voiceIsolation
    }

    func writeSettings(to object: JSObject) {
        object["sampleRate"] = .number(sampleRate)
        object["sampleSize"] = .number(Double(sampleSize))
        object["channelCount"] = .number(Double(channelCount))
        if let latency { object["latency"] = .number(latency) }
        if let echoCancellation { object["echoCancellation"] = .boolean(echoCancellation) }
        if let autoGainControl { object["autoGainControl"] = .boolean(autoGainControl) }
        if let noiseSuppression { object["noiseSuppression"] = .boolean(noiseSuppression) }
        if let voiceIsolation { object["voiceIsolation"] = .boolean(voiceIsolation) }
    }
}

/// Discrete MediaTrackConstraint members use the same required/ideal treatment
/// as numeric members. Bare values are ideals in the basic set and requirements
/// in an advanced set.
struct DiscreteConstraint<Value: Equatable> {
    var exact: Value?
    var ideal: Value?
    var bare = false

    func isRequired(advanced: Bool) -> Bool {
        exact != nil || (advanced && bare)
    }

    func matches(_ value: Value?, advanced: Bool) -> Bool {
        guard isRequired(advanced: advanced) else { return true }
        let required = advanced && bare ? ideal : exact
        return value == required
    }

    func distance(to value: Value?) -> Double {
        guard let ideal else { return 0 }
        return ideal == value ? 0 : 1
    }

    func requiredValue(advanced: Bool) -> Value? {
        advanced && bare ? ideal : exact
    }
}

typealias BoolConstraint = DiscreteConstraint<Bool>

/// `echoCancellation` accepts a boolean or a UA-defined string mode. A source
/// that exposes boolean cancellation must never coerce a requested string mode
/// to `true`.
enum BooleanOrStringConstraintValue: Equatable {
    case boolean(Bool)
    case string(String)
}

typealias BooleanOrStringConstraint = DiscreteConstraint<BooleanOrStringConstraintValue>

extension DiscreteConstraint where Value == BooleanOrStringConstraintValue {
    func matches(_ value: Bool?, advanced: Bool) -> Bool {
        guard isRequired(advanced: advanced) else { return true }
        switch requiredValue(advanced: advanced) {
        case .boolean(let required): return value == required
        case .string, .none: return false
        }
    }

    func distance(to value: Bool?) -> Double {
        switch ideal {
        case .boolean(let ideal): return ideal == value ? 0 : 1
        case .string: return 1
        case .none: return 0
        }
    }
}

/// Audio members of a MediaTrackConstraintSet. Parsing remains with Web IDL
/// bindings so this model can also be used by non-JavaScript capture clients.
struct AudioMediaConstraintSet {
    var sampleRate: NumericConstraint? = nil
    var sampleSize: NumericConstraint? = nil
    var channelCount: NumericConstraint? = nil
    var latency: NumericConstraint? = nil
    var echoCancellation: BooleanOrStringConstraint? = nil
    var autoGainControl: BoolConstraint? = nil
    var noiseSuppression: BoolConstraint? = nil
    var voiceIsolation: BoolConstraint? = nil

    func filter<T>(
        _ matches: inout [T],
        advanced: Bool,
        settings: (T) -> ScriptAudioSettings?
    ) throws(UnsatisfiedConstraint) {
        func filterNumeric(
            _ name: String,
            _ constraint: NumericConstraint?,
            _ value: @escaping (ScriptAudioSettings) -> Double?
        ) throws(UnsatisfiedConstraint) {
            guard let constraint, constraint.isRequired(advanced: advanced) else { return }
            matches.removeAll { candidate in
                guard let setting = settings(candidate), let value = value(setting) else { return true }
                return constraint.intersection(with: value...value, advanced: advanced) == nil
            }
            guard !matches.isEmpty else { throw UnsatisfiedConstraint(name) }
        }

        func filterBoolean(
            _ name: String,
            _ constraint: BoolConstraint?,
            _ value: @escaping (ScriptAudioSettings) -> Bool?
        ) throws(UnsatisfiedConstraint) {
            guard let constraint, constraint.isRequired(advanced: advanced) else { return }
            matches.removeAll { candidate in
                guard let setting = settings(candidate) else { return true }
                return !constraint.matches(value(setting), advanced: advanced)
            }
            guard !matches.isEmpty else { throw UnsatisfiedConstraint(name) }
        }

        func filterEchoCancellation() throws(UnsatisfiedConstraint) {
            guard let echoCancellation, echoCancellation.isRequired(advanced: advanced) else { return }
            matches.removeAll { candidate in
                guard let setting = settings(candidate) else { return true }
                return !echoCancellation.matches(setting.echoCancellation, advanced: advanced)
            }
            guard !matches.isEmpty else { throw UnsatisfiedConstraint("echoCancellation") }
        }

        try filterNumeric("sampleRate", sampleRate, \.sampleRate)
        try filterNumeric("sampleSize", sampleSize) { Double($0.sampleSize) }
        try filterNumeric("channelCount", channelCount) { Double($0.channelCount) }
        try filterNumeric("latency", latency, \.latency)
        try filterEchoCancellation()
        try filterBoolean("autoGainControl", autoGainControl, \.autoGainControl)
        // Voice isolation is stronger than noise suppression. A false
        // noise-suppression requirement is ignored when voice isolation is
        // required to be true by this constraint set.
        let voiceIsolationRequired = voiceIsolation?.requiredValue(advanced: advanced) == true
        if !voiceIsolationRequired || noiseSuppression?.requiredValue(advanced: advanced) != false {
            try filterBoolean("noiseSuppression", noiseSuppression, \.noiseSuppression)
        }
        try filterBoolean("voiceIsolation", voiceIsolation, \.voiceIsolation)
    }

    func distance(to settings: ScriptAudioSettings?) -> Double {
        func numericDistance(_ constraint: NumericConstraint?, _ value: Double?) -> Double {
            guard let constraint, constraint.ideal != nil else { return 0 }
            return value.map(constraint.distance) ?? 1
        }
        let ignoresNoiseSuppression =
            voiceIsolation?.requiredValue(advanced: false) == true
            && (noiseSuppression?.requiredValue(advanced: false) == false
                || noiseSuppression?.ideal == false)
        var distance = numericDistance(sampleRate, settings?.sampleRate)
        distance += numericDistance(sampleSize, settings.map { Double($0.sampleSize) })
        distance += numericDistance(channelCount, settings.map { Double($0.channelCount) })
        distance += numericDistance(latency, settings?.latency)
        distance += echoCancellation?.distance(to: settings?.echoCancellation) ?? 0
        distance += autoGainControl?.distance(to: settings?.autoGainControl) ?? 0
        if !ignoresNoiseSuppression {
            distance += noiseSuppression?.distance(to: settings?.noiseSuppression) ?? 0
        }
        distance += voiceIsolation?.distance(to: settings?.voiceIsolation) ?? 0
        return distance
    }

    static let supportedConstraintNames = [
        "sampleRate", "sampleSize", "channelCount", "latency", "echoCancellation",
        "autoGainControl", "noiseSuppression", "voiceIsolation",
    ]
}

extension Array where Element == ScriptAudioSettings {
    func writeCapabilities(to object: JSObject, in context: JSContext) throws {

        func numericRange(_ key: String, _ values: [Double]) throws {
            guard let minimum = values.min(), let maximum = values.max() else { return }
            let range = try context.makeObject()
            range["min"] = .number(minimum)
            range["max"] = .number(maximum)
            object[key] = .object(range)
        }

        func booleans(_ key: String, _ values: [Bool?]) throws {
            let values = Set(values.compactMap { $0 }).sorted { !$0 && $1 }
            guard !values.isEmpty else { return }
            object[key] = try context.makeArray(values.map(JSValue.boolean))
        }

        try numericRange("sampleRate", map(\.sampleRate))
        try numericRange("sampleSize", map { Double($0.sampleSize) })
        try numericRange("channelCount", map { Double($0.channelCount) })
        try numericRange("latency", compactMap(\.latency))
        try booleans("echoCancellation", map(\.echoCancellation))
        try booleans("autoGainControl", map(\.autoGainControl))
        try booleans("noiseSuppression", map(\.noiseSuppression))
        try booleans("voiceIsolation", map(\.voiceIsolation))
    }

}
