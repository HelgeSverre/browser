import JavaScript

public enum ScriptFacingMode: String, Sendable {
    case user, environment, left, right
}

public struct ScriptVideoMode: Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let frameRates: ClosedRange<Double>
    var aspectRatio: Double { Double(width) / Double(height) }

    public init(width: Int, height: Int, frameRates: ClosedRange<Double>) {
        self.width = width
        self.height = height
        self.frameRates = frameRates
    }
}

public struct ScriptVideoSettings: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let frameRate: Double

    public init(width: Int, height: Int, frameRate: Double) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }
}

public struct ScriptCaptureSelection: Sendable {
    public let deviceID: String
    public let video: ScriptVideoSettings?
    public let audio: ScriptAudioSettings?

    package init(deviceID: String, video: ScriptVideoSettings? = nil, audio: ScriptAudioSettings? = nil) {
        self.deviceID = deviceID
        self.video = video
        self.audio = audio
    }
}

enum ConstraintStrings {
    case single(String)
    case sequence([String])

    func excludes(_ id: String?) -> Bool {
        switch self {
        case .single(let value): return value != id
        case .sequence(let values): return !values.isEmpty && !values.contains(where: { $0 == id })
        }
    }
}

struct StringConstraint {
    var exact: ConstraintStrings?
    var ideal: ConstraintStrings?
    var bare = false
}

struct NumericConstraint {
    var exact: Double?
    var ideal: Double?
    var min: Double?
    var max: Double?
    var bare = false

    func isRequired(advanced: Bool) -> Bool {
        exact != nil || min != nil || max != nil || (advanced && bare)
    }

    func intersection(with range: ClosedRange<Double>, advanced: Bool) -> ClosedRange<Double>? {
        let required = advanced && bare ? ideal : exact
        let lower = Swift.max(range.lowerBound, min ?? -.infinity, required ?? -.infinity)
        let upper = Swift.min(range.upperBound, max ?? .infinity, required ?? .infinity)
        return lower <= upper ? lower...upper : nil
    }

    func distance(to value: Double) -> Double {
        guard let ideal, ideal != value else { return 0 }
        return abs(value - ideal) / Swift.max(abs(value), abs(ideal))
    }
}

struct MediaConstraintSet {
    var deviceID: StringConstraint?
    var groupID: StringConstraint?
    var facingMode: StringConstraint?
    var resizeMode: StringConstraint?
    var audio = AudioMediaConstraintSet()
    var aspectRatio: NumericConstraint?
    var width: NumericConstraint?
    var height: NumericConstraint?
    var frameRate: NumericConstraint?

    var hasVideo: Bool { aspectRatio != nil || width != nil || height != nil || frameRate != nil }
}

struct UnsatisfiedConstraint: Error {
    let name: String
    init(_ name: String) { self.name = name }
}

struct MediaConstraints {
    var basic = MediaConstraintSet()
    var advanced: [MediaConstraintSet]?

    // A format's two dimensions and frame-rate range must be satisfied together.
    // Keep ranges intact until the advanced sets have been considered.
    private struct Candidate {
        let id: String
        let groupID: String
        let facingMode: ScriptFacingMode?
        let audio: ScriptAudioSettings?
        let mode: ScriptVideoMode?
        var rates: ClosedRange<Double>?

        init(device: ScriptMediaDevice, mode: ScriptVideoMode? = nil, audio: ScriptAudioSettings? = nil) {
            self.audio = audio
            facingMode = device.facingMode
            id = device.deviceID
            groupID = device.groupID
            self.mode = mode
            rates = mode?.frameRates
        }
    }

