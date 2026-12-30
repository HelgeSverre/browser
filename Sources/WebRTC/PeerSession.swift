import Darwin
import Foundation

/// Package-scoped scheduling interposition for deterministic transport
/// lifecycle tests. Browser-created peers always use `.none`.
package struct PeerSessionInterposition: Sendable {
    package let beforeDTLSStart: (@Sendable () async -> Void)?

    package init(beforeDTLSStart: (@Sendable () async -> Void)? = nil) {
        self.beforeDTLSStart = beforeDTLSStart
    }

    package static let none = PeerSessionInterposition()
}

/// Serial coordinator for a single browser-facing peer connection.
///
/// It owns no JavaScript objects. `PeerTransport` exposes its event stream to
/// the document bridge, which dispatches those values on the page event loop.
/// ICE may select a network path here, but the session does not expose an SCTP
/// packet until DTLS has authenticated the remote certificate fingerprint.
actor PeerSession {
    enum Input: Sendable {
        case command(PeerTransport.Command)
    }

    private let identity: RTCDTLSIdentity
    private let interfacePolicy: ICEInterfacePolicy
    private let consentTiming: ICEConsentTiming
    private let interposition: PeerSessionInterposition
    private let isClosing: @Sendable () -> Bool
    private let input: AsyncStream<Input>.Continuation
    private let output: AsyncStream<PeerTransport.Event>.Continuation
    private var ice: ICEAgent?
    private var iceEvents: Task<Void, Never>?
    private let mdnsPublisher = ICEMDNSPublisher()
    private var dtls: OpenSSLDTLSAssociation?
    private var dtlsEvents: Task<Void, Never>?
    /// ICE selection becomes visible independently at each endpoint. A DTLS
    /// client can therefore send its first flight before the selected peer has
    /// run its own selection callback and created an association. Preserve
    /// those ICE-selected-path datagrams in arrival order until `startDTLS`
    /// has installed the association.
    private var pendingDTLSDatagrams: [Data] = []
    private var dtlsRole: RTCDTLSRole?
    private var dtlsIsConnected = false
    private var sctp: SCTPAssociation?
    private var reportedSCTPState: PeerTransport.SCTPState?
    private var dcep: DCEPChannelManager?
    private var sctpTimer: Task<Void, Never>?
    /// Drives retryable RTCP feedback even in media-only sessions, where SCTP
    /// (and its maintenance timer) is deliberately absent.
    private var mediaFeedbackTimer: (deadline: UInt64, task: Task<Void, Never>)?
    private var closed = false
    private var hasReportedMissingDTLS = false
    private var localDescription: RTCSDPDocument?
    private var remoteDescription: RTCSDPDocument?
    /// Credentials that have actually been installed in the current ICE
    /// agent. A newly received remote description can describe a subsequent
    /// ICE generation before its matching local answer exists.
    private var appliedRemoteCredentials: ICECredentials?
    /// Remote descriptions are installed only after their matching ICE
    /// generation exists. This prevents a restart offer from mutating the
    /// old agent while the local answer is still being created.
    private var remoteDescriptionNeedsApplication = false
    private var authenticatedRemoteFingerprint: RTCDTLSFingerprint?
    /// RFC 8842 association identifiers recorded when the current DTLS
    /// transport authenticated. An absent identifier falls back to RFC 8842's
    /// fingerprint and setup-role reuse rules for legacy interoperability.
    private var activeLocalTLSID: RTCDTLSTLSID?
    private var activeRemoteTLSID: RTCDTLSTLSID?
    /// The ICE agent owns gathering configuration. A configuration change
    /// therefore requires a new agent rather than silently retaining stale
    /// STUN/TURN policy during a restart.
    private var gatheringServers: [PeerTransport.Server] = []
    private var gatheringRelayOnly = false
    /// The Web API accepts trickle candidates after a remote description is
    /// installed, even if this peer has not yet created its local ICE agent.
    /// Keep their signaling order until the local description creates that
    /// agent, then apply them to the matching remote description.
    private struct RemoteCandidateInput {
        let source: String?
        let usernameFragment: String?
    }

    private var pendingRemoteCandidates: [RemoteCandidateInput] = []
    private var candidateMID = "0"
    private var candidateIndex = 0
    private var localUsernameFragment = ""
    private var pendingChannels: [UUID: PeerTransport.Channel] = [:]
    private var streamByChannel: [UUID: UInt16] = [:]
    private var channelByStream: [UInt16: UUID] = [:]
    private var localWasOffer = false
    private var mediaConfigurations: [String: PeerTransport.Media] = [:]
    private var mediaBindings: [String: RTPMediaBinding] = [:]
    // The DTLS association outlives individual media bindings. Preserve
    // per-SSRC sequence, rollover and replay state across renegotiation.
    private var inboundMedia: SRTPContext?
    private var outboundMedia: SRTPContext?
    private var nextSequenceBySSRC: [UInt32: UInt16] = [:]
    /// Monotonically fences event tasks belonging to superseded ICE/DTLS/SCTP
    /// generations. A JSEP rollback must not leak queued candidates or state
    /// transitions from the abandoned generation into the document.
    private var transportGeneration: UInt64 = 0

    init(
        identity: RTCDTLSIdentity,
        interfacePolicy: ICEInterfacePolicy,
        consentTiming: ICEConsentTiming,
        interposition: PeerSessionInterposition,
        isClosing: @escaping @Sendable () -> Bool,
        input: AsyncStream<Input>.Continuation,
        output: AsyncStream<PeerTransport.Event>.Continuation
    ) {
        self.identity = identity
        self.interfacePolicy = interfacePolicy
        self.consentTiming = consentTiming
        self.interposition = interposition
        self.isClosing = isClosing
        self.input = input
        self.output = output
    }

    func run(_ commands: AsyncStream<Input>) async {
        for await input in commands {
            guard !Task.isCancelled, !closed else { break }
            switch input {
            case .command(let command):
                await handle(command)
            }
        }
        await shutdown()
    }

    private func handle(_ command: PeerTransport.Command) async {
        switch command {
        case .localDescription(let sdp, let isOffer, let servers, let relayOnly):
            await installLocalDescription(sdp, isOffer: isOffer, servers: servers, relayOnly: relayOnly)
        case .remoteDescription(let sdp, let isOffer):
            await installRemoteDescription(sdp, isOffer: isOffer)
        case .rollback(let local):
            await rollback(local: local)
        case .addCandidate(let candidate, let usernameFragment):
            await addRemoteCandidate(candidate, usernameFragment: usernameFragment)
        case .createChannel(let identifier, let channel):
            pendingChannels[identifier] = channel
            await openChannel(identifier)
        case .send(let identifier, let bytes, let binary):
            await send(bytes, binary: binary, on: identifier)
        case .closeChannel(let identifier):
            await closeChannel(identifier)
        case .configureMedia(let media):
            await configureMedia(media)
        case .sendMedia(let mid, let frame):
            await sendMedia(mid: mid, frame: frame)
        case .sendRTCP(let mid, let packet):
            await sendRTCP(mid: mid, packet: packet)
        case .stopMedia(let mid):
            stopMedia(mid: mid)
        }
    }

    private func installLocalDescription(
        _ source: String,
        isOffer: Bool,
        servers: [PeerTransport.Server],
        relayOnly: Bool
    ) async {
        do {
            let document = try RTCSDP.parse(source)
            let transport = try primaryTransport(in: document)
            guard let credentials = transport.iceCredentials else {
                throw RTCSDPError.conflictingTransportCredentials
            }
            guard
                transport.fingerprints.contains(where: {
                    $0.algorithm == "sha-256" && $0.value == identity.sha256Fingerprint
                })
            else {
                output.yield(.error("Local SDP fingerprint does not match the connection identity"))
                output.yield(.connectionState(.failed))
                return
            }

            let localCredentialsChanged: Bool
            if let ice {
                localCredentialsChanged = await ice.localCredentials != credentials
            } else {
                localCredentialsChanged = false
            }
            let canReuseDTLS = canReuseDTLS(
                with: remoteDescription,
                localDescription: document,
                localWasOffer: isOffer
            )
            let gatheringConfigurationChanged = servers != gatheringServers || relayOnly != gatheringRelayOnly

            // A second offer can add tracks before the first ICE checks or
            // DTLS handshake finish. Preserve the sockets and trickled pairs
            // as long as neither the ICE generation nor the association changes.
            if ice != nil, !localCredentialsChanged, !remoteDescriptionNeedsApplication,
                !gatheringConfigurationChanged, dtls == nil || canReuseDTLS
            {
                installLocalDescription(document, isOffer: isOffer, credentials: credentials)
                return
            }
            if let ice, dtlsIsConnected, canReuseDTLS, !gatheringConfigurationChanged,
                localCredentialsChanged || remoteDescriptionNeedsApplication
            {
                installLocalDescription(document, isOffer: isOffer, credentials: credentials)
                try await ice.restart(
                    localCredentials: credentials,
                    role: isOffer ? .controlling : .controlled
                )
                appliedRemoteCredentials = nil
                if remoteDescriptionNeedsApplication, let remoteDescription {
                    try await applyRemoteDescription(remoteDescription, to: ice)
                    remoteDescriptionNeedsApplication = false
                }
                await applyPendingRemoteCandidates()
                return
            }

            // DNS resolution suspends this actor. Retire first and retain a
            // generation token so a later rollback or a newer description
            // cannot be resurrected when resolution completes.
            await retireTransportGeneration()
            let generation = transportGeneration
            let resolvedServers = try await resolveICEServers(servers)
            guard !closed, generation == transportGeneration else { return }
            for failure in resolvedServers.failures {
                output.yield(
                    .candidateError(
                        url: failure.source,
                        code: 701,
                        message: failure.error.localizedDescription
                    )
                )
            }

            installLocalDescription(document, isOffer: isOffer, credentials: credentials)
            let agent = ICEAgent(
                localCredentials: credentials,
                role: isOffer ? .controlling : .controlled,
                consentTiming: consentTiming
            )
            ice = agent
            listen(to: agent)
            if let remoteDescription {
                try await applyRemoteDescription(remoteDescription, to: agent)
                remoteDescriptionNeedsApplication = false
            }
            await applyPendingRemoteCandidates()
            try await agent.startGathering(
                options: ICEGatheringOptions(
                    interfacePolicy: interfacePolicy,
                    candidatePolicy: relayOnly ? .relayOnly : .all
                ),
                stunServers: resolvedServers.stun,
                turnServers: resolvedServers.turn
            )
            gatheringServers = servers
            gatheringRelayOnly = relayOnly
        } catch {
            output.yield(.error("Invalid local WebRTC description: \(error)"))
            output.yield(.connectionState(.failed))
        }
    }

    private func installRemoteDescription(_ source: String, isOffer: Bool) async {
        do {
            let document = try RTCSDP.parse(source)
            let transport = try primaryTransport(in: document)
            guard let credentials = transport.iceCredentials else {
                throw RTCSDPError.conflictingTransportCredentials
            }
            guard !transport.fingerprints.isEmpty else {
                output.yield(.error("Remote SDP has no DTLS certificate fingerprint"))
                output.yield(.connectionState(.failed))
                return
            }
            // A changed ufrag or password starts a new remote ICE generation.
            // Candidates already waiting for its predecessor must not be
            // applied to the replacement checklist. A renegotiation that
            // retains credentials is the same ICE generation, so preserving
            // its queued candidates avoids dropping valid trickle signaling.
            if let remoteDescription,
                try primaryTransport(in: remoteDescription).iceCredentials != credentials
            {
                pendingRemoteCandidates.removeAll()
            }
            remoteDescription = document
            remoteDescriptionNeedsApplication = true
            // A remote offer starts a new generation only once its matching
            // local answer restarts the ICE agent. Conversely, a remote
            // answer belongs to an already-installed local offer and can be
            // applied to that agent immediately. `localWasOffer` describes a
            // prior negotiation, so it cannot distinguish these messages.
            if let ice, appliedRemoteCredentials == credentials || !isOffer {
                // A restart offer can provisionally keep DTLS. The answer
                // determines whether the remote association also survived.
                if !isOffer, appliedRemoteCredentials == nil, dtlsIsConnected, let localDescription,
                    !canReuseDTLS(
                        with: document,
                        localDescription: localDescription,
                        localWasOffer: localWasOffer
                    )
                {
                    let generation = transportGeneration
                    await closeDataChannelsAfterTerminalTransport()
                    await retireDTLSAssociation()
                    guard isCurrentTransportGeneration(generation) else { return }
                }
                try await applyRemoteDescription(document, to: ice)
                remoteDescriptionNeedsApplication = false
                await applyPendingRemoteCandidates()
            }
        } catch {
            output.yield(.error("Invalid remote WebRTC description: \(error)"))
            output.yield(.connectionState(.failed))
        }
    }

    private func applyRemoteDescription(_ document: RTCSDPDocument, to agent: ICEAgent) async throws {
        let transport = try primaryTransport(in: document)
        guard let credentials = transport.iceCredentials else {
            throw RTCSDPError.conflictingTransportCredentials
        }
        try await agent.setRemoteCredentials(credentials)
        for candidate in transport.candidates {
            guard let candidate = candidate.iceCandidate else { continue }
            try await addRemoteCandidate(candidate, to: agent)
        }
        if transport.endOfCandidates { try await agent.endOfRemoteCandidates() }
        appliedRemoteCredentials = credentials
    }

    private func installLocalDescription(
        _ document: RTCSDPDocument,
        isOffer: Bool,
        credentials: ICECredentials
    ) {
        localDescription = document
        localWasOffer = isOffer
        candidateMID = document.media.first?.mid ?? "0"
        candidateIndex = 0
        localUsernameFragment = credentials.usernameFragment
    }

    private func applyPendingRemoteCandidates() async {
        let candidates = pendingRemoteCandidates
        pendingRemoteCandidates.removeAll()
        for candidate in candidates {
            await addRemoteCandidate(candidate.source, usernameFragment: candidate.usernameFragment)
        }
    }

    private func addRemoteCandidate(_ source: String?, usernameFragment: String? = nil) async {
        guard let remoteDescription else {
            // Native signaling can deliver trickle messages between a local
            // offer and its answer. The DOM checks its own signaling state.
            if localDescription != nil, localWasOffer {
                pendingRemoteCandidates.append(.init(source: source, usernameFragment: usernameFragment))
                return
            }
            output.yield(.error("Cannot add an ICE candidate before setting a remote description"))
            return
        }

        // Untagged candidates follow the most recent description. During an
        // ICE restart, explicitly tagged ones can still refer to the live pair.
        let latest = try? primaryTransport(in: remoteDescription).iceCredentials
        let matchesLatest = usernameFragment == nil || usernameFragment == latest?.usernameFragment
        if matchesLatest && (remoteDescriptionNeedsApplication || ice == nil) {
            pendingRemoteCandidates.append(.init(source: source, usernameFragment: usernameFragment))
            return
        }
        guard let ice,
            usernameFragment == nil || usernameFragment == appliedRemoteCredentials?.usernameFragment
        else {
            output.yield(.error("Remote ICE candidate does not match a known ICE generation"))
            return
        }
        do {
            guard let source else {
                try await ice.endOfRemoteCandidates()
                return
            }
            guard let candidate = try parseCandidate(source).iceCandidate else {
                // `icecandidateerror` with 701 is reserved for failures to
                // gather through a configured STUN/TURN server. A remote
                // candidate using a transport this implementation cannot use
                // is not a server-gathering failure, so it is ignored.
                return
            }
            try await addRemoteCandidate(candidate, to: ice)
        } catch is CancellationError {
            // Closing a peer cancels its command task. A local mDNS lookup can
            // still be suspended while that happens, but its cancellation is
            // an expected part of closing and must not surface as a transport
            // failure before the terminal state.
            guard !isClosing(), !closed else { return }
            output.yield(.error("Remote ICE candidate resolution was cancelled"))
        } catch {
            // This is not a STUN/TURN gathering failure, so it must not be
            // reported as `icecandidateerror` 701. Keep unexpected parsing,
            // mDNS-resolution, and ICE-agent failures observable instead.
            output.yield(.error("Remote ICE candidate failed: \(error)"))
        }
    }

    private func addRemoteCandidate(_ candidate: ICECandidate, to agent: ICEAgent) async throws {
        for resolved in try await ICEMDNSResolver.resolve(candidate) {
            try await agent.addRemoteCandidate(resolved)
        }
    }

    private func listen(to agent: ICEAgent) {
        iceEvents?.cancel()
        let generation = transportGeneration
        iceEvents = Task { [weak self, events = agent.events] in
            for await event in events {
                await self?.receive(event, generation: generation)
            }
        }
    }

    private func receive(_ event: ICEEvent, generation: UInt64) async {
        guard !closed, generation == transportGeneration else { return }
        switch event {
        case .gatheringStateChanged(let state):
            if state == .gathering { output.yield(.gathering) }
        case .localCandidate(let candidate):
            await emitLocalCandidate(candidate, generation: generation)
        case .gatheringComplete:
            output.yield(.gatheringComplete)
        case .connectionStateChanged(let state):
            output.yield(.iceState(state))
            switch state {
            case .checking:
                output.yield(.connectionState(.connecting))
            case .closed:
                output.yield(.connectionState(.closed))
            case .failed:
                output.yield(.connectionState(.failed))
            case .disconnected:
                output.yield(.connectionState(.disconnected))
            case .connected where dtlsIsConnected:
                // Consent freshness can recover the nominated ICE route
                // without selecting it again. DTLS remains authenticated, so
                // restore the aggregate peer-connection state as well.
                output.yield(.connectionState(.connected))
            default:
                break
            }
        case .selectedPair(let pair):
            output.yield(.selectedPair(pair))
            if dtlsIsConnected {
                // ICE restarts can nominate a new route without changing the
                // DTLS association. There is no second DTLS handshake event
                // in that case, so report the restored aggregate state here.
                output.yield(.connectionState(.connected))
            } else {
                output.yield(.connectionState(.connecting))
                await startDTLS(afterSelecting: pair)
            }
        case .datagram(let datagram, _):
            await receiveSelectedDatagram(datagram)
        case .error(let error):
            output.yield(.error("ICE error: \(error)"))
        }
    }

    private func emitLocalCandidate(_ candidate: ICECandidate, generation: UInt64) async {
        // Publishing a host name suspends this actor. Keep the signaling
        // metadata associated with the candidate that began publication.
        let mid = candidateMID
        let index = candidateIndex
        let usernameFragment = localUsernameFragment
        let candidateForSignaling: ICECandidate
        if candidate.type == .host {
            do {
                guard let publication = try await mdnsPublisher.publish([candidate]).first else { return }
                guard !closed, generation == transportGeneration else { return }
                candidateForSignaling = publication.advertisement.candidateForSignaling
            } catch {
                guard !closed, generation == transportGeneration else { return }
                // Never fall back to a numeric host address when mDNS
                // publication fails. Other candidate types can still make
                // the connection viable without revealing local topology.
                output.yield(
                    .candidateError(
                        url: "",
                        code: 701,
                        message: "Could not publish private ICE host candidate: \(error)"
                    )
                )
                return
            }
        } else {
            candidateForSignaling = candidate
        }
        let text =
            "candidate:"
            + RTCSDP.serialize(
                RTCSDPCandidate(
                    foundation: candidateForSignaling.foundation,
                    component: candidateForSignaling.component,
                    transport: candidateForSignaling.transport.rawValue,
                    priority: candidateForSignaling.priority,
                    endpoint: candidateForSignaling.endpoint,
                    type: candidateForSignaling.type.rawValue,
                    relatedEndpoint: candidateForSignaling.relatedEndpoint,
                    tcpType: candidateForSignaling.tcpType
                )
            )
        output.yield(
            .candidate(
                text,
                mid: mid,
                index: index,
                usernameFragment: usernameFragment
            )
        )
    }

    private func startDTLS(afterSelecting _: ICECandidatePair) async {
        guard dtls == nil, let ice, let localDescription, let remoteDescription else { return }
        let generation = transportGeneration
        var association: OpenSSLDTLSAssociation?
        do {
            let remoteTransport = try primaryTransport(in: remoteDescription)
            let localTransport = try primaryTransport(in: localDescription)
            guard let fingerprint = remoteTransport.fingerprints.first(where: { $0.algorithm == "sha-256" })
            else {
                throw PeerSessionError.missingRemoteFingerprint
            }
            let role = dtlsRole(for: remoteTransport.setupRole)
            let createdAssociation = try OpenSSLDTLSAssociation(
                identity: identity,
                role: role,
                remoteFingerprint: try decodeFingerprint(fingerprint.value),
                sendDatagram: { datagram in try await ice.send(datagram) }
            )
            association = createdAssociation
            dtls = createdAssociation
            dtlsRole = role
            authenticatedRemoteFingerprint = fingerprint
            activeLocalTLSID = localTransport.tlsID
            activeRemoteTLSID = remoteTransport.tlsID
            listen(to: createdAssociation)
            if let beforeDTLSStart = interposition.beforeDTLSStart {
                await beforeDTLSStart()
            }
            guard isCurrentTransportGeneration(generation, association: createdAssociation) else { return }
            try await createdAssociation.start()
            guard isCurrentTransportGeneration(generation, association: createdAssociation) else { return }
            let pendingDatagrams = pendingDTLSDatagrams
            pendingDTLSDatagrams.removeAll()
            for datagram in pendingDatagrams {
                try await createdAssociation.receiveDatagram(datagram)
                guard isCurrentTransportGeneration(generation, association: createdAssociation) else {
                    return
                }
            }
        } catch {
            guard isCurrentTransportGeneration(generation, association: association) else { return }
            // No later generation may inherit packets that were received for
            // an association which could not be started.
            pendingDTLSDatagrams.removeAll()
            reportDTLSFailure(error)
        }
    }

    private func isCurrentTransportGeneration(
        _ generation: UInt64,
        association: OpenSSLDTLSAssociation? = nil
    ) -> Bool {
        guard !closed, generation == transportGeneration else { return false }
        guard let association else { return true }
        guard let dtls else { return false }
        return dtls === association
    }

    private func listen(to association: OpenSSLDTLSAssociation) {
        dtlsEvents?.cancel()
        let generation = transportGeneration
        dtlsEvents = Task { [weak self, events = association.events] in
            for await event in events {
                await self?.receive(event, generation: generation, association: association)
            }
        }
    }

    private func receive(_ event: RTCDTLSEvent, generation: UInt64, association: OpenSSLDTLSAssociation) async
    {
        guard isCurrentTransportGeneration(generation, association: association) else { return }
        switch event {
        case .stateChanged(let state):
            if state == .connected {
                let certificate = await association.peerCertificate()
                guard isCurrentTransportGeneration(generation, association: association) else { return }
                output.yield(.remoteCertificates(certificate.map { [$0] } ?? []))
            } else if state == .connecting {
                output.yield(.remoteCertificates([]))
            }
            output.yield(.dtlsState(state))
            switch state {
            case .connecting:
                output.yield(.connectionState(.connecting))
            case .connected:
                dtlsIsConnected = true
                // The peer connection's aggregate transport state is driven by
                // ICE and DTLS. SCTP is optional and a media-only description has
                // no SCTP association to establish.
                output.yield(.connectionState(.connected))
                await activateMedia(generation: generation)
                guard !closed, generation == transportGeneration, dtlsIsConnected else { return }
                await startSCTP()
            case .failed:
                await closeDataChannelsAfterTerminalTransport()
                output.yield(.connectionState(.failed))
            case .closed:
                // A clean peer DTLS shutdown ends its channels but does not close
                // the peer connection's aggregate state while ICE is connected.
                await closeDataChannelsAfterTerminalTransport()
            case .new:
                break
            }
        case .failed:
            output.yield(.dtlsState(.failed))
            await closeDataChannelsAfterTerminalTransport()
            output.yield(.connectionState(.failed))
        case .closed:
            output.yield(.dtlsState(.closed))
            await closeDataChannelsAfterTerminalTransport()
        case .applicationData(let datagram):
            guard let sctp else { return }
            await process(await sctp.receive(datagram, at: now()))
        }
    }

    private static let dtlsRecordOverhead = 64

    private func startSCTP() async {
        guard sctp == nil, negotiatesDataChannels else { return }
        let dtlsMaximum = dtls?.maximumDatagramSize ?? 1_200
        let maximumDatagramPayload = max(29, (dtlsMaximum - Self.dtlsRecordOverhead) & ~3)
        let association = SCTPAssociation(
            configuration: SCTPConfiguration(
                maximumDatagramPayload: maximumDatagramPayload
            )
        )
        sctp = association
        emitSCTPState(.connecting)
        let remoteSetup = (try? primaryTransport(in: remoteDescription ?? emptyDescription()))?.setupRole
        dcep = DCEPChannelManager(role: dtlsRole(for: remoteSetup) == .client ? .client : .server)
        await process(await association.start(at: now()))
        scheduleSCTPTimer(generation: transportGeneration)
    }

    private func emitSCTPState(_ state: PeerTransport.SCTPState) {
        guard reportedSCTPState != state else { return }
        reportedSCTPState = state
        output.yield(.sctpState(state))
    }

    private var negotiatesDataChannels: Bool {
        guard let localDescription, let remoteDescription else { return false }
        return [localDescription, remoteDescription].allSatisfy { document in
            document.media.contains { $0.kind == .application && !$0.isRejected }
        }
    }

    private func configureMedia(_ media: [PeerTransport.Media]) async {
        var next: [String: PeerTransport.Media] = [:]
        for configuration in media {
            let mid = configuration.section.mid
            guard !mid.isEmpty, next[mid] == nil else {
                output.yield(
                    .mediaError(mid: mid.isEmpty ? nil : mid, message: "Duplicate or empty media MID")
                )
                return
            }
            guard configuration.section.rtcpMux else {
                output.yield(
                    .mediaError(
                        mid: mid,
                        message: "RTP without rtcp-mux is not supported by this ICE component"
                    )
                )
                return
            }
            guard configuration.section.codecs.contains(configuration.codec) else {
                output.yield(
                    .mediaError(mid: mid, message: "Media configuration codec is not negotiated for its MID")
                )
                return
            }
            next[mid] = configuration
        }

        let removed = Set(mediaConfigurations.keys).subtracting(next.keys)
        for mid in removed where mediaBindings.removeValue(forKey: mid) != nil {
            output.yield(.mediaState(mid: mid, state: .stopped))
        }
        for mid in next.keys where mediaConfigurations[mid] != next[mid] {
            if mediaBindings.removeValue(forKey: mid) != nil {
                output.yield(.mediaState(mid: mid, state: .stopped))
            }
        }
        mediaConfigurations = next
        scheduleMediaFeedbackTimer(generation: transportGeneration)
        await activateMedia()
    }

    private func activateMedia(generation: UInt64? = nil) async {
        let generation = generation ?? transportGeneration
        guard !mediaConfigurations.isEmpty, dtlsIsConnected, let dtls, let dtlsRole, let ice else { return }
        let selectedBudget = await ice.selectedDatagramBudget()
        guard !closed, generation == transportGeneration else { return }
        guard case .measured(let budget) = selectedBudget else {
            let description: String
            switch selectedBudget {
            case .unknown(let reason):
                description = "Selected ICE path has no usable datagram budget: \(reason)"
            case .failed(let failure): description = "Selected ICE path budget failed: \(failure)"
            case .measured: preconditionFailure("Handled above")
            }
            for mid in mediaConfigurations.keys where mediaBindings[mid] == nil {
                output.yield(.mediaError(mid: mid, message: description))
            }
            return
        }
        do {
            let keyingMaterial = try await dtls.exportSRTPKeyingMaterial()
            guard !closed, generation == transportGeneration else { return }
            if outboundMedia == nil {
                outboundMedia = try SRTPContext(
                    dtlsKeys: keyingMaterial.localKeys(for: dtlsRole),
                    profile: keyingMaterial.profile
                )
            }
            if inboundMedia == nil {
                inboundMedia = try SRTPContext(
                    dtlsKeys: keyingMaterial.remoteKeys(for: dtlsRole),
                    profile: keyingMaterial.profile
                )
            }
            let tagSize = srtpAuthenticationTagLength(for: keyingMaterial.profile)
            guard budget.maximumUDPPayload > tagSize else {
                throw PeerSessionError.insufficientMediaDatagramBudget(budget.maximumUDPPayload)
            }
            for mid in mediaConfigurations.keys.sorted() where mediaBindings[mid] == nil {
                guard let configuration = mediaConfigurations[mid] else { continue }
                do {
                    let size =
                        configuration.section.mediaType == .video
                        ? budget.initialVideoDatagramSize : budget.maximumUDPPayload
                    var stream = try RTPMediaStream(
                        section: configuration.section,
                        codec: configuration.codec,
                        initialSequenceNumber: nextSequenceBySSRC[configuration.section.localSSRC]
                            ?? configuration.initialSequenceNumber,
                        maximumPacketSize: size - tagSize
                    )
                    stream.start()
                    mediaBindings[mid] = RTPMediaBinding(stream: stream)
                    output.yield(.mediaState(mid: mid, state: .active))
                } catch {
                    output.yield(.mediaError(mid: mid, message: "Could not establish secure media: \(error)"))
                }
            }
        } catch {
            for mid in mediaConfigurations.keys where mediaBindings[mid] == nil {
                output.yield(.mediaError(mid: mid, message: "Could not establish secure media: \(error)"))
            }
        }
    }

    private func stopMedia(mid: String) {
        mediaConfigurations.removeValue(forKey: mid)
        guard mediaBindings.removeValue(forKey: mid) != nil else { return }
        output.yield(.mediaState(mid: mid, state: .stopped))
        scheduleMediaFeedbackTimer(generation: transportGeneration)
    }

    private func sendMedia(mid: String, frame: RTPFrame) async {
        let generation = transportGeneration
        guard let binding = mediaBindings[mid] else {
            output.yield(.mediaError(mid: mid, message: "Secure media transport is not active"))
            return
        }
        let traffic = mediaConfigurations[mid]?.outboundVideo
        var complete = false
        defer { traffic?.sent(frame, codec: binding.stream.codec, complete: complete) }
        guard let ice else {
            output.yield(.mediaError(mid: mid, message: "ICE has no selected media path"))
            return
        }
        do {
            let packets = try binding.stream.outgoingPackets(for: frame)
            if let last = packets.last { nextSequenceBySSRC[last.ssrc] = last.sequenceNumber &+ 1 }
            for packet in packets {
                guard !closed, generation == transportGeneration, mediaBindings[mid] === binding else {
                    return
                }
                guard let protected = try outboundMedia?.protectRTP(packet.wireData()) else { return }
                try await ice.send(protected)
            }
            complete = !packets.isEmpty
        } catch {
            output.yield(.mediaError(mid: mid, message: "Could not send protected media: \(error)"))
        }
    }

    private func sendRTCP(mid: String, packet: RTCPPacket) async {
        guard mediaBindings[mid] != nil else {
            output.yield(.mediaError(mid: mid, message: "Secure media transport is not active"))
            return
        }
        guard let ice else {
            output.yield(.mediaError(mid: mid, message: "ICE has no selected media path"))
            return
        }
        do {
            guard let protected = try outboundMedia?.protectRTCP(packet.wireData()) else { return }
            try await ice.send(protected)
        } catch {
            output.yield(.mediaError(mid: mid, message: "Could not send protected RTCP: \(error)"))
        }
    }

    private func receiveSelectedDatagram(_ datagram: Data) async {
        switch DatagramKind(datagram) {
        case .dtls:
            guard let association = dtls else {
                pendingDTLSDatagrams.append(datagram)
                return
            }
            let generation = transportGeneration
            do {
                try await association.receiveDatagram(datagram)
            } catch {
                await reportDTLSFailureIfCurrent(error, generation: generation, association: association)
            }
        case .rtp:
            await receiveProtectedRTP(datagram)
        case .rtcp:
            await receiveProtectedRTCP(datagram)
        case .other:
            // ICE consumes STUN and TURN before this layer. RFC 7983 leaves
            // any other first-octet range unassigned for this session.
            return
        }
    }

    private func receiveProtectedRTP(_ datagram: Data) async {
        guard let ssrc = datagram.rtcUInt32(at: 8),
            let mid = mediaBindings.first(where: { $0.value.stream.section.remoteSSRC == ssrc })?.key,
            let binding = mediaBindings[mid]
        else { return }
        let receivedAt = now()
        let previousDeadline = binding.stream.pictureLossIndicationDeadline
        do {
            guard let data = try inboundMedia?.unprotectRTP(datagram) else { return }
            let packet = try RTPPacket(wireData: data)
            mediaConfigurations[mid]?.inboundVideo?.received(packet)
            let frames = try binding.stream.receiveAuthenticatedPacket(
                packet,
                arrivalTimestamp: UInt32(truncatingIfNeeded: receivedAt)
            )
            for frame in frames { output.yield(.mediaFrame(mid: mid, frame: frame)) }
        } catch {
            output.yield(.mediaError(mid: mid, message: "Discarded invalid RTP: \(error)"))
        }
        let feedback = binding.stream.pictureLossIndication(at: receivedAt)
        if binding.stream.pictureLossIndicationDeadline != previousDeadline {
            scheduleMediaFeedbackTimer(generation: transportGeneration)
        }
        if let feedback { await sendRTCP(mid: mid, packet: feedback) }
    }

    private func remoteMids(for sources: Set<UInt32>) -> [String] {
        mediaBindings.compactMap { mid, binding in
            guard let source = binding.stream.section.remoteSSRC, sources.contains(source) else { return nil }
            return mid
        }
    }

    private func receiveProtectedRTCP(_ datagram: Data) async {
        do {
            guard let data = try inboundMedia?.unprotectRTCP(datagram) else { return }
            var routed: [String: [RTCPPacket]] = [:]
            for packet in try RTCPPacket.decodeCompound(data) {
                let destinations: [String]
                switch packet {
                case .pictureLossIndication(_, let media), .genericNack(_, let media, _):
                    destinations = mediaBindings.compactMap {
                        $0.value.stream.section.localSSRC == media ? $0.key : nil
                    }
                case .senderReport(let ssrc, _, _, _, _, _), .receiverReport(let ssrc, _):
                    destinations = remoteMids(for: [ssrc])
                case .sourceDescription(let chunks):
                    destinations = remoteMids(for: Set(chunks.map(\.ssrc)))
                case .goodbye(let sources, _):
                    destinations = remoteMids(for: Set(sources))
                }
                for mid in destinations { routed[mid, default: []].append(packet) }
            }
            for (mid, packets) in routed {
                output.yield(.rtcp(mid: mid, packets: packets))
            }
        } catch {
            output.yield(.mediaError(mid: nil, message: "Discarded invalid RTCP: \(error)"))
        }
    }

    private func scheduleSCTPTimer(generation: UInt64) {
        sctpTimer?.cancel()
        sctpTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                await self?.advanceSCTP(generation: generation)
            }
        }
    }

    private func advanceSCTP(generation: UInt64) async {
        guard let sctp, !closed, generation == transportGeneration else { return }
        await process(await sctp.advance(to: now()))
    }

    private func scheduleMediaFeedbackTimer(generation: UInt64) {
        guard !closed, generation == transportGeneration else { return }
        let deadline = mediaBindings.values.lazy.compactMap(\.stream.pictureLossIndicationDeadline).min()
        guard deadline != mediaFeedbackTimer?.deadline else { return }
        mediaFeedbackTimer?.task.cancel()
        mediaFeedbackTimer = nil
        guard let deadline else { return }
        let time = now()
        let delay = deadline > time ? deadline - time : 0
        let task = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(Int64(clamping: delay))) }
            guard !Task.isCancelled else { return }
            await self?.retryMediaFeedback(generation: generation)
        }
        mediaFeedbackTimer = (deadline, task)
    }

    private func retryMediaFeedback(generation: UInt64) async {
        guard !Task.isCancelled, !closed, generation == transportGeneration else { return }
        mediaFeedbackTimer = nil
        let time = now()
        var feedbacks: [(String, RTPMediaBinding, RTCPPacket)] = []
        for mid in mediaBindings.keys.sorted() {
            guard let binding = mediaBindings[mid],
                let feedback = binding.stream.pictureLossIndication(at: time)
            else { continue }
            feedbacks.append((mid, binding, feedback))
        }
        scheduleMediaFeedbackTimer(generation: generation)
        for (mid, binding, feedback) in feedbacks {
            guard mediaBindings[mid] === binding, binding.stream.pictureLossIndicationDeadline != nil else {
                continue
            }
            await sendRTCP(mid: mid, packet: feedback)
        }
    }

    private func process(_ outputs: [SCTPOutput]) async {
        for output in outputs {
            switch output {
            case .datagram(let datagram):
                guard let association = dtls else {
                    reportUnavailableDTLS()
                    return
                }
                let generation = transportGeneration
                do {
                    try await association.sendApplicationData(datagram)
                } catch {
                    await reportDTLSFailureIfCurrent(error, generation: generation, association: association)
                }
            case .event(let event):
                await process(event)
            }
        }
    }

    private func process(_ event: SCTPEvent) async {
        switch event {
        case .established:
            guard let sctp, let maxChannels = await sctp.negotiatedMaximumChannels else {
                output.yield(.error("SCTP established without negotiated stream capacity"))
                return
            }
            emitSCTPState(.connected(maxChannels: maxChannels))
            guard var dcep else { return }
            do {
                let actions = try dcep.associationEstablished()
                self.dcep = dcep
                await processDCEP(actions, opening: nil)
                for identifier in pendingChannels.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    await openChannel(identifier)
                }
            } catch {
                output.yield(.error("Could not establish data channels: \(error)"))
            }
        case .message(let streamID, let ppid, let payload, _):
            guard var dcep else { return }
            let actions = dcep.receive(streamID: streamID, ppid: ppid, payload: payload)
            self.dcep = dcep
            await processDCEP(actions, opening: nil)
        case .streamReset(let streams):
            guard var dcep else { return }
            for stream in streams {
                let actions = dcep.streamDidReset(stream)
                await processDCEP(actions, opening: nil)
            }
            self.dcep = dcep
        case .peerStreamReset(let streams):
            guard var dcep else { return }
            for stream in streams {
                let actions = dcep.peerDidReset(stream)
                await processDCEP(actions, opening: nil)
            }
            self.dcep = dcep
        case .payloadReleased(let streamID, let ppid, let bytes):
            // Only non-empty user data messages contribute to RTCDataChannel.bufferedAmount;
            // DCEP frames and empty-message sentinel payloads do not.
            guard bytes > 0,
                ppid == RTCDataChannelPPID.string.rawValue || ppid == RTCDataChannelPPID.binary.rawValue,
                let identifier = channelByStream[streamID]
            else { return }
            output.yield(.bufferedAmountDrained(identifier, bytes: bytes))
        case .closed:
            // SCTP is optional for a peer connection. Its terminal state
            // closes data channels without changing the ICE/DTLS aggregate.
            emitSCTPState(.closed)
            await closeDataChannelsAfterTerminalTransport()
        case .failed(let failure):
            emitSCTPState(.closed)
            await closeDataChannelsAfterTerminalTransport()
            output.yield(.error("SCTP failed: \(failure)"))
        }
    }

    /// A terminal DTLS or SCTP event has no per-stream reset exchange. Release
    /// every DCEP channel explicitly so the browser can deliver its `close`
    /// event before the terminal transport state. The DCEP manager handles
    /// streams with an assigned SCTP identifier; pending handles without one
    /// are also observable to callers and must close exactly once.
    private func closeDataChannelsAfterTerminalTransport() async {
        if sctp != nil { emitSCTPState(.closed) }
        let unassigned = pendingChannels.keys.filter { streamByChannel[$0] == nil }
        if var dcep {
            let actions = dcep.associationDidClose()
            self.dcep = dcep
            await processDCEP(actions, opening: nil)
        }
        for identifier in unassigned.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard pendingChannels.removeValue(forKey: identifier) != nil else { continue }
            output.yield(.channelClosed(identifier))
        }
        streamByChannel.removeAll()
        channelByStream.removeAll()
        sctpTimer?.cancel()
        sctpTimer = nil
        sctp = nil
        reportedSCTPState = nil
        dcep = nil
    }

    private func openChannel(_ identifier: UUID) async {
        guard var dcep, let channel = pendingChannels[identifier], sctp != nil else { return }
        do {
            let requestedStreamID = channel.id.flatMap { UInt16(exactly: $0) }
            if channel.id != nil && requestedStreamID == nil {
                throw PeerSessionError.invalidChannelConfiguration
            }
            if channel.negotiated && requestedStreamID == nil {
                throw PeerSessionError.invalidChannelConfiguration
            }
            let actions = try dcep.createChannel(
                configuration: try dataChannelConfiguration(channel),
                streamID: requestedStreamID
            )
            self.dcep = dcep
            await processDCEP(actions, opening: identifier)
        } catch {
            output.yield(.channelError(identifier, message: "Could not create data channel: \(error)"))
        }
    }

    private func send(_ bytes: Data, binary: Bool, on identifier: UUID) async {
        guard let streamID = streamByChannel[identifier], var dcep else {
            output.yield(.channelError(identifier, message: "Data channel is not open"))
            return
        }
        let value: RTCDataChannelValue =
            binary ? .binary(bytes) : .string(String(decoding: bytes, as: UTF8.self))
        let actions = dcep.send(streamID: streamID, value: value)
        self.dcep = dcep
        await processDCEP(actions, opening: nil)
    }

    private func closeChannel(_ identifier: UUID) async {
        guard let streamID = streamByChannel[identifier], var dcep else {
            pendingChannels.removeValue(forKey: identifier)
            output.yield(.channelClosed(identifier))
            return
        }
        let actions = dcep.close(streamID: streamID)
        self.dcep = dcep
        await processDCEP(actions, opening: nil)
    }

    private func processDCEP(_ actions: [DCEPAction], opening: UUID?) async {
        for action in actions {
            switch action {
            case .send(let streamID, let ppid, let payload, let ordered, let reliability):
                if let opening { record(opening, streamID: streamID) }
                guard let sctp else { return }
                do {
                    let outputs = try await sctp.send(
                        streamID: streamID,
                        ppid: ppid,
                        payload: payload,
                        ordered: ordered,
                        reliability: sctpReliability(reliability),
                        at: now()
                    )
                    await process(outputs)
                } catch {
                    if let identifier = channelByStream[streamID] {
                        output.yield(.channelError(identifier, message: "SCTP send failed: \(error)"))
                    }
                }
            case .reset(let streamID):
                guard let sctp else { return }
                do { await process(try await sctp.reset(streams: [streamID], at: now())) } catch {
                    output.yield(.error("SCTP reset failed: \(error)"))
                }
            case .opened(let channel):
                if let identifier = channelByStream[channel.streamID] {
                    output.yield(.channelOpen(identifier, id: Int(channel.streamID)))
                } else if !channel.initiatedLocally {
                    let identifier = UUID()
                    let value = PeerTransport.Channel(
                        label: channel.configuration.label,
                        ordered: channel.configuration.ordered,
                        maxPacketLifeTime: lifetime(channel.configuration.reliability),
                        maxRetransmits: retransmits(channel.configuration.reliability),
                        protocolName: channel.configuration.protocolName,
                        negotiated: channel.configuration.negotiated,
                        id: Int(channel.streamID)
                    )
                    pendingChannels[identifier] = value
                    record(identifier, streamID: channel.streamID)
                    output.yield(.incomingChannel(identifier, value))
                    output.yield(.channelOpen(identifier, id: Int(channel.streamID)))
                }
            case .received(let streamID, let value):
                guard let identifier = channelByStream[streamID] else { continue }
                switch value {
                case .string(let text): output.yield(.message(identifier, Data(text.utf8), binary: false))
                case .binary(let data): output.yield(.message(identifier, data, binary: true))
                }
            case .closed(let streamID):
                if let identifier = channelByStream.removeValue(forKey: streamID) {
                    streamByChannel.removeValue(forKey: identifier)
                    pendingChannels.removeValue(forKey: identifier)
                    output.yield(.channelClosed(identifier))
                }
            case .failed(let streamID, let error):
                if let streamID, let identifier = channelByStream[streamID] {
                    output.yield(.channelError(identifier, message: "Data channel error: \(error)"))
                } else {
                    output.yield(.error("Data channel error: \(error)"))
                }
            }
        }
    }

    private func record(_ identifier: UUID, streamID: UInt16) {
        streamByChannel[identifier] = streamID
        channelByStream[streamID] = identifier
    }

    private func dataChannelConfiguration(_ channel: PeerTransport.Channel) throws
        -> RTCDataChannelConfiguration
    {
        let reliability: RTCDataChannelReliability
        if let retransmits = channel.maxRetransmits {
            guard retransmits >= 0, let value = UInt32(exactly: retransmits) else {
                throw PeerSessionError.invalidChannelConfiguration
            }
            reliability = .retransmissions(value)
        } else if let lifetime = channel.maxPacketLifeTime {
            guard lifetime >= 0, let value = UInt32(exactly: lifetime) else {
                throw PeerSessionError.invalidChannelConfiguration
            }
            reliability = .lifetime(milliseconds: value)
        } else {
            reliability = .reliable
        }
        return RTCDataChannelConfiguration(
            label: channel.label,
            protocolName: channel.protocolName,
            ordered: channel.ordered,
            reliability: reliability,
            negotiated: channel.negotiated
        )
    }

    private func sctpReliability(_ reliability: RTCDataChannelReliability) -> SCTPReliability {
        switch reliability {
        case .reliable: .reliable
        case .retransmissions(let value): .maxRetransmits(value)
        case .lifetime(let value): .maxLifetime(milliseconds: SCTPInstant(value))
        }
    }

    private func retransmits(_ reliability: RTCDataChannelReliability) -> Int? {
        if case .retransmissions(let value) = reliability { return Int(value) }
        return nil
    }

    private func lifetime(_ reliability: RTCDataChannelReliability) -> Int? {
        if case .lifetime(let value) = reliability { return Int(value) }
        return nil
    }

    private func now() -> SCTPInstant { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    private func emptyDescription() -> RTCSDPDocument {
        RTCSDPDocument(origin: .init(sessionID: 0, sessionVersion: 0))
    }

    private func dtlsRole(for remoteSetup: RTCDTLSSetupRole?) -> RTCDTLSRole {
        dtlsRole(
            for: remoteSetup,
            localDescription: localDescription,
            localWasOffer: localWasOffer
        )
    }

    private func dtlsRole(
        for remoteSetup: RTCDTLSSetupRole?,
        localDescription: RTCSDPDocument?,
        localWasOffer: Bool
    ) -> RTCDTLSRole {
        switch remoteSetup {
        case .active: return .server
        case .passive: return .client
        case .actpass:
            // An offer uses actpass. Its answer selects the role, so a peer
            // receiving that offer must derive its role from its own answer
            // rather than treating the remote actpass as a server selection.
            let localSetup = (try? primaryTransport(in: localDescription ?? emptyDescription()))?.setupRole
            switch localSetup {
            case .active: return .client
            case .passive: return .server
            case .actpass, .holdconn, nil: return localWasOffer ? .client : .server
            }
        case .holdconn, nil: return localWasOffer ? .client : .server
        }
    }

    /// RFC 8842 permits an ICE restart to retain DTLS when the authenticated
    /// remote certificate and the selected DTLS role have not changed. SCTP
    /// and DCEP are carried by that association, so replacing it would also
    /// discard established data-channel state.
    private func canReuseDTLS(
        with document: RTCSDPDocument?,
        localDescription: RTCSDPDocument,
        localWasOffer: Bool
    ) -> Bool {
        guard
            dtls != nil,
            let authenticatedRemoteFingerprint,
            let document,
            let transport = try? primaryTransport(in: document),
            let localTransport = try? primaryTransport(in: localDescription),
            let fingerprint = transport.fingerprints.first(where: { $0.algorithm == "sha-256" })
        else {
            return false
        }
        return fingerprint == authenticatedRemoteFingerprint
            && RTCSDP.retainsDTLSAssociation(
                activeLocalTLSID: activeLocalTLSID,
                activeRemoteTLSID: activeRemoteTLSID,
                localTransport: localTransport,
                remoteTransport: transport
            )
            && dtlsRole
                == dtlsRole(
                    for: transport.setupRole,
                    localDescription: localDescription,
                    localWasOffer: localWasOffer
                )
    }

    /// `RTPMediaStream` packetizes plaintext RTP, while the selected ICE
    /// budget includes the eventual SRTP authentication tag. The tag size is
    /// fixed by the DTLS-negotiated RFC 5764 profile, not a local default.
    private func srtpAuthenticationTagLength(for profile: RTCDTLSSRTPProfile) -> Int {
        switch profile {
        case .aes128CMHMACSHA1_80: 10
        case .aes128CMHMACSHA1_32: 4
        }
    }

    private func decodeFingerprint(_ value: String) throws -> Data {
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 32 else { throw PeerSessionError.invalidRemoteFingerprint }
        var data = Data()
        data.reserveCapacity(components.count)
        for component in components {
            guard let byte = UInt8(component, radix: 16) else {
                throw PeerSessionError.invalidRemoteFingerprint
            }
            data.append(byte)
        }
        return data
    }

    private func reportDTLSFailure(_ error: Error) {
        // Closing the association invalidates a racing SCTP acknowledgement.
        // Local shutdown emits `.closed` itself, so it must not become a
        // spurious DTLS failure. A peer that closes DTLS while this session is
        // active still remains observable as a transport failure.
        guard !closed, !isClosing() else { return }
        output.yield(.error("DTLS failed: \(error)"))
        output.yield(.connectionState(.failed))
    }

    /// A receive or send can suspend while renegotiation retires its DTLS
    /// association. Ignore only errors from that retired association, or from
    /// an association that has already emitted a clean close notification.
    /// Failures from the active association remain observable.
    private func reportDTLSFailureIfCurrent(
        _ error: Error,
        generation: UInt64,
        association: OpenSSLDTLSAssociation
    ) async {
        guard await association.state != .closed else { return }
        guard isCurrentTransportGeneration(generation, association: association) else { return }
        reportDTLSFailure(error)
    }

    private func reportUnavailableDTLS(for channel: UUID? = nil) {
        if let channel {
            output.yield(.channelError(channel, message: "WebRTC DTLS transport is not ready"))
        }
        guard !hasReportedMissingDTLS else { return }
        hasReportedMissingDTLS = true
        output.yield(
            .error("WebRTC cannot expose ICE datagrams until DTLS authenticates the remote certificate")
        )
        output.yield(.connectionState(.failed))
    }

    private func primaryTransport(in document: RTCSDPDocument) throws -> RTCSDPTransportDescription {
        if let first = document.media.first(where: { !$0.isRejected }) {
            return try RTCSDP.effectiveTransport(for: first, in: document)
        }
        return document.transport
    }

    private func parseCandidate(_ source: String) throws -> RTCSDPCandidate {
        let normalized = source.hasPrefix("candidate:") ? source : "candidate:\(source)"
        let document = try RTCSDP.parse(
            "v=0\r\n" + "o=- 0 0 IN IP4 0.0.0.0\r\n" + "s=-\r\n" + "t=0 0\r\n" + "a=\(normalized)\r\n"
        )
        guard let candidate = document.transport.candidates.first else {
            throw RTCSDPError.invalidAttribute(normalized)
        }
        return candidate
    }

    /// Resolves WebRTC `RTCIceServer` URLs at the browser-facing boundary.
    /// ICE only receives numeric endpoints, so UDP socket ownership and TURN
    /// packet routing stay in the ICE layer rather than depending on URL or
    /// DNS representation there.
    private func resolveICEServers(_ servers: [PeerTransport.Server]) async throws -> ICEServerResolution {
        var resolution = ICEServerResolution()
        for server in servers {
            for source in server.urls {
                let parsed = try ICEServerURL(source)
                do {
                    let endpoints = try await ICEServerURL.resolve(
                        host: parsed.host,
                        port: parsed.port
                    )
                    switch parsed.kind {
                    case .stun:
                        resolution.stun.append(contentsOf: endpoints)
                    case .turn:
                        let credentials: TURNCredentials?
                        if let username = server.username, let password = server.credential {
                            credentials = TURNCredentials(username: username, password: password)
                        } else {
                            credentials = nil
                        }
                        resolution.turn.append(
                            contentsOf: endpoints.map {
                                TURNServerConfiguration(endpoint: $0, credentials: credentials)
                            }
                        )
                    }
                } catch {
                    resolution.failures.append(ICEServerResolution.Failure(source: source, error: error))
                }
            }
        }
        return resolution
    }

    private func rollback(local: Bool) async {
        // Remote rollback withdraws a pending remote description in the
        // browser bridge. It must not tear down an established local transport.
        // A local rollback, however, abandons the gathering generation that
        // originated from the withdrawn local offer/pranswer.
        guard local else {
            // The script layer permits remote rollback only for a pending
            // remote description. Any candidates queued for that pending
            // generation must be discarded with it.
            pendingRemoteCandidates.removeAll()
            return
        }
        await retireTransportGeneration()
        localDescription = nil
        localWasOffer = false
        candidateMID = "0"
        candidateIndex = 0
        localUsernameFragment = ""
        pendingRemoteCandidates.removeAll()
        output.yield(.iceState(.new))
        output.yield(.connectionState(.new))
    }

    private func retireTransportGeneration() async {
        transportGeneration &+= 1
        iceEvents?.cancel()
        iceEvents = nil
        await retireDTLSAssociation()
        if let ice { await ice.close() }
        await mdnsPublisher.close()
        ice = nil
        appliedRemoteCredentials = nil
        gatheringServers = []
        gatheringRelayOnly = false
    }

    private func retireDTLSAssociation() async {
        dtlsEvents?.cancel()
        dtlsEvents = nil
        sctpTimer?.cancel()
        sctpTimer = nil
        mediaFeedbackTimer?.task.cancel()
        mediaFeedbackTimer = nil
        let retired = dtls
        dtls = nil
        dtlsRole = nil
        dtlsIsConnected = false
        authenticatedRemoteFingerprint = nil
        activeLocalTLSID = nil
        activeRemoteTLSID = nil
        if sctp != nil { emitSCTPState(.closed) }
        sctp = nil
        reportedSCTPState = nil
        dcep = nil
        mediaBindings.removeAll()
        inboundMedia = nil
        outboundMedia = nil
        nextSequenceBySSRC.removeAll()
        pendingDTLSDatagrams.removeAll()
        hasReportedMissingDTLS = false
        streamByChannel.removeAll()
        channelByStream.removeAll()
        await retired?.close()
    }

    private func shutdown() async {
        guard !closed else { return }
        closed = true
        input.finish()
        await retireTransportGeneration()
        output.yield(.dtlsState(.closed))
        output.yield(.iceState(.closed))
        pendingRemoteCandidates.removeAll()
        for identifier in pendingChannels.keys {
            output.yield(.channelClosed(identifier))
        }
        pendingChannels.removeAll()
        output.yield(.connectionState(.closed))
        output.finish()
    }
}

