import CoreMedia
import Foundation
import JavaScript
import Networking
import VideoToolbox

/// The Media Capabilities API. Its answers come from the checks that the media
/// element, MediaSource and RTCPeerConnection make themselves.
enum ScriptMediaCapabilities {
    static func install(in context: JSContext) -> JSObject {
        var object: JSObject!
        _ = context.installHostInterface("MediaCapabilities") { interface in
            object = context.makeHostObject(prototype: interface.prototype)
            for (name, isDecoding) in [("decodingInfo", true), ("encodingInfo", false)] {
                interface.method(name, length: 1) { [weak object, weak context] receiver, arguments in
                    guard let context else { return .undefined }
                    return try promise(in: context) {
                        guard case .object(let target) = receiver, target === object else {
                            throw JSError.type("MediaCapabilities.\(name) requires a MediaCapabilities")
                        }
                        let configuration = try MediaConfiguration(
                            try arguments.required(0),
                            isDecoding: isDecoding,
                            in: context
                        )
                        return try result(configuration, in: context)
                    }
                }
            }
        }
        return object
    }

    private static func promise(in context: JSContext, _ body: () throws -> JSObject) throws -> JSValue {
        let promise = try context.makePromise()
        try context.withExceptionCapture { take in
            do {
                try context.resolve(promise, with: .object(try body()))
            } catch {
                let reason = try take().map(context.rejectionReason) ?? error
                try context.reject(promise, because: reason)
            }
        }
        return promise.value
    }

    private static func result(_ configuration: MediaConfiguration, in context: JSContext) throws -> JSObject
    {
        let support = configuration.support
        let result = try context.makeObject()
        result["supported"] = .boolean(support != nil)
        result["smooth"] = .boolean(support?.isSmooth == true)
        result["powerEfficient"] = .boolean(support?.isPowerEfficient == true)
        if configuration.isDecoding { result["keySystemAccess"] = .null }
        result["configuration"] = .object(configuration.copy)
        return result
    }
}

/// A validated MediaDecodingConfiguration or MediaEncodingConfiguration.
private struct MediaConfiguration {
    enum Decoding: String {
        case file, webrtc
        case mediaSource = "media-source"
    }
    enum Encoding: String { case record, webrtc }

    struct Support {
        var isSmooth: Bool
        var isPowerEfficient: Bool
    }

    let isDecoding: Bool
    /// What a page receives back: the members that it defined, after conversion.
    let copy: JSObject
    private(set) var support: Support?

    init(_ value: JSValue, isDecoding: Bool, in context: JSContext) throws {
        self.isDecoding = isDecoding
        copy = try context.makeObject()
        let options = try ScriptAudioOptions(value, in: context)
        let audio = try options.member("audio").map { try Audio($0, in: context) }
        let isProtected = isDecoding ? try options.member("keySystemConfiguration") != nil : false
        let decoding = isDecoding ? try options.enumeration("type", Decoding.self) : nil
        let encoding = isDecoding ? nil : try options.enumeration("type", Encoding.self)
        let video = try options.member("video").map { try Video($0, in: context) }
        guard let type = decoding?.rawValue ?? encoding?.rawValue else {
            throw JSError.type("A media configuration requires a type")
        }
        guard audio != nil || video != nil else {
            throw JSError.type("A media configuration requires audio or video")
        }
        copy["type"] = .string(type)
        if let audio { copy["audio"] = .object(audio.copy) }
        if let video { copy["video"] = .object(video.copy) }

        let isRealTime = decoding == .webrtc || encoding == .webrtc
        if let audio { try audio.type.validate(as: "audio", isRealTime: isRealTime) }
        if let video { try video.type.validate(as: "video", isRealTime: isRealTime) }

        // No key system exists to decrypt with, and nothing records a stream.
        guard !isProtected, encoding != .record else { return }
        func isSupported(_ type: ContentType, _ kind: String) -> Bool {
            switch decoding {
            case .file: !VideoElement.canPlayType(type.text).isEmpty
            case .mediaSource: ScriptMediaSource.supports(type.text, kind: kind)
            case .webrtc, nil: type.matchesCodec(of: kind)
            }
        }
        var support = Support(isSmooth: true, isPowerEfficient: true)
        if let audio {
            guard isSupported(audio.type, "audio"), !audio.isSpatial else { return }
        }
        if let video {
            guard isSupported(video.type, "video"), video.isStandardRange else { return }
            let isAccelerated = video.type.hasHardwareCodec
            support.isPowerEfficient = isAccelerated
            // An estimate: a hardware decoder handles 4K at 60 frames per second,
            // and software a quarter of that.
            let limit = isAccelerated ? 4096.0 * 2304 * 60 : 1920.0 * 1088 * 60
            support.isSmooth = video.pixelRate <= limit
        }
        self.support = support
    }

    struct Audio {
        let type: ContentType
        let isSpatial: Bool
        let copy: JSObject

        init(_ value: JSValue, in context: JSContext) throws {
            let options = try ScriptAudioOptions(value, in: context)
            copy = try context.makeObject()
            let bitrate = try options.integer("bitrate")
            let channels = try options.member("channels").map(context.string)
            type = ContentType(try options.requiredString("contentType"))
            let sampleRate = try options.unsignedLong("samplerate")
            let isSpatial = try options.member("spatialRendering").map(\.isTruthy)
            self.isSpatial = isSpatial == true
            copy["contentType"] = .string(type.text)
            if let channels { copy["channels"] = .string(channels) }
            if let bitrate { copy["bitrate"] = .number(bitrate) }
            if let sampleRate { copy["samplerate"] = .number(Double(sampleRate)) }
            if let isSpatial { copy["spatialRendering"] = .boolean(isSpatial) }
        }
    }

