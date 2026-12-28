import Foundation

/// A deterministic RFC 9260 association running inside a DTLS application-data
/// channel. The embedding transport owns sockets, DTLS, clock scheduling and
/// cancellation. Every method returns its packet output synchronously so that
/// no native task can retain a JavaScript realm or page.
public actor SCTPAssociation {
    private enum State: Sendable {
        case idle
        case cookieWait
        case cookieEchoed
        case established
        case shutdownSent
        case shutdownReceived
        case closed
    }

    private struct SentData: Sendable {
        var chunk: SCTPData
        var sentAt: SCTPInstant
        let firstSentAt: SCTPInstant
        var retransmissions: UInt32
        let reliability: SCTPReliability
        var missingReports: UInt8
    }

    private struct Reassembly: Sendable {
        let sequenceNumber: UInt16
        let ppid: UInt32
        let unordered: Bool
        var bytes: Data
    }

    private struct QueuedMessage: Sendable {
        let streamID: UInt16
        let sequenceNumber: UInt16
        let ppid: UInt32
        let unordered: Bool
        let reliability: SCTPReliability
        let requestedAt: SCTPInstant
        let payload: Data
        var readOffset = 0
        var hasBegun = false

        var remainingCount: Int { payload.count - readOffset }
    }

    private enum OutboundDisposition: Sendable {
        case acknowledged
        case abandoned(SentData)
    }

    private struct ReleasedKey: Hashable {
        let streamID: UInt16
        let ppid: UInt32
    }

    private struct ReleasedAccumulator {
        private var singleKey: ReleasedKey?
        private var singleBytes = 0
        private var multiple: [ReleasedKey: Int]?

        mutating func add(streamID: UInt16, ppid: UInt32, bytes: Int) {
            guard bytes > 0 else { return }
            let key = ReleasedKey(streamID: streamID, ppid: ppid)
            if var multiple {
                multiple[key, default: 0] += bytes
                self.multiple = multiple
            } else if let singleKey {
                if singleKey == key {
                    singleBytes += bytes
                } else {
                    multiple = [singleKey: singleBytes, key: bytes]
                    self.singleKey = nil
                    singleBytes = 0
                }
            } else {
                singleKey = key
                singleBytes = bytes
            }
        }

        func appendEvents(to output: inout [SCTPOutput]) {
            if let singleKey, singleBytes > 0 {
                output.append(
                    .event(
                        .payloadReleased(
                            streamID: singleKey.streamID,
                            ppid: singleKey.ppid,
                            bytes: singleBytes
                        )
                    )
                )
            } else if let multiple {
                for key in multiple.keys.sorted(by: {
                    $0.streamID != $1.streamID ? $0.streamID < $1.streamID : $0.ppid < $1.ppid
                }) {
                    if let bytes = multiple[key], bytes > 0 {
                        output.append(
                            .event(.payloadReleased(streamID: key.streamID, ppid: key.ppid, bytes: bytes))
                        )
                    }
                }
            }
        }
    }

    private struct PeerReconfigurationResponse: Sendable {
        let requestSequenceNumber: UInt32
        let datagram: Data
    }

    private var state: State = .idle
    private let configuration: SCTPConfiguration
    private var peerVerificationTag: UInt32?
    private var peerInitialTSN: UInt32?
    private var issuedCookie: Data?
    private var peerCookie: Data?
    private var cumulativeInboundTSN: UInt32?
    private var pendingInbound: [UInt32: SCTPData] = [:]
    private var duplicateInboundTSNs: [UInt32] = []
    private var sackGapStart = 0
    private var reassemblies: [UInt16: Reassembly] = [:]
    private var completedOrderedMessages: [UInt16: [UInt16: Reassembly]] = [:]
    private var nextOutboundTSN: UInt32
    private var forwardTSN: UInt32
    private var nextOutboundSSN: [UInt16: UInt16] = [:]
    private var nextInboundSSN: [UInt16: UInt16] = [:]
    private var sent: [UInt32: SentData] = [:]
    private var bytesInFlight: UInt64 = 0
    private var lastCumulativeAck: UInt32
    private var queued: [QueuedMessage] = []
    private var outboundDispositions: [UInt32: OutboundDisposition] = [:]
    private var peerReceiverWindow: UInt32 = 0
    private var peerOutboundStreams: UInt16?
    private var peerInboundStreams: UInt16?
    private var congestionWindow: UInt64
    private var slowStartThreshold: UInt64 = .max
    private var partialBytesAcknowledged: UInt64 = 0
    private var nextReconfigurationSequence: UInt32
    private var lastPeerReconfigurationSequence: UInt32?
    private var lastPeerReconfigurationResponse: PeerReconfigurationResponse?
    private var pendingResets: [UInt32: [UInt16]] = [:]
    private var handshakeDatagram: Data?
    private var handshakeSentAt: SCTPInstant?
    private var emittedClosed = false

    public init(configuration: SCTPConfiguration = .init()) {
        self.configuration = configuration
        nextOutboundTSN = configuration.initialTSN
        lastCumulativeAck = configuration.initialTSN &- 1
        forwardTSN = configuration.initialTSN &- 1
        // RFC 6525 section 4.1 initializes the reconfiguration request
        // sequence number from this association's Initial TSN.
        nextReconfigurationSequence = configuration.initialTSN
        let pathMTU = UInt64(max(1, configuration.maximumDatagramPayload ?? Int(UInt16.max)))
        let doubled = pathMTU.multipliedReportingOverflow(by: 2).partialValue
        let quadrupled = pathMTU.multipliedReportingOverflow(by: 4).partialValue
        congestionWindow = min(quadrupled, max(doubled, 4_380))
    }

    /// The data-channel stream capacity agreed by the SCTP INIT exchange.
    /// It is unavailable until the peer's stream counts have arrived in a
    /// validated INIT or INIT_ACK.
    public var negotiatedMaximumChannels: UInt16? {
        guard let peerOutboundStreams, let peerInboundStreams else { return nil }
        let outbound = min(configuration.outboundStreams, peerInboundStreams)
        let inbound = min(configuration.inboundStreams, peerOutboundStreams)
        return min(outbound, inbound)
    }

    // RFC 6525 advertises RE-CONFIG in Supported Extensions on both handshake legs.
    private static let supportedExtensions = Data([130])

    /// Begins association setup by emitting an INIT packet. Repeated calls while
    /// setup is in progress do not alter state or allocate a new verification tag.
    public func start(at time: SCTPInstant) -> [SCTPOutput] {
        guard state == .idle else { return [] }
        state = .cookieWait
        let datagram: Data
        do {
            datagram = try packet(
                verificationTag: 0,
                chunks: [
                    .initChunk(
                        SCTPInit(
                            initiateTag: configuration.initiateTag,
                            advertisedReceiverWindow: configuration.advertisedReceiverWindow,
                            outboundStreams: configuration.outboundStreams,
                            inboundStreams: configuration.inboundStreams,
                            initialTSN: configuration.initialTSN,
                            supportedExtensions: Self.supportedExtensions
                        )
                    )
                ]
            )
        } catch let failure as SCTPFailure {
            return [.event(.failed(failure))]
        } catch {
            return [.event(.failed(.protocolViolation("unable to encode SCTP INIT")))]
        }
        handshakeDatagram = datagram
        handshakeSentAt = time
        return [.datagram(datagram)]
    }

    /// Feeds a complete decrypted SCTP datagram into the association.
    public func receive(_ datagram: Data, at time: SCTPInstant) -> [SCTPOutput] {
        // RFC 9260 state transitions are terminal after ABORT or a completed
        // shutdown. Late UDP datagrams cannot resurrect the association or
        // emit a second failure into the browser lifecycle.
        guard state != .closed else { return [] }
        let decoded: SCTPPacket
        do {
            decoded = try SCTPCodec.decode(datagram)
        } catch {
            return [.event(.failed(.malformedPacket))]
        }
        guard decoded.sourcePort == configuration.destinationPort,
            decoded.destinationPort == configuration.sourcePort,
            !decoded.chunks.isEmpty
        else {
            return [.event(.failed(.malformedPacket))]
        }

        let isInit = decoded.chunks.contains {
            if case .initChunk = $0 { return true }
            return false
        }
        if isInit {
            guard decoded.verificationTag == 0 else { return [.event(.failed(.invalidVerificationTag))] }
        } else if decoded.verificationTag != configuration.initiateTag {
            return [.event(.failed(.invalidVerificationTag))]
        }

        var output: [SCTPOutput] = []
        for chunk in decoded.chunks {
            output += receive(chunk, at: time)
        }
        return output
    }

    /// Advances retransmission and partial-reliability timers to an explicit
    /// monotonic time. Calling this with the same time is idempotent.
    public func advance(to time: SCTPInstant) -> [SCTPOutput] {
        guard state != .closed else { return [] }
        var output: [SCTPOutput] = []
        if state == .cookieWait || state == .cookieEchoed,
            let handshakeDatagram,
            let handshakeSentAt,
            elapsed(from: handshakeSentAt, to: time) >= configuration.initialRTO
        {
            self.handshakeSentAt = time
            output.append(.datagram(handshakeDatagram))
        }
        var timedOut = false
        var released = ReleasedAccumulator()
        for tsn in sent.keys.sorted(by: tsnPrecedes) {
            guard var pending = sent[tsn] else { continue }
            if shouldAbandon(pending, at: time) {
                sent.removeValue(forKey: tsn)
                bytesInFlight -= UInt64(pending.chunk.payload.count)
                outboundDispositions[tsn] = .abandoned(pending)
                released.add(
                    streamID: pending.chunk.streamID,
                    ppid: pending.chunk.ppid,
                    bytes: pending.chunk.payload.count
                )
                continue
            }
            guard elapsed(from: pending.sentAt, to: time) >= configuration.initialRTO else { continue }
            if !timedOut {
                applyLossResponse()
                timedOut = true
            }
            pending.sentAt = time
            pending.retransmissions &+= 1
            pending.missingReports = 0
            sent[tsn] = pending
            output.append(packetOutput(chunks: [.data(pending.chunk)]))
        }
        released.appendEvents(to: &output)

        output += emitForwardTSNIfPossible()
        output += (try? flushQueuedData(at: time)) ?? []
        return output
    }

    /// Queues one application message. The payload is fragmented only when the
    /// caller configured a path-MTU boundary or an SCTP chunk length requires it.
    public func send(
        streamID: UInt16,
        ppid: UInt32,
        payload: Data,
        ordered: Bool = true,
        reliability: SCTPReliability = .reliable,
        at time: SCTPInstant
    ) throws -> [SCTPOutput] {
        guard state == .established else {
            throw state == .closed ? SCTPFailure.associationClosed : SCTPFailure.notEstablished
        }
        let sequenceNumber: UInt16
        if ordered {
            sequenceNumber = nextOutboundSSN[streamID, default: 0]
            nextOutboundSSN[streamID] = sequenceNumber &+ 1
        } else {
            sequenceNumber = 0
        }

        queued.append(
            QueuedMessage(
                streamID: streamID,
                sequenceNumber: sequenceNumber,
                ppid: ppid,
                unordered: !ordered,
                reliability: reliability,
                requestedAt: time,
                payload: payload
            )
        )
        return try flushQueuedData(at: time)
    }

    /// Requests an RFC 6525 outgoing stream reset. A successful response emits
    /// `streamReset`; an unsuccessful response leaves the stream operational.
    public func reset(streams: [UInt16], at time: SCTPInstant) throws -> [SCTPOutput] {
        guard state == .established else {
            throw state == .closed ? SCTPFailure.associationClosed : SCTPFailure.notEstablished
        }
        guard let lastPeerReconfigurationSequence else {
            throw SCTPFailure.protocolViolation("missing peer initial TSN")
        }
        let uniqueStreams = Array(Set(streams)).sorted()
        guard !uniqueStreams.isEmpty else { return [] }
        // An outgoing SSN-reset parameter has 12 fixed bytes, a four-byte
        // parameter header and a two-byte stream number per entry. Split only
        // at the RFC 9260 chunk-length boundary, never at an implementation cap.
        let streamsPerRequest = (Int(UInt16.max) - 4 - 4 - 12) / 2
        var output: [SCTPOutput] = []
        var offset = 0
        while offset < uniqueStreams.count {
            let end = min(offset + streamsPerRequest, uniqueStreams.count)
            let streams = Array(uniqueStreams[offset..<end])
            let sequence = nextReconfigurationSequence
            nextReconfigurationSequence &+= 1
            pendingResets[sequence] = streams
            let reconfiguration = SCTPReconfig(
                requestSequenceNumber: sequence,
                requestResponseSequenceNumber: lastPeerReconfigurationSequence,
                senderLastAssignedTSN: nextOutboundTSN &- 1,
                streams: streams
            )
            output.append(packetOutput(chunks: [.reconfig(reconfiguration)]))
            offset = end
        }
        return output
    }

    /// Begins graceful shutdown. The peer completes the exchange with
    /// SHUTDOWN_ACK, followed by SHUTDOWN_COMPLETE.
    public func close(at time: SCTPInstant) -> [SCTPOutput] {
        guard state != .closed else { return [] }
        guard state == .established else {
            state = .closed
            handshakeDatagram = nil
            handshakeSentAt = nil
            return closedOutput()
        }
        state = .shutdownSent
        let cumulative = cumulativeInboundTSN ?? (peerInitialTSN.map { $0 &- 1 } ?? 0)
        return [packetOutput(chunks: [.shutdown(cumulativeTSN: cumulative)])]
    }

    private func receive(_ chunk: SCTPChunk, at time: SCTPInstant) -> [SCTPOutput] {
        switch chunk {
        case .initChunk(let initial):
            return receiveInit(initial)
        case .initAck(let initial):
            return receiveInitAck(initial, at: time)
        case .cookieEcho(let cookie):
            return receiveCookieEcho(cookie)
        case .cookieAck:
            return receiveCookieAck()
        case .data(let data):
            return receiveData(data)
        case .sack(let acknowledgement):
            return receiveSack(acknowledgement, at: time)
        case .heartbeat(let information):
            return [packetOutput(chunks: [.heartbeatAck(information)])]
        case .heartbeatAck:
            return []
        case .forwardTSN(let forward):
            return receiveForwardTSN(forward)
        case .reconfig(let reconfiguration):
            return receiveReconfiguration(reconfiguration)
        case .shutdown:
            guard state == .established || state == .shutdownSent else { return [] }
            state = .shutdownReceived
            return [packetOutput(chunks: [.shutdownAck])]
        case .shutdownAck:
            guard state == .shutdownSent else { return [] }
            state = .closed
            return [packetOutput(chunks: [.shutdownComplete])] + closedOutput()
        case .shutdownComplete:
            guard state == .shutdownReceived else { return [] }
            state = .closed
            return closedOutput()
        case .abort:
            state = .closed
            handshakeDatagram = nil
            handshakeSentAt = nil
            return [.event(.failed(.associationAborted))] + closedOutput()
        case .unknown(let type, _, _):
            // RFC 9260 reserves the upper two type bits for unrecognized chunk
            // handling. Stop-and-report forms receive an ABORT; skip forms are
            // safely ignored while preserving the remaining packet chunks.
            switch type & 0xC0 {
            case 0x00, 0x40:
                state = .closed
                handshakeDatagram = nil
                handshakeSentAt = nil
                return [packetOutput(chunks: [.abort(Data())])] + closedOutput()
            default:
                return []
            }
        }
    }

    private func receiveInit(_ initial: SCTPInit) -> [SCTPOutput] {
        guard initial.initiateTag != 0 else {
            return [.event(.failed(.protocolViolation("zero initiate tag")))]
        }
        // A peer repeats its INIT when the answer is late. RFC 9260 section 5.2
        // answers the copy without changing state, so the cookie from the first
        // answer stays valid.
        let cookie: Data
        if let issuedCookie, peerVerificationTag == initial.initiateTag {
            cookie = issuedCookie
        } else {
            peerVerificationTag = initial.initiateTag
            peerInitialTSN = initial.initialTSN
            lastPeerReconfigurationSequence = initial.initialTSN &- 1
            peerReceiverWindow = initial.advertisedReceiverWindow
            peerOutboundStreams = initial.outboundStreams
            peerInboundStreams = initial.inboundStreams
            if cumulativeInboundTSN == nil { cumulativeInboundTSN = initial.initialTSN &- 1 }
            cookie = makeCookie()
            issuedCookie = cookie
        }
        let acknowledgement = SCTPInit(
            initiateTag: configuration.initiateTag,
            advertisedReceiverWindow: configuration.advertisedReceiverWindow,
            outboundStreams: configuration.outboundStreams,
            inboundStreams: configuration.inboundStreams,
            initialTSN: configuration.initialTSN,
            supportedExtensions: Self.supportedExtensions,
            stateCookie: cookie
        )
        return [packetOutput(chunks: [.initAck(acknowledgement)])]
    }

    private func receiveInitAck(_ initial: SCTPInit, at time: SCTPInstant) -> [SCTPOutput] {
        // RFC 9260 section 5.2.3: outside COOKIE-WAIT this answers a repeated INIT.
        guard state == .cookieWait else { return [] }
        guard initial.initiateTag != 0, let cookie = initial.stateCookie else {
            return [.event(.failed(.protocolViolation("invalid INIT_ACK")))]
        }
        peerVerificationTag = initial.initiateTag
        peerInitialTSN = initial.initialTSN
        lastPeerReconfigurationSequence = initial.initialTSN &- 1
        peerReceiverWindow = initial.advertisedReceiverWindow
        peerOutboundStreams = initial.outboundStreams
        peerInboundStreams = initial.inboundStreams
        if cumulativeInboundTSN == nil { cumulativeInboundTSN = initial.initialTSN &- 1 }
        peerCookie = cookie
        state = .cookieEchoed
        let datagram: Data
        do {
            datagram = try packet(chunks: [.cookieEcho(cookie)])
        } catch let failure as SCTPFailure {
            return [.event(.failed(failure))]
        } catch {
            return [.event(.failed(.protocolViolation("unable to encode SCTP COOKIE_ECHO")))]
        }
        handshakeDatagram = datagram
        handshakeSentAt = time
        return [.datagram(datagram)]
    }

    private func receiveCookieEcho(_ cookie: Data) -> [SCTPOutput] {
        guard let issuedCookie, constantTimeEqual(cookie, issuedCookie) else {
            state = .closed
            handshakeDatagram = nil
            handshakeSentAt = nil
            return [packetOutput(chunks: [.abort(Data())])] + closedOutput()
        }
        let wasEstablished = state == .established
        state = .established
        handshakeDatagram = nil
        handshakeSentAt = nil
        var output: [SCTPOutput] = [packetOutput(chunks: [.cookieAck])]
        if !wasEstablished { output.append(.event(.established)) }
        return output
    }

    private func receiveCookieAck() -> [SCTPOutput] {
        guard state == .cookieEchoed else { return [] }
        state = .established
        handshakeDatagram = nil
        handshakeSentAt = nil
        return [.event(.established)]
    }

    private func receiveData(_ data: SCTPData) -> [SCTPOutput] {
        guard state == .established else { return [] }
        guard let cumulative = cumulativeInboundTSN else {
            return [.event(.failed(.protocolViolation("DATA before INIT")))]
        }
        if data.tsn == cumulative || tsnPrecedes(data.tsn, cumulative) {
            duplicateInboundTSNs.append(data.tsn)
            return [packetOutput(chunks: [.sack(makeSack())])]
        }
        // The advertised receive window is a backpressure signal to a conforming
        // peer. A valid DATA chunk that arrives after the peer has exhausted it
        // remains queued for ordered delivery. Dropping it here would turn a
        // transient window update race into silent application data loss.
        pendingInbound[data.tsn] = data
        var output = drainInbound()
        output.append(packetOutput(chunks: [.sack(makeSack())]))
        return output
    }

    private func drainInbound() -> [SCTPOutput] {
        var output: [SCTPOutput] = []
        while let cumulative = cumulativeInboundTSN {
            let next = cumulative &+ 1
            guard let data = pendingInbound.removeValue(forKey: next) else { break }
            cumulativeInboundTSN = next
            if data.beginning {
                reassemblies[data.streamID] = Reassembly(
                    sequenceNumber: data.sequenceNumber,
                    ppid: data.ppid,
                    unordered: data.unordered,
                    bytes: data.payload
                )
            } else if var assembly = reassemblies[data.streamID],
                assembly.sequenceNumber == data.sequenceNumber
            {
                assembly.bytes.append(data.payload)
                reassemblies[data.streamID] = assembly
            } else {
                continue
            }
            guard data.ending, let assembly = reassemblies.removeValue(forKey: data.streamID) else {
                continue
            }
            if assembly.unordered {
                output.append(messageEvent(streamID: data.streamID, assembly: assembly))
                continue
            }
            completedOrderedMessages[data.streamID, default: [:]][assembly.sequenceNumber] = assembly
            let nextSequence = nextInboundSSN[data.streamID, default: 0]
            output += drainOrderedMessages(streamID: data.streamID, firstSequence: nextSequence)
        }
        return output
    }

    private func receiveSack(_ acknowledgement: SCTPSack, at time: SCTPInstant) -> [SCTPOutput] {
        guard state == .established || state == .shutdownSent else { return [] }
        peerReceiverWindow = acknowledgement.advertisedReceiverWindow
        var output: [SCTPOutput] = []
        var newlyAcknowledgedBytes: UInt64 = 0
        var released = ReleasedAccumulator()

        if acknowledgement.gapAcknowledgements.isEmpty {
            if !sent.isEmpty, tsnPrecedes(lastCumulativeAck, acknowledgement.cumulativeTSNAck) {
                let upperBound = nextOutboundTSN &- 1
                let target =
                    tsnPrecedes(acknowledgement.cumulativeTSNAck, upperBound)
                    ? acknowledgement.cumulativeTSNAck : upperBound
                var tsn = lastCumulativeAck &+ 1
                while tsnPrecedesOrEqual(tsn, target) {
                    if let pending = sent.removeValue(forKey: tsn) {
                        bytesInFlight -= UInt64(pending.chunk.payload.count)
                        outboundDispositions[tsn] = .acknowledged
                        newlyAcknowledgedBytes &+= UInt64(pending.chunk.payload.count)
                        released.add(
                            streamID: pending.chunk.streamID,
                            ppid: pending.chunk.ppid,
                            bytes: pending.chunk.payload.count
                        )
                    }
                    if tsn == target { break }
                    tsn &+= 1
                }
                lastCumulativeAck = target
            }
        } else {
            let acknowledged = Set(
                acknowledgement.gapAcknowledgements.flatMap { gap in
                    gap.map { acknowledgement.cumulativeTSNAck &+ UInt32($0) }
                }
            )
            let highestGap = acknowledged.max(by: tsnPrecedes)
            for tsn in sent.keys.sorted(by: tsnPrecedes) {
                guard var pending = sent[tsn] else { continue }
                if tsn == acknowledgement.cumulativeTSNAck
                    || tsnPrecedes(tsn, acknowledgement.cumulativeTSNAck)
                    || acknowledged.contains(tsn)
                {
                    sent.removeValue(forKey: tsn)
                    bytesInFlight -= UInt64(pending.chunk.payload.count)
                    outboundDispositions[tsn] = .acknowledged
                    newlyAcknowledgedBytes &+= UInt64(pending.chunk.payload.count)
                    released.add(
                        streamID: pending.chunk.streamID,
                        ppid: pending.chunk.ppid,
                        bytes: pending.chunk.payload.count
                    )
                    continue
                }
                if let highestGap, tsnPrecedes(tsn, highestGap), !acknowledged.contains(tsn) {
                    pending.missingReports &+= 1
                    if pending.missingReports >= 3 {
                        applyLossResponse()
                        pending.missingReports = 0
                        pending.retransmissions &+= 1
                        pending.sentAt = time
                        sent[tsn] = pending
                        output.append(packetOutput(chunks: [.data(pending.chunk)]))
                    } else {
                        sent[tsn] = pending
                    }
                }
            }
        }
        released.appendEvents(to: &output)
        growCongestionWindow(for: newlyAcknowledgedBytes)
        output += emitForwardTSNIfPossible()
        output += (try? flushQueuedData(at: time)) ?? []
        return output
    }

    private func receiveForwardTSN(_ forward: SCTPForwardTSN) -> [SCTPOutput] {
        guard state == .established, let cumulative = cumulativeInboundTSN else { return [] }
        guard tsnPrecedes(cumulative, forward.newCumulativeTSN) else { return [] }
        cumulativeInboundTSN = forward.newCumulativeTSN
        pendingInbound = pendingInbound.filter { !tsnPrecedesOrEqual($0.key, forward.newCumulativeTSN) }
        for stream in forward.streams {
            nextInboundSSN[stream.streamID] = stream.sequenceNumber &+ 1
            reassemblies.removeValue(forKey: stream.streamID)
            completedOrderedMessages.removeValue(forKey: stream.streamID)
        }
        return [packetOutput(chunks: [.sack(makeSack())])]
    }

    private func receiveReconfiguration(_ reconfiguration: SCTPReconfig) -> [SCTPOutput] {
        var output: [SCTPOutput] = []
        if let request = reconfiguration.requestSequenceNumber {
            if let previous = lastPeerReconfigurationResponse,
                previous.requestSequenceNumber == request
            {
                output.append(.datagram(previous.datagram))
            } else if let lastPeerReconfigurationSequence,
                request != lastPeerReconfigurationSequence &+ 1
            {
                output.append(reconfigurationResponse(for: request, result: 5))
            } else {
                let response = reconfigurationResponse(for: request, result: 1)
                guard case .datagram(let responseDatagram) = response else { return [response] }
                lastPeerReconfigurationSequence = request
                lastPeerReconfigurationResponse = PeerReconfigurationResponse(
                    requestSequenceNumber: request,
                    datagram: responseDatagram
                )
                for stream in reconfiguration.streams {
                    reassemblies.removeValue(forKey: stream)
                    completedOrderedMessages.removeValue(forKey: stream)
                    nextInboundSSN[stream] = 0
                }
                output.append(.event(.peerStreamReset(reconfiguration.streams)))
                output.append(response)
            }
        }
        if let response = reconfiguration.responseSequenceNumber,
            let streams = pendingResets.removeValue(forKey: response),
            reconfiguration.result == 1
        {
            for stream in streams { nextOutboundSSN[stream] = 0 }
            output.append(.event(.streamReset(streams)))
        }
        return output
    }

    private func reconfigurationResponse(for request: UInt32, result: UInt32) -> SCTPOutput {
        packetOutput(
            chunks: [
                .reconfig(
                    SCTPReconfig(
                        responseSequenceNumber: request,
                        result: result
                    )
                )
            ]
        )
    }

    private func makeSack() -> SCTPSack {
        let cumulative = cumulativeInboundTSN ?? 0
        let offsets = pendingInbound.keys.compactMap { tsn -> UInt16? in
            let distance = tsn &- cumulative
            guard distance > 0, distance <= UInt32(UInt16.max) else { return nil }
            return UInt16(distance)
        }.sorted()
        var gaps: [ClosedRange<UInt16>] = []
        for offset in offsets {
            if let last = gaps.last, offset == last.upperBound &+ 1 {
                gaps[gaps.count - 1] = last.lowerBound...offset
            } else {
                gaps.append(offset...offset)
            }
        }
        // A SACK's 16-bit chunk length has room for at most this many four-byte
        // gap/duplicate entries after its fixed 12-byte body. Rotate oversized
        // gap sets rather than narrowing their counts or discarding receipt
        // state. The remaining entries stay pending for a later SACK.
        let maximumEntries = (Int(UInt16.max) - 4 - 12) / 4
        let selectedGaps: [ClosedRange<UInt16>]
        if gaps.count <= maximumEntries {
            selectedGaps = gaps
            sackGapStart = 0
        } else {
            let start = sackGapStart % gaps.count
            let rotated = Array(gaps[start...]) + Array(gaps[..<start])
            selectedGaps = Array(rotated.prefix(maximumEntries))
            sackGapStart = (start + maximumEntries) % gaps.count
        }
        let duplicateCapacity = maximumEntries - selectedGaps.count
        let duplicates = Array(duplicateInboundTSNs.prefix(duplicateCapacity))
        duplicateInboundTSNs.removeFirst(duplicates.count)
        return SCTPSack(
            cumulativeTSNAck: cumulative,
            advertisedReceiverWindow: UInt32(clamping: availableReceiverWindow),
            gapAcknowledgements: selectedGaps,
            duplicateTSNs: duplicates
        )
    }

    /// RFC 3758 only permits forwarding a contiguous prefix of outstanding
    /// TSNs. ACKed chunks may advance that prefix without appearing in the
    /// skipped-stream list, while abandoned chunks must be listed for their
    /// ordered stream's SSN update.
    private func emitForwardTSNIfPossible() -> [SCTPOutput] {
        var skipped: [SentData] = []
        while let disposition = outboundDispositions.removeValue(forKey: forwardTSN &+ 1) {
            forwardTSN &+= 1
            if case .abandoned(let pending) = disposition { skipped.append(pending) }
        }
        guard !skipped.isEmpty else { return [] }
        let streams = skipped.compactMap { pending -> (streamID: UInt16, sequenceNumber: UInt16)? in
            guard !pending.chunk.unordered else { return nil }
            return (streamID: pending.chunk.streamID, sequenceNumber: pending.chunk.sequenceNumber)
        }
        return [
            packetOutput(chunks: [.forwardTSN(SCTPForwardTSN(newCumulativeTSN: forwardTSN, streams: streams))]
            )
        ]
    }

    private func drainOrderedMessages(streamID: UInt16, firstSequence: UInt16) -> [SCTPOutput] {
        var sequence = firstSequence
        var output: [SCTPOutput] = []
        while let assembly = completedOrderedMessages[streamID]?[sequence] {
            completedOrderedMessages[streamID]?.removeValue(forKey: sequence)
            output.append(messageEvent(streamID: streamID, assembly: assembly))
            sequence &+= 1
        }
        nextInboundSSN[streamID] = sequence
        return output
    }

    private func messageEvent(streamID: UInt16, assembly: Reassembly) -> SCTPOutput {
        .event(
            .message(
                streamID: streamID,
                ppid: assembly.ppid,
                payload: assembly.bytes,
                unordered: assembly.unordered
            )
        )
    }

    private func maximumDataPayload() throws -> Int {
        let representable = Int(UInt16.max) - 16
        guard let datagramPayload = configuration.maximumDatagramPayload else { return representable }
        let payload = datagramPayload - 12 - 16
        guard payload > 0 else {
            throw SCTPFailure.protocolViolation("configured SCTP datagram capacity cannot contain DATA")
        }
        return min(representable, payload)
    }

    /// Emits as much of the application queue as both the peer receive window
    /// and RFC 9260 congestion window permit. The remainder is retained, with
    /// no data loss or fixed queue length.
    private func flushQueuedData(at time: SCTPInstant) throws -> [SCTPOutput] {
        var output: [SCTPOutput] = []
        let maximumPayload = try maximumDataPayload()
        discardExpiredQueuedMessages(at: time, output: &output)

        while !queued.isEmpty {
            let budget = availableSendBudget
            var message = queued[0]
            let remaining = message.remainingCount
            if remaining == 0 {
                let chunk = makeOutboundData(
                    message: message,
                    payload: Data(),
                    beginning: !message.hasBegun,
                    ending: true,
                    at: time
                )
                queued.removeFirst()
                output.append(packetOutput(chunks: [.data(chunk)]))
                continue
            }
            guard budget > 0 else { break }
            let count = min(remaining, maximumPayload, Int(clamping: budget))
            guard count > 0 else { break }
            let start = message.payload.index(message.payload.startIndex, offsetBy: message.readOffset)
            let end = message.payload.index(start, offsetBy: count)
            let payload = message.payload[start..<end]
            message.readOffset += count
            let isEnding = message.remainingCount == 0
            let chunk = makeOutboundData(
                message: message,
                payload: payload,
                beginning: !message.hasBegun,
                ending: isEnding,
                at: time
            )
            message.hasBegun = true
            if isEnding {
                queued.removeFirst()
            } else {
                queued[0] = message
            }
            output.append(packetOutput(chunks: [.data(chunk)]))
        }
        return output
    }

    private func makeOutboundData(
        message: QueuedMessage,
        payload: Data,
        beginning: Bool,
        ending: Bool,
        at time: SCTPInstant
    ) -> SCTPData {
        let chunk = SCTPData(
            tsn: nextOutboundTSN,
            streamID: message.streamID,
            sequenceNumber: message.sequenceNumber,
            ppid: message.ppid,
            payload: payload,
            beginning: beginning,
            ending: ending,
            unordered: message.unordered
        )
        sent[nextOutboundTSN] = SentData(
            chunk: chunk,
            sentAt: time,
            firstSentAt: message.requestedAt,
            retransmissions: 0,
            reliability: message.reliability,
            missingReports: 0
        )
        bytesInFlight &+= UInt64(payload.count)
        nextOutboundTSN &+= 1
        return chunk
    }

    private func discardExpiredQueuedMessages(at time: SCTPInstant, output: inout [SCTPOutput]) {
        var released = ReleasedAccumulator()
        queued.removeAll { message in
            guard case .maxLifetime(let lifetime) = message.reliability else { return false }
            let expired = elapsed(from: message.requestedAt, to: time) >= lifetime
            if expired {
                released.add(
                    streamID: message.streamID,
                    ppid: message.ppid,
                    bytes: message.remainingCount
                )
            }
            return expired
        }
        released.appendEvents(to: &output)
    }

    private var availableSendBudget: UInt64 {
        let limit = min(UInt64(peerReceiverWindow), congestionWindow)
        return limit > bytesInFlight ? limit - bytesInFlight : 0
    }

    private var availableReceiverWindow: UInt64 {
        let pending = pendingInbound.values.reduce(into: UInt64.zero) { partial, data in
            partial &+= UInt64(data.payload.count)
        }
        let reassembling = reassemblies.values.reduce(into: UInt64.zero) { partial, assembly in
            partial &+= UInt64(assembly.bytes.count)
        }
        let completed = completedOrderedMessages.values.reduce(into: UInt64.zero) { partial, bySequence in
            for assembly in bySequence.values { partial &+= UInt64(assembly.bytes.count) }
        }
        let occupied = pending &+ reassembling &+ completed
        let advertised = UInt64(configuration.advertisedReceiverWindow)
        return advertised > occupied ? advertised - occupied : 0
    }

    private var pathMTU: UInt64 {
        UInt64(max(1, configuration.maximumDatagramPayload ?? Int(UInt16.max)))
    }

    private func growCongestionWindow(for acknowledgedBytes: UInt64) {
        guard acknowledgedBytes > 0 else { return }
        if congestionWindow < slowStartThreshold {
            congestionWindow &+= min(acknowledgedBytes, pathMTU)
            return
        }
        partialBytesAcknowledged &+= acknowledgedBytes
        while partialBytesAcknowledged >= congestionWindow {
            partialBytesAcknowledged -= congestionWindow
            congestionWindow &+= pathMTU
        }
    }

    private func applyLossResponse() {
        slowStartThreshold = max(congestionWindow / 2, pathMTU &* 4)
        congestionWindow = pathMTU
        partialBytesAcknowledged = 0
    }

    private func shouldAbandon(_ pending: SentData, at time: SCTPInstant) -> Bool {
        switch pending.reliability {
        case .reliable: return false
        case .maxRetransmits(let maximum): return pending.retransmissions >= maximum
        case .maxLifetime(let lifetime): return elapsed(from: pending.firstSentAt, to: time) >= lifetime
        }
    }

    private func elapsed(from earlier: SCTPInstant, to later: SCTPInstant) -> SCTPInstant {
        guard later >= earlier else { return 0 }
        return later - earlier
    }

    private func packet(verificationTag: UInt32? = nil, chunks: [SCTPChunk]) throws -> Data {
        try SCTPCodec.encode(
            SCTPPacket(
                sourcePort: configuration.sourcePort,
                destinationPort: configuration.destinationPort,
                verificationTag: verificationTag ?? peerVerificationTag ?? 0,
                chunks: chunks
            )
        )
    }

    private func packetOutput(verificationTag: UInt32? = nil, chunks: [SCTPChunk]) -> SCTPOutput {
        do {
            return .datagram(try packet(verificationTag: verificationTag, chunks: chunks))
        } catch let failure as SCTPFailure {
            return .event(.failed(failure))
        } catch {
            return .event(.failed(.protocolViolation("unable to encode SCTP packet")))
        }
    }

    private func makeCookie() -> Data {
        var generator = SystemRandomNumberGenerator()
        var random = [UInt8](repeating: 0, count: 16)
        for index in random.indices { random[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return Data(random)
    }

    private func closedOutput() -> [SCTPOutput] {
        guard !emittedClosed else { return [] }
        emittedClosed = true
        return [.event(.closed)]
    }
}

private func tsnPrecedes(_ lhs: UInt32, _ rhs: UInt32) -> Bool {
    lhs != rhs && Int32(bitPattern: lhs &- rhs) < 0
}

private func tsnPrecedesOrEqual(_ lhs: UInt32, _ rhs: UInt32) -> Bool {
    lhs == rhs || tsnPrecedes(lhs, rhs)
}

private func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0
    for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
    return difference == 0
}
