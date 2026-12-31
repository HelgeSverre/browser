import Foundation
import Security

public enum ICEAgentError: Error, Sendable, Equatable {
    case closed
    case missingRemoteCredentials
    case noMatchingLocalCandidate
    case noSelectedPair
    case unsupportedRemoteTransport
    case transport(ICETransportError)
}

public enum ICEEvent: Sendable {
    case gatheringStateChanged(ICEGatheringState)
    case localCandidate(ICECandidate)
    case gatheringComplete
    case connectionStateChanged(ICEConnectionState)
    case selectedPair(ICECandidatePair)
    /// Application data received over the selected ICE tuple. The next WebRTC
    /// layer owns its DTLS classification and handshake.
    case datagram(Data, from: ICECandidatePair)
    case error(ICEAgentError)
}

/// Consent scheduling defaults required by RFC 7675. Package-scoped callers
/// can supply an explicit schedule when exercising an otherwise real network
/// path in an integration test; browser connections always use `.standard`.
package struct ICEConsentTiming: Sendable {
    package let interval: Duration
    package let retransmissionInterval: Duration?
    package let maximumRetransmissions: Int
    var expiry: Duration = .seconds(30)

    package init(
        interval: Duration,
        retransmissionInterval: Duration? = nil,
        maximumRetransmissions: Int
    ) {
        self.interval = interval
        self.retransmissionInterval = retransmissionInterval
        self.maximumRetransmissions = maximumRetransmissions
    }

    // RFC 7675 §5.1 uses a randomized five-second probe interval. The
    // 30-second expiry is not the interval between probes. Report a
    // recoverable disconnect after three unanswered requests.
    package static let standard = ICEConsentTiming(interval: .seconds(5), maximumRetransmissions: 2)

    func nextProbeDelay() -> Duration {
        if retransmissionInterval != nil { return interval }
        return interval * Double.random(in: 0.8...1.2)
    }
}

