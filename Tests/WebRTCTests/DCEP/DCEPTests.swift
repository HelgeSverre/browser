import Foundation
import Testing

@testable import WebRTC

@Suite("Data Channel Establishment Protocol")
struct DCEPTests {
    @Test func openWireFormatRoundTripsUTF8ReliabilityAndOrdering() throws {
        let configuration = RTCDataChannelConfiguration(
            label: "hi",
            protocolName: "p",
            ordered: false,
            reliability: .lifetime(milliseconds: 500),
            priority: 17
        )

        let wire = try DCEPCodec.encode(.open(configuration))
        #expect(wire == Data([0x03, 0x82, 0, 17, 0, 0, 1, 244, 0, 2, 0, 1, 104, 105, 112]))
        #expect(try DCEPCodec.decode(wire) == .open(configuration))
        #expect(try DCEPCodec.decode(Data([0x02])) == .acknowledgment)
    }

    @Test func invalidOpenAndACKPayloadsAreRejected() {
        #expect(throws: DCEPError.truncated) {
            try DCEPCodec.decode(Data([0x03]))
        }
        #expect(throws: DCEPError.invalidDCEPPayload) {
            try DCEPCodec.decode(Data([0x02, 0x00]))
        }
        #expect(throws: DCEPError.invalidChannelType(0x7F)) {
            try DCEPCodec.decode(Data([0x03, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        }
    }

    @Test func peersOpenAChannelAndDeliverTextAndEmptyBinary() throws {
        var client = DCEPChannelManager(role: .client)
        var server = DCEPChannelManager(role: .server)
        let configuration = RTCDataChannelConfiguration(label: "events", ordered: false)

        #expect(try client.createChannel(configuration: configuration).isEmpty)
        #expect(try server.associationEstablished().isEmpty)
        let create = try client.associationEstablished()
        guard case .send(let streamID, let ppid, let open, let ordered, let reliability) = create[0] else {
            Issue.record("Expected DATA_CHANNEL_OPEN")
            return
        }
        #expect(streamID == 0)
        #expect(ppid == RTCDataChannelPPID.dcep.rawValue)
        #expect(ordered)
        #expect(reliability == .reliable)

        let accept = server.receive(streamID: streamID, ppid: ppid, payload: open)
        guard case .send(_, let ackPPID, let ack, let ackOrdered, let ackReliability) = accept[0] else {
            Issue.record("Expected DATA_CHANNEL_ACK")
            return
        }
        #expect(ackPPID == RTCDataChannelPPID.dcep.rawValue)
        #expect(ack == Data([0x02]))
        #expect(ackOrdered)
        #expect(ackReliability == .reliable)
        #expect(
            accept[1]
                == .opened(
                    RTCDataChannel(
                        streamID: 0,
                        configuration: configuration,
                        state: .open,
                        initiatedLocally: false
                    )
                )
        )

        let acknowledged = client.receive(streamID: streamID, ppid: ackPPID, payload: ack)
        #expect(
            acknowledged == [
                .opened(
                    RTCDataChannel(
                        streamID: 0,
                        configuration: configuration,
                        state: .open,
                        initiatedLocally: true
                    )
                )
            ]
        )

        let stringSend = client.send(streamID: streamID, value: .string("hello"))
        guard case .send(_, let stringPPID, let stringPayload, let stringOrdered, _) = stringSend[0] else {
            Issue.record("Expected string user message")
            return
        }
        #expect(stringPPID == RTCDataChannelPPID.string.rawValue)
        #expect(!stringOrdered)
        #expect(
            server.receive(streamID: streamID, ppid: stringPPID, payload: stringPayload) == [
                .received(streamID: 0, value: .string("hello"))
            ]
        )

        let emptySend = server.send(streamID: streamID, value: .binary(Data()))
        guard case .send(_, let emptyPPID, let emptyPayload, _, _) = emptySend[0] else {
            Issue.record("Expected empty binary user message")
            return
        }
        #expect(emptyPPID == RTCDataChannelPPID.emptyBinary.rawValue)
        #expect(emptyPayload == Data([0]))
        #expect(
            client.receive(streamID: streamID, ppid: emptyPPID, payload: emptyPayload) == [
                .received(streamID: 0, value: .binary(Data()))
            ]
        )
    }

    @Test func parityAndClosingAreEnforcedAtProtocolBoundary() throws {
        var client = DCEPChannelManager(role: .client)
        #expect(throws: DCEPError.streamIDHasWrongParity) {
            try client.createChannel(configuration: .init(), streamID: 1)
        }

        var server = DCEPChannelManager(role: .server)
        let invalidOpen = try DCEPCodec.encode(.open(.init(label: "invalid")))
        #expect(
            server.receive(streamID: 1, ppid: RTCDataChannelPPID.dcep.rawValue, payload: invalidOpen)
                == [.failed(streamID: 1, error: .streamIDHasWrongParity), .reset(streamID: 1)]
        )

        let negotiated = RTCDataChannelConfiguration(label: "known", negotiated: true)
        #expect(try client.createChannel(configuration: negotiated, streamID: 1).isEmpty)
        #expect(
            try client.associationEstablished()
                == [
                    .opened(
                        RTCDataChannel(
                            streamID: 1,
                            configuration: negotiated,
                            state: .open,
                            initiatedLocally: true
                        )
                    )
                ]
        )
        #expect(client.close(streamID: 1) == [.reset(streamID: 1)])
        #expect(client.streamDidReset(1) == [.closed(streamID: 1)])
    }

    @Test func dataBeforeAcknowledgmentIsOrderedAndUnsupportedPPIDsCloseTheChannel() throws {
        var client = DCEPChannelManager(role: .client)
        let unordered = RTCDataChannelConfiguration(label: "fast", ordered: false)
        #expect(try client.createChannel(configuration: unordered).isEmpty)
        _ = try client.associationEstablished()

        let beforeACK = client.send(streamID: 0, value: .string("first"))
        guard case .send(_, let ppid, let payload, let ordered, _) = beforeACK[0] else {
            Issue.record("Expected user message")
            return
        }
        #expect(ppid == RTCDataChannelPPID.string.rawValue)
        #expect(payload == Data("first".utf8))
        #expect(ordered)

        #expect(
            client.receive(streamID: 0, ppid: 9_999, payload: Data())
                == [.failed(streamID: 0, error: .invalidPPID(9_999)), .reset(streamID: 0)]
        )
    }

    @Test func receivingAPeerResetRequestsTheMatchingLocalReset() throws {
        var client = DCEPChannelManager(role: .client)
        let configuration = RTCDataChannelConfiguration(label: "control", negotiated: true)
        #expect(try client.createChannel(configuration: configuration, streamID: 1).isEmpty)
        _ = try client.associationEstablished()

        #expect(client.peerDidReset(1) == [.reset(streamID: 1)])
        #expect(client.channel(streamID: 1)?.state == .closing)
        #expect(client.streamDidReset(1) == [.closed(streamID: 1)])
    }

    @Test func closingTheAssociationClosesEveryOpenAndConnectingChannel() throws {
        var client = DCEPChannelManager(role: .client)
        let negotiated = RTCDataChannelConfiguration(label: "negotiated", negotiated: true)
        let inBand = RTCDataChannelConfiguration(label: "in-band")

        #expect(try client.createChannel(configuration: negotiated, streamID: 2).isEmpty)
        #expect(try client.createChannel(configuration: inBand, streamID: 0).isEmpty)
        _ = try client.associationEstablished()

        #expect(client.associationDidClose() == [.closed(streamID: 0), .closed(streamID: 2)])
        #expect(client.channel(streamID: 0) == nil)
        #expect(client.channel(streamID: 2) == nil)
        #expect(client.associationDidClose().isEmpty)
    }
}
