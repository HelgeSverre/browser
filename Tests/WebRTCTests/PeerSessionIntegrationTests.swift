import Foundation
import Testing

@testable import WebRTC

@Suite("WebRTC peer transport loopback")
struct PeerSessionIntegrationTests {
    @Test(.timeLimit(.minutes(1)))
    func independentPeersNegotiateDTLSSCTPAndDataChannelsOverLoopback() async throws {
        let peers = try await startLoopbackPeers(
            offerMedia: [.dataChannel(mid: "data")],
            answerMedia: [.dataChannel(mid: "data")]
        )
        defer { peers.close() }

        let channel = UUID()
        try await waitForLoopbackExchange(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            channel: channel
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func fragmentedBinaryMessageReassemblesAndDrainsExactUserBytesOverLoopback() async throws {
        let peers = try await startLoopbackPeers(
            offerMedia: [.dataChannel(mid: "data")],
            answerMedia: [.dataChannel(mid: "data")]
        )
        defer { peers.close() }

        let channel = UUID()
        let payload = Data((0..<16_384).map { UInt8(($0 &* 31) & 0xFF) })
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var connected = Set<PeerSide>()
                var sctpConnected = Set<PeerSide>()
                var channelCreated = false
                var sent = false
                var receivedPayload: Data?
                var receivedEmpty = false
                var drainedBytes = 0

                for await observed in peers.events {
                    switch observed.event {
                    case .connectionState(.connected):
                        connected.insert(observed.side)
                        if connected == Set([.offerer, .answerer]),
                            sctpConnected == Set([.offerer, .answerer]),
                            !channelCreated
                        {
                            channelCreated = true
                            peers.offerer.submit(.createChannel(channel, .init(label: "bulk")))
                        }
                    case .sctpState(.connected):
                        sctpConnected.insert(observed.side)
                        if connected == Set([.offerer, .answerer]),
                            sctpConnected == Set([.offerer, .answerer]),
                            !channelCreated
                        {
                            channelCreated = true
                            peers.offerer.submit(.createChannel(channel, .init(label: "bulk")))
                        }
                    case .channelOpen(let identifier, _)
                    where observed.side == .offerer && identifier == channel:
                        guard !sent else { continue }
                        sent = true
                        peers.offerer.submit(.send(channel, Data(), binary: true))
                        peers.offerer.submit(.send(channel, payload, binary: true))
                    case .message(_, let data, let binary) where observed.side == .answerer && binary:
                        if data.isEmpty {
                            receivedEmpty = true
                        } else {
                            receivedPayload = data
                        }
                    case .bufferedAmountDrained(let identifier, let bytes)
                    where observed.side == .offerer && identifier == channel:
                        drainedBytes += bytes
                    case .connectionState(.failed), .error, .channelError:
                        throw LoopbackFailure.transportFailure(observed)
                    default:
                        break
                    }
                    if receivedEmpty, receivedPayload == payload, drainedBytes == payload.count {
                        return
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func trickleCandidateBeforeLocalDescriptionReachesTheNewICEGeneration() async throws {
        let peers = try await startLoopbackPeers(
            offerMedia: [.dataChannel(mid: "data")],
            answerMedia: [.dataChannel(mid: "data")],
            forwardTrickleBeforeLocalDescription: true
        )
        defer { peers.close() }

        try await waitForLoopbackExchange(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            channel: UUID()
        )
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func independentPeersReconnectAfterAnICESDPRestart(changeRemoteTLSID: Bool) async throws {
        let media: [RTCJSEPMedia] = [.dataChannel(mid: "data")]
        let localID = try RTCDTLSTLSID(value: "local_transport_id_0001")
        let remoteID = try RTCDTLSTLSID(value: "remote_transport_id_0001")
        let peers = try await startLoopbackPeers(
            offerMedia: media,
            answerMedia: media,
            offerID: localID,
            answerID: remoteID
        )
        defer { peers.close() }

        let restartedOfferCredentials = uniqueCredentials(prefix: "restartoffer")
        let restartedAnswerCredentials = uniqueCredentials(prefix: "restartanswer")
        let restartedOffer = try RTCJSEPNegotiator.makeOffer(
            configuration: configuration(
                identity: peers.offererIdentity,
                sessionID: 1,
                sessionVersion: 2,
                usernameFragment: restartedOfferCredentials.usernameFragment,
                password: restartedOfferCredentials.password,
                tlsID: localID,
                media: media
            )
        )
        let restartedAnswer = try RTCJSEPNegotiator.makeAnswer(
            to: restartedOffer,
            configuration: configuration(
                identity: peers.answererIdentity,
                sessionID: 2,
                sessionVersion: 2,
                usernameFragment: restartedAnswerCredentials.usernameFragment,
                password: restartedAnswerCredentials.password,
                tlsID: changeRemoteTLSID ? RTCDTLSTLSID(value: "remote_transport_id_0002") : remoteID,
                media: media
            )
        )

        try await waitForRestartedLoopbackChannelExchange(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            offer: try RTCSDP.serialize(restartedOffer),
            answer: try RTCSDP.serialize(restartedAnswer),
            restartInitiator: .offerer,
            expectNewAssociation: changeRemoteTLSID
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteRestartOfferWaitsForTheMatchingLocalAnswer() async throws {
        let media: [RTCJSEPMedia] = [.dataChannel(mid: "data")]
        let peers = try await startLoopbackPeers(offerMedia: media, answerMedia: media)
        defer { peers.close() }

        let offerCredentials = uniqueCredentials(prefix: "restartoffer")
        let answerCredentials = uniqueCredentials(prefix: "restartanswer")
        let restartOffer = try RTCJSEPNegotiator.makeOffer(
            configuration: configuration(
                identity: peers.answererIdentity,
                sessionID: 2,
                sessionVersion: 2,
                usernameFragment: offerCredentials.usernameFragment,
                password: offerCredentials.password,
                media: media
            )
        )
        var restartAnswer = try RTCJSEPNegotiator.makeAnswer(
            to: restartOffer,
            configuration: configuration(
                identity: peers.offererIdentity,
                sessionID: 1,
                sessionVersion: 2,
                usernameFragment: answerCredentials.usernameFragment,
                password: answerCredentials.password,
                media: media
            )
        )
        // Retain the original offerer's DTLS server role. The test then
        // isolates the remote-offer generation hand-off from a DTLS change.
        for index in restartAnswer.media.indices {
            restartAnswer.media[index].transport.setupRole = .passive
        }

        try await waitForRestartedLoopbackChannelExchange(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            offer: try RTCSDP.serialize(restartOffer),
            answer: try RTCSDP.serialize(restartAnswer),
            restartInitiator: .answerer
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func repeatedOfferWhileConnectingRetainsTheGatheredICEGeneration() async throws {
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let remote = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let transport = PeerTransport(identity: identity, interfacePolicy: .loopbackOnly)
        defer { transport.close() }
        let localICE = uniqueCredentials(prefix: "local")
        let remoteICE = uniqueCredentials(prefix: "remote")
        var gatherings = 0
        for version in [UInt64(1), 2] {
            var media: [RTCJSEPMedia] = [.dataChannel(mid: "data")]
            if version == 2 { media.append(mediaDescription(mid: "audio", ssrc: 42, cname: "audio")) }
            let offer = try RTCJSEPNegotiator.makeOffer(
                configuration: configuration(
                    identity: remote,
                    sessionID: 1,
                    sessionVersion: version,
                    usernameFragment: remoteICE.usernameFragment,
                    password: remoteICE.password,
                    media: media
                )
            )
            let answer = try RTCJSEPNegotiator.makeAnswer(
                to: offer,
                configuration: configuration(
                    identity: identity,
                    sessionID: 2,
                    sessionVersion: version,
                    usernameFragment: localICE.usernameFragment,
                    password: localICE.password,
                    media: media
                )
            )
            transport.submit(.remoteDescription(sdp: try RTCSDP.serialize(offer), isOffer: true))
            transport.submit(
                .localDescription(
                    sdp: try RTCSDP.serialize(answer),
                    isOffer: false,
                    servers: [],
                    relayOnly: false
                )
            )
            if version == 1 {
                for await event in transport.events {
                    if case .gathering = event { gatherings += 1 }
                    if case .gatheringComplete = event { break }
                    if case .error(let description) = event { Issue.record("\(description)") }
                }
            }
        }
        // The rollback state marks the end of the preceding serialized commands.
        transport.submit(.rollback(local: true))
        for await event in transport.events {
            if case .gathering = event { gatherings += 1 }
            if case .connectionState(.new) = event { break }
            if case .error(let description) = event { Issue.record("\(description)") }
        }
        #expect(gatherings == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func closingATransportEmitsOneClosedStateThenFinishesItsEventStream() async throws {
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let transport = PeerTransport(identity: identity, interfacePolicy: .loopbackOnly)

        transport.close()
        transport.close()

        let events = try await collectEventsUntilTransportFinishes(transport.events)
        let closedStates = events.filter {
            if case .connectionState(.closed) = $0 { return true }
            return false
        }
        #expect(closedStates.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func remoteTransportClosureClosesAnOpenDataChannelBeforeItsTerminalState() async throws {
        let media: [RTCJSEPMedia] = [.dataChannel(mid: "data")]
        let peers = try await startLoopbackPeers(offerMedia: media, answerMedia: media)
        defer { peers.close() }

        try await waitForRemoteChannelClose(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            channel: UUID()
        )
    }

    @Test(.timeLimit(.minutes(1)))
    func rolledBackGenerationDoesNotReportFailureFromSuspendedDTLSStart() async throws {
        let gate = PeerSessionGate()
        let peers = try await startLoopbackPeers(
            offerMedia: [.dataChannel(mid: "data")],
            answerMedia: [.dataChannel(mid: "data")],
            offererInterposition: .init(beforeDTLSStart: { await gate.hold() })
        )
        defer { peers.close() }

        await gate.waitForEntry()
        peers.offerer.submit(.rollback(local: true))
        try await waitForConnectionState(.new, from: .offerer, events: peers.events)
        await gate.release()
        try await requireNoTerminalOffererEvent(events: peers.events)
    }

    @Test(.timeLimit(.minutes(1)))
    func independentPeersDeliverAuthenticatedRTPAndRTCPFeedbackOverLoopback() async throws {
        let offererSSRC: UInt32 = 0x1000_0001
        let answererSSRC: UInt32 = 0x2000_0001
        let offerMedia = mediaDescription(mid: "audio", ssrc: offererSSRC, cname: "offerer")
        let answerMedia = mediaDescription(mid: "audio", ssrc: answererSSRC, cname: "answerer")
        let peers = try await startLoopbackPeers(offerMedia: [offerMedia], answerMedia: [answerMedia])
        defer { peers.close() }

        let offerConfiguration = PeerTransport.Media(
            section: .init(
                mid: "audio",
                mediaType: .audio,
                codecs: [.pcmu],
                localSSRC: offererSSRC,
                remoteSSRC: answererSSRC
            ),
            codec: .pcmu,
            initialSequenceNumber: 10
        )
        let answerConfiguration = PeerTransport.Media(
            section: .init(
                mid: "audio",
                mediaType: .audio,
                codecs: [.pcmu],
                localSSRC: answererSSRC,
                remoteSSRC: offererSSRC
            ),
            codec: .pcmu,
            initialSequenceNumber: 20
        )
        try await waitForAuthenticatedMedia(
            events: peers.events,
            offerer: peers.offerer,
            answerer: peers.answerer,
            offerConfiguration: offerConfiguration,
            answerConfiguration: answerConfiguration,
            senderSSRC: offererSSRC
        )
    }

    private func startLoopbackPeers(
        offerMedia: [RTCJSEPMedia],
        answerMedia: [RTCJSEPMedia],
        offerID: RTCDTLSTLSID? = nil,
        answerID: RTCDTLSTLSID? = nil,
        forwardTrickleBeforeLocalDescription: Bool = false,
        offererInterposition: PeerSessionInterposition = .none
    ) async throws -> LoopbackPeers {
        let offererIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let answererIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let offerer = PeerTransport(
            identity: offererIdentity,
            interfacePolicy: .loopbackOnly,
            consentTiming: .standard,
            interposition: offererInterposition
        )
        let answerer = PeerTransport(identity: answererIdentity, interfacePolicy: .loopbackOnly)
        let relay = CandidateRelay()
        let (events, eventOutput) = AsyncStream<ObservedEvent>.makeStream()
        let candidateSignal: AsyncStream<Void>?
        let candidateSignalOutput: AsyncStream<Void>.Continuation?
        if forwardTrickleBeforeLocalDescription {
            let (stream, output) = AsyncStream<Void>.makeStream()
            candidateSignal = stream
            candidateSignalOutput = output
        } else {
            candidateSignal = nil
            candidateSignalOutput = nil
        }

        let offererObserver = observe(
            offerer.events,
            from: .offerer,
            signaling: answerer,
            signalingTarget: .answerer,
            relay: relay,
            candidateSignal: candidateSignalOutput,
            output: eventOutput
        )
        let answererObserver = observe(
            answerer.events,
            from: .answerer,
            signaling: offerer,
            signalingTarget: .offerer,
            relay: relay,
            output: eventOutput
        )
        let offererCredentials = uniqueCredentials(prefix: "offer")
        let answererCredentials = uniqueCredentials(prefix: "answer")

        let offerConfiguration = try configuration(
            identity: offererIdentity,
            sessionID: 1,
            usernameFragment: offererCredentials.usernameFragment,
            password: offererCredentials.password,
            tlsID: offerID,
            media: offerMedia
        )
        let offer = try RTCJSEPNegotiator.makeOffer(configuration: offerConfiguration)
        let offerSource = try RTCSDP.serialize(offer)

        let answerConfiguration = try configuration(
            identity: answererIdentity,
            sessionID: 2,
            usernameFragment: answererCredentials.usernameFragment,
            password: answererCredentials.password,
            tlsID: answerID,
            media: answerMedia
        )
        let answer = try RTCJSEPNegotiator.makeAnswer(to: offer, configuration: answerConfiguration)
        let answerSource = try RTCSDP.serialize(answer)

        offerer.submit(
            .localDescription(sdp: offerSource, isOffer: true, servers: [], relayOnly: false)
        )
        await relay.markReady(.offerer, transport: offerer)

        answerer.submit(.remoteDescription(sdp: offerSource, isOffer: true))
        if let candidateSignal {
            // The remote description is installed, but no local description
            // exists yet. A normal trickle sender can deliver candidates in
            // this interval.
            await relay.markReady(.answerer, transport: answerer)
            try await waitForCandidate(candidateSignal)
            candidateSignalOutput?.finish()
        }
        answerer.submit(
            .localDescription(sdp: answerSource, isOffer: false, servers: [], relayOnly: false)
        )
        await relay.markReady(.answerer, transport: answerer)
        offerer.submit(.remoteDescription(sdp: answerSource, isOffer: false))

        return .init(
            offerer: offerer,
            answerer: answerer,
            offererIdentity: offererIdentity,
            answererIdentity: answererIdentity,
            events: events,
            output: eventOutput,
            observers: [offererObserver, answererObserver]
        )
    }

    private func uniqueCredentials(prefix: String) -> ICECredentials {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return .init(
            usernameFragment: "\(prefix)\(nonce.prefix(12))",
            password: "\(prefix)\(nonce)\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        )
    }

    private func configuration(
        identity: RTCDTLSIdentity,
        sessionID: UInt64,
        sessionVersion: UInt64 = 1,
        usernameFragment: String,
        password: String,
        tlsID: RTCDTLSTLSID? = nil,
        media: [RTCJSEPMedia]
    ) throws -> RTCJSEPConfiguration {
        RTCJSEPConfiguration(
            origin: .init(sessionID: sessionID, sessionVersion: sessionVersion),
            iceCredentials: .init(usernameFragment: usernameFragment, password: password),
            fingerprint: try .init(value: identity.sha256Fingerprint),
            tlsID: tlsID,
            media: media
        )
    }

    private func mediaDescription(mid: String, ssrc: UInt32, cname: String) -> RTCJSEPMedia {
        .init(
            kind: .audio,
            mid: mid,
            codecs: [.init(payloadType: 0, name: "PCMU", clockRate: 8_000, channels: 1)],
            localSSRC: ssrc,
            cname: cname
        )
    }

    private func observe(
        _ source: AsyncStream<PeerTransport.Event>,
        from side: PeerSide,
        signaling target: PeerTransport,
        signalingTarget: PeerSide,
        relay: CandidateRelay,
        candidateSignal: AsyncStream<Void>.Continuation? = nil,
        output: AsyncStream<ObservedEvent>.Continuation
    ) -> Task<Void, Never> {
        Task {
            for await event in source {
                switch event {
                case .candidate(let source, _, _, _):
                    await relay.forward(.addCandidate(source), to: signalingTarget, transport: target)
                    candidateSignal?.yield()
                case .gatheringComplete:
                    await relay.forward(.addCandidate(nil), to: signalingTarget, transport: target)
                default:
                    break
                }
                output.yield(.init(side: side, event: event))
            }
        }
    }

    private func waitForCandidate(_ signal: AsyncStream<Void>) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in signal { return }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func collectEventsUntilTransportFinishes(
        _ events: AsyncStream<PeerTransport.Event>
    ) async throws -> [PeerTransport.Event] {
        try await withThrowingTaskGroup(of: [PeerTransport.Event].self) { group in
            group.addTask {
                var received: [PeerTransport.Event] = []
                for await event in events { received.append(event) }
                return received
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            guard let result = try await group.next() else { throw LoopbackFailure.eventStreamEnded }
            group.cancelAll()
            return result
        }
    }

    private func waitForConnectionState(
        _ expected: PeerTransport.State,
        from side: PeerSide,
        events: AsyncStream<ObservedEvent>
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await observed in events {
                    if case .connectionState(expected) = observed.event, observed.side == side { return }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func requireNoTerminalOffererEvent(events: AsyncStream<ObservedEvent>) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await observed in events where observed.side == .offerer {
                    switch observed.event {
                    case .connectionState(.failed), .error:
                        throw LoopbackFailure.transportFailure(observed)
                    default:
                        continue
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(100))
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func waitForLoopbackExchange(
        events: AsyncStream<ObservedEvent>,
        offerer: PeerTransport,
        answerer: PeerTransport,
        channel: UUID
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var offererConnected = false
                var answererConnected = false
                var sctpConnected = Set<PeerSide>()
                var channelCreated = false
                var sentMessages = false
                var textDelivered = false
                var binaryDelivered = false
                var offererClosed = false
                var answererClosed = false
                var sctpClosed = Set<PeerSide>()

                for await observed in events {
                    switch observed.event {
                    case .connectionState(.connected):
                        if observed.side == .offerer {
                            offererConnected = true
                        } else {
                            answererConnected = true
                        }
                        if offererConnected,
                            answererConnected,
                            sctpConnected == Set([.offerer, .answerer]),
                            !channelCreated
                        {
                            channelCreated = true
                            offerer.submit(.createChannel(channel, .init(label: "loopback")))
                        }

                    case .sctpState(.connected(let maxChannels)):
                        #expect(maxChannels == UInt16.max)
                        sctpConnected.insert(observed.side)
                        if offererConnected,
                            answererConnected,
                            sctpConnected == Set([.offerer, .answerer]),
                            !channelCreated
                        {
                            channelCreated = true
                            offerer.submit(.createChannel(channel, .init(label: "loopback")))
                        }

                    case .sctpState(.closed):
                        sctpClosed.insert(observed.side)

                    case .channelOpen(let identifier, _)
                    where observed.side == .offerer && identifier == channel:
                        guard !sentMessages else { continue }
                        sentMessages = true
                        offerer.submit(.send(channel, Data("text payload".utf8), binary: false))
                        offerer.submit(.send(channel, Data([0x00, 0x01, 0xFF]), binary: true))

                    case .message(_, let value, let binary) where observed.side == .answerer:
                        if binary {
                            guard value == Data([0x00, 0x01, 0xFF]) else {
                                throw LoopbackFailure.unexpectedMessage
                            }
                            binaryDelivered = true
                        } else {
                            guard value == Data("text payload".utf8) else {
                                throw LoopbackFailure.unexpectedMessage
                            }
                            textDelivered = true
                        }
                        if textDelivered && binaryDelivered && !offererClosed && !answererClosed {
                            offerer.close()
                            answerer.close()
                        }

                    case .connectionState(.closed):
                        if observed.side == .offerer {
                            offererClosed = true
                        } else {
                            answererClosed = true
                        }
                        if textDelivered,
                            binaryDelivered,
                            offererClosed,
                            answererClosed,
                            sctpClosed == Set([.offerer, .answerer])
                        {
                            return
                        }

                    case .connectionState(.failed), .error, .channelError:
                        throw LoopbackFailure.transportFailure(observed)

                    default:
                        break
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func waitForRemoteChannelClose(
        events: AsyncStream<ObservedEvent>,
        offerer: PeerTransport,
        answerer: PeerTransport,
        channel: UUID
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var connected = Set<PeerSide>()
                var opened = false
                var closedChannel = false

                for await observed in events {
                    switch observed.event {
                    case .connectionState(.connected):
                        connected.insert(observed.side)
                        if connected == Set([.offerer, .answerer]) && !opened {
                            offerer.submit(.createChannel(channel, .init(label: "terminal")))
                        }

                    case .channelOpen(let identifier, _)
                    where observed.side == .offerer && identifier == channel:
                        guard !opened else { continue }
                        opened = true
                        answerer.close()

                    case .channelClosed(let identifier)
                    where observed.side == .offerer && identifier == channel:
                        guard opened, !closedChannel else {
                            throw LoopbackFailure.unexpectedEvent(observed)
                        }
                        closedChannel = true
                        // The queued rollback is an ordering marker: events
                        // emitted by the remote terminal notification must
                        // precede the subsequent command's `.new` state.
                        offerer.submit(.rollback(local: true))

                    case .connectionState(.new) where observed.side == .offerer:
                        guard closedChannel else {
                            throw LoopbackFailure.unexpectedEvent(observed)
                        }
                        return

                    case .connectionState(.failed),
                        .connectionState(.closed)
                    where observed.side == .offerer:
                        throw LoopbackFailure.transportFailure(observed)

                    case .error, .channelError:
                        throw LoopbackFailure.transportFailure(observed)

                    default:
                        break
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func waitForRestartedLoopbackChannelExchange(
        events: AsyncStream<ObservedEvent>,
        offerer: PeerTransport,
        answerer: PeerTransport,
        offer: String,
        answer: String,
        restartInitiator: PeerSide,
        expectNewAssociation: Bool = false
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var initialConnections = Set<PeerSide>()
                var restartedConnections = Set<PeerSide>()
                var newAssociations = Set<PeerSide>()
                let channel = UUID()
                var channelCreated = false
                var restartStarted = false
                var sentAfterRestart = false

                for await observed in events {
                    switch observed.event {
                    case .dtlsState(.connected) where restartStarted:
                        newAssociations.insert(observed.side)
                    case .connectionState(.connected):
                        if restartStarted {
                            restartedConnections.insert(observed.side)
                            if restartedConnections == Set([.offerer, .answerer]), !sentAfterRestart {
                                if expectNewAssociation {
                                    #expect(newAssociations == Set([.offerer, .answerer]))
                                    return
                                }
                                #expect(newAssociations.isEmpty)
                                sentAfterRestart = true
                                offerer.submit(
                                    .send(channel, Data("after restart".utf8), binary: false)
                                )
                            }
                        } else {
                            initialConnections.insert(observed.side)
                            if initialConnections == Set([.offerer, .answerer]), !channelCreated {
                                channelCreated = true
                                offerer.submit(.createChannel(channel, .init(label: "restart")))
                            }
                        }

                    case .channelOpen(let identifier, _)
                    where observed.side == .offerer && identifier == channel && !restartStarted:
                        restartStarted = true
                        let restartingOfferer = restartInitiator == .offerer ? offerer : answerer
                        let restartingAnswerer = restartInitiator == .offerer ? answerer : offerer
                        restartingOfferer.submit(
                            .localDescription(
                                sdp: offer,
                                isOffer: true,
                                servers: [],
                                relayOnly: false
                            )
                        )
                        restartingAnswerer.submit(.remoteDescription(sdp: offer, isOffer: true))
                        restartingAnswerer.submit(
                            .localDescription(
                                sdp: answer,
                                isOffer: false,
                                servers: [],
                                relayOnly: false
                            )
                        )
                        restartingOfferer.submit(.remoteDescription(sdp: answer, isOffer: false))

                    case .message(_, let value, let binary) where observed.side == .answerer:
                        guard sentAfterRestart, !binary, value == Data("after restart".utf8) else {
                            throw LoopbackFailure.unexpectedMessage
                        }
                        return

                    case .connectionState(.failed), .error, .channelError:
                        throw LoopbackFailure.transportFailure(observed)

                    default:
                        break
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func waitForAuthenticatedMedia(
        events: AsyncStream<ObservedEvent>,
        offerer: PeerTransport,
        answerer: PeerTransport,
        offerConfiguration: PeerTransport.Media,
        answerConfiguration: PeerTransport.Media,
        senderSSRC: UInt32
    ) async throws {
        let frame = RTPFrame(timestamp: 8_000, duration: 160, payload: Data([0xD5, 0x55]), marker: true)
        let feedback = RTCPPacket.genericNack(senderSSRC: 0, mediaSSRC: senderSSRC, sequenceNumbers: [9])
        let pictureLossIndication = RTCPPacket.pictureLossIndication(
            senderSSRC: 0,
            mediaSSRC: senderSSRC
        )
        let report = RTCPPacket.senderReport(
            ssrc: senderSSRC,
            ntpTimestamp: 1,
            rtpTimestamp: frame.timestamp,
            packetCount: 1,
            octetCount: UInt32(frame.payload.count),
            reports: []
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var offererConnected = false
                var answererConnected = false
                var offererMediaActive = false
                var answererMediaActive = false
                var sent = false
                var frameDelivered = false
                var reportDelivered = false
                var feedbackDelivered = false
                var pictureLossIndicationDelivered = false
                var rebinding = false
                var resumed = false
                var offererClosed = false
                var answererClosed = false

                for await observed in events {
                    switch observed.event {
                    case .connectionState(.connected):
                        if observed.side == .offerer {
                            offererConnected = true
                        } else {
                            answererConnected = true
                        }
                        if offererConnected && answererConnected {
                            offerer.submit(.configureMedia([offerConfiguration]))
                            answerer.submit(.configureMedia([answerConfiguration]))
                        }

                    case .mediaState(mid: "audio", state: .active):
                        if observed.side == .offerer {
                            offererMediaActive = true
                        } else {
                            answererMediaActive = true
                        }
                        if rebinding && observed.side == .offerer {
                            offerer.submit(.sendMedia(mid: "audio", frame: frame))
                        } else if offererMediaActive && answererMediaActive && !sent {
                            sent = true
                            offerer.submit(.sendMedia(mid: "audio", frame: frame))
                            offerer.submit(.sendRTCP(mid: "audio", packet: report))
                            answerer.submit(.sendRTCP(mid: "audio", packet: feedback))
                            answerer.submit(.sendRTCP(mid: "audio", packet: pictureLossIndication))
                        }

                    case .mediaFrame(mid: "audio", let received) where observed.side == .answerer:
                        // RTP carries timestamps, not a frame duration. A
                        // receiver derives duration from adjacent timestamps
                        // or its codec framing.
                        guard
                            received.timestamp == frame.timestamp,
                            received.payload == frame.payload,
                            received.marker == frame.marker
                        else { throw LoopbackFailure.unexpectedMessage }
                        if rebinding { resumed = true }
                        frameDelivered = true

                    case .rtcp(mid: "audio", let packets) where observed.side == .answerer:
                        guard packets == [report] else { throw LoopbackFailure.unexpectedMessage }
                        reportDelivered = true

                    case .rtcp(mid: "audio", let packets) where observed.side == .offerer:
                        if packets == [feedback] {
                            feedbackDelivered = true
                        } else if packets == [pictureLossIndication] {
                            pictureLossIndicationDelivered = true
                        } else {
                            throw LoopbackFailure.unexpectedMessage
                        }

                    case .connectionState(.closed):
                        if observed.side == .offerer {
                            offererClosed = true
                        } else {
                            answererClosed = true
                        }
                        if frameDelivered,
                            reportDelivered,
                            feedbackDelivered,
                            pictureLossIndicationDelivered,
                            resumed,
                            offererClosed,
                            answererClosed
                        {
                            return
                        }

                    case .connectionState(.failed), .error, .channelError, .mediaError:
                        throw LoopbackFailure.transportFailure(observed)

                    default:
                        break
                    }
                    if frameDelivered,
                        reportDelivered,
                        feedbackDelivered,
                        pictureLossIndicationDelivered,
                        !rebinding
                    {
                        // The unchanged receiver must accept the next packet
                        // from the same SSRC after the sender is reconfigured.
                        rebinding = true
                        offerer.submit(.configureMedia([]))
                        offerer.submit(.configureMedia([offerConfiguration]))
                    }
                    if resumed, !offererClosed, !answererClosed {
                        offerer.close()
                        answerer.close()
                    }
                }
                throw LoopbackFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw LoopbackFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }
}

private struct LoopbackPeers {
    let offerer: PeerTransport
    let answerer: PeerTransport
    let offererIdentity: RTCDTLSIdentity
    let answererIdentity: RTCDTLSIdentity
    let events: AsyncStream<ObservedEvent>
    let output: AsyncStream<ObservedEvent>.Continuation
    let observers: [Task<Void, Never>]

    func close() {
        for observer in observers { observer.cancel() }
        output.finish()
        offerer.close()
        answerer.close()
    }
}

private enum PeerSide: Sendable, Hashable, CustomStringConvertible {
    case offerer
    case answerer

    var description: String {
        switch self {
        case .offerer: "offerer"
        case .answerer: "answerer"
        }
    }
}

private struct ObservedEvent: Sendable, CustomStringConvertible {
    let side: PeerSide
    let event: PeerTransport.Event

    var description: String { "\(side): \(event)" }
}

private actor PeerSessionGate {
    private let entries: AsyncStream<Void>
    private let entryOutput: AsyncStream<Void>.Continuation
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init() {
        let stream = AsyncStream<Void>.makeStream()
        entries = stream.stream
        entryOutput = stream.continuation
    }

    func hold() async {
        entryOutput.yield()
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForEntry() async {
        for await _ in entries { return }
    }

    func release() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor CandidateRelay {
    private var ready = Set<PeerSide>()
    private var pending: [PeerSide: [PeerTransport.Command]] = [:]

    func forward(_ command: PeerTransport.Command, to side: PeerSide, transport: PeerTransport) {
        guard ready.contains(side) else {
            pending[side, default: []].append(command)
            return
        }
        transport.submit(command)
    }

    func markReady(_ side: PeerSide, transport: PeerTransport) {
        ready.insert(side)
        let commands = pending.removeValue(forKey: side) ?? []
        for command in commands { transport.submit(command) }
    }
}

private enum LoopbackFailure: Error, CustomStringConvertible {
    case unexpectedMessage
    case transportFailure(ObservedEvent)
    case unexpectedEvent(ObservedEvent)
    case eventStreamEnded
    case timedOut

    var description: String {
        switch self {
        case .unexpectedMessage: "unexpected message"
        case .transportFailure(let observed): "transport failure from \(observed)"
        case .unexpectedEvent(let observed): "unexpected event from \(observed)"
        case .eventStreamEnded: "event stream ended"
        case .timedOut: "timed out"
        }
    }
}
