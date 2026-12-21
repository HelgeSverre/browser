import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// A timestamp that can safely cross the media, transport and page queues.
public struct RTCMediaTime: Sendable, Equatable, Hashable, Comparable {
    public let value: Int64
    public let timescale: Int32

    public init(value: Int64, timescale: Int32) throws {
        guard timescale > 0 else { throw WebRTCCodecError.invalidSampleRate(Int(timescale)) }
        self.value = value
        self.timescale = timescale
    }

    public static func < (lhs: RTCMediaTime, rhs: RTCMediaTime) -> Bool {
        CMTimeCompare(lhs.cmTime, rhs.cmTime) < 0
    }

    fileprivate var cmTime: CMTime { CMTime(value: value, timescale: timescale) }

    public init(cmTime: CMTime) throws {
        guard cmTime.isValid, cmTime.timescale > 0 else { throw WebRTCCodecError.invalidMediaTime }
        value = cmTime.value
        timescale = cmTime.timescale
    }
}

/// One H.264 access unit. NAL units never include Annex-B start codes or AVCC
/// length prefixes, which leaves packet framing entirely to RFC 6184.
public struct RTCH264AccessUnit: Sendable, Equatable {
    public let timestamp: RTCMediaTime
    public let duration: RTCMediaTime?
    public let isKeyFrame: Bool
    public let nalUnits: [Data]
    public let parameterSets: [Data]

    public init(
        timestamp: RTCMediaTime,
        duration: RTCMediaTime? = nil,
        isKeyFrame: Bool,
        nalUnits: [Data],
        parameterSets: [Data] = []
    ) throws {
        guard !nalUnits.isEmpty, nalUnits.allSatisfy({ !$0.isEmpty }) else {
            throw WebRTCCodecError.malformedAccessUnit
        }
        self.timestamp = timestamp
        self.duration = duration
        self.isKeyFrame = isKeyFrame
        self.nalUnits = nalUnits
        self.parameterSets = parameterSets
    }
}

public struct RTCH264EncoderConfiguration: Sendable, Equatable {
    /// Optional negotiated or capture-known dimensions. Omit both to bind the
    /// encoder to the first captured pixel buffer.
    public let width: Int?
    public let height: Int?
    /// Omit to use VideoToolbox's native rate control.
    public let averageBitRate: Int?
    /// Omit when capture does not supply a meaningful frame-rate constraint.
    public let frameRate: Int?

    public init(
        width: Int? = nil,
        height: Int? = nil,
        averageBitRate: Int? = nil,
        frameRate: Int? = nil
    ) throws {
        guard (width == nil) == (height == nil) else { throw WebRTCCodecError.invalidFrameSize(0) }
        guard width.map({ $0 > 0 }) ?? true, height.map({ $0 > 0 }) ?? true,
            averageBitRate.map({ $0 > 0 }) ?? true, frameRate.map({ $0 > 0 }) ?? true
        else { throw WebRTCCodecError.invalidFrameSize(0) }
        self.width = width
        self.height = height
        self.averageBitRate = averageBitRate
        self.frameRate = frameRate
    }

    func resolved(width: Int, height: Int) throws -> Resolved {
        guard width > 0, height > 0 else { throw WebRTCCodecError.invalidFrameSize(0) }
        guard self.width == nil || (self.width == width && self.height == height) else {
            throw WebRTCCodecError.frameDimensionsMismatch(
                expectedWidth: self.width!,
                expectedHeight: self.height!,
                actualWidth: width,
                actualHeight: height
            )
        }
        return Resolved(
            width: width,
            height: height,
            averageBitRate: averageBitRate,
            frameRate: frameRate
        )
    }

    struct Resolved {
        let width: Int
        let height: Int
        let averageBitRate: Int?
        let frameRate: Int?
    }
}

