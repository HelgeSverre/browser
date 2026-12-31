import CoreVideo
import Foundation
import Testing

@testable import WebRTC

@Suite("WebRTC media codecs")
struct CodecTests {
    @Test("G.711 µ-law reference values")
    func muLawReferenceValues() {
        #expect(G711Codec.encodeMuLaw(0) == 0xFF)
        #expect(G711Codec.encodeMuLaw(32_124) == 0x80)
        #expect(G711Codec.encodeMuLaw(-32_124) == 0x00)
        #expect(G711Codec.decodeMuLaw(0xFF) == 0)
        #expect(G711Codec.decodeMuLaw(0x80) == 32_124)
        #expect(G711Codec.decodeMuLaw(0x00) == -32_124)
    }

    @Test("G.711 A-law zero and sign mapping")
    func aLawReferenceValues() {
        #expect(G711Codec.encodeALaw(0) == 0xD5)
        #expect(G711Codec.encodeALaw(-1) == 0x55)
        #expect(G711Codec.decodeALaw(0xD5) == 8)
        #expect(G711Codec.decodeALaw(0x55) == -8)
    }

    @Test("G.711 preserves the frame clock and shape")
    func g711RoundTripShape() throws {
        let samples: [Int16] = [0, 1_000, -1_000, 12_000, -12_000, .max, .min]
        let input = try RTCPCMFrame(samples: samples, sampleRate: 8_000, channelCount: 1)
        let encoded = try G711Codec.encode(input, using: .muLaw, timestamp: 42)
        let decoded = try G711Codec.decode(encoded)
        #expect(encoded.codec == .pcmu)
        #expect(encoded.timestamp == 42)
        #expect(encoded.data.count == input.frameCount)
        #expect(decoded.sampleRate == 8_000)
        #expect(decoded.samples.count == samples.count)
    }

    @Test("AudioToolbox encodes and decodes synthetic Opus audio")
    func opusSyntheticRoundTrip() throws {
        let samples = (0..<960).map { index in
            Int16(((index % 160) - 80) * 300)
        }
        let input = try RTCPCMFrame(samples: samples, sampleRate: 48_000, channelCount: 1)
        let encoder = try RTCOpusEncoder(channelCount: 1)
        let decoder = try RTCOpusDecoder(channelCount: 1)
        let encoded = try encoder.encode(input, timestamp: 9_600)
        let decoded = try decoder.decode(encoded)
        #expect(encoded.codec == .opus)
        #expect(!encoded.data.isEmpty)
        #expect(decoded.sampleRate == 48_000)
        #expect(decoded.channelCount == 1)
        #expect(!decoded.samples.isEmpty)
    }

    @Test("Track adapters preserve encoded audio boundary")
    func trackAdapterAudioBoundary() throws {
        let raw = try RTCPCMFrame(
            samples: [0, 1_000, -1_000, 0],
            sampleRate: 8_000,
            channelCount: 1
        )
        let encoder = try RTCTrackEncoder(audio: .pcmu)
        let decoder = try RTCTrackDecoder(audio: .pcmu)
        var encoded: RTCEncodedTrackFrame?
        try encoder.encode(.audio(raw, timestamp: 80)) { result in encoded = try? result.get() }
        let encodedFrame = try #require(encoded)
        guard case .audio(let audio) = encodedFrame else {
            Issue.record("Expected a PCM audio access unit")
            return
        }
        #expect(audio.timestamp == 80)
        var decoded: RTCTrackRawFrame?
        try decoder.decode(encodedFrame) { result in decoded = try? result.get() }
        guard case .audio(let decodedAudio, let timestamp)? = decoded else {
            Issue.record("Expected decoded PCM audio")
            return
        }
        #expect(timestamp == 80)
        #expect(decodedAudio.sampleRate == 8_000)
        #expect(decodedAudio.samples.count == raw.samples.count)
    }

