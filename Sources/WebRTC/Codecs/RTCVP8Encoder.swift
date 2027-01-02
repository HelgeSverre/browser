import CoreMedia
import CoreVideo
import Foundation
import VP8
import VideoToolbox

/// Queue-confined VP8 encoder for captured video frames.
///
/// It accepts the formats emitted by the camera, canvas, display, and test
/// capture sources, and presents the software codec with tightly packed,
/// video-range BT.601 planes.
public final class RTCVP8Encoder {
    private var encoder = VP8Encoder()
    private var resolution = VP8SendResolution()
    var scaler = VP8PixelBufferScaler()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    public init() {}

    /// Encodes one complete VP8 picture. RTP packetization deliberately stays
    /// in the transport layer, so the returned payload has no RFC 7741 header.
    public func encode(_ frame: RTCVideoFrame, forceKeyFrame: Bool = false) throws -> RTPFrame {
        let start = now()
        let source = frame.pixelBuffer
        let size = resolution.target(
            width: CVPixelBufferGetWidth(source),
            height: CVPixelBufferGetHeight(source)
        )
        // Scaling is optional. A failed transfer must never send the contents
        // of an old destination or prevent the original frame from being sent.
        let input = scaler.input(for: source, target: size)
        let buffer = input ?? source
        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        let payload = try encoder.encode(
            width: planes.width,
            height: planes.height,
            y: planes.y,
            u: planes.u,
            v: planes.v,
            forceKeyFrame: forceKeyFrame
        )
        resolution.record(
            timestamp: frame.timestamp,
            duration: frame.duration,
            keyFrame: payload[0] & 1 == 0,
            encodingTime: input == nil ? nil : now() - start
        )
        return RTPFrame(
            timestamp: frame.timestamp.rtpVideoTimestamp,
            duration: frame.duration?.rtpVideoTimestamp,
            payload: Data(payload)
        )
    }
}

private typealias VP8Size = (width: Int, height: Int)

/// Per-sender feedback independent of the pixel buffer format and transfer session.
private struct VP8SendResolution {
    private var sourceSize: VP8Size?
    private var previousTimestamp: RTCMediaTime?
    private var previousWasKeyFrame = false
    private var scale = 1.0
    private var load = targetLoad

    mutating func target(width: Int, height: Int) -> VP8Size? {
        if let sourceSize, sourceSize != (width, height) { self = Self() }
        sourceSize = (width, height)
        guard scale < 1, width > 1, height > 1 else { return nil }
        // NV12 uses whole chroma pairs. Stop reducing scale once both
        // dimensions reach one pair so the sender can recover from overload.
        scale = max(scale, 2 / Double(max(width, height)))
        func even(_ length: Int) -> Int { max(1, Int((Double(length) * scale / 2).rounded())) * 2 }
        return (even(width), even(height))
    }

    // Back off at 85% to leave room for capture and packetization.
    // Aim between that threshold and the 30% recovery threshold.
    private static let targetLoad = 0.60

    mutating func record(
        timestamp: RTCMediaTime,
        duration: RTCMediaTime?,
        keyFrame: Bool,
        encodingTime: TimeInterval?
    ) {
        defer {
            previousTimestamp = timestamp
            previousWasKeyFrame = keyFrame
        }
        // A resize forces an expensive intra frame. Let interframes establish
        // the new cost unless the stream is sending keyframes continuously.
        // A failed resize has no timing sample at the requested resolution.
        guard let encodingTime, encodingTime > 0, !keyFrame || previousWasKeyFrame else { return }
        let period: Double
        if let duration, duration.value > 0 {
            period = Double(duration.value) / Double(duration.timescale)
        } else if let previousTimestamp {
            period =
                Double(timestamp.value) / Double(timestamp.timescale)
                - Double(previousTimestamp.value) / Double(previousTimestamp.timescale)
        } else {
            return
        }
        guard period > 0 else { return }

        // Smooth over several frames so a single expensive picture does
        // not repeatedly change dimensions. Cost tracks pixel area.
        load += (encodingTime / period - load) * 0.2
        guard load > 0.85 || (scale < 1 && load < Self.targetLoad / 2) else { return }
        scale = min(1, scale * (Self.targetLoad / load).squareRoot())
        load = Self.targetLoad
    }
}

