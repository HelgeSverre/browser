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

    @Test(arguments: [true, false])
    func interruptedH264UnitRequestsNegotiatedRefreshUntilCompleteIDR(feedback: Bool) throws {
        let codec = RTPCodec(
            mimeType: "video/H264",
            clockRate: 90_000,
            payloadType: 96,
            supportsPictureLossIndication: feedback
        )
        let slice = Data([0x61, 3, 4])
        // The next slice can arrive alone, aggregated or fragmented.
        for next in [
            [slice], [Data([0x78, 0, 3]) + slice], [Data([0x7C, 0x81, 3]), Data([0x7C, 0x41, 4])],
        ] {
            var stream = try RTPMediaStream(
                section: .init(mid: "v", mediaType: .video, codecs: [codec], localSSRC: 8, remoteSSRC: 7),
                codec: codec,
                initialSequenceNumber: 1,
                maximumPacketSize: 1200
            )
            stream.start()
            func receive(_ sequence: UInt16, _ timestamp: UInt32, _ payload: Data, end: Bool = true) throws
                -> [Data]
            {
                let packet = RTPPacket(
                    marker: end,
                    payloadType: codec.payloadType,
                    sequenceNumber: sequence,
                    timestamp: timestamp,
                    ssrc: 7,
                    payload: payload
                )
                return try stream.receiveAuthenticatedPacket(packet, arrivalTimestamp: timestamp).map(
                    \.payload
                )
            }
            let idr = Data([0x65, 1])
            #expect(try receive(1, 100, idr) == [idr])
            #expect(try receive(2, 200, Data([0x7C, 0x81, 2]), end: false).isEmpty)
            #expect(stream.pictureLossIndication(at: 200) == nil)
            // Sequence 3, the last fragment, is lost.
            var received: [Data] = []
            for (index, payload) in next.enumerated() {
                received += try receive(4 + UInt16(index), 300, payload, end: index == next.count - 1)
            }
            #expect(received == [slice])
            let expected: RTCPPacket? = feedback ? .pictureLossIndication(senderSSRC: 8, mediaSSRC: 7) : nil
            #expect(stream.pictureLossIndication(at: 300) == expected)
            let start = 4 + UInt16(next.count)
            #expect(try receive(start, 400, Data([0x7C, 0x85, 5]), end: false).isEmpty)
            #expect(stream.pictureLossIndication(at: 1300) == expected)
            #expect(try receive(start + 1, 400, Data([0x7C, 0x45, 6])) == [Data([0x65, 5, 6])])
            #expect(stream.pictureLossIndication(at: 2300) == nil)
        }
    }

    @Test func videoTrafficCountsOnlyDeliveredPicturesAndReceivedPayload() throws {
        let outbound = RTPVideoTraffic()
        let inbound = RTPVideoTraffic()
        let unrelated = RTPVideoTraffic()
        var packetizer = try RTPPacketizer(
            codec: .h264,
            ssrc: 7,
            initialSequenceNumber: 4,
            maximumPacketSize: 20
        )
        let parameter = RTPFrame(timestamp: 10, payload: Data([0x67, 1]), marker: false)
        let picture = RTPFrame(timestamp: 10, payload: Data([0x65] + Array(repeating: 3, count: 15)))
        let packets = try packetizer.packetize(picture)
        try #require(packets.count == 3)
        #expect(inbound.bytesReceived == nil)
        outbound.sent(parameter, codec: .h264, complete: true)
        #expect(outbound.framesSent == 0)
        for packet in packets.dropLast() { inbound.received(packet) }
        // Two 6-byte fragments with a 2-byte FU-A prefix each. RTP headers are excluded.
        #expect(inbound.bytesReceived == 16)
        outbound.sent(picture, codec: .h264, complete: false)
        #expect(outbound.framesSent == 0)

        // A late failure in an earlier NAL invalidates the whole picture.
        outbound.sent(parameter, codec: .h264, complete: false)
        outbound.sent(picture, codec: .h264, complete: true)
        #expect(outbound.framesSent == 0)
        outbound.sent(parameter, codec: .h264, complete: true)
        outbound.sent(picture, codec: .h264, complete: true)
        #expect(outbound.framesSent == 1)
        inbound.received(try #require(packets.last))
        #expect(inbound.bytesReceived == 21)

        unrelated.sent(RTPFrame(timestamp: 10, payload: Data([0, 1])), codec: .vp8, complete: true)
        #expect(unrelated.framesSent == 1)
        #expect(unrelated.bytesReceived == nil)
        #expect(inbound.framesSent == 0)
        #expect(outbound.bytesReceived == nil)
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