/// A VideoToolbox-backed H.264 encoder. Callbacks may arrive on an internal
/// VideoToolbox queue, so callers should hand the result to their media queue.
public final class RTCH264Encoder {
    public typealias Completion = (Result<RTCH264AccessUnit, WebRTCCodecError>) -> Void

    private var session: VTCompressionSession?

    public convenience init(configuration: RTCH264EncoderConfiguration) throws {
        guard let width = configuration.width, let height = configuration.height else {
            throw WebRTCCodecError.unconfiguredVideoDimensions
        }
        try self.init(
            configuration: configuration,
            resolution: try configuration.resolved(width: width, height: height)
        )
    }

    init(
        configuration: RTCH264EncoderConfiguration,
        resolution: RTCH264EncoderConfiguration.Resolved
    ) throws {
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(resolution.width),
            height: Int32(resolution.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.output,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { throw WebRTCCodecError.native(status: status) }
        self.session = session

        try set(kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue, on: session)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse, on: session)
        if let frameRate = resolution.frameRate {
            try set(kVTCompressionPropertyKey_ExpectedFrameRate, value: frameRate as CFTypeRef, on: session)
        }
        if let averageBitRate = resolution.averageBitRate {
            try set(kVTCompressionPropertyKey_AverageBitRate, value: averageBitRate as CFTypeRef, on: session)
        }
        try set(
            kVTCompressionPropertyKey_ProfileLevel,
            value: kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel,
            on: session
        )
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepareStatus == noErr else { throw WebRTCCodecError.native(status: prepareStatus) }
    }

    deinit {
        close()
    }

    public func encode(
        pixelBuffer: CVPixelBuffer,
        timestamp: RTCMediaTime,
        duration: RTCMediaTime? = nil,
        forceKeyFrame: Bool = false,
        completion: @escaping Completion
    ) throws {
        guard let session else { throw WebRTCCodecError.unavailable(.h264) }
        let pending = PendingEncode(completion: completion)
        let properties: CFDictionary? =
            forceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: timestamp.cmTime,
            duration: duration?.cmTime ?? .invalid,
            frameProperties: properties,
            sourceFrameRefcon: Unmanaged.passRetained(pending).toOpaque(),
            infoFlagsOut: nil
        )
        guard status == noErr else {
            Unmanaged<PendingEncode>.fromOpaque(Unmanaged.passUnretained(pending).toOpaque()).release()
            throw WebRTCCodecError.native(status: status)
        }
    }

    public func finish() throws {
        guard let session else { return }
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else { throw WebRTCCodecError.native(status: status) }
    }

    /// Stops encoding and drains submitted frames before releasing native state.
    /// The owner calls this when a sender or page closes.
    public func close() {
        guard let session else { return }
        self.session = nil
        _ = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    private static let output: VTCompressionOutputCallback = {
        _,
        sourceFrameRefcon,
        status,
        flags,
        sampleBuffer in
        guard let sourceFrameRefcon else { return }
        let pending = Unmanaged<PendingEncode>.fromOpaque(sourceFrameRefcon).takeRetainedValue()
        guard status == noErr else {
            pending.completion(.failure(.native(status: status)))
            return
        }
        guard !flags.contains(.frameDropped), let sampleBuffer else {
            pending.completion(.failure(.noOutput(.h264)))
            return
        }
        do {
            pending.completion(.success(try accessUnit(from: sampleBuffer)))
        } catch let error as WebRTCCodecError {
            pending.completion(.failure(error))
        } catch {
            pending.completion(.failure(.malformedAccessUnit))
        }
    }

    private static func accessUnit(from sampleBuffer: CMSampleBuffer) throws -> RTCH264AccessUnit {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { throw WebRTCCodecError.malformedAccessUnit }
        let parameterSets = try h264ParameterSets(description)
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer else {
            throw WebRTCCodecError.native(status: status)
        }
        let bytes = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        var nalUnits: [Data] = []
        while offset < totalLength {
            guard totalLength - offset >= 4 else { throw WebRTCCodecError.malformedAccessUnit }
            let length = Int(
                UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8
                    | UInt32(bytes[offset + 3])
            )
            offset += 4
            guard length > 0, length <= totalLength - offset else {
                throw WebRTCCodecError.malformedAccessUnit
            }
            nalUnits.append(Data(bytes: bytes.advanced(by: offset), count: length))
            offset += length
        }
        let attachments =
            CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]]
        let containsIDR = nalUnits.contains { ($0.first ?? 0) & 0x1F == 5 }
        let nonSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? !containsIDR
        let timestamp = try RTCMediaTime(cmTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        return try RTCH264AccessUnit(
            timestamp: timestamp,
            duration: duration.isValid ? try RTCMediaTime(cmTime: duration) : nil,
            isKeyFrame: !nonSync,
            nalUnits: nalUnits,
            parameterSets: !nonSync ? parameterSets : []
        )
    }
}