struct VP8PixelBufferScaler {
    var transferImage = VTPixelTransferSessionTransferImage
    private var transfer: VTPixelTransferSession?
    private var destination: CVPixelBuffer?

    fileprivate mutating func input(for source: CVPixelBuffer, target: VP8Size?) -> CVPixelBuffer? {
        guard let target else {
            destination = nil
            return source
        }
        do {
            return try resize(source, to: target)
        } catch {
            transfer = nil
            destination = nil
            return nil
        }
    }

    private mutating func resize(_ source: CVPixelBuffer, to target: VP8Size) throws -> CVPixelBuffer {
        if transfer == nil {
            let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            guard status == noErr else { throw WebRTCCodecError.native(status: status) }
        }
        if destination.map({
            CVPixelBufferGetWidth($0) != target.width || CVPixelBufferGetHeight($0) != target.height
        }) ?? true {
            let status = CVPixelBufferCreate(
                nil,
                target.width,
                target.height,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &destination
            )
            guard status == kCVReturnSuccess else { throw WebRTCCodecError.native(status: status) }
        }
        guard let transfer, let destination else { throw WebRTCCodecError.unavailable(.vp8) }
        let status = transferImage(transfer, source, destination)
        guard status == noErr else { throw WebRTCCodecError.native(status: status) }
        return destination
    }
}

extension RTCMediaTime {
    /// Converts a media timestamp to the fixed 90 kHz clock used by video RTP.
    /// `UInt32` conversion deliberately preserves RTP's specified wrapping.
    public var rtpVideoTimestamp: UInt32 {
        let mediaTime = CMTime(value: value, timescale: timescale)
        let scaled = CMTimeConvertScale(mediaTime, timescale: 90_000, method: .default)
        return UInt32(truncatingIfNeeded: scaled.value)
    }
}

enum VP8PixelBufferConverter {
    static func planes(from pixelBuffer: CVPixelBuffer) throws -> VP8VideoPlanes {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { throw WebRTCCodecError.invalidFrameSize(0) }
        let status = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard status == kCVReturnSuccess else { throw WebRTCCodecError.native(status: status) }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return try copyNV12(pixelBuffer, width: width, height: height, fullRange: false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return try copyNV12(pixelBuffer, width: width, height: height, fullRange: true)
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs:
            guard CVPixelBufferGetPlaneCount(pixelBuffer) == 0,
                let base = CVPixelBufferGetBaseAddress(pixelBuffer)
            else { throw WebRTCCodecError.malformedAccessUnit }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let bgra = format == kCVPixelFormatType_32BGRA
            let groups = bgra ? width : (width + 1) / 2
            guard stride >= groups * 4 else { throw WebRTCCodecError.malformedAccessUnit }
            let pixels = UnsafeBufferPointer(
                start: base.assumingMemoryBound(to: UInt8.self),
                count: height * stride
            )
            if bgra { return .bgra(width: width, height: height, pixels: pixels, stride: stride) }
            return .packed422(
                width: width,
                height: height,
                lumaFirst: format == kCVPixelFormatType_422YpCbCr8_yuvs,
                pixels: pixels,
                stride: stride
            )
        default:
            throw WebRTCCodecError.incompatibleFrame(.vp8)
        }
    }

    private static func copyNV12(
        _ pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        fullRange: Bool
    ) throws -> VP8VideoPlanes {
        let chromaWidth = (width + 1) / 2
        let chromaHeight = (height + 1) / 2
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2,
            let lumaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
            let chromaBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
        else { throw WebRTCCodecError.malformedAccessUnit }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        guard lumaStride >= width, chromaStride >= chromaWidth * 2,
            CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) >= height,
            CVPixelBufferGetHeightOfPlane(pixelBuffer, 1) >= chromaHeight
        else { throw WebRTCCodecError.malformedAccessUnit }

        return .nv12(
            width: width,
            height: height,
            fullRange: fullRange,
            luma: .init(start: lumaBase.assumingMemoryBound(to: UInt8.self), count: height * lumaStride),
            lumaStride: lumaStride,
            chroma: .init(
                start: chromaBase.assumingMemoryBound(to: UInt8.self),
                count: chromaHeight * chromaStride
            ),
            chromaStride: chromaStride
        )
    }

}
