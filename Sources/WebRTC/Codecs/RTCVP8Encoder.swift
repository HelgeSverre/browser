import CoreMedia
import CoreVideo
import Foundation
import VP8

/// Queue-confined VP8 encoder for captured video frames.
///
/// It accepts the formats emitted by the camera, canvas, display, and test
/// capture sources, and presents the software codec with tightly packed,
/// video-range BT.601 planes.
public final class RTCVP8Encoder {
    private var encoder = VP8Encoder()

    public init() {}

    /// Encodes one complete VP8 picture. RTP packetization deliberately stays
    /// in the transport layer, so the returned payload has no RFC 7741 header.
    public func encode(_ frame: RTCVideoFrame, forceKeyFrame: Bool = false) throws -> RTPFrame {
        let planes = try VP8PixelBufferConverter.planes(from: frame.pixelBuffer)
        let payload = try encoder.encode(
            width: planes.width,
            height: planes.height,
            y: planes.y,
            u: planes.u,
            v: planes.v,
            forceKeyFrame: forceKeyFrame
        )
        return RTPFrame(
            timestamp: frame.timestamp.rtpVideoTimestamp,
            duration: frame.duration?.rtpVideoTimestamp,
            payload: Data(payload)
        )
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