/// A VideoToolbox-backed H.264 decoder. The remote SDP/offer answer layer owns
/// the parameter-set lifecycle and creates a new decoder after renegotiation.
public final class RTCH264Decoder {
    public typealias Completion = (Result<CVPixelBuffer, WebRTCCodecError>) -> Void

    private var session: VTDecompressionSession?
    private let formatDescription: CMVideoFormatDescription

    public init(parameterSets: [Data]) throws {
        formatDescription = try makeFormatDescription(parameterSets: parameterSets)
        var created: VTDecompressionSession?
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.output,
            decompressionOutputRefCon: nil
        )
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: nil,
            outputCallback: &callback,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else { throw WebRTCCodecError.native(status: status) }
        session = created
    }

    deinit {
        close()
    }

    public func decode(_ accessUnit: RTCH264AccessUnit, completion: @escaping Completion) throws {
        guard let session else { throw WebRTCCodecError.unavailable(.h264) }
        let sampleBuffer = try makeSampleBuffer(accessUnit, formatDescription: formatDescription)
        let pending = PendingDecode(completion: completion)
        var infoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: Unmanaged.passRetained(pending).toOpaque(),
            infoFlagsOut: &infoFlags
        )
        guard status == noErr else {
            Unmanaged<PendingDecode>.fromOpaque(Unmanaged.passUnretained(pending).toOpaque()).release()
            throw WebRTCCodecError.native(status: status)
        }
    }

    public func finish() throws {
        guard let session else { return }
        let status = VTDecompressionSessionFinishDelayedFrames(session)
        guard status == noErr else { throw WebRTCCodecError.native(status: status) }
    }

    /// Stops decoding after pending asynchronous output is delivered.
    public func close() {
        guard let session else { return }
        self.session = nil
        _ = VTDecompressionSessionFinishDelayedFrames(session)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
    }

    private static let output: VTDecompressionOutputCallback = {
        _,
        sourceFrameRefcon,
        status,
        _,
        imageBuffer,
        _,
        _ in
        guard let sourceFrameRefcon else { return }
        let pending = Unmanaged<PendingDecode>.fromOpaque(sourceFrameRefcon).takeRetainedValue()
        guard status == noErr, let imageBuffer else {
            pending.completion(.failure(.native(status: status)))
            return
        }
        pending.completion(.success(imageBuffer))
    }
}

private final class PendingEncode {
    let completion: RTCH264Encoder.Completion
    init(completion: @escaping RTCH264Encoder.Completion) { self.completion = completion }
}

private final class PendingDecode {
    let completion: RTCH264Decoder.Completion
    init(completion: @escaping RTCH264Decoder.Completion) { self.completion = completion }
}

private func set(_ key: CFString, value: CFTypeRef, on session: VTCompressionSession) throws {
    let status = VTSessionSetProperty(session, key: key, value: value)
    guard status == noErr else { throw WebRTCCodecError.native(status: status) }
}