    @Test("Track adapters normalize capture PCM for negotiated Opus")
    func trackAdapterNormalizesCapturePCMForOpus() throws {
        let input = try RTCPCMFrame(
            samples: (0..<480).map { Int16(($0 % 40) * 700 - 14_000) },
            sampleRate: 48_000,
            channelCount: 1
        )
        let encoder = try RTCTrackEncoder(audio: .opus, channelCount: 2)
        let decoder = try RTCTrackDecoder(audio: .opus, channelCount: 2)
        var packets: [RTCEncodedTrackFrame] = []
        for block in 0..<6 {
            try encoder.encode(.audio(input, timestamp: UInt32(4_800 + block * 480))) {
                if let packet = try? $0.get() { packets.append(packet) }
            }
        }
        try #require(packets.count == 3)
        for (index, encodedFrame) in packets.enumerated() {
            let start = UInt32(4_800 + index * 960)
            guard case .audio(let audio) = encodedFrame else {
                Issue.record("Expected encoded Opus audio")
                return
            }
            #expect(audio.timestamp == start)
            #expect(audio.sampleCount == 960)
            var decoded: RTCTrackRawFrame?
            try decoder.decode(encodedFrame) { decoded = try? $0.get() }
            guard case .audio(let pcm, let timestamp)? = decoded else {
                Issue.record("Expected decoded Opus audio")
                return
            }
            #expect(timestamp == start)
            #expect(pcm.sampleRate == 48_000)
            #expect(pcm.channelCount == 2)
            #expect(pcm.samples.contains { $0 != 0 })
            if index > 0 { #expect(pcm.frameCount == 960) }
        }
    }

    @Test("Track adapters resample capture PCM for G.711 and scale the RTP clock")
    func trackAdapterResamplesCapturePCMForG711() throws {
        let input = try RTCPCMFrame(
            samples: (0..<960).map { Int16(($0 % 80) * 600 - 24_000) },
            sampleRate: 48_000,
            channelCount: 1
        )
        let encoder = try RTCTrackEncoder(audio: .pcmu)
        var encoded: RTCEncodedTrackFrame?
        try encoder.encode(.audio(input, timestamp: 9_600)) { encoded = try? $0.get() }
        let encodedFrame = try #require(encoded)
        guard case .audio(let audio) = encodedFrame else {
            Issue.record("Expected encoded G.711 audio")
            return
        }
        #expect(audio.sampleCount == 160)
        #expect(audio.data.count == 160)
        #expect(audio.timestamp == 1_600)

        let decoder = try RTCTrackDecoder(audio: .pcmu)
        var decoded: RTCTrackRawFrame?
        try decoder.decode(encodedFrame) { decoded = try? $0.get() }
        guard case .audio(let pcm, _)? = decoded else {
            Issue.record("Expected decoded G.711 audio")
            return
        }
        #expect(pcm.sampleRate == 8_000)
        #expect(pcm.frameCount == 160)
    }

    @Test("H.264 assembler emits a marked multi-NAL access unit")
    func h264AssemblerGroupsNALUnits() throws {
        var assembler = try RTCH264AccessUnitAssembler(mid: "video", ssrc: 1)
        let sps = RTPFrame(timestamp: 90_000, payload: Data([0x67, 0x42, 0xE0, 0x1F]), marker: false)
        let pps = RTPFrame(timestamp: 90_000, payload: Data([0x68, 0xCE, 0x06, 0xE2]), marker: false)
        let idr = RTPFrame(timestamp: 90_000, payload: Data([0x65, 0x88, 0x84]), marker: true)
        #expect(try assembler.append(sps).isEmpty)
        #expect(try assembler.append(pps).isEmpty)
        let events = try assembler.append(idr)
        let accessUnit = try #require(
            events.compactMap { event -> RTCH264AccessUnit? in
                guard case .accessUnit(let value) = event else { return nil }
                return value
            }.first
        )
        #expect(accessUnit.isKeyFrame)
        #expect(accessUnit.nalUnits == [sps.payload, pps.payload, idr.payload])
        #expect(accessUnit.parameterSets == [sps.payload, pps.payload])
        #expect(assembler.isDecoderReady)
    }