// Isolated to PeerSession. A send can suspend while receive advances the
// same stream. Never write a pre-send copy over the current binding.
private final class RTPMediaBinding {
    var stream: RTPMediaStream

    init(stream: RTPMediaStream) {
        self.stream = stream
    }
}

private enum DatagramKind {
    case dtls
    case rtp
    case rtcp
    case other

    init(_ datagram: Data) {
        guard let first = datagram.first else {
            self = .other
            return
        }
        switch first {
        case 20...63:
            self = .dtls
        case 128...191:
            if let second = datagram.dropFirst().first, (192...223).contains(second) {
                self = .rtcp
            } else {
                self = .rtp
            }
        default:
            self = .other
        }
    }
}

private struct ICEServerResolution: Sendable {
    struct Failure: Sendable {
        let source: String
        let error: Error
    }

    var stun: [ICEEndpoint] = []
    var turn: [TURNServerConfiguration] = []
    var failures: [Failure] = []
}

private struct ICEServerURL: Sendable {
    enum Kind: Sendable {
        case stun
        case turn
    }

    let source: String
    let kind: Kind
    let host: String
    let port: UInt16

    init(_ source: String) throws {
        self.source = source
        guard let separator = source.firstIndex(of: ":") else {
            throw ICEServerURLError.invalidURL(source)
        }
        let scheme = source[..<separator].lowercased()
        let remainder = String(source[source.index(after: separator)...])
        let parts = remainder.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2, !parts[0].isEmpty else {
            throw ICEServerURLError.invalidURL(source)
        }

        let query = parts.count == 2 ? String(parts[1]) : nil
        let defaultPort: UInt16
        switch scheme {
        case "stun":
            guard query == nil else { throw ICEServerURLError.unsupportedQuery(source) }
            kind = .stun
            defaultPort = 3478
        case "turn":
            if let query, query.lowercased() != "transport=udp" {
                throw ICEServerURLError.unsupportedTransport(source)
            }
            kind = .turn
            defaultPort = 3478
        case "stuns", "turns":
            throw ICEServerURLError.unsupportedTLS(source)
        default:
            throw ICEServerURLError.unsupportedScheme(source)
        }

        let authority = String(parts[0])
        let parsed = try Self.parseAuthority(authority, defaultPort: defaultPort, source: source)
        host = parsed.host
        port = parsed.port
    }