private func h264ParameterSets(_ description: CMFormatDescription) throws -> [Data] {
    var count = 0
    var headerLength: Int32 = 0
    let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        description,
        parameterSetIndex: 0,
        parameterSetPointerOut: nil,
        parameterSetSizeOut: nil,
        parameterSetCountOut: &count,
        nalUnitHeaderLengthOut: &headerLength
    )
    guard countStatus == noErr, headerLength == 4, count >= 2 else {
        throw WebRTCCodecError.malformedAccessUnit
    }
    return try (0..<count).map { index in
        var pointer: UnsafePointer<UInt8>?
        var length = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description,
            parameterSetIndex: index,
            parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &length,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil
        )
        guard status == noErr, let pointer, length > 0 else { throw WebRTCCodecError.malformedAccessUnit }
        return Data(bytes: pointer, count: length)
    }
}

private func makeFormatDescription(parameterSets: [Data]) throws -> CMVideoFormatDescription {
    guard parameterSets.count >= 2, parameterSets.allSatisfy({ !$0.isEmpty }) else {
        throw WebRTCCodecError.malformedAccessUnit
    }
    var description: CMFormatDescription?
    let status = parameterSets.withUnsafeBufferPointer { sets in
        withUnsafePointers(
            sets,
            body: { pointers, sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: sets.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        )
    }
    guard status == noErr, let description else { throw WebRTCCodecError.native(status: status) }
    return description
}

private func withUnsafePointers<Result>(
    _ parameterSets: UnsafeBufferPointer<Data>,
    body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> Result
) -> Result {
    var pointers: [UnsafePointer<UInt8>] = []
    var sizes: [Int] = []
    func recurse(_ index: Int) -> Result {
        guard index < parameterSets.count else {
            return pointers.withUnsafeBufferPointer { pointerBuffer in
                sizes.withUnsafeBufferPointer { sizeBuffer in
                    body(pointerBuffer.baseAddress!, sizeBuffer.baseAddress!)
                }
            }
        }
        return parameterSets[index].withUnsafeBytes { raw in
            pointers.append(raw.bindMemory(to: UInt8.self).baseAddress!)
            sizes.append(raw.count)
            defer {
                _ = pointers.popLast()
                _ = sizes.popLast()
            }
            return recurse(index + 1)
        }
    }
    return recurse(0)
}

private func makeSampleBuffer(_ accessUnit: RTCH264AccessUnit, formatDescription: CMVideoFormatDescription)
    throws -> CMSampleBuffer
{
    var bytes = Data()
    for nalUnit in accessUnit.nalUnits {
        guard nalUnit.count <= Int(UInt32.max) else { throw WebRTCCodecError.malformedAccessUnit }
        bytes.appendNetwork(UInt32(nalUnit.count))
        bytes.append(nalUnit)
    }
    var blockBuffer: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
        allocator: nil,
        memoryBlock: nil,
        blockLength: bytes.count,
        blockAllocator: nil,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: bytes.count,
        flags: 0,
        blockBufferOut: &blockBuffer
    )
    guard status == kCMBlockBufferNoErr, let blockBuffer else {
        throw WebRTCCodecError.native(status: status)
    }
    status = bytes.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(
            with: $0.baseAddress!,
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: bytes.count
        )
    }
    guard status == kCMBlockBufferNoErr else { throw WebRTCCodecError.native(status: status) }
    var timing = CMSampleTimingInfo(
        duration: accessUnit.duration?.cmTime ?? .invalid,
        presentationTimeStamp: accessUnit.timestamp.cmTime,
        decodeTimeStamp: .invalid
    )
    var size = bytes.count
    var sampleBuffer: CMSampleBuffer?
    status = CMSampleBufferCreateReady(
        allocator: nil,
        dataBuffer: blockBuffer,
        formatDescription: formatDescription,
        sampleCount: 1,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 1,
        sampleSizeArray: &size,
        sampleBufferOut: &sampleBuffer
    )
    guard status == noErr, let sampleBuffer else { throw WebRTCCodecError.native(status: status) }
    return sampleBuffer
}
