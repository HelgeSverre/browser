import Foundation
import JavaScript

/// The sample storage of an AudioBuffer. Once script asks for a channel, its
/// Float32Array is the storage, so writes need no copy back. Playback acquires
/// the contents and detaches the arrays, as the standard requires.
final class ScriptAudioBuffer: JSReferenceHolder {
    private enum Channel {
        case native([Float])
        case exposed(JSObject)
    }

    static let maximumChannelCount = 32
    /// The range that every current browser engine agrees on.
    static let sampleRates = Float(3_000)...Float(768_000)

    let length: Int
    let sampleRate: Float
    private var channels: [Channel]

    init(channels: [[Float]], sampleRate: Float) {
        length = channels.first?.count ?? 0
        self.sampleRate = sampleRate
        self.channels = channels.map(Channel.native)
    }

    convenience init(channelCount: Int, length: Int, sampleRate: Float) throws {
        try Self.validate(channelCount: channelCount, length: length, sampleRate: sampleRate)
        try Self.requireMemory(channelCount: channelCount, length: length)
        self.init(
            channels: Array(repeating: [Float](repeating: 0, count: length), count: channelCount),
            sampleRate: sampleRate
        )
    }

    static func validate(channelCount: Int, length: Int, sampleRate: Float) throws {
        guard (1...maximumChannelCount).contains(channelCount) else {
            throw JSHostException("NotSupportedError", "The number of channels must be from 1 to 32")
        }
        guard length > 0 else { throw JSHostException("NotSupportedError", "The length must not be zero") }
        guard sampleRates.contains(sampleRate) else {
            throw JSHostException("NotSupportedError", "The sample rate is outside the supported range")
        }
    }

    /// Allocation failure would end the process instead of throwing.
    static func requireMemory(channelCount: Int, length: Int) throws {
        let bytes = UInt64(channelCount) * UInt64(length) * UInt64(MemoryLayout<Float>.size)
        guard bytes <= ProcessInfo.processInfo.physicalMemory else {
            throw JSError.range("The audio data exceeds physical memory")
        }
    }

    static func require(_ value: JSValue) throws -> ScriptAudioBuffer {
        guard case .object(let object) = value, let buffer = object.hostState as? ScriptAudioBuffer else {
            throw JSError.type("Expected an AudioBuffer")
        }
        return buffer
    }