    struct Video {
        enum MetadataType: String {
            case smpteSt2086
            case smpteSt2094_10 = "smpteSt2094-10"
            case smpteSt2094_40 = "smpteSt2094-40"
        }
        enum Gamut: String { case srgb, p3, rec2020 }
        enum Transfer: String { case srgb, pq, hlg }

        let type: ContentType
        let pixelRate: Double
        /// Frames are decoded to eight bits per channel without transparency.
        let isStandardRange: Bool
        let copy: JSObject

        init(_ value: JSValue, in context: JSContext) throws {
            let options = try ScriptAudioOptions(value, in: context)
            copy = try context.makeObject()
            let bitrate = try options.required("bitrate", options.integer)
            let gamut = try options.enumeration("colorGamut", Gamut.self)
            type = ContentType(try options.requiredString("contentType"))
            let frameRate = try options.required("framerate", options.double)
            let hasAlpha = try options.member("hasAlphaChannel").map(\.isTruthy)
            let metadata = try options.enumeration("hdrMetadataType", MetadataType.self)
            let height = Double(try options.required("height", options.unsignedLong))
            let scalability = try options.member("scalabilityMode").map(context.string)
            let isScalable = try options.member("spatialScalability").map(\.isTruthy)
            let transfer = try options.enumeration("transferFunction", Transfer.self)
            let width = Double(try options.required("width", options.unsignedLong))
            guard frameRate > 0 else { throw JSError.type("The frame rate must be greater than zero") }
            pixelRate = width * height * frameRate
            isStandardRange =
                hasAlpha != true && metadata == nil && isScalable != true && scalability == nil
                && (gamut ?? .srgb) == .srgb && (transfer ?? .srgb) == .srgb
            copy["contentType"] = .string(type.text)
            copy["width"] = .number(width)
            copy["height"] = .number(height)
            copy["bitrate"] = .number(bitrate)
            copy["framerate"] = .number(frameRate)
            if let hasAlpha { copy["hasAlphaChannel"] = .boolean(hasAlpha) }
            if let metadata { copy["hdrMetadataType"] = .string(metadata.rawValue) }
            if let gamut { copy["colorGamut"] = .string(gamut.rawValue) }
            if let transfer { copy["transferFunction"] = .string(transfer.rawValue) }
            if let scalability { copy["scalabilityMode"] = .string(scalability) }
            if let isScalable { copy["spatialScalability"] = .boolean(isScalable) }
        }
    }
}

/// A media type that names the codec of a single track.
private struct ContentType {
    let text: String
    private let essence: String?
    private var parameters: [String: String] = [:]

    init(_ text: String) {
        self.text = text
        // The codecs of a media type may be quoted, but hold no semicolon.
        let parts = text.split(separator: ";", omittingEmptySubsequences: false)
        essence = MediaType.extract(from: [parts.first.map(String.init) ?? ""])?.essence
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let name = pair.first, !name.isEmpty else { continue }
            let value = pair.count > 1 ? pair[1].trimmingCharacters(in: ["\""]) : ""
            parameters[name.lowercased()] = value.lowercased()
        }
    }

    func validate(as kind: String, isRealTime: Bool) throws {
        let codecs = parameters["codecs"]
        guard let essence, essence.hasPrefix(kind + "/") || essence.hasPrefix("application/") && !isRealTime,
            isRealTime || parameters.isEmpty || parameters.count == 1 && codecs?.contains(",") == false
        else { throw JSError.type("'\(text)' is not a media type of one \(kind) codec") }
    }

    /// Compares with the codecs that a peer connection negotiates.
    func matchesCodec(of kind: String) -> Bool {
        ScriptRTCRtpCodecCapability.capabilities(for: kind)?.contains { codec in
            guard codec.mimeType.lowercased() == essence else { return false }
            let required = (codec.sdpFmtpLine ?? "").lowercased().split(separator: ";").map {
                $0.split(separator: "=", maxSplits: 1).map(String.init)
            }
            // A page may leave parameters out, which then take the codec's own value.
            return required.allSatisfy { pair in
                pair.count < 2 || parameters[pair[0]].map { $0 == pair[1] } ?? true
            }
        } == true
    }

    var hasHardwareCodec: Bool {
        let codec = parameters["codecs"] ?? essence?.split(separator: "/").last.map(String.init) ?? ""
        let type: CMVideoCodecType
        switch codec.prefix(4) {
        case "avc1", "avc3", "h264", "mp4": type = kCMVideoCodecType_H264
        case "hvc1", "hev1": type = kCMVideoCodecType_HEVC
        case "vp09": type = kCMVideoCodecType_VP9
        case "av01": type = kCMVideoCodecType_AV1
        default: return false
        }
        return VTIsHardwareDecodeSupported(type)
    }
}

extension ScriptAudioOptions {
    fileprivate func required<Value>(_ name: String, _ read: (String) throws -> Value?) throws -> Value {
        guard let value = try read(name) else { throw JSError.type("The member \(name) is required") }
        return value
    }

    fileprivate func requiredString(_ name: String) throws -> String {
        try required(name) { try member($0).map(context.string) }
    }

    /// An `unsigned long long`. Only values beyond exact numbers differ.
    fileprivate func integer(_ name: String) throws -> Double? {
        guard let number = try member(name).map(context.number) else { return nil }
        guard number.isFinite else { return 0 }
        let modulus = 0x1p64
        let integer = number.rounded(.towardZero).truncatingRemainder(dividingBy: modulus)
        return integer < 0 ? integer + modulus : integer + 0
    }
}