/// RFC 8445 ICE agent. The agent owns UDP bindings and candidate-pair state;
/// it does not know about JavaScript, SDP or DTLS.
public actor ICEAgent {
    public nonisolated let events: AsyncStream<ICEEvent>

    public private(set) var localCredentials: ICECredentials
    public private(set) var role: ICEAgentRole
    public let tieBreaker: UInt64
    public private(set) var gatheringState: ICEGatheringState = .new
    public private(set) var connectionState: ICEConnectionState = .new
    public private(set) var remoteCredentials: ICECredentials?
    public private(set) var localCandidates: [ICECandidate] = []
    public private(set) var remoteCandidates: [ICECandidate] = []
    public private(set) var selectedPair: ICECandidatePair?

    private let eventContinuation: AsyncStream<ICEEvent>.Continuation
    private var bindings: [ICECandidateTransportBinding] = []
    private var receiverTasks: [Task<Void, Never>] = []
    private var checkTasks: [ICECandidatePair: Task<Void, Never>] = [:]
    private var transactions: [STUNTransactionID: ICETransaction] = [:]
    private var serverTransactions: [STUNTransactionID: ServerReflexiveTransaction] = [:]
    private var serverTasks: [STUNTransactionID: Task<Void, Never>] = [:]
    private var checks: [ICECandidatePair: ICECheck] = [:]
    /// A controlling agent nominates one succeeded pair at a time. A
    /// controlled agent selects the first valid USE-CANDIDATE request it
    /// receives, so concurrent regular nominations could otherwise make the
    /// agents select different pairs.
    private var nominatingPair: ICECandidatePair?
    private var consentTask: Task<Void, Never>?
    private var consentExpiryTask: Task<Void, Never>?
    private var consentExpired = false
    private var remoteGatheringComplete = false
    private var turnGatheringPending = false
    private var permittedRelayPeers: [ICECandidate: Set<ICEEndpoint>] = [:]
    private let turnState = TURNRoutingState()
    private let consentTiming: ICEConsentTiming
    private var isClosed = false

    public init(
        localCredentials: ICECredentials,
        role: ICEAgentRole,
        tieBreaker: UInt64? = nil
    ) {
        self.init(
            localCredentials: localCredentials,
            role: role,
            tieBreaker: tieBreaker,
            consentTiming: .standard
        )
    }

    package init(
        localCredentials: ICECredentials,
        role: ICEAgentRole,
        tieBreaker: UInt64? = nil,
        consentTiming: ICEConsentTiming
    ) {
        self.localCredentials = localCredentials
        self.role = role
        self.tieBreaker = tieBreaker ?? Self.randomTieBreaker()
        self.consentTiming = consentTiming
        let stream = AsyncStream<ICEEvent>.makeStream()
        events = stream.stream
        eventContinuation = stream.continuation
    }

    deinit {
        eventContinuation.finish()
        for task in receiverTasks { task.cancel() }
    }

    /// Binds local UDP host candidates. The default excludes loopback so a
    /// normal document does not accidentally publish a loopback-only route.
    public func startGathering(
        policy: ICEInterfacePolicy = .nonLoopback,
        stunServers: [ICEEndpoint] = [],
        turnServers: [TURNServerConfiguration] = []
    ) async throws {
        try await startGathering(
            options: ICEGatheringOptions(interfacePolicy: policy),
            stunServers: stunServers,
            turnServers: turnServers
        )
    }

    public func startGathering(
        options: ICEGatheringOptions = .init(),
        stunServers: [ICEEndpoint] = [],
        turnServers: [TURNServerConfiguration] = []
    ) async throws {
        try requireOpen()
        guard gatheringState == .new else { return }
        gatheringState = .gathering
        emit(.gatheringStateChanged(.gathering))
        do {
            let gathered = try await ICEHostCandidateGatherer.gather(policy: options.interfacePolicy)
            try await addLocalBindings(gathered, publishCandidates: options.candidatePolicy == .all)
            turnGatheringPending = !turnServers.isEmpty
            let turnActions = await turnState.start(configurations: turnServers, bindings: gathered)
            await handleTURNActions(turnActions)
            if options.candidatePolicy == .relayOnly {
                if !turnGatheringPending { finishGathering() }
            } else if stunServers.isEmpty, !turnGatheringPending {
                finishGathering()
            } else {
                for server in stunServers { startServerReflexiveGathering(with: server) }
                finishGatheringIfPossible()
            }
        } catch let error as ICETransportError {
            emit(.error(.transport(error)))
            throw ICEAgentError.transport(error)
        }
    }

    /// Lets an embedder provide an already-bound UDP transport. This keeps the
    /// production packet path real while allowing a profile-owned socket policy.
    public func addLocalTransport(
        _ transport: any ICEDatagramTransport,
        candidate: ICECandidate
    ) async throws {
        try requireOpen()
        let bound = try await transport.localEndpoint
        guard bound == candidate.endpoint else { throw ICEAgentError.noMatchingLocalCandidate }
        try await addLocalBindings([ICECandidateTransportBinding(candidate: candidate, transport: transport)])
    }

    public func setRemoteCredentials(_ credentials: ICECredentials) throws {
        try requireOpen()
        remoteCredentials = credentials
        beginChecksIfPossible()
    }

    public func addRemoteCandidate(_ candidate: ICECandidate) throws {
        try requireOpen()
        guard candidate.transport == .udp else { throw ICEAgentError.unsupportedRemoteTransport }
        guard !remoteCandidates.contains(candidate) else { return }
        remoteCandidates.append(candidate)
        Task { [weak self] in await self?.requestTURNPermissions(for: [candidate]) }
        beginChecksIfPossible()
    }

    public func endOfRemoteCandidates() throws {
        try requireOpen()
        remoteGatheringComplete = true
        beginChecksIfPossible()
        transitionToCompletedIfPossible()
    }

    /// Replaces local credentials and discards the prior nominated route. The
    /// caller signals the new credentials to the peer through SDP.
    public func restart(localCredentials: ICECredentials, role: ICEAgentRole? = nil) throws {
        try requireOpen()
        self.localCredentials = localCredentials
        if let role { self.role = role }
        selectedPair = nil
        remoteCredentials = nil
        remoteCandidates.removeAll()
        remoteGatheringComplete = false
        cancelChecks()
        consentExpired = false
        consentExpiryTask?.cancel()
        consentExpiryTask = nil
        consentTask?.cancel()
        consentTask = nil
        for candidate in permittedRelayPeers.keys { permittedRelayPeers[candidate] = [] }
        transitionConnection(to: .new)

        // Existing host bindings remain usable across an ICE restart. Re-emit
        // them for the new generation so a peer that discarded its checklist
        // can form fresh pairs without replacing the underlying sockets.
        let gatheringWasComplete = gatheringState == .complete
        if gatheringWasComplete {
            gatheringState = .gathering
            emit(.gatheringStateChanged(.gathering))
        }
        for candidate in localCandidates { emit(.localCandidate(candidate)) }
        if gatheringWasComplete { finishGathering() }
    }

    /// Sends a post-ICE datagram only after a nominated tuple exists. This is
    /// the single real packet path used by the DTLS layer.
    public func send(_ datagram: Data) async throws {
        try requireOpen()
        guard let selectedPair else { throw ICEAgentError.noSelectedPair }
        guard let binding = binding(for: selectedPair.local) else {
            throw ICEAgentError.noMatchingLocalCandidate
        }
        do {
            if selectedPair.local.type == .relay {
                try await turnState.send(datagram, from: selectedPair.local, to: selectedPair.remote.endpoint)
            } else {
                try await binding.transport.send(datagram, to: selectedPair.remote.endpoint)
            }
        } catch let error as ICETransportError {
            emit(.error(.transport(error)))
            throw ICEAgentError.transport(error)
        }
    }

    /// Returns the maximum UDP payload for the nominated route. The payload
    /// includes all bytes above UDP, including an SRTP-protected RTP packet.
    /// Relay candidates measure the actual host-to-TURN-server UDP path.
    public func selectedDatagramBudget() async -> ICEDatagramBudget {
        guard let selectedPair else { return .unknown(.noSelectedPair) }
        guard let binding = binding(for: selectedPair.local) else {
            return .unknown(.localTransportUnavailable)
        }
        let destination: ICEEndpoint
        if selectedPair.local.type == .relay {
            guard let server = await turnState.server(for: selectedPair.local) else {
                return .unknown(.relayServerUnavailable)
            }
            destination = server
        } else {
            destination = selectedPair.remote.endpoint
        }
        return await binding.transport.datagramBudget(to: destination)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        for task in receiverTasks { task.cancel() }
        receiverTasks.removeAll()
        cancelChecks()
        cancelServerGathering()
        consentExpiryTask?.cancel()
        consentExpiryTask = nil
        consentTask?.cancel()
        consentTask = nil
        await turnState.close()
        for binding in bindings { await binding.transport.close() }
        bindings.removeAll()
        selectedPair = nil
        transitionConnection(to: .closed)
        eventContinuation.finish()
    }

    private func addLocalBindings(
        _ additions: [ICECandidateTransportBinding],
        publishCandidates: Bool = true
    ) async throws {
        for binding in additions {
            guard !bindings.contains(where: { $0.candidate == binding.candidate }) else { continue }
            bindings.append(binding)
            if publishCandidates {
                localCandidates.append(binding.candidate)
                emit(.localCandidate(binding.candidate))
            }
            startReceiver(for: binding)
        }
        beginChecksIfPossible()
    }

    private func startReceiver(for binding: ICECandidateTransportBinding) {
        let transport = binding.transport
        let candidate = binding.candidate
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let datagram = try await transport.receive()
                    await self?.received(datagram, on: candidate)
                } catch {
                    await self?.transportDidFail(error, candidate: candidate)
                    return
                }
            }
        }
        receiverTasks.append(task)
    }

    private func received(_ datagram: ICEDatagram, on local: ICECandidate) async {
        guard !isClosed else { return }
        let turnActions = await turnState.receive(datagram.payload, source: datagram.source, host: local)
        if !turnActions.isEmpty {
            await handleTURNActions(turnActions)
            return
        }
        if isSTUN(datagram.payload) {
            handleSTUN(datagram.payload, source: datagram.source, local: local)
            return
        }
        // Before selection, arbitrary non-STUN UDP payload is never surfaced.
        guard let selectedPair, selectedPair.local == local, selectedPair.remote.endpoint == datagram.source
        else {
            return
        }
        emit(.datagram(datagram.payload, from: selectedPair))
    }

    private func handleTURNActions(_ actions: [TURNRoutingAction]) async {
        for action in actions {
            switch action {
            case .allocated(let key, let relay, _):
                let candidate = relayCandidate(for: key.host, endpoint: relay)
                await turnState.register(relay: candidate, for: key)
                permittedRelayPeers[candidate] = []
                guard !localCandidates.contains(candidate) else { continue }
                localCandidates.append(candidate)
                emit(.localCandidate(candidate))
                formChecklist()
                await requestTURNPermissions(for: remoteCandidates)
            case .permission(let key, let peer):
                await turnState.markPermitted(peer, on: key)
                if let relay = await turnState.relayCandidate(for: key) {
                    permittedRelayPeers[relay, default: []].insert(peer)
                }
                beginChecksIfPossible()
            case .received(let key, let payload, let peer):
                guard let relay = await turnState.relayCandidate(for: key) else { continue }
                receiveRelayed(payload, from: peer, on: relay)
            case .failed:
                continue
            }
        }
        if await turnState.gatheringComplete {
            turnGatheringPending = false
            finishGatheringIfPossible()
        }
    }

    private func requestTURNPermissions(for candidates: [ICECandidate]) async {
        await turnState.requestPermissions(for: candidates)
    }

    private func receiveRelayed(_ payload: Data, from peer: ICEEndpoint, on local: ICECandidate) {
        if isSTUN(payload) {
            handleSTUN(payload, source: peer, local: local)
            return
        }
        guard let selectedPair, selectedPair.local == local, selectedPair.remote.endpoint == peer else {
            return
        }
        emit(.datagram(payload, from: selectedPair))
    }

    private func relayCandidate(for host: ICECandidate, endpoint: ICEEndpoint) -> ICECandidate {
        let localPreference = (host.priority >> 8) & 0xFFFF
        let priority = (localPreference << 8) | (UInt32(256) - UInt32(host.component))
        return ICECandidate(
            foundation: ICEFoundation.make(["relay", host.foundation, endpoint.description]),
            component: host.component,
            priority: priority,
            endpoint: endpoint,
            type: .relay,
            relatedEndpoint: host.endpoint
        )
    }

    private func transportDidFail(_ error: Error, candidate: ICECandidate) {
        guard !isClosed else { return }
        if let error = error as? ICETransportError { emit(.error(.transport(error))) }
        if selectedPair?.local == candidate { transitionConnection(to: .failed) }
    }

    private func beginChecksIfPossible() {
        guard !isClosed, remoteCredentials != nil, !localCandidates.isEmpty, !remoteCandidates.isEmpty else {
            return
        }
        if connectionState == .new { transitionConnection(to: .checking) }
        formChecklist()
        scheduleNextCheck()
    }

    private enum CheckPurpose: Sendable {
        case connectivity
        case nomination
        case consent
    }

    private enum CheckState: Sendable {
        case waiting
        case inProgress
        case succeeded
        case failed
    }

    private struct ICECheck: Sendable {
        let pair: ICECandidatePair
        var state: CheckState
        var nominated: Bool
    }

    private struct ICETransaction: Sendable {
        let pair: ICECandidatePair
        let purpose: CheckPurpose
        let attempt: Int
    }

    private struct ServerReflexiveTransaction: Sendable {
        let local: ICECandidate
        let server: ICEEndpoint
        let attempt: Int
    }

    private func formChecklist() {
        for local in localCandidates {
            for remote in remoteCandidates where compatible(local, remote) {
                let pair = ICECandidatePair(local: local, remote: remote)
                if checks[pair] == nil {
                    checks[pair] = ICECheck(pair: pair, state: .waiting, nominated: false)
                }
            }
        }
    }

    private func compatible(_ local: ICECandidate, _ remote: ICECandidate) -> Bool {
        local.component == remote.component
            && local.transport == .udp
            && remote.transport == .udp
            && sameAddressFamily(local.endpoint, remote.endpoint)
            && (local.type != .relay || permittedRelayPeers[local, default: []].contains(remote.endpoint))
    }

    private func sameAddressFamily(_ lhs: ICEEndpoint, _ rhs: ICEEndpoint) -> Bool {
        switch (lhs.host, rhs.host) {
        case (.ipv4, .ipv4), (.ipv6, .ipv6): true
        default: false
        }
    }

    private func scheduleNextCheck() {
        guard selectedPair == nil, !isClosed, !consentExpired else { return }

        if startNextNomination() { return }

        guard
            let pair = checks.values
                .filter({ $0.state == .waiting })
                .sorted(by: { pairPriority($0.pair) > pairPriority($1.pair) })
                .first?.pair
        else {
            if checks.values.allSatisfy({ $0.state == .failed }) { transitionConnection(to: .failed) }
            return
        }
        startCheck(for: pair, purpose: .connectivity, attempt: 0)
    }

    /// Starts the next regular nomination, if one is not already in flight.
    /// RFC 8445 regular nomination requires the controlling agent to select a
    /// valid pair with USE-CANDIDATE; keeping this single-flight makes that
    /// selection agree with the controlled peer's first accepted request.
    @discardableResult
    private func startNextNomination() -> Bool {
        guard role == .controlling, selectedPair == nil, nominatingPair == nil,
            let pair = checks.values
                .filter({ $0.state == .succeeded && !$0.nominated })
                .sorted(by: { pairPriority($0.pair) > pairPriority($1.pair) })
                .first?.pair
        else { return false }

        // Set this before writing the STUN request. The controlled peer can
        // process USE-CANDIDATE before the response returns to this agent.
        nominatingPair = pair
        startCheck(for: pair, purpose: .nomination, attempt: 0)
        return true
    }

    private func startCheck(for pair: ICECandidatePair, purpose: CheckPurpose, attempt: Int) {
        guard !isClosed, let binding = binding(for: pair.local),
            let remoteCredentials
        else { return }
        let transactionID = STUNTransactionID()
        let useCandidate = purpose == .nomination
        let request = STUNMessage.bindingRequest(
            transactionID: transactionID,
            username: "\(remoteCredentials.usernameFragment):\(localCredentials.usernameFragment)",
            integrityKey: Data(remoteCredentials.password.utf8),
            useCandidate: useCandidate,
            priority: pair.local.priority,
            iceControlling: role == .controlling ? tieBreaker : nil,
            iceControlled: role == .controlled ? tieBreaker : nil
        )
        guard
            let packet = try? request.encoded(
                integrityKey: Data(remoteCredentials.password.utf8),
                includeFingerprint: true
            )
        else {
            if purpose == .nomination, nominatingPair == pair { nominatingPair = nil }
            checks[pair]?.state = .failed
            scheduleNextCheck()
            return
        }
        transactions[transactionID] = ICETransaction(pair: pair, purpose: purpose, attempt: attempt)
        if purpose != .consent { checks[pair]?.state = .inProgress }
        Task { [weak self, binding, packet, pair, transactionID, purpose, attempt] in
            do {
                guard let self else { return }
                if pair.local.type == .relay {
                    try await self.turnState.send(packet, from: pair.local, to: pair.remote.endpoint)
                } else {
                    try await binding.transport.send(packet, to: pair.remote.endpoint)
                }
                await self.scheduleRetransmission(
                    transactionID: transactionID,
                    pair: pair,
                    purpose: purpose,
                    attempt: attempt
                )
            } catch let error as ICETransportError {
                await self?.transportDidFail(error, candidate: pair.local)
            } catch {
                await self?.checkSendFailed(transactionID)
            }
        }
    }

    private func checkSendFailed(_ id: STUNTransactionID) {
        guard let transaction = transactions.removeValue(forKey: id) else { return }
        checkDidFail(transaction.pair, purpose: transaction.purpose)
    }

    private func scheduleRetransmission(
        transactionID: STUNTransactionID,
        pair: ICECandidatePair,
        purpose: CheckPurpose,
        attempt: Int
    ) {
        guard transactions[transactionID] != nil, !isClosed else { return }
        let timing = consentTiming
        let task = Task { [weak self] in
            let delay: Duration
            if purpose == .consent {
                // Each follow-up uses a fresh transaction ID in startCheck.
                delay = timing.retransmissionInterval ?? timing.nextProbeDelay()
            } else {
                // RFC 8445's initial RTO is 500 ms. The maximum of seven
                // retries is the protocol's retransmission bound, not a
                // product limit.
                let shift = min(attempt, 6)
                delay = .milliseconds(500 * (1 << shift))
            }
            try? await Task.sleep(for: delay)
            await self?.retransmit(
                transactionID: transactionID,
                pair: pair,
                purpose: purpose,
                attempt: attempt
            )
        }
        checkTasks[pair]?.cancel()
        checkTasks[pair] = task
    }

    private func retransmit(
        transactionID: STUNTransactionID,
        pair: ICECandidatePair,
        purpose: CheckPurpose,
        attempt: Int
    ) {
        guard transactions.removeValue(forKey: transactionID) != nil, !isClosed else { return }
        let maximumAttempts = purpose == .consent ? consentTiming.maximumRetransmissions : 7
        guard attempt < maximumAttempts else {
            checkDidFail(pair, purpose: purpose)
            return
        }
        startCheck(for: pair, purpose: purpose, attempt: attempt + 1)
    }

    private func checkDidFail(_ pair: ICECandidatePair, purpose: CheckPurpose) {
        checkTasks[pair]?.cancel()
        checkTasks[pair] = nil
        if purpose == .consent {
            transitionConnection(to: .disconnected)
        } else {
            if purpose == .nomination, nominatingPair == pair { nominatingPair = nil }
            checks[pair]?.state = .failed
            scheduleNextCheck()
        }
    }

    private func handleSTUN(_ payload: Data, source: ICEEndpoint, local: ICECandidate) {
        guard let message = try? STUNCodec.decode(payload), message.type.method == 0x001 else { return }
        switch message.type.messageClass {
        case .request:
            handleBindingRequest(message, source: source, local: local)
        case .successResponse:
            handleBindingSuccess(message, source: source, local: local)
        case .errorResponse:
            handleBindingError(message, source: source, local: local)
        case .indication:
            break
        }
    }

    private func handleBindingRequest(_ message: STUNMessage, source: ICEEndpoint, local: ICECandidate) {
        guard let remoteCredentials, validInboundUsername(message, remoteCredentials: remoteCredentials),
            (try? message.validate(integrityKey: Data(localCredentials.password.utf8), requireIntegrity: true))
                != nil
        else { return }
        guard resolveRoleConflict(message, source: source, local: local) else { return }
        guard
            let priority = message.attributes.compactMap({ attribute -> UInt32? in
                if case .priority(let value) = attribute { return value }
                return nil
            }).first
        else { return }
        let remote = remoteCandidate(for: source, priority: priority, component: local.component)
        let pair = ICECandidatePair(local: local, remote: remote)
        if checks[pair] == nil { checks[pair] = ICECheck(pair: pair, state: .succeeded, nominated: false) }
        sendBindingSuccess(for: message, source: source, using: local)
        let nominated = message.attributes.contains {
            if case .useCandidate = $0 { return true }
            return false
        }
        if nominated, role == .controlled {
            checks[pair]?.nominated = true
            select(pair)
        } else if selectedPair == nil {
            scheduleNextCheck()
        }
    }

    private func handleBindingSuccess(_ message: STUNMessage, source: ICEEndpoint, local: ICECandidate) {
        if let transaction = serverTransactions[message.transactionID], source == transaction.server,
            (try? message.validatedMappedAddress(requireFingerprint: true)) != nil
        {
            serverTransactions[message.transactionID] = nil
            serverTasks[message.transactionID]?.cancel()
            serverTasks[message.transactionID] = nil
            handleServerReflexiveSuccess(message, transaction: transaction, source: source)
            finishGatheringIfPossible()
            return
        }
        guard let transaction = transactions[message.transactionID],
            transaction.pair.local == local,
            transaction.pair.remote.endpoint == source, let remoteCredentials,
            (try? message.validate(
                integrityKey: Data(remoteCredentials.password.utf8),
                requireIntegrity: true,
                requireFingerprint: true
            )) != nil
        else { return }
        transactions[message.transactionID] = nil
        checkTasks[transaction.pair]?.cancel()
        checkTasks[transaction.pair] = nil
        switch transaction.purpose {
        case .connectivity:
            checks[transaction.pair]?.state = .succeeded
            scheduleNextCheck()
        case .nomination:
            guard nominatingPair == transaction.pair else { return }
            nominatingPair = nil
            checks[transaction.pair]?.state = .succeeded
            checks[transaction.pair]?.nominated = true
            select(transaction.pair)
        case .consent:
            refreshConsent(for: transaction.pair)
            if connectionState == .disconnected { transitionConnection(to: .connected) }
        }
    }

    private func handleBindingError(_ message: STUNMessage, source: ICEEndpoint, local: ICECandidate) {
        if let transaction = serverTransactions[message.transactionID], source == transaction.server,
            (try? message.validate(requireFingerprint: true)) != nil
        {
            serverTransactions[message.transactionID] = nil
            serverTasks[message.transactionID]?.cancel()
            serverTasks[message.transactionID] = nil
            finishGatheringIfPossible()
            return
        }
        guard let transaction = transactions[message.transactionID],
            transaction.pair.local == local,
            transaction.pair.remote.endpoint == source, let remoteCredentials,
            (try? message.validate(
                integrityKey: Data(remoteCredentials.password.utf8),
                requireIntegrity: true,
                requireFingerprint: true
            )) != nil
        else { return }
        transactions[message.transactionID] = nil
        let isRoleConflict = message.attributes.contains { attribute in
            if case .errorCode(let error) = attribute { return error.code == 487 }
            return false
        }
        if isRoleConflict {
            role = role == .controlling ? .controlled : .controlling
            cancelChecks()
            beginChecksIfPossible()
            return
        }
        checkDidFail(transaction.pair, purpose: transaction.purpose)
    }

    private func validInboundUsername(_ message: STUNMessage, remoteCredentials: ICECredentials) -> Bool {
        let expected = "\(localCredentials.usernameFragment):\(remoteCredentials.usernameFragment)"
        return message.attributes.contains { attribute in
            if case .username(let value) = attribute { return value == expected }
            return false
        }
    }

    private func resolveRoleConflict(_ message: STUNMessage, source: ICEEndpoint, local: ICECandidate) -> Bool
    {
        let remoteControlling = message.attributes.compactMap { attribute -> UInt64? in
            if case .iceControlling(let value) = attribute { return value }
            return nil
        }.first
        let remoteControlled = message.attributes.compactMap { attribute -> UInt64? in
            if case .iceControlled(let value) = attribute { return value }
            return nil
        }.first
        guard (remoteControlling != nil) != (remoteControlled != nil) else { return false }
        let rejected: Bool
        let roleChanged: Bool
        if role == .controlling, let remoteControlling {
            rejected = remoteControlling < tieBreaker
            roleChanged = !rejected
            if roleChanged { role = .controlled }
        } else if role == .controlled, let remoteControlled {
            rejected = remoteControlled >= tieBreaker
            roleChanged = !rejected
            if roleChanged { role = .controlling }
        } else {
            rejected = remoteControlling != nil && remoteControlled != nil
            roleChanged = false
        }
        if rejected {
            sendRoleConflict(for: message, source: source, using: local)
            return false
        }
        if roleChanged {
            cancelChecks()
            beginChecksIfPossible()
        }
        return true
    }

    private func sendRoleConflict(for request: STUNMessage, source: ICEEndpoint, using local: ICECandidate) {
        guard let binding = binding(for: local),
            let error = try? STUNErrorCode(code: 487, reason: "Role Conflict")
        else { return }
        let response = STUNMessage(
            type: .bindingError,
            transactionID: request.transactionID,
            attributes: [.errorCode(error)]
        )
        guard
            let packet = try? response.encoded(
                integrityKey: Data(localCredentials.password.utf8),
                includeFingerprint: true
            )
        else { return }
        Task { [weak self, binding, packet, source, local] in
            guard let self else { return }
            if local.type == .relay {
                try? await self.turnState.send(packet, from: local, to: source)
            } else {
                try? await binding.transport.send(packet, to: source)
            }
        }
    }

    private func sendBindingSuccess(for request: STUNMessage, source: ICEEndpoint, using local: ICECandidate)
    {
        guard let binding = binding(for: local), let address = stunAddress(source) else { return }
        let response = STUNMessage(
            type: .bindingSuccess,
            transactionID: request.transactionID,
            attributes: [.xorMappedAddress(address)]
        )
        guard
            let packet = try? response.encoded(
                integrityKey: Data(localCredentials.password.utf8),
                includeFingerprint: true
            )
        else { return }
        Task { [weak self, binding, packet, source, local] in
            guard let self else { return }
            if local.type == .relay {
                try? await self.turnState.send(packet, from: local, to: source)
            } else {
                try? await binding.transport.send(packet, to: source)
            }
        }
    }

    private func remoteCandidate(for endpoint: ICEEndpoint, priority: UInt32, component: UInt16)
        -> ICECandidate
    {
        if let candidate = remoteCandidates.first(where: {
            $0.endpoint == endpoint && $0.component == component
        }) {
            return candidate
        }
        let candidate = ICECandidate(
            foundation: ICEFoundation.make(["prflx", endpoint.description, String(component)]),
            component: component,
            priority: priority,
            endpoint: endpoint,
            type: .peerReflexive
        )
        remoteCandidates.append(candidate)
        return candidate
    }

    private func select(_ pair: ICECandidatePair) {
        guard !consentExpired else { return }
        if let selectedPair {
            // RFC 8445 requires a regular controlling agent to nominate only
            // one pair. Legacy peers can still nominate more than one; a
            // controlled agent that accepts those requests uses the
            // highest-priority nominated pair at both endpoints.
            guard pairPriority(pair) > pairPriority(selectedPair) else { return }
        }
        selectedPair = pair
        cancelChecks()
        transitionConnection(to: .connected)
        emit(.selectedPair(pair))
        refreshConsent(for: pair)
        startConsentChecks(for: pair)
        transitionToCompletedIfPossible()
    }

    // Only selection or an authenticated response to our own probe extends
    // the deadline. Unsolicited inbound traffic cannot keep a dead call alive.
    private func refreshConsent(for pair: ICECandidatePair) {
        consentExpiryTask?.cancel()
        let deadline = ContinuousClock.now.advanced(by: consentTiming.expiry)
        consentExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch { return }
            await self?.expireConsent(for: pair)
        }
    }

    private func expireConsent(for pair: ICECandidatePair) {
        guard !Task.isCancelled, selectedPair == pair, !isClosed else { return }
        consentExpired = true
        selectedPair = nil
        consentTask?.cancel()
        consentTask = nil
        consentExpiryTask = nil
        cancelChecks()
        transitionConnection(to: .failed)
    }

    private func startConsentChecks(for pair: ICECandidatePair) {
        consentTask?.cancel()
        let timing = consentTiming
        consentTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: timing.nextProbeDelay())
                } catch { return }
                await self?.startConsentCheck(for: pair)
            }
        }
    }

    private func startConsentCheck(for pair: ICECandidatePair) {
        guard selectedPair == pair, !isClosed else { return }
        guard !transactions.values.contains(where: { $0.pair == pair && $0.purpose == .consent }) else {
            return
        }
        startCheck(for: pair, purpose: .consent, attempt: 0)
    }

    private func cancelChecks() {
        for task in checkTasks.values { task.cancel() }
        checkTasks.removeAll()
        transactions.removeAll()
        checks.removeAll()
        nominatingPair = nil
    }

    private func cancelServerGathering() {
        for task in serverTasks.values { task.cancel() }
        serverTasks.removeAll()
        serverTransactions.removeAll()
    }

    private func binding(for candidate: ICECandidate) -> ICECandidateTransportBinding? {
        if let exact = bindings.first(where: { $0.candidate == candidate }) { return exact }
        guard let relatedEndpoint = candidate.relatedEndpoint else { return nil }
        return bindings.first(where: {
            $0.candidate.endpoint == relatedEndpoint && $0.candidate.component == candidate.component
        })
    }

    private func startServerReflexiveGathering(with server: ICEEndpoint) {
        for binding in bindings {
            startServerReflexiveRequest(local: binding.candidate, server: server, attempt: 0)
        }
    }

    private func startServerReflexiveRequest(local: ICECandidate, server: ICEEndpoint, attempt: Int) {
        guard let binding = binding(for: local) else { return }
        let transactionID = STUNTransactionID()
        let request = STUNMessage(type: .bindingRequest, transactionID: transactionID)
        guard let packet = try? request.encoded(includeFingerprint: true) else { return }
        serverTransactions[transactionID] = ServerReflexiveTransaction(
            local: local,
            server: server,
            attempt: attempt
        )
        Task { [weak self, binding, packet, server, transactionID, local, attempt] in
            do {
                try await binding.transport.send(packet, to: server)
                await self?.scheduleServerRetransmission(
                    transactionID: transactionID,
                    local: local,
                    server: server,
                    attempt: attempt
                )
            } catch {
                await self?.serverRequestDidFail(transactionID)
            }
        }
    }

    private func scheduleServerRetransmission(
        transactionID: STUNTransactionID,
        local: ICECandidate,
        server: ICEEndpoint,
        attempt: Int
    ) {
        guard serverTransactions[transactionID] != nil, !isClosed else { return }
        serverTasks[transactionID] = Task { [weak self] in
            let shift = min(attempt, 6)
            try? await Task.sleep(for: .milliseconds(500 * (1 << shift)))
            await self?.retransmitServerRequest(
                transactionID: transactionID,
                local: local,
                server: server,
                attempt: attempt
            )
        }
    }

    private func retransmitServerRequest(
        transactionID: STUNTransactionID,
        local: ICECandidate,
        server: ICEEndpoint,
        attempt: Int
    ) {
        guard serverTransactions.removeValue(forKey: transactionID) != nil else { return }
        serverTasks[transactionID] = nil
        guard attempt < 7 else {
            finishGatheringIfPossible()
            return
        }
        startServerReflexiveRequest(local: local, server: server, attempt: attempt + 1)
    }

    private func serverRequestDidFail(_ transactionID: STUNTransactionID) {
        serverTransactions[transactionID] = nil
        serverTasks[transactionID]?.cancel()
        serverTasks[transactionID] = nil
        finishGatheringIfPossible()
    }

    private func handleServerReflexiveSuccess(
        _ message: STUNMessage,
        transaction: ServerReflexiveTransaction,
        source: ICEEndpoint
    ) {
        guard source == transaction.server,
            let address = try? message.validatedMappedAddress(), let endpoint = iceEndpoint(address)
        else { return }
        guard (1...256).contains(transaction.local.component) else { return }
        let localPreference = (transaction.local.priority >> 8) & 0xFFFF
        let priority =
            (UInt32(100) << 24) | (localPreference << 8)
            | (UInt32(256) - UInt32(transaction.local.component))
        let candidate = ICECandidate(
            foundation: ICEFoundation.make([
                "srflx", transaction.local.foundation, endpoint.description,
            ]),
            component: transaction.local.component,
            priority: priority,
            endpoint: endpoint,
            type: .serverReflexive,
            relatedEndpoint: transaction.local.endpoint
        )
        guard !localCandidates.contains(candidate) else { return }
        localCandidates.append(candidate)
        emit(.localCandidate(candidate))
        formChecklist()
    }

    private func finishGatheringIfPossible() {
        guard gatheringState == .gathering, serverTransactions.isEmpty, !turnGatheringPending else { return }
        finishGathering()
    }

    private func finishGathering() {
        gatheringState = .complete
        emit(.gatheringStateChanged(.complete))
        emit(.gatheringComplete)
        transitionToCompletedIfPossible()
    }

    private func transitionToCompletedIfPossible() {
        guard selectedPair != nil, gatheringState == .complete, remoteGatheringComplete else { return }
        transitionConnection(to: .completed)
    }

    private func iceEndpoint(_ address: STUNAddress) -> ICEEndpoint? {
        switch address.family {
        case .ipv4:
            guard address.address.count == 4 else { return nil }
            let value = address.address.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return ICEEndpoint(host: .ipv4(value), port: address.port)
        case .ipv6:
            guard address.address.count == 16 else { return nil }
            return ICEEndpoint(host: .ipv6(address.address, scopeID: 0), port: address.port)
        }
    }

    private func pairPriority(_ pair: ICECandidatePair) -> UInt64 {
        let controlling = role == .controlling ? pair.local.priority : pair.remote.priority
        let controlled = role == .controlling ? pair.remote.priority : pair.local.priority
        let lower = min(controlling, controlled)
        let higher = max(controlling, controlled)
        return (UInt64(lower) << 32) + (UInt64(higher) << 1) + (controlling > controlled ? 1 : 0)
    }

    private func isSTUN(_ packet: Data) -> Bool {
        packet.count >= 20
            && packet[0] & 0xC0 == 0
            && packet.rtcUInt32(at: 4) == STUNCodec.magicCookie
    }

    private func stunAddress(_ endpoint: ICEEndpoint) -> STUNAddress? {
        switch endpoint.host {
        case .ipv4(let value):
            return try? STUNAddress(
                family: .ipv4,
                port: endpoint.port,
                address: [
                    UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                    UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
                ]
            )
        case .ipv6(let address, _):
            return try? STUNAddress(family: .ipv6, port: endpoint.port, address: address)
        case .hostname:
            return nil
        }
    }

    private func transitionConnection(to next: ICEConnectionState) {
        guard connectionState != next else { return }
        connectionState = next
        emit(.connectionStateChanged(next))
    }

    private func emit(_ event: ICEEvent) {
        eventContinuation.yield(event)
    }

    private func requireOpen() throws {
        guard !isClosed else { throw ICEAgentError.closed }
    }

    private static func randomTieBreaker() -> UInt64 {
        var value: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &value) { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        return value
    }
}
