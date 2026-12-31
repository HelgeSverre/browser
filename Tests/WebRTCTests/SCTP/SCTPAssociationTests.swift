import Foundation
import Testing

@testable import WebRTC

@Suite("SCTP association")
struct SCTPAssociationTests {
    @Test("encodes and decodes a known DATA packet shape")
    func codecPreservesDataChunkFields() throws {
        let packet = SCTPPacket(
            sourcePort: 5_000,
            destinationPort: 5_001,
            verificationTag: 0x1122_3344,
            chunks: [
                .data(
                    SCTPData(
                        tsn: 0x0102_0304,
                        streamID: 7,
                        sequenceNumber: 9,
                        ppid: 51,
                        payload: Data("hello".utf8),
                        beginning: true,
                        ending: true,
                        unordered: false
                    )
                )
            ]
        )

        let encoded = try SCTPCodec.encode(packet)
        // Common header, DATA type, B/E flags, and encoded chunk length are
        // fixed by RFC 9260 regardless of the computed CRC-32C field.
        #expect(
            Array(encoded.prefix(16)) == [
                0x13, 0x88, 0x13, 0x89, 0x11, 0x22, 0x33, 0x44, encoded[8], encoded[9], encoded[10],
                encoded[11], 0, 3, 0, 21,
            ]
        )
        #expect(try SCTPCodec.decode(encoded) == packet)
    }

    @Test("uses SCTP CRC-32C byte order in the common header")
    func codecAcceptsLittleEndianChecksumField() throws {
        // RFC 9260 places the reflected CRC-32C remainder least-significant
        // byte first, even though the other common-header fields use network
        // byte order. This is a minimal INIT packet with no parameters.
        let wire = Data([
            0x13, 0x88, 0x13, 0x88, 0x00, 0x00, 0x00, 0x00,
            0xF9, 0x9A, 0x7B, 0x0D,
            0x01, 0x00, 0x00, 0x14,
            0x01, 0x02, 0x03, 0x04,
            0x00, 0x01, 0x00, 0x00,
            0xFF, 0xFF, 0xFF, 0xFF,
            0x05, 0x06, 0x07, 0x08,
        ])
        let packet = SCTPPacket(
            sourcePort: 5_000,
            destinationPort: 5_000,
            verificationTag: 0,
            chunks: [
                .initChunk(
                    SCTPInit(
                        initiateTag: 0x0102_0304,
                        advertisedReceiverWindow: 0x0001_0000,
                        initialTSN: 0x0506_0708
                    )
                )
            ]
        )

        #expect(try SCTPCodec.decode(wire) == packet)
        #expect(try SCTPCodec.encode(packet) == wire)

        var networkOrderChecksum = wire
        networkOrderChecksum.replaceSubrange(8..<12, with: [0x0D, 0x7B, 0x9A, 0xF9])
        #expect(throws: SCTPFailure.malformedPacket) {
            _ = try SCTPCodec.decode(networkOrderChecksum)
        }
    }

    @Test("performs a cookie handshake and transfers a reliable message")
    func handshakeAndReliableTransfer() async throws {
        let (initiator, responder) = makePeers()
        try await establish(initiator, responder)

        let sent = try await initiator.send(
            streamID: 0,
            ppid: 51,
            payload: Data("neutral message".utf8),
            at: 10
        )
        let delivery = await responder.receive(try datagram(from: sent), at: 11)
        #expect(
            delivery.contains {
                $0
                    == .event(
                        .message(
                            streamID: 0,
                            ppid: 51,
                            payload: Data("neutral message".utf8),
                            unordered: false
                        )
                    )
            }
        )

        let acknowledgement = try datagram(from: delivery)
        _ = await initiator.receive(acknowledgement, at: 12)
        let afterAcknowledgement = await initiator.advance(to: 3_012)
        #expect(afterAcknowledgement.isEmpty)
    }

    @Test("completes the handshake when a late answer crosses a repeated INIT")
    func repeatedInitDoesNotDisturbTheHandshake() async throws {
        let (initiator, responder) = makePeers()
        let first = try datagram(from: await initiator.start(at: 0))
        let repeated = try datagram(from: await initiator.advance(to: 3_000))
        let firstAnswer = try datagram(from: await responder.receive(first, at: 3_001))
        let repeatedAnswer = try datagram(from: await responder.receive(repeated, at: 3_002))

        let cookieEcho = try datagram(from: await initiator.receive(firstAnswer, at: 3_003))
        // RFC 9260 section 5.2.3 discards an INIT ACK outside COOKIE-WAIT.
        #expect(await initiator.receive(repeatedAnswer, at: 3_004).isEmpty)

        let accepted = await responder.receive(cookieEcho, at: 3_005)
        #expect(accepted.contains(.event(.established)))
        let final = await initiator.receive(try datagram(from: accepted), at: 3_006)
        #expect(final == [.event(.established)])
        #expect(await initiator.receive(repeatedAnswer, at: 3_007).isEmpty)
    }

    @Test("Both handshake legs advertise RE-CONFIG for stream reset")
    func streamResetNegotiation() async throws {
        let (initiator, responder) = makePeers()
        let initial = try datagram(from: await initiator.start(at: 0))
        let reply = try datagram(from: await responder.receive(initial, at: 1))
        // Supported Extensions parameter with a single RE-CONFIG chunk type.
        for packet in [initial, reply] {
            #expect(packet.dropFirst(32).range(of: Data([0x80, 0x08, 0, 5, 130])) != nil)
        }
    }

    @Test("negotiates data-channel capacity from both INIT stream counts")
    func handshakeNegotiatesMaximumChannels() async throws {
        let initiator = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_000,
                destinationPort: 5_001,
                initiateTag: 10,
                initialTSN: 100,
                outboundStreams: 4,
                inboundStreams: 7
            )
        )
        let responder = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_001,
                destinationPort: 5_000,
                initiateTag: 20,
                initialTSN: 200,
                outboundStreams: 5,
                inboundStreams: 9
            )
        )

        try await establish(initiator, responder)

        #expect(await initiator.negotiatedMaximumChannels == 4)
        #expect(await responder.negotiatedMaximumChannels == 4)
    }

    @Test("reassembles a fragmented unordered message")
    func fragmentedMessageIsDeliveredOnce() async throws {
        let first = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_010,
                destinationPort: 5_011,
                initiateTag: 10,
                initialTSN: 100,
                maximumDatagramPayload: 40
            )
        )
        let second = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_011,
                destinationPort: 5_010,
                initiateTag: 20,
                initialTSN: 200,
                maximumDatagramPayload: 40
            )
        )
        try await establish(first, second)
        let payload = Data(repeating: 0xAB, count: 40)
        let output = try await first.send(streamID: 2, ppid: 53, payload: payload, ordered: false, at: 0)
        var events: [SCTPEvent] = []
        for case .datagram(let packet) in output {
            let received = await second.receive(packet, at: 1)
            events += received.compactMap {
                if case .event(let event) = $0 { return event }
                return nil
            }
        }
        #expect(events == [.message(streamID: 2, ppid: 53, payload: payload, unordered: true)])
    }

    @Test("releases payload as each fragment is first sent, before acknowledgement")
    func payloadReleasedMatchesSentBytes() async throws {
        let first = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_040,
                destinationPort: 5_041,
                initiateTag: 401,
                initialTSN: 100,
                maximumDatagramPayload: 1_136
            )
        )
        let second = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_041,
                destinationPort: 5_040,
                initiateTag: 402,
                initialTSN: 200,
                maximumDatagramPayload: 1_136
            )
        )
        try await establish(first, second)

        let payload = Data((0..<16_384).map { UInt8($0 & 0xFF) })
        var pending = try await first.send(streamID: 0, ppid: 53, payload: payload, at: 0)
        var delivered: [SCTPEvent] = []
        var releasedBytes = 0
        var time: SCTPInstant = 1
        while !pending.isEmpty {
            let datagrams = pending.compactMap { output -> Data? in
                if case .datagram(let data) = output { return data }
                return nil
            }
            let previouslyReleased = releasedBytes
            for output in pending {
                if case .event(.payloadReleased(streamID: 0, ppid: 53, let bytes)) = output {
                    releasedBytes += bytes
                }
            }
            pending = []
            var sentBytes = 0
            for packet in datagrams {
                for case .data(let chunk) in try SCTPCodec.decode(packet).chunks {
                    sentBytes += chunk.payload.count
                }
                #expect(packet.count <= 1_136)
                let received = await second.receive(packet, at: time)
                time += 1
                for output in received {
                    switch output {
                    case .event(let event):
                        delivered.append(event)
                    case .datagram(let reply):
                        pending += await first.receive(reply, at: time)
                        time += 1
                    }
                }
            }
            #expect(releasedBytes - previouslyReleased == sentBytes)
        }

        #expect(delivered == [.message(streamID: 0, ppid: 53, payload: payload, unordered: false)])
        #expect(releasedBytes == payload.count)
    }

    @Test("retransmits a reliable unacknowledged chunk and abandons a partial one")
    func retransmissionAndPartialReliability() async throws {
        let (initiator, responder) = makePeers()
        try await establish(initiator, responder)

        let reliable = try await initiator.send(streamID: 0, ppid: 51, payload: Data("r".utf8), at: 0)
        let repeated = await initiator.advance(to: 3_000)
        let initialReliablePacket = try datagram(from: reliable)
        let repeatedReliablePacket = try datagram(from: repeated)
        #expect(initialReliablePacket == repeatedReliablePacket)

        #expect(repeated == [.datagram(initialReliablePacket)])
        let partial = try await responder.send(
            streamID: 1,
            ppid: 53,
            payload: Data("p".utf8),
            reliability: .maxRetransmits(0),
            at: 0
        )
        let abandoned = await responder.advance(to: 3_000)
        let release = SCTPOutput.event(.payloadReleased(streamID: 1, ppid: 53, bytes: 1))
        #expect(partial.contains(release))
        #expect(!abandoned.contains(release))
        let decoded = try SCTPCodec.decode(try datagram(from: abandoned))
        #expect(
            decoded.chunks.contains {
                if case .forwardTSN = $0 { return true }
                return false
            }
        )
    }

    @Test("a peer abort closes an established SCTP association once")
    func peerAbortReportsFailureAndTerminalClosure() async throws {
        let (initiator, responder) = makePeers()
        try await establish(initiator, responder)

        let abort = try SCTPCodec.encode(
            SCTPPacket(
                sourcePort: 5_001,
                destinationPort: 5_000,
                verificationTag: 0x1111_1111,
                chunks: [.abort(Data())]
            )
        )
        let terminal = await initiator.receive(abort, at: 10)
        #expect(terminal == [.event(.failed(.associationAborted)), .event(.closed)])
        let repeated = await initiator.receive(abort, at: 11)
        #expect(repeated.isEmpty)
    }

    @Test("holds data at zero peer window and flushes it when SACK reopens the window")
    func peerWindowBlocksThenReopensQueuedData() async throws {
        let initiator = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_020,
                destinationPort: 5_021,
                initiateTag: 101,
                initialTSN: 100
            )
        )
        let responder = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_021,
                destinationPort: 5_020,
                initiateTag: 202,
                initialTSN: 200
            )
        )
        try await establish(initiator, responder)

        let zeroWindow = try SCTPCodec.encode(
            SCTPPacket(
                sourcePort: 5_021,
                destinationPort: 5_020,
                verificationTag: 101,
                chunks: [.sack(SCTPSack(cumulativeTSNAck: 99, advertisedReceiverWindow: 0))]
            )
        )
        _ = await initiator.receive(zeroWindow, at: 10)
        let blocked = try await initiator.send(streamID: 0, ppid: 51, payload: Data("queued".utf8), at: 10)
        #expect(blocked.isEmpty)
        let expiring = try await initiator.send(
            streamID: 1,
            ppid: 53,
            payload: Data([1, 2]),
            reliability: .maxLifetime(milliseconds: 1),
            at: 10
        )
        #expect(expiring.isEmpty)
        let expired = await initiator.advance(to: 11)
        #expect(expired == [.event(.payloadReleased(streamID: 1, ppid: 53, bytes: 2))])

        let windowUpdate = try SCTPCodec.encode(
            SCTPPacket(
                sourcePort: 5_021,
                destinationPort: 5_020,
                verificationTag: 101,
                chunks: [.sack(SCTPSack(cumulativeTSNAck: 99, advertisedReceiverWindow: 64))]
            )
        )
        let flushed = await initiator.receive(windowUpdate, at: 11)
        #expect(flushed.contains(.event(.payloadReleased(streamID: 0, ppid: 51, bytes: 6))))
        let delivery = await responder.receive(try datagram(from: flushed), at: 12)
        #expect(
            delivery.contains {
                $0 == .event(.message(streamID: 0, ppid: 51, payload: Data("queued".utf8), unordered: false))
            }
        )
    }

    @Test("advertises only remaining receive capacity while an out-of-order TSN is pending")
    func pendingOutOfOrderDataConsumesReceiveWindow() async throws {
        let first = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_030,
                destinationPort: 5_031,
                initiateTag: 301,
                initialTSN: 100,
                maximumDatagramPayload: 29
            )
        )
        let second = SCTPAssociation(
            configuration: SCTPConfiguration(
                sourcePort: 5_031,
                destinationPort: 5_030,
                initiateTag: 302,
                initialTSN: 200,
                advertisedReceiverWindow: 4,
                maximumDatagramPayload: 29
            )
        )
        try await establish(first, second)
        let packets = try await first.send(streamID: 0, ppid: 51, payload: Data("ab".utf8), at: 0)
            .compactMap { output -> Data? in
                if case .datagram(let data) = output { return data }
                return nil
            }
        try #require(packets.count == 2)

        let pending = await second.receive(packets[1], at: 1)
        let pendingSack = try SCTPCodec.decode(try datagram(from: pending))
        #expect(sack(in: pendingSack)?.advertisedReceiverWindow == 3)
        #expect(
            !pending.contains {
                if case .event(.message) = $0 { return true }
                return false
            }
        )

        let delivered = await second.receive(packets[0], at: 2)
        let deliveredSack = try SCTPCodec.decode(try datagram(from: delivered))
        #expect(sack(in: deliveredSack)?.advertisedReceiverWindow == 4)
        #expect(
            delivered.contains {
                $0 == .event(.message(streamID: 0, ppid: 51, payload: Data("ab".utf8), unordered: false))
            }
        )
    }

    @Test("uses initial TSNs and replays a duplicate reconfiguration response")
    func resetCarriesInitialTSNsAndReplaysDuplicateResponse() async throws {
        let (first, second) = makePeers()
        try await establish(first, second)

        let peerRequest = try await second.reset(streams: [7], at: 1)
        let firstReceipt = await first.receive(try datagram(from: peerRequest), at: 2)
        let firstResponse = try datagram(from: firstReceipt)
        #expect(firstReceipt.contains(.event(.peerStreamReset([7]))))

        let localRequest = try await first.reset(streams: [8], at: 3)
        let packet = try SCTPCodec.decode(try datagram(from: localRequest))
        guard case .reconfig(let request)? = packet.chunks.first else {
            Issue.record("Expected an RFC 6525 RE-CONFIG chunk")
            return
        }
        #expect(request.requestSequenceNumber == 100)
        #expect(request.requestResponseSequenceNumber == 200)
        #expect(request.senderLastAssignedTSN == 99)

        let replay = await first.receive(try datagram(from: peerRequest), at: 4)
        #expect(replay == [.datagram(firstResponse)])
    }

    @Test("processes a reconfiguration response bundled with a reset request")
    func combinedReconfigurationRequestAndResponse() async throws {
        let (first, second) = makePeers()
        try await establish(first, second)

        _ = try await first.reset(streams: [3], at: 1)
        let peerRequest = try await second.reset(streams: [4], at: 2)
        let initialReceipt = await first.receive(try datagram(from: peerRequest), at: 3)
        let cachedResponse = try datagram(from: initialReceipt)
        var combined = try SCTPCodec.decode(try datagram(from: peerRequest))
        guard case .reconfig(let request)? = combined.chunks.first else {
            Issue.record("Expected an RFC 6525 RE-CONFIG chunk")
            return
        }
        combined.chunks = [
            .reconfig(
                SCTPReconfig(
                    requestSequenceNumber: request.requestSequenceNumber,
                    requestResponseSequenceNumber: request.requestResponseSequenceNumber,
                    senderLastAssignedTSN: request.senderLastAssignedTSN,
                    streams: request.streams,
                    responseSequenceNumber: 100,
                    result: 1
                )
            )
        ]

        let output = await first.receive(try SCTPCodec.encode(combined), at: 4)
        #expect(output == [.datagram(cachedResponse), .event(.streamReset([3]))])
    }

    @Test("rejects stale reconfiguration requests without a duplicate peer reset")
    func staleReconfigurationRequestDoesNotResetPeerStreamAgain() async throws {
        let (first, second) = makePeers()
        try await establish(first, second)

        let firstRequest = try await second.reset(streams: [5], at: 1)
        _ = await first.receive(try datagram(from: firstRequest), at: 2)
        let secondRequest = try await second.reset(streams: [6], at: 3)
        _ = await first.receive(try datagram(from: secondRequest), at: 4)

        let delayed = await first.receive(try datagram(from: firstRequest), at: 5)
        #expect(!delayed.contains(.event(.peerStreamReset([5]))))
        let response = try SCTPCodec.decode(try datagram(from: delayed))
        guard case .reconfig(let reconfiguration)? = response.chunks.first else {
            Issue.record("Expected an RFC 6525 RE-CONFIG response")
            return
        }
        #expect(reconfiguration.responseSequenceNumber == 200)
        #expect(reconfiguration.result == 5)
    }

    private func makePeers() -> (SCTPAssociation, SCTPAssociation) {
        (
            SCTPAssociation(
                configuration: SCTPConfiguration(
                    sourcePort: 5_000,
                    destinationPort: 5_001,
                    initiateTag: 0x1111_1111,
                    initialTSN: 100
                )
            ),
            SCTPAssociation(
                configuration: SCTPConfiguration(
                    sourcePort: 5_001,
                    destinationPort: 5_000,
                    initiateTag: 0x2222_2222,
                    initialTSN: 200
                )
            )
        )
    }

    private func establish(_ initiator: SCTPAssociation, _ responder: SCTPAssociation) async throws {
        let initial = await initiator.start(at: 0)
        let initialAcknowledgement = await responder.receive(try datagram(from: initial), at: 1)
        let cookieEcho = await initiator.receive(try datagram(from: initialAcknowledgement), at: 2)
        let cookieAcknowledgement = await responder.receive(try datagram(from: cookieEcho), at: 3)
        let final = await initiator.receive(try datagram(from: cookieAcknowledgement), at: 4)
        #expect(cookieAcknowledgement.contains { $0 == .event(.established) })
        #expect(final == [.event(.established)])
    }

    private func datagram(from output: [SCTPOutput]) throws -> Data {
        guard
            let datagram = output.compactMap({
                if case .datagram(let data) = $0 { return data }
                return nil
            }).first
        else {
            throw SCTPFailure.protocolViolation("expected SCTP datagram")
        }
        return datagram
    }

    private func sack(in packet: SCTPPacket) -> SCTPSack? {
        for chunk in packet.chunks {
            if case .sack(let acknowledgement) = chunk { return acknowledgement }
        }
        return nil
    }
}
