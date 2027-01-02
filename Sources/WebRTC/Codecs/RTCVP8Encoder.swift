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
    private var scaler = VP8SendScaler()
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    public init() {}

    /// Encodes one complete VP8 picture. RTP packetization deliberately stays
    /// in the transport layer, so the returned payload has no RFC 7741 header.
    public func encode(_ frame: RTCVideoFrame, forceKeyFrame: Bool = false) throws -> RTPFrame {
        let start = now()
        let buffer = try scaler.input(for: frame.pixelBuffer)
        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        let payload = try encoder.encode(
            width: planes.width,
            height: planes.height,
            y: planes.y,
            u: planes.u,
            v: planes.v,
            forceKeyFrame: forceKeyFrame
        )
        scaler.record(frame, encodingTime: now() - start)
        return RTPFrame(
            timestamp: frame.timestamp.rtpVideoTimestamp,
            duration: frame.duration?.rtpVideoTimestamp,
            payload: Data(payload)
        )
    }
}

/// Keep synchronous software encoding within the capture period. Scaling
/// applies to this sender only. The encoder starts a new keyframe whenever
/// its input dimensions change.
private struct VP8SendScaler {
    private var sourceSize: (width: Int, height: Int)?
    private var previousTimestamp: RTCMediaTime?
    private var transfer: VTPixelTransferSession?
    private var destination: CVPixelBuffer?
    private var scale = 1.0
    private var load = targetLoad

    // A synchronous encoder using 95% of a 60 Hz period leaves less than
    // 1 ms to capture and submit the frame. Start backing off at 85% and
    // aim between that threshold and the recovery threshold so a resize
    // and its keyframe don't immediately trigger another resize.
    private static let targetLoad = 0.60

    mutating func record(_ frame: RTCVideoFrame, encodingTime: TimeInterval) {
        defer { previousTimestamp = frame.timestamp }
        let period: Double
        if let duration = frame.duration, duration.value > 0 {
            period = Double(duration.value) / Double(duration.timescale)
        } else if let previousTimestamp {
            period =
                Double(frame.timestamp.value) / Double(frame.timestamp.timescale)
                - Double(previousTimestamp.value) / Double(previousTimestamp.timescale)
        } else {
            return
        }
        guard period > 0, encodingTime > 0 else { return }

        // Smooth over several frames so a single expensive picture does
        // not repeatedly change dimensions. Cost tracks pixel area.
        load += (encodingTime / period - load) * 0.2
        guard load > 0.85 || (scale < 1 && load < Self.targetLoad / 2) else { return }
        scale = min(1, scale * (Self.targetLoad / load).squareRoot())
        load = Self.targetLoad
    }

    mutating func input(for source: CVPixelBuffer) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        if let sourceSize, sourceSize != (width, height) { self = Self() }
        sourceSize = (width, height)
        guard scale < 1, width > 1, height > 1 else {
            destination = nil
            return source
        }

        // The destination uses video-range NV12 with whole chroma pairs.
        let targetWidth = max(1, Int((Double(width) * scale / 2).rounded())) * 2
        let targetHeight = max(1, Int((Double(height) * scale / 2).rounded())) * 2
        if transfer == nil {
            let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            guard status == noErr else { throw WebRTCCodecError.native(status: status) }
        }
        if destination.map({
            CVPixelBufferGetWidth($0) != targetWidth || CVPixelBufferGetHeight($0) != targetHeight
        }) ?? true {
            let status = CVPixelBufferCreate(
                nil,
                targetWidth,
                targetHeight,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &destination
            )
            guard status == kCVReturnSuccess else { throw WebRTCCodecError.native(status: status) }
        }
        guard let transfer, let destination else { throw WebRTCCodecError.unavailable(.vp8) }
        let status = VTPixelTransferSessionTransferImage(transfer, from: source, to: destination)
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
