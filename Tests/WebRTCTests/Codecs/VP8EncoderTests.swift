import CoreVideo
import Testing
import VideoToolbox

@testable import VP8
@testable import WebRTC

struct VP8EncoderTests {
    private struct Stream {
        let buffer: CVPixelBuffer
        let fps: Int32
        var hasDuration = true
        let encoder = RTCVP8Encoder()
        var index: Int64 = 0

        mutating func send(cost: Double, forceKeyFrame: Bool = false) throws -> RTPFrame {
            defer { index += 1 }
            var elapsed = 0.0
            encoder.now = {
                defer { elapsed += cost }
                return elapsed
            }
            let timestamp = try RTCMediaTime(value: index, timescale: fps)
            let duration = try RTCMediaTime(value: 1, timescale: fps)
            let frame = try encoder.encode(
                .init(pixelBuffer: buffer, timestamp: timestamp, duration: hasDuration ? duration : nil),
                forceKeyFrame: forceKeyFrame
            )
            #expect(frame.timestamp == UInt32(index * 90_000 / Int64(fps)))
            return frame
        }
    }

    @Test func failedScaleUsesTheSourceAndCanRetryOnTheNextFrame() throws {
        var stream = try Stream(buffer: solidBuffer(), fps: 30)
        var decoder = VP8Decoder()
        func send() throws -> Int {
            let frame = try stream.send(cost: 0.120)
            return try #require(try decoder.decode(Array(frame.payload))).width
        }
        var width = try send()
        while width == 320 && stream.index < 12 { width = try send() }
        try #require(width < 320)
        let transfer = stream.encoder.scaler.transferImage
        stream.encoder.scaler.transferImage = { _, _, _ in kCVReturnError }
        #expect(try send() == 320)
        #expect(try send() == 320)
        stream.encoder.scaler.transferImage = transfer
        #expect(try send() < 320)
    }

    @Test(arguments: [true, false])
    func onlySustainedKeyframeLoadReducesResolution(continuous: Bool) throws {
        var stream = try Stream(buffer: solidBuffer(), fps: 60)
        var decoder = VP8Decoder()
        var reduced = false
        for index in 0..<12 {
            let force = index == 2 || (continuous && index > 2)
            let frame = try stream.send(cost: force ? 0.040 : 0.010, forceKeyFrame: force)
            let picture = try #require(try decoder.decode(Array(frame.payload)))
            if picture.width < 320 {
                reduced = true
                break
            }
        }
        #expect(reduced == continuous)
    }

    @Test(arguments: [true, false], [Int32(30), Int32(60)])
    func slowEncodingReducesSendResolutionAndRecoversWithKeyFrames(hasDuration: Bool, fps: Int32) throws {
        var stream = try Stream(buffer: solidBuffer(), fps: fps, hasDuration: hasDuration)
        // At 60 Hz a 15 ms encode leaves under 2 ms for the rest of the capture path.
        let slow = fps == 60 ? 0.015 : 0.12
        var decoder = VP8Decoder()
        let first = try #require(try decoder.decode(Array(stream.send(cost: slow).payload)))
        #expect(first.width == 320)
        var reduced = false
        for _ in 0..<15 {
            let frame = try stream.send(cost: slow)
            let picture = try #require(try decoder.decode(Array(frame.payload)))
            if picture.width < first.width {
                #expect(frame.payload[0] & 1 == 0)
                #expect(abs(picture.width - picture.height * 2) <= 2)
                reduced = true
                break
            }
        }
        #expect(reduced)
        #expect(CVPixelBufferGetWidth(stream.buffer) == 320)

        var restored = false
        for _ in 0..<60 {
            let frame = try stream.send(cost: 0.001)
            if frame.payload[0] & 1 == 0 {
                var fresh = VP8Decoder()
                let decoded = try #require(try fresh.decode(Array(frame.payload)))
                if decoded.width == 320 && decoded.height == 160 {
                    restored = true
                    break
                }
            }
        }
        #expect(restored)
    }