    var channelCount: Int { channels.count }
    var duration: Double { Double(length) / Double(sampleRate) }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        channels.claimStorage()
        for case .exposed(let object) in channels { graph.visit(.object(object)) }
    }

    private func requireChannel(_ index: Int) throws {
        guard channels.indices.contains(index) else {
            throw JSHostException("IndexSizeError", "The channel index is out of range")
        }
    }

    func channelData(_ index: Int, in context: JSContext) throws -> JSValue {
        try requireChannel(index)
        switch channels[index] {
        case .exposed(let object): return .object(object)
        case .native(let samples):
            let bytes = samples.withUnsafeBytes { Array($0) }
            let value = try context.makeBufferView(
                .typedArray(.float32),
                bytes: bytes,
                byteOffset: 0,
                byteLength: bytes.count
            )
            if case .object(let object) = value { channels[index] = .exposed(object) }
            return value
        }
    }

    func copy(from index: Int, offset: Int, to destination: JSValue, in context: JSContext) throws {
        try requireFloats(destination)
        try requireChannel(index)
        let view = try context.bufferView(destination)
        guard offset < length, let bytes = bytes(of: index, in: context) else { return }
        let start = offset * MemoryLayout<Float>.size
        guard start < bytes.count else { return }
        try view.replaceBytes(Array(bytes[start...].prefix(view.byteLength)))
    }

    func copy(_ source: JSValue, to index: Int, offset: Int, in context: JSContext) throws {
        try requireFloats(source)
        try requireChannel(index)
        let incoming = try context.bufferView(source).copiedBytes()
        guard offset < length else { return }
        let start = offset * MemoryLayout<Float>.size
        let count = min(incoming.count, length * MemoryLayout<Float>.size - start)
        switch channels[index] {
        case .native(var samples):
            channels[index] = .native([])
            samples.withUnsafeMutableBytes { target in
                UnsafeMutableRawBufferPointer(rebasing: target[start...]).copyBytes(
                    from: incoming.prefix(count)
                )
            }
            channels[index] = .native(samples)
        case .exposed(let object):
            // Script may have detached the array it was given.
            guard let view = try? context.bufferView(.object(object)) else { return }
            try view.replaceBytes(Array(incoming.prefix(count)), at: start)
        }
    }

    /// Nil when script detached the channel's array.
    private func bytes(of index: Int, in context: JSContext) -> [UInt8]? {
        switch channels[index] {
        case .native(let samples): return samples.withUnsafeBytes { Array($0) }
        case .exposed(let object): return try? context.bufferView(.object(object)).copiedBytes()
        }
    }

    private func requireFloats(_ value: JSValue) throws {
        guard value.typedArrayKind == .float32 else { throw JSError.type("Expected a Float32Array") }
    }

    /// Take the current contents for playback. Arrays handed out before are
    /// detached and the next request creates new ones. A buffer whose array
    /// was already detached by script has nothing to play.
    func acquire(in context: JSContext) throws -> AudioSampleData? {
        var views: [Int: JSBufferView] = [:]
        for case (let index, .exposed(let object)) in channels.enumerated() {
            guard let view = try? context.bufferView(.object(object)) else { return nil }
            views[index] = view
        }
        let acquired = try channels.enumerated().map { index, channel -> [Float] in
            if case .native(let samples) = channel { return samples }
            let bytes = try views[index]?.transfer() ?? []
            return [Float](unsafeUninitializedCapacity: length) { samples, count in
                UnsafeMutableRawBufferPointer(samples).copyBytes(from: bytes)
                count = length
            }
        }
        channels = acquired.map(Channel.native)
        return AudioSampleData(channels: acquired, sampleRate: Double(sampleRate))
    }
}

/// Web IDL conversions for the numeric types of the Web Audio interfaces.
extension JSContext {
    func audioDouble(_ value: JSValue) throws -> Double {
        let number = try number(value)
        guard number.isFinite else { throw JSError.type("Expected a finite number") }
        return number
    }

    func audioFloat(_ value: JSValue) throws -> Float {
        let number = Float(try number(value))
        guard number.isFinite else { throw JSError.type("Expected a finite number") }
        return number
    }

    func audioUnsignedLong(_ value: JSValue) throws -> Int { Int(UInt32(bitPattern: try int32(value))) }
}

/// An options dictionary. Absent and undefined members read as nil.
struct ScriptAudioOptions {
    let context: JSContext
    private let dictionary: JSValue?

    init(_ value: JSValue?, in context: JSContext) throws {
        self.context = context
        switch value {
        case nil, .undefined, .null: dictionary = nil
        case .object: dictionary = value
        default: throw JSError.type("Expected an options dictionary")
        }
    }

    func member(_ name: String) throws -> JSValue? {
        guard let dictionary else { return nil }
        let value = try context.property(name, of: dictionary)
        if case .undefined = value { return nil }
        return value
    }

    func float(_ name: String) throws -> Float? { try member(name).map(context.audioFloat) }
    func double(_ name: String) throws -> Double? { try member(name).map(context.audioDouble) }
    func unsignedLong(_ name: String) throws -> Int? { try member(name).map(context.audioUnsignedLong) }

    func enumeration<Value: RawRepresentable<String>>(_ name: String, _: Value.Type) throws -> Value? {
        guard let text = try member(name).map(context.string) else { return nil }
        guard let value = Value(rawValue: text) else {
            throw JSError.type("'\(text)' is not a valid value for \(name)")
        }
        return value
    }
}