    @Test("H.264 assembler reports a timestamp boundary loss")
    func h264AssemblerReportsTimestampBoundary() throws {
        var assembler = try RTCH264AccessUnitAssembler(mid: "video", ssrc: 1)
        _ = try assembler.append(RTPFrame(timestamp: 1, payload: Data([0x41, 0xAA]), marker: false))
        let events = try assembler.append(RTPFrame(timestamp: 2, payload: Data([0x41, 0xBB]), marker: true))
        #expect(events.first == .discarded(timestamp: 1))
        #expect(events.count == 2)
    }

    @Test("H.264 assembler exposes explicit partial-unit loss")
    func h264AssemblerDropsPartialUnit() throws {
        var assembler = try RTCH264AccessUnitAssembler(mid: "video", ssrc: 1)
        _ = try assembler.append(RTPFrame(timestamp: 1, payload: Data([0x41, 0xAA]), marker: false))
        #expect(assembler.discardPartialAccessUnit() == .discarded(timestamp: 1))
        #expect(assembler.discardPartialAccessUnit() == nil)
    }

    private func syntheticKeyFrame(width: Int) async throws -> RTCH264AccessUnit {
        let configuration = try RTCH264EncoderConfiguration(
            width: width,
            height: 64,
            averageBitRate: 128_000,
            frameRate: 30
        )
        let encoder = try RTCH264Encoder(configuration: configuration)
        let width = try #require(configuration.width)
        let height = try #require(configuration.height)
        let pixelBuffer = try makePixelBuffer(width: width, height: height)
        let timestamp = try RTCMediaTime(value: 0, timescale: 90_000)
        let accessUnit: RTCH264AccessUnit = try await withCheckedThrowingContinuation { continuation in
            do {
                try encoder.encode(pixelBuffer: pixelBuffer, timestamp: timestamp, forceKeyFrame: true) {
                    result in
                    continuation.resume(with: result)
                }
                try encoder.finish()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        return accessUnit
    }

    @Test func trackDecoderFollowsInBandResolutionChanges() async throws {
        let first = try await syntheticKeyFrame(width: 64)
        let resized = try await syntheticKeyFrame(width: 128)
        let decoder = try RTCTrackDecoder(h264ParameterSets: first.parameterSets)
        defer { decoder.close() }
        for (unit, expected) in [(first, 64), (resized, 128), (first, 64)] {
            let width: Int = try await withCheckedThrowingContinuation { continuation in
                do {
                    try decoder.decode(.h264(unit)) { result in
                        switch result {
                        case .success(.video(let frame)):
                            continuation.resume(returning: CVPixelBufferGetWidth(frame.pixelBuffer))
                        case .success(.audio):
                            continuation.resume(returning: 0)
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                    try decoder.finish()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            #expect(width == expected)
        }
    }

    @Test("VideoToolbox encodes and decodes a synthetic H.264 frame")
    func h264SyntheticRoundTrip() async throws {
        let accessUnit = try await syntheticKeyFrame(width: 64)
        #expect(accessUnit.isKeyFrame)
        #expect(!accessUnit.nalUnits.isEmpty)
        #expect(accessUnit.parameterSets.count >= 2)

        let decoder = try RTCH264Decoder(parameterSets: accessUnit.parameterSets)
        let decoded: PixelBufferBox = try await withCheckedThrowingContinuation { continuation in
            do {
                try decoder.decode(accessUnit) { result in
                    switch result {
                    case .success(let buffer):
                        continuation.resume(returning: PixelBufferBox(buffer))
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                try decoder.finish()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(CVPixelBufferGetWidth(decoded.buffer) == 64)
        #expect(CVPixelBufferGetHeight(decoded.buffer) == 64)
    }

    private func makePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { throw WebRTCCodecError.native(status: status) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw WebRTCCodecError.malformedAccessUnit
        }
        base.initializeMemory(as: UInt8.self, repeating: 0, count: CVPixelBufferGetDataSize(buffer))
        return buffer
    }
}

/// VideoToolbox owns the pixel buffer's reference count. The test only moves
/// that retained value through a continuation before reading immutable size
/// metadata, so this wrapper does not expose mutable cross-task access.
private final class PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