    func select(
        from devices: [ScriptMediaDevice],
        current: ScriptVideoSettings? = nil,
        currentAudio: ScriptAudioSettings? = nil,
        sharing: [MediaConstraints] = [],
        unprocessedAudioOnly: Bool = false
    ) throws -> ScriptCaptureSelection {
        guard let first = devices.first else { throw ScriptMediaCaptureError.notFound }
        let video = first.kind == .video
        var candidates = devices.flatMap { device in
            if !video, !device.audioModes.isEmpty {
                return device.audioModes.map { Candidate(device: device, audio: $0) }
            }
            return device.videoModes.isEmpty
                ? [Candidate(device: device)]
                : device.videoModes.map { Candidate(device: device, mode: $0) }
        }
        if unprocessedAudioOnly { candidates.removeAll { $0.audio?.echoCancellation != false } }
        var needsMode = false
        func filter(_ set: MediaConstraintSet, advanced: Bool) throws(UnsatisfiedConstraint) {
            // Apply requirements in a stable order. The constraint which
            // eliminates the last candidate must not depend on device order.
            var matches = candidates
            if let ids = set.deviceID, let required = advanced && ids.bare ? ids.ideal : ids.exact {
                matches.removeAll { required.excludes($0.id) }
                guard !matches.isEmpty else { throw UnsatisfiedConstraint("deviceId") }
            }
            if let groups = set.groupID, let required = advanced && groups.bare ? groups.ideal : groups.exact
            {
                matches.removeAll { required.excludes($0.groupID) }
                guard !matches.isEmpty else { throw UnsatisfiedConstraint("groupId") }
            }
            if video {
                if let facing = set.facingMode,
                    let required = advanced && facing.bare ? facing.ideal : facing.exact
                {
                    matches.removeAll { required.excludes($0.facingMode?.rawValue) }
                    guard !matches.isEmpty else { throw UnsatisfiedConstraint("facingMode") }
                }
                if let resize = set.resizeMode,
                    let required = advanced && resize.bare ? resize.ideal : resize.exact,
                    required.excludes("none")
                {
                    throw UnsatisfiedConstraint("resizeMode")
                }
                func constrain(
                    _ name: String,
                    _ value: NumericConstraint?,
                    _ dimension: (ScriptVideoMode) -> Double
                ) throws(UnsatisfiedConstraint) {
                    guard let value, value.isRequired(advanced: advanced) else { return }
                    matches.removeAll { candidate in
                        guard let mode = candidate.mode else { return true }
                        let n = dimension(mode)
                        return value.intersection(with: n...n, advanced: advanced) == nil
                    }
                    guard !matches.isEmpty else { throw UnsatisfiedConstraint(name) }
                }
                try constrain("width", set.width) { Double($0.width) }
                try constrain("height", set.height) { Double($0.height) }
                try constrain("aspectRatio", set.aspectRatio, \.aspectRatio)
                if let rate = set.frameRate, rate.isRequired(advanced: advanced) {
                    for i in matches.indices {
                        matches[i].rates = matches[i].rates.flatMap {
                            rate.intersection(with: $0, advanced: advanced)
                        }
                    }
                    matches.removeAll { $0.rates == nil }
                    guard !matches.isEmpty else { throw UnsatisfiedConstraint("frameRate") }
                }
            } else {
                try set.audio.filter(&matches, advanced: advanced, settings: \.audio)
            }
            candidates = matches
            needsMode = needsMode || set.hasVideo
        }

        // Cloned tracks share the hardware. Do not invalidate a sibling's
        // required settings when applying new constraints to this track.
        for sibling in sharing { try filter(sibling.basic, advanced: false) }
        try filter(basic, advanced: false)
        // Each optional set is all-or-nothing. Failed sets leave candidates unchanged.
        for set in advanced ?? [] { try? filter(set, advanced: true) }

        var best: ScriptCaptureSelection?
        var bestDistance = Double.infinity
        for candidate in candidates {
            var distance = 0.0
            if basic.deviceID?.ideal?.excludes(candidate.id) == true {
                distance += 1
            }
            if basic.groupID?.ideal?.excludes(candidate.groupID) == true { distance += 1 }
            if video {
                if basic.facingMode?.ideal?.excludes(candidate.facingMode?.rawValue) == true { distance += 1 }
            } else {
                distance += basic.audio.distance(to: candidate.audio)
            }
            var settings: ScriptVideoSettings?
            if needsMode, let mode = candidate.mode, let rates = candidate.rates {
                distance += basic.aspectRatio?.distance(to: mode.aspectRatio) ?? 0
                distance += basic.width?.distance(to: Double(mode.width)) ?? 0
                distance += basic.height?.distance(to: Double(mode.height)) ?? 0
                let desired = basic.frameRate?.ideal ?? current?.frameRate ?? rates.upperBound
                let rate = min(max(desired, rates.lowerBound), rates.upperBound)
                distance += basic.frameRate?.distance(to: rate) ?? 0
                settings = ScriptVideoSettings(width: mode.width, height: mode.height, frameRate: rate)
            }
            let retainsSize =
                current != nil && settings?.width == current?.width && settings?.height == current?.height
            let retainsAudio =
                currentAudio != nil && candidate.audio == currentAudio && best?.audio != currentAudio
            if distance < bestDistance
                || (distance == bestDistance && ((retainsSize && best?.video != current) || retainsAudio))
            {
                bestDistance = distance
                best = ScriptCaptureSelection(deviceID: candidate.id, video: settings, audio: candidate.audio)
            }
        }
        guard let best else { throw ScriptMediaCaptureError.notFound }
        return best
    }
}

extension ScriptMediaDevice {
    func capabilities(in context: JSContext) throws -> JSValue {
        let result = try context.makeObject()
        result["deviceId"] = .string(deviceID)
        result["groupId"] = .string(groupID)
        if kind == .audio {
            try audioModes.writeCapabilities(to: result, in: context)
            return .object(result)
        }
        if let facingMode { result["facingMode"] = try context.makeArray([.string(facingMode.rawValue)]) }
        result["resizeMode"] = try context.makeArray([.string("none")])
        func range(_ key: String, _ lower: Double?, _ upper: Double?) throws {
            guard let lower, let upper else { return }
            let bounds = try context.makeObject()
            bounds["min"] = .number(lower)
            bounds["max"] = .number(upper)
            result[key] = .object(bounds)
        }
        let ratios = videoModes.map(\.aspectRatio)
        try range("aspectRatio", ratios.min(), ratios.max())
        let widths = videoModes.map { Double($0.width) }
        let heights = videoModes.map { Double($0.height) }
        try range("width", widths.min(), widths.max())
        try range("height", heights.min(), heights.max())
        try range(
            "frameRate",
            videoModes.map { $0.frameRates.lowerBound }.min(),
            videoModes.map { $0.frameRates.upperBound }.max()
        )
        return .object(result)
    }
}