    private static func parseAuthority(
        _ authority: String,
        defaultPort: UInt16,
        source: String
    ) throws -> (host: String, port: UInt16) {
        if authority.hasPrefix("[") {
            guard let closing = authority.firstIndex(of: "]") else {
                throw ICEServerURLError.invalidURL(source)
            }
            let host = String(authority[authority.index(after: authority.startIndex)..<closing])
            let suffix = authority[authority.index(after: closing)...]
            guard !host.isEmpty else { throw ICEServerURLError.invalidURL(source) }
            if suffix.isEmpty { return (host, defaultPort) }
            guard suffix.hasPrefix(":"),
                let port = UInt16(suffix.dropFirst())
            else {
                throw ICEServerURLError.invalidURL(source)
            }
            return (host, port)
        }

        let components = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard !components[0].isEmpty else { throw ICEServerURLError.invalidURL(source) }
        if components.count == 1 { return (String(components[0]), defaultPort) }
        guard let port = UInt16(components[1]) else { throw ICEServerURLError.invalidURL(source) }
        return (String(components[0]), port)
    }

    static func resolve(host: String, port: UInt16) async throws -> [ICEEndpoint] {
        try await Task.detached(priority: .utility) {
            var hints = addrinfo(
                ai_flags: AI_ADDRCONFIG,
                ai_family: AF_UNSPEC,
                ai_socktype: SOCK_DGRAM,
                ai_protocol: IPPROTO_UDP,
                ai_addrlen: 0,
                ai_canonname: nil,
                ai_addr: nil,
                ai_next: nil
            )
            var result: UnsafeMutablePointer<addrinfo>?
            let code = getaddrinfo(host, String(port), &hints, &result)
            guard code == 0, let result else {
                throw ICEServerURLError.resolutionFailed(host)
            }
            defer { freeaddrinfo(result) }

            var endpoints: [ICEEndpoint] = []
            var seen: Set<ICEEndpoint> = []
            var item: UnsafeMutablePointer<addrinfo>? = result
            while let current = item {
                item = current.pointee.ai_next
                guard let address = current.pointee.ai_addr else { continue }
                var storage = sockaddr_storage()
                let byteCount = min(Int(current.pointee.ai_addrlen), MemoryLayout<sockaddr_storage>.size)
                withUnsafeMutableBytes(of: &storage) { destination in
                    destination.baseAddress?.copyMemory(from: address, byteCount: byteCount)
                }
                if let endpoint = ICEEndpoint(socketAddress: storage), seen.insert(endpoint).inserted {
                    endpoints.append(endpoint)
                }
            }
            guard !endpoints.isEmpty else { throw ICEServerURLError.resolutionFailed(host) }
            return endpoints
        }.value
    }
}

