import Foundation
import Testing

@testable import WebRTC

@Suite("VP8 RTP depacketization")
struct VP8DepacketizerTests {
    @Test func reassemblesPayloadsWithExtendedDescriptorsAndNoncontiguousPartitions() throws {
        var depacketizer = VP8Depacketizer()
        let packets = [
            packet(
                sequence: 10,
                timestamp: 90_000,
                payload: Data([0x90, 0xF0, 0x81, 0x23, 0x04, 0x05, 0x00, 0xAA])
            ),
            packet(
                marker: true,
                sequence: 11,
                timestamp: 90_000,
                payload: Data([0x12, 0xBB])
            ),
        ]

        #expect(try depacketizer.receive(packets[0]).isEmpty)
        #expect(
            try depacketizer.receive(packets[1])
                == [RTPFrame(timestamp: 90_000, payload: Data([0x00, 0xAA, 0xBB]), marker: true)]
        )
        #expect(!depacketizer.needsKeyFrame)
    }

    @Test func dropsALostFrameAndWaitsForANewKeyFrame() throws {
        var depacketizer = VP8Depacketizer()
        let firstKeyframePacket = packet(sequence: 1, timestamp: 1, payload: Data([0x10, 0x00, 0xA0]))
        let afterLoss = packet(marker: true, sequence: 3, timestamp: 1, payload: Data([0x00, 0xB0]))
        let deltaFrame = packet(marker: true, sequence: 4, timestamp: 2, payload: Data([0x10, 0x01, 0xC0]))
        let recovery = packet(marker: true, sequence: 5, timestamp: 3, payload: Data([0x10, 0x00, 0xD0]))

        #expect(try depacketizer.receive(firstKeyframePacket).isEmpty)
        #expect(try depacketizer.receive(afterLoss).isEmpty)
        #expect(depacketizer.needsKeyFrame)
        #expect(try depacketizer.receive(deltaFrame).isEmpty)
        #expect(
            try depacketizer.receive(recovery)
                == [RTPFrame(timestamp: 3, payload: Data([0x00, 0xD0]), marker: true)]
        )
        #expect(!depacketizer.needsKeyFrame)
    }

    @Test func rtpDepacketizerExposesVP8RecoveryState() throws {
        let codec = RTPCodec(mimeType: "video/VP8", clockRate: 90_000, payloadType: 96)
        var depacketizer = RTPDepacketizer(codec: codec)
        let incomplete = packet(sequence: 1, timestamp: 1, payload: Data([0x10, 0x00]))
        let loss = packet(marker: true, sequence: 3, timestamp: 1, payload: Data([0x00, 0xAA]))

        #expect(try depacketizer.receive(incomplete).isEmpty)
        #expect(try depacketizer.receive(loss).isEmpty)
        #expect(depacketizer.needsKeyFrame)
    }

    @Test func lateDuplicateAndPaddingDoNotInterruptAnInFlightPictureAcrossSequenceWrap() throws {
        var receiver = VP8Depacketizer()
        let key = packet(marker: true, sequence: 65_534, timestamp: 1, payload: Data([0x10, 0]))
        #expect(try receiver.receive(key).count == 1)
        let start = packet(sequence: 65_535, timestamp: 2, payload: Data([0x10, 1, 2]))
        #expect(try receiver.receive(start).isEmpty)
        #expect(try receiver.receive(key).isEmpty)
        #expect(try receiver.receive(packet(sequence: 0, timestamp: 2, payload: Data())).isEmpty)
        let end = packet(marker: true, sequence: 1, timestamp: 2, payload: Data([0, 3]))
        #expect(try receiver.receive(end).first?.payload == Data([1, 2, 3]))
        #expect(!receiver.needsKeyFrame)
    }

    @Test func sequenceGapAfterCompletedFrameRequiresAKeyFrame() throws {
        var depacketizer = VP8Depacketizer()
        let completedKeyFrame = packet(
            marker: true,
            sequence: 1,
            timestamp: 1,
            payload: Data([0x10, 0x00, 0xA0])
        )
        let deltaFrameAfterGap = packet(
            marker: true,
            sequence: 3,
            timestamp: 2,
            payload: Data([0x10, 0x01, 0xB0])
        )

        #expect(try depacketizer.receive(completedKeyFrame).count == 1)
        #expect(!depacketizer.needsKeyFrame)
        #expect(try depacketizer.receive(deltaFrameAfterGap).isEmpty)
        #expect(depacketizer.needsKeyFrame)
    }

    @Test func malformedPayloadUpdatesRTPDepacketizerRecoveryState() throws {
        let codec = RTPCodec(mimeType: "video/VP8", clockRate: 90_000, payloadType: 96)
        var depacketizer = RTPDepacketizer(codec: codec)
        let completedKeyFrame = packet(
            marker: true,
            sequence: 1,
            timestamp: 1,
            payload: Data([0x10, 0x00, 0xA0])
        )
        let malformed = packet(sequence: 2, timestamp: 2, payload: Data([0x90, 0x80]))

        #expect(try depacketizer.receive(completedKeyFrame).count == 1)
        #expect(!depacketizer.needsKeyFrame)
        #expect(throws: RTPError.invalidVP8Payload) {
            try depacketizer.receive(malformed)
        }
        #expect(depacketizer.needsKeyFrame)
    }

    @Test func rejectsTruncatedExtendedPayloadDescriptors() {
        #expect(throws: RTPError.invalidVP8Payload) {
            _ = try VP8PayloadDescriptor(payload: Data([0x90, 0x80]))
        }
    }

    @Test func ignoresReservedPayloadDescriptorBitWhenReadingPartitionID() throws {
        let descriptor = try VP8PayloadDescriptor(payload: Data([0x18, 0x00]))

        #expect(descriptor.startsPartition)
        #expect(descriptor.partitionID == 0)
    }

    @Test func packetizesOneVP8PartitionWithinTheRTPBudgetAndRoundTripsAcrossSequenceWrap() throws {
        var packetizer = try RTPPacketizer(
            codec: .vp8,
            ssrc: 1,
            initialSequenceNumber: 65_534,
            maximumPacketSize: 16
        )
        let frame = RTPFrame(timestamp: 90_000, payload: Data([0, 1, 2, 3, 4, 5, 6, 7, 8]))
        let packets = try packetizer.packetize(frame)

        #expect(packets.map(\.sequenceNumber) == [65_534, 65_535, 0])
        #expect(packets.map(\.marker) == [false, false, true])
        #expect(packets.map(\.payload) == [Data([0x10, 0, 1, 2]), Data([0, 3, 4, 5]), Data([0, 6, 7, 8])])
        #expect(packets.allSatisfy { (try? $0.wireData().count) == 16 })

        var depacketizer = RTPDepacketizer(codec: .vp8)
        #expect(try packets.flatMap { try depacketizer.receive($0) } == [frame])
        #expect(!depacketizer.needsKeyFrame)

        let nonFinalFrame = try packetizer.packetize(
            RTPFrame(timestamp: 180_000, payload: Data([0, 1]), marker: false)
        )
        #expect(nonFinalFrame.allSatisfy { !$0.marker })
    }

    @Test func packetizingVP8RequiresRoomForTheDescriptorAndEncodedByte() throws {
        var packetizer = try RTPPacketizer(
            codec: .vp8,
            ssrc: 1,
            initialSequenceNumber: 1,
            maximumPacketSize: 13
        )

        #expect(throws: RTPError.mtuTooSmall) {
            try packetizer.packetize(RTPFrame(timestamp: 0, payload: Data([0])))
        }
        var minimum = try RTPPacketizer(
            codec: .vp8,
            ssrc: 1,
            initialSequenceNumber: 1,
            maximumPacketSize: 14
        )
        #expect(
            try minimum.packetize(RTPFrame(timestamp: 0, payload: Data([0]))).first?.payload
                == Data([0x10, 0])
        )
        #expect(throws: RTPError.invalidVP8Payload) {
            try minimum.packetize(RTPFrame(timestamp: 0, payload: Data()))
        }
    }

    @Test func receivePayloadSwitchAndLossFeedbackAreIndependentOfTheSender() throws {
        let inbound = RTPCodec(
            mimeType: "video/VP8",
            clockRate: 90_000,
            payloadType: 96,
            supportsPictureLossIndication: true
        )
        let outbound = RTPCodec(mimeType: "video/H264", clockRate: 90_000, payloadType: 102)
        var stream = try RTPMediaStream(
            section: .init(
                mid: "v",
                mediaType: .video,
                codecs: [inbound, outbound],
                localSSRC: 8,
                remoteSSRC: 7
            ),
            codec: outbound,
            initialSequenceNumber: 1,
            maximumPacketSize: 1200
        )
        stream.start()
        let delta = packet(marker: true, sequence: 1, timestamp: 100, payload: Data([0x10, 1]))
        #expect(try stream.receiveAuthenticatedPacket(delta, arrivalTimestamp: 100).isEmpty)
        #expect(
            stream.pictureLossIndication(at: 100)
                == .pictureLossIndication(senderSSRC: 8, mediaSSRC: 7)
        )
        #expect(stream.pictureLossIndication(at: 100) == nil)
        let key = packet(marker: true, sequence: 2, timestamp: 200, payload: Data([0x10, 0, 0]))
        let frames = try stream.receiveAuthenticatedPacket(key, arrivalTimestamp: 200)
        #expect(frames.first?.receivedCodec == inbound)
        #expect(stream.pictureLossIndication(at: 200) == nil)
        let lost = packet(marker: true, sequence: 4, timestamp: 400, payload: Data([0x10, 1]))
        #expect(try stream.receiveAuthenticatedPacket(lost, arrivalTimestamp: 400).isEmpty)
        #expect(stream.pictureLossIndication(at: 400) != nil)
        let packets = try stream.outgoingPackets(forH264NALUnits: [Data([0x65, 1])], timestamp: 42)
        #expect(packets.first?.payloadType == 102)
        #expect(
            try stream.receiveAuthenticatedPacket(packets[0], arrivalTimestamp: 500).first?.receivedCodec
                == outbound
        )
    }

    @Test func retriesOutstandingLossFeedbackWithoutInterruptingHealthyStartup() throws {
        let inbound = RTPCodec(
            mimeType: "video/VP8",
            clockRate: 90_000,
            payloadType: 96,
            supportsPictureLossIndication: true
        )
        var stream = try RTPMediaStream(
            section: .init(
                mid: "v",
                mediaType: .video,
                codecs: [inbound],
                localSSRC: 8,
                remoteSSRC: 7
            ),
            codec: inbound,
            initialSequenceNumber: 1,
            maximumPacketSize: 1200
        )
        stream.start()

        // A valid first keyframe can span RTP packets; it must not prompt a
        // PLI while its remaining fragments are still arriving.
        let keyStart = packet(sequence: 1, timestamp: 100, payload: Data([0x10, 0, 0xA0]))
        let keyEnd = packet(marker: true, sequence: 2, timestamp: 100, payload: Data([0, 0xB0]))
        #expect(try stream.receiveAuthenticatedPacket(keyStart, arrivalTimestamp: 100).isEmpty)
        #expect(stream.pictureLossIndication(at: 100) == nil)
        #expect(try stream.receiveAuthenticatedPacket(keyEnd, arrivalTimestamp: 101).count == 1)
        #expect(stream.pictureLossIndication(at: 101) == nil)

        let delta = packet(marker: true, sequence: 4, timestamp: 200, payload: Data([0x10, 1, 0xC0]))
        #expect(try stream.receiveAuthenticatedPacket(delta, arrivalTimestamp: 200).isEmpty)
        #expect(
            stream.pictureLossIndication(at: 200)
                == .pictureLossIndication(senderSSRC: 8, mediaSSRC: 7)
        )
        #expect(stream.pictureLossIndication(at: 1_199) == nil)
        #expect(
            stream.pictureLossIndication(at: 1_200)
                == .pictureLossIndication(senderSSRC: 8, mediaSSRC: 7)
        )

        stream.stop()
        #expect(stream.pictureLossIndication(at: 2_200) == nil)
    }

    private func packet(
        marker: Bool = false,
        sequence: UInt16,
        timestamp: UInt32,
        payload: Data
    ) -> RTPPacket {
        RTPPacket(
            marker: marker,
            payloadType: 96,
            sequenceNumber: sequence,
            timestamp: timestamp,
            ssrc: 7,
            payload: payload
        )
    }
}