    @Test(arguments: [kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs])
    func convertsPacked422AndAveragesChromaAcrossRows(format: OSType) throws {
        let buffer = try makePixelBuffer(width: 4, height: 3, format: format)
        try withLockedBuffer(buffer) {
            let pixels = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<3 {
                for pair in 0..<2 {
                    let index = row * 2 + pair
                    let y = UInt8(30 + index * 2)
                    let cb = UInt8(70 + index * 3)
                    let cr = UInt8(200 - index * 5)
                    let bytes =
                        format == kCVPixelFormatType_422YpCbCr8
                        ? [cb, y, cr, y + 1] : [y, cb, y + 1, cr]
                    for (offset, byte) in bytes.enumerated() {
                        pixels[row * stride + pair * 4 + offset] = byte
                    }
                }
            }
        }

        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        #expect(planes.y == Array(UInt8(30)...UInt8(41)))
        #expect(planes.u == [73, 76, 82, 85])
        #expect(planes.v == [195, 190, 180, 175])
    }

    @Test func convertsVideoRangeNV12WithoutIncludingStridePadding() throws {
        let buffer = try makePixelBuffer(
            width: 3,
            height: 3,
            format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        try withLockedBuffer(buffer) {
            let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
                .assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
                .assumingMemoryBound(to: UInt8.self)
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            for row in 0..<3 {
                for column in 0..<3 { y[row * yStride + column] = UInt8(16 + row * 3 + column) }
            }
            for row in 0..<2 {
                for column in 0..<2 {
                    let offset = row * chromaStride + column * 2
                    chroma[offset] = UInt8(90 + row * 2 + column)
                    chroma[offset + 1] = UInt8(170 + row * 2 + column)
                }
            }
        }

        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        #expect(planes.width == 3)
        #expect(planes.height == 3)
        #expect(planes.y == Array(UInt8(16)...UInt8(24)))
        #expect(planes.u == [90, 91, 92, 93])
        #expect(planes.v == [170, 171, 172, 173])
    }

    @Test func mapsFullRangeNV12IntoVideoRange() throws {
        let buffer = try makePixelBuffer(
            width: 1,
            height: 1,
            format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        try withLockedBuffer(buffer) {
            try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
                .assumingMemoryBound(to: UInt8.self)[0] = 255
            let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
                .assumingMemoryBound(to: UInt8.self)
            chroma[0] = 0
            chroma[1] = 255
        }

        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        #expect(planes.y == [235])
        #expect(planes.u == [16])
        #expect(planes.v == [240])
    }

    @Test func convertsBGRAToVideoRangeYUV420WithOddEdges() throws {
        let buffer = try makePixelBuffer(width: 3, height: 3, format: kCVPixelFormatType_32BGRA)
        try withLockedBuffer(buffer) {
            let pixels = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<3 {
                for column in 0..<3 {
                    let offset = row * stride + column * 4
                    pixels[offset] = 255
                    pixels[offset + 1] = 0
                    pixels[offset + 2] = 0
                    pixels[offset + 3] = 255
                }
            }
        }

        let planes = try VP8PixelBufferConverter.planes(from: buffer)
        #expect(planes.y == Array(repeating: 41, count: 9))
        #expect(planes.u == Array(repeating: 240, count: 4))
        #expect(planes.v == Array(repeating: 110, count: 4))

        let wrapped = try RTCMediaTime(value: Int64(UInt32.max) + 1, timescale: 90_000)
        #expect(wrapped.rtpVideoTimestamp == 0)
        let timestamp = try RTCMediaTime(value: 1, timescale: 30)
        let duration = try RTCMediaTime(value: 1, timescale: 30)
        let encoded = try RTCVP8Encoder().encode(
            RTCVideoFrame(pixelBuffer: buffer, timestamp: timestamp, duration: duration),
            forceKeyFrame: true
        )

        var decoder = VP8Decoder()
        let decoded = try #require(try decoder.decode(Array(encoded.payload)))
        #expect(encoded.timestamp == 3_000)
        #expect(encoded.duration == 3_000)
        #expect(encoded.marker)
        #expect(decoded.width == 3)
        #expect(decoded.height == 3)
        // Lossy coding may round the blue sample by a quantization step.
        #expect(abs(Int(decoded.picture.y.pixels[0]) - 41) <= 2)
        #expect(abs(Int(decoded.picture.u.pixels[0]) - 240) <= 2)
        #expect(abs(Int(decoded.picture.v.pixels[0]) - 110) <= 2)
    }

    @Test func successiveInterframesPreserveDistinctRowsAndChromaAtPaddedEdges() throws {
        var encoder = VP8Encoder()
        var decoder = VP8Decoder()
        // The final column and row each contain one visible luma sample.
        let width = 33
        let height = 273
        for frame in 0...3 {
            func stripes(width: Int, height: Int, size: Int, base: Int) -> [UInt8] {
                (0..<(width * height)).map { index in
                    let row = index / width / size
                    let column = index % width / size
                    return UInt8(base + 5 * row + 9 * column + frame * (row.isMultiple(of: 2) ? 8 : -7))
                }
            }
            let y = stripes(width: width, height: height, size: 16, base: 50)
            let u = stripes(width: 17, height: 137, size: 8, base: 70)
            let v = stripes(width: 17, height: 137, size: 8, base: 90)
            let bytes = try encoder.encode(
                width: width,
                height: height,
                y: y,
                u: u,
                v: v,
                forceKeyFrame: false
            )
            #expect(bytes[0] & 1 == (frame == 0 ? 0 : 1))
            let picture = try #require(try decoder.decode(bytes)).picture
            for (plane, samples, stride) in [(picture.y, y, width), (picture.u, u, 17), (picture.v, v, 17)] {
                let matches = samples.indices.allSatisfy { index in
                    let actual = plane.pixels[index / stride * plane.width + index % stride]
                    return abs(Int(actual) - Int(samples[index])) <= 2
                }
                #expect(matches)
            }
        }
    }

    @Test func keyframeRequestsAndResolutionChangesRestartTheReferencePicture() throws {
        var encoder = VP8Encoder()
        func encode(_ width: Int, luma: UInt8, force: Bool = false) throws -> [UInt8] {
            let chroma = [UInt8](repeating: 128, count: ((width + 1) / 2) * 9)
            return try encoder.encode(
                width: width,
                height: 18,
                y: [UInt8](repeating: luma, count: width * 18),
                u: chroma,
                v: chroma,
                forceKeyFrame: force
            )
        }
        let key = try encode(17, luma: 48)
        let delta = try encode(17, luma: 144)
        #expect(key[0] & 1 == 0)
        #expect(delta[0] & 1 == 1)
        var receiver = VP8Decoder()
        _ = try receiver.decode(key)
        let changed = try #require(try receiver.decode(delta))
        #expect(abs(Int(changed.picture.y.pixels[16]) - 144) <= 2)

        // A receiver joining after loss has no usable reference.
        _ = try encode(17, luma: 80)
        let recovery = try encode(17, luma: 190, force: true)
        // Even a change within the same padded macroblock grid needs new dimensions.
        let resized = try encode(18, luma: 64)
        for (frame, width, luma) in [(recovery, 17, 190), (resized, 18, 64)] {
            var fresh = VP8Decoder()
            let output = try #require(try fresh.decode(frame))
            #expect(output.width == width)
            #expect(output.height == 18)
            #expect(abs(Int(output.picture.y.pixels[width - 1]) - luma) <= 2)
        }
    }

    private func solidBuffer() throws -> CVPixelBuffer {
        let buffer = try makePixelBuffer(width: 320, height: 160, format: kCVPixelFormatType_32BGRA)
        try withLockedBuffer(buffer) {
            let base = try #require(CVPixelBufferGetBaseAddress(buffer))
            base.initializeMemory(
                as: UInt8.self,
                repeating: 128,
                count: CVPixelBufferGetBytesPerRow(buffer) * 160
            )
        }
        return buffer
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil,
            width,
            height,
            format,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &output
        )
        guard status == kCVReturnSuccess, let output else { throw WebRTCCodecError.native(status: status) }
        return output
    }

    private func withLockedBuffer(_ buffer: CVPixelBuffer, _ body: () throws -> Void) throws {
        let status = CVPixelBufferLockBaseAddress(buffer, [])
        guard status == kCVReturnSuccess else { throw WebRTCCodecError.native(status: status) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        try body()
    }
}