private enum ICEServerURLError: Error, Sendable, CustomStringConvertible {
    case invalidURL(String)
    case unsupportedScheme(String)
    case unsupportedQuery(String)
    case unsupportedTransport(String)
    case unsupportedTLS(String)
    case resolutionFailed(String)

    var description: String {
        switch self {
        case .invalidURL(let source): "Invalid ICE server URL: \(source)"
        case .unsupportedScheme(let source): "Unsupported ICE server scheme: \(source)"
        case .unsupportedQuery(let source): "Unsupported ICE server URL query: \(source)"
        case .unsupportedTransport(let source): "Unsupported ICE server transport: \(source)"
        case .unsupportedTLS(let source): "Secure ICE server transports are not available: \(source)"
        case .resolutionFailed(let host): "Could not resolve ICE server host: \(host)"
        }
    }
}

private enum PeerSessionError: Error, CustomStringConvertible {
    case missingRemoteFingerprint
    case invalidRemoteFingerprint
    case invalidChannelConfiguration
    case insufficientMediaDatagramBudget(Int)

    var description: String {
        switch self {
        case .missingRemoteFingerprint: "Remote SDP has no SHA-256 DTLS fingerprint"
        case .invalidRemoteFingerprint: "Remote SDP has an invalid SHA-256 DTLS fingerprint"
        case .invalidChannelConfiguration: "Data channel reliability must be a non-negative UInt32"
        case .insufficientMediaDatagramBudget(let bytes):
            "Selected ICE datagram budget is too small for SRTP: \(bytes) bytes"
        }
    }
}
