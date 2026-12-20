import CoreVideo
import Foundation
import Testing

@testable import VP8
@testable import WebRTC

struct VP8DecoderTests {
    @Test func decodesCroppedPictureAndDependentFrameIntoVideoRangeNV12() throws {
        // Two synthetic solid red frames, 18×18 at 4 Hz. Their BT.601 video-range
        // samples are Y=81, Cb=90, Cr=240. The encoded macroblock grid is 32×32.
        let key = Data([
            16, 3, 0, 157, 1, 42, 18, 0, 18, 0, 0, 71, 8, 133, 133, 136, 133, 132, 136, 2, 2, 2,
            117, 170, 3, 248, 3, 250, 2, 8, 89, 12, 189, 0, 254, 253, 110, 243, 255, 227, 153, 55,
            48, 196, 255, 142, 109, 255, 241, 97, 60, 14, 40, 200, 255, 241, 81, 0,
        ])
        let delta = Data([177, 1, 0, 1, 16, 16, 0, 24, 0, 24, 88, 47, 244, 0, 8, 112, 0])
        let decoder = RTCVP8Decoder()
        #expect(throws: VP8Error.missingReference) {
            try decoder.decode(.init(timestamp: 0, payload: delta))
        }
        for (index, payload) in [key, delta].enumerated() {
            let timestamp = UInt32(index * 22_500)
            let frame = try #require(try decoder.decode(.init(timestamp: timestamp, payload: payload)))
            #expect(frame.timestamp == (try RTCMediaTime(value: Int64(timestamp), timescale: 90_000)))
            let buffer = frame.pixelBuffer
            #expect(CVPixelBufferGetWidth(buffer) == 18)
            #expect(CVPixelBufferGetHeight(buffer) == 18)
            try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            for plane in 0...1 {
                let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                let row =
                    plane == 0
                    ? [UInt8](repeating: 81, count: 18)
                    : Array(repeating: [UInt8(90), 240], count: 9).flatMap { $0 }
                for y in 0..<(18 >> plane) {
                    let samples = UnsafeRawBufferPointer(start: base.advanced(by: y * stride), count: 18)
                    #expect(samples.elementsEqual(row))
                }
            }
        }
    }
}
