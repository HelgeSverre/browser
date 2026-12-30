import Foundation
import Testing

@testable import WebRTC

@Suite("RTP and RTCP wire formats")
struct RTPTests {
    @Test func rtpPacketRoundTripsHeaderExtensionsAndPaddingFreePayload() throws {
        let packet = RTPPacket(
            marker: true,
            payloadType: 111,
            sequenceNumber: 0xFFFE,
            timestamp: 0x0102_0304,
            ssrc: 0x1122_3344,
            contributingSources: [0x5566_7788],
            headerExtension: .init(profile: 0xBEDE, data: Data([1, 2, 3, 0])),
            payload: Data([9, 8, 7])
        )
        #expect(try RTPPacket(wireData: packet.wireData()) == packet)
    }

    @Test func h264FragmentationRoundTripsACompleteNALUnit() throws {
        var packetizer = try RTPPacketizer(
            codec: .h264,
            ssrc: 4,
            initialSequenceNumber: 8,
            maximumPacketSize: 24
        )
        let nal = Data([0x65] + Array(repeating: 0xAB, count: 47))
        let packets = try packetizer.packetizeH264(nalUnits: [nal], timestamp: 90_000)
        #expect(packets.count == 5)
        let first = try #require(packets.first)
        let last = try #require(packets.last)
        #expect(first.payload[0] & 0x1F == 28)
        #expect(first.payload[1] & 0x80 != 0)
        #expect(last.payload[1] & 0x40 != 0)
        #expect(packets.last?.marker == true)

        var depacketizer = RTPDepacketizer(codec: .h264)
        let frames = try packets.flatMap { try depacketizer.receive($0) }
        #expect(frames == [RTPFrame(timestamp: 90_000, payload: nal, marker: true)])
    }

    @Test func missingH264FragmentDoesNotProduceCorruptFrame() throws {
        var packetizer = try RTPPacketizer(
            codec: .h264,
            ssrc: 4,
            initialSequenceNumber: 8,
            maximumPacketSize: 20
        )
        let packets = try packetizer.packetizeH264(
            nalUnits: [Data([0x61] + Array(repeating: 1, count: 39))],
            timestamp: 1
        )
        var depacketizer = RTPDepacketizer(codec: .h264)
        _ = try depacketizer.receive(packets[0])
        let frames = try depacketizer.receive(packets[2])
        #expect(frames.isEmpty)
        #expect(depacketizer.needsKeyFrame)

        // A receiver joining mid-stream also needs an IDR before it can
        // display its first non-IDR slice.
        var lateReceiver = RTPDepacketizer(codec: .h264)
        for packet in packets { _ = try lateReceiver.receive(packet) }
        #expect(lateReceiver.needsKeyFrame)
        let refresh = try packetizer.packetizeH264(nalUnits: [Data([0x65, 1])], timestamp: 2)
        for packet in refresh {
            _ = try depacketizer.receive(packet)
            _ = try lateReceiver.receive(packet)
        }
        #expect(!depacketizer.needsKeyFrame)
        #expect(!lateReceiver.needsKeyFrame)
    }

    @Test func h264PacketizerRejectsAnRTPAggregationHeaderAsANALUnit() throws {
        var packetizer = try RTPPacketizer(
            codec: .h264,
            ssrc: 4,
            initialSequenceNumber: 8,
            maximumPacketSize: 1_200
        )

        #expect(throws: RTPError.invalidH264Payload) {
            try packetizer.packetizeH264(nalUnits: [Data([24])], timestamp: 90_000)
        }
    }

    @Test func receiverReportRoundTripsLossAndJitter() throws {
        let report = RTCPReceptionReport(
            ssrc: 9,
            fractionLost: 127,
            cumulativeLost: -2,
            highestSequenceNumber: 0x0001_0002,
            jitter: 4,
            lastSenderReport: 5,
            delaySinceLastSenderReport: 6
        )
        let packet = RTCPPacket.receiverReport(ssrc: 3, reports: [report])
        #expect(try RTCPPacket.decodeCompound(packet.wireData()) == [packet])
    }

    @Test func pictureLossIndicationUsesPayloadSpecificFeedbackFormat() throws {
        let packet = RTCPPacket.pictureLossIndication(senderSSRC: 3, mediaSSRC: 4)
        #expect(try packet.wireData() == Data([0x81, 206, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4]))
        #expect(try RTCPPacket.decodeCompound(packet.wireData()) == [packet])
    }

    @Test func genericNackCompactsAdjacentLostSequences() throws {
        let packet = RTCPPacket.genericNack(senderSSRC: 3, mediaSSRC: 4, sequenceNumbers: [99, 100, 103])
        #expect(try packet.wireData() == Data([0x81, 205, 0, 3, 0, 0, 0, 3, 0, 0, 0, 4, 0, 99, 0, 9]))
        #expect(try RTCPPacket.decodeCompound(packet.wireData()) == [packet])
    }

    @Test func sourceDescriptionAndGoodbyeRoundTripCompoundControlData() throws {
        let source = RTCPPacket.sourceDescription(chunks: [.init(ssrc: 7, canonicalName: "browser@host")])
        let goodbye = RTCPPacket.goodbye(sources: [7], reason: "done")
        let wire = try source.wireData() + goodbye.wireData()
        #expect(try RTCPPacket.decodeCompound(wire) == [source, goodbye])
    }

    @Test func opusDoesNotSplitOneEncodedPacketAcrossRTPPackets() throws {
        var packetizer = try RTPPacketizer(
            codec: .opus,
            ssrc: 1,
            initialSequenceNumber: 1,
            maximumPacketSize: 20
        )
        #expect(throws: RTPError.frameTooLarge) {
            try packetizer.packetize(RTPFrame(timestamp: 0, payload: Data(repeating: 1, count: 9)))
        }
    }

    @Test func packetizerAcceptsTheExactRTPHeaderBudgetForAnEmptyPacket() throws {
        #expect(throws: RTPError.mtuTooSmall) {
            try RTPPacketizer(codec: .pcmu, ssrc: 1, initialSequenceNumber: 1, maximumPacketSize: 11)
        }
        var packetizer = try RTPPacketizer(
            codec: .pcmu,
            ssrc: 1,
            initialSequenceNumber: 1,
            maximumPacketSize: 12
        )

        let packets = try packetizer.packetize(RTPFrame(timestamp: 0, payload: Data()))
        #expect(
            packets == [
                RTPPacket(
                    marker: true,
                    payloadType: 0,
                    sequenceNumber: 1,
                    timestamp: 0,
                    ssrc: 1,
                    payload: Data()
                )
            ]
        )
        #expect(try packets[0].wireData().count == 12)
    }

    @Test func receiveStatisticsTrackSequenceWrapAndLoss() {
        var statistics = RTPReceiveStatistics()
        statistics.receive(
            RTPPacket(payloadType: 0, sequenceNumber: 65_534, timestamp: 1, ssrc: 1, payload: Data([1])),
            arrivalTimestamp: 1
        )
        statistics.receive(
            RTPPacket(payloadType: 0, sequenceNumber: 0, timestamp: 2, ssrc: 1, payload: Data([1])),
            arrivalTimestamp: 2
        )
        #expect(statistics.highestExtendedSequenceNumber == 65_536)
        #expect(statistics.packetsLost == 1)
    }
}
