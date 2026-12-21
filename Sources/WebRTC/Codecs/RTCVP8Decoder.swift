import CoreVideo
import Foundation
import VP8

/// Queue-confined decoder for complete VP8 frames from the RTP layer.
public final class RTCVP8Decoder {
    private var decoder = VP8Decoder()

    public init() {}

    public func decode(_ frame: RTPFrame) throws -> RTCVideoFrame? {
        guard let decoded = try decoder.decode(Array(frame.payload)) else { return nil }
        return try RTCVideoFrame(
            pixelBuffer: decoded.picture.pixelBuffer(width: decoded.width, height: decoded.height),
            timestamp: RTCMediaTime(value: Int64(frame.timestamp), timescale: 90_000)
        )
    }
}

extension VP8Picture {
    /// Preserve video-range BT.601 samples and crop macroblock padding when
    /// exporting the decoded picture to the media presentation pipeline.
    func pixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        let result = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &output
        )
        guard result == kCVReturnSuccess, let output else { throw WebRTCCodecError.native(status: result) }
        let status = CVPixelBufferLockBaseAddress(output, [])
        guard status == kCVReturnSuccess else { throw WebRTCCodecError.native(status: status) }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(output, 0),
            let chroma = CVPixelBufferGetBaseAddressOfPlane(output, 1)
        else {
            throw WebRTCCodecError.malformedAccessUnit
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(output, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(output, 1)
        let uvWidth = (width + 1) / 2
        let uvHeight = (height + 1) / 2
        guard yStride >= width, uvStride >= uvWidth * 2,
            CVPixelBufferGetHeightOfPlane(output, 0) >= height,
            CVPixelBufferGetHeightOfPlane(output, 1) >= uvHeight
        else { throw WebRTCCodecError.malformedAccessUnit }
        try y.pixels.withUnsafeBytes { src in
            guard let base = src.baseAddress else { throw WebRTCCodecError.malformedAccessUnit }
            for row in 0..<height {
                luma.advanced(by: row * yStride).copyMemory(
                    from: base.advanced(by: row * y.width),
                    byteCount: width
                )
            }
        }
        for row in 0..<uvHeight {
            let dest = chroma.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
            let offset = row * u.width
            for col in 0..<uvWidth {
                dest[2 * col] = u.pixels[offset + col]
                dest[2 * col + 1] = v.pixels[offset + col]
            }
        }
        CVBufferSetAttachment(
            output,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            .shouldPropagate
        )
        return output
    }
}
