import Foundation

/// TURN configuration for an ICE gather. The server endpoint is resolved before this type is created so a
/// host UDP socket can keep ownership of the actual datagram path.
public struct TURNServerConfiguration: Sendable, Hashable {
    public let endpoint: ICEEndpoint
    public let credentials: TURNCredentials?

    public init(endpoint: ICEEndpoint, credentials: TURNCredentials?) {
        self.endpoint = endpoint
        self.credentials = credentials
    }
}

/// One TURN allocation over one ICE host binding. `ICEAgent` creates relay candidates from `allocated` actions
/// and feeds server datagrams into `receive(_:)`; this object owns no socket of its own.
package actor TURNRelaySession {
    package let hostCandidate: ICECandidate
    package let server: ICEEndpoint
    private let transport: any ICEDatagramTransport
    private let client: TURNClient
    private var retransmissionTasks: [STUNTransactionID: Task<Void, Never>] = [:]
    private var allocationRefreshTask: Task<Void, Never>?
    private var permissionRefreshTasks: [ICEEndpoint: Task<Void, Never>] = [:]
    private var channelRefreshTasks: [UInt16: Task<Void, Never>] = [:]

    package init(
        hostCandidate: ICECandidate,
        transport: any ICEDatagramTransport,
        configuration: TURNServerConfiguration
    ) {
        self.hostCandidate = hostCandidate
        server = configuration.endpoint
        self.transport = transport
        client = TURNClient(server: configuration.endpoint, credentials: configuration.credentials)
    }

    package func start() async throws -> [TURNEvent] {
        try await transmit(client.allocate())
        return [.allocationStateChanged(.allocating)]
    }

    package func refresh(lifetime: UInt32? = nil) async throws -> [TURNEvent] {
        try await transmit(client.refresh(lifetime: lifetime))
        return [.allocationStateChanged(.refreshing)]
    }

    package func release() async throws -> [TURNEvent] {
        try await transmit(client.release())
        return [.allocationStateChanged(.refreshing)]
    }

    package func createPermission(for peers: [ICEEndpoint]) async throws {
        try await transmit(client.createPermission(for: peers))
    }

    package func bind(channel: UInt16, to peer: ICEEndpoint) async throws {
        try await transmit(client.bind(channel: channel, to: peer))
    }

    package func send(_ payload: Data, to peer: ICEEndpoint) async throws {
        try await transmit(client.send(payload, to: peer))
    }

    package func receive(_ datagram: Data) async -> [TURNEvent] {
        let result = await client.receive(datagram)
        if let transactionID = result.completedTransaction {
            retransmissionTasks[transactionID]?.cancel()
            retransmissionTasks[transactionID] = nil
        }
        for outbound in result.outbound {
            try? await transmit(outbound)
        }
        scheduleLeaseMaintenance(for: result.events)
        return result.events
    }

    package func close() async {
        let release = await client.close()
        for task in retransmissionTasks.values { task.cancel() }
        retransmissionTasks.removeAll()
        allocationRefreshTask?.cancel()
        allocationRefreshTask = nil
        for task in permissionRefreshTasks.values { task.cancel() }
        permissionRefreshTasks.removeAll()
        for task in channelRefreshTasks.values { task.cancel() }
        channelRefreshTasks.removeAll()
        guard let release else { return }
        await withTaskCancellationHandler {
            try? await transport.send(release.datagram, to: release.destination)
        } onCancel: {
            Task { [transport, release] in
                try? await transport.send(release.datagram, to: release.destination)
            }
        }
    }

    private func transmit(_ outbound: TURNOutbound) async throws {
        try await transport.send(outbound.datagram, to: outbound.destination)
        if let transactionID = outbound.transactionID {
            scheduleRetransmission(for: transactionID)
        }
    }

    /// RFC 8489's UDP transaction timing starts at 500 ms and permits seven retransmissions.
    private func scheduleRetransmission(for transactionID: STUNTransactionID) {
        retransmissionTasks[transactionID]?.cancel()
        retransmissionTasks[transactionID] = Task { [weak self] in
            for attempt in 0..<7 {
                let milliseconds = 500 * (1 << attempt)
                try? await Task.sleep(for: .milliseconds(milliseconds))
                guard !Task.isCancelled, let self, let outbound = await self.client.retransmit(transactionID)
                else {
                    return
                }
                try? await self.transport.send(outbound.datagram, to: outbound.destination)
            }
            guard !Task.isCancelled, let self else { return }
            let events = await self.client.expire(transactionID)
            await self.processExpiredTransaction(transactionID, events: events)
        }
    }

    private func processExpiredTransaction(_ transactionID: STUNTransactionID, events: [TURNEvent]) {
        retransmissionTasks[transactionID] = nil
        scheduleLeaseMaintenance(for: events)
    }

    private func scheduleLeaseMaintenance(for events: [TURNEvent]) {
        for event in events {
            switch event {
            case .allocationCreated(_, let lifetime), .allocationStateChanged(.allocated(_, let lifetime)):
                scheduleAllocationRefresh(after: lifetime)
            case .permissionCreated(let peer):
                schedulePermissionRefresh(for: peer)
            case .channelBound(let channel, let peer):
                schedulePermissionRefresh(for: peer)
                scheduleChannelRefresh(channel, peer: peer)
            case .allocationReleased, .allocationStateChanged(.idle), .allocationStateChanged(.closed):
                allocationRefreshTask?.cancel()
                allocationRefreshTask = nil
            case .authenticationRequired, .received, .serverError, .protocolError,
                .allocationStateChanged(.allocating),
                .allocationStateChanged(.refreshing):
                continue
            }
        }
    }

    /// Refresh at the midpoint of the server-issued lifetime, before expiry rather than on a guessed timer.
    private func scheduleAllocationRefresh(after lifetime: UInt32) {
        allocationRefreshTask?.cancel()
        guard lifetime > 0 else { return }
        allocationRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(lifetime) * 500))
            guard !Task.isCancelled, let self else { return }
            if let outbound = try? await self.client.refresh() {
                try? await self.transmit(outbound)
            }
        }
    }

    /// RFC 8656 permissions last five minutes. Reissue them halfway through their specified lease.
    private func schedulePermissionRefresh(for peer: ICEEndpoint) {
        permissionRefreshTasks[peer]?.cancel()
        permissionRefreshTasks[peer] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(150))
            guard !Task.isCancelled, let self else { return }
            if let outbound = try? await self.client.createPermission(for: [peer]) {
                try? await self.transmit(outbound)
            }
        }
    }

    /// RFC 8656 ChannelBind leases last ten minutes. Keep the selected channel valid at its midpoint.
    private func scheduleChannelRefresh(_ channel: UInt16, peer: ICEEndpoint) {
        channelRefreshTasks[channel]?.cancel()
        channelRefreshTasks[channel] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled, let self else { return }
            if let outbound = try? await self.client.bind(channel: channel, to: peer) {
                try? await self.transmit(outbound)
            }
        }
    }
}

package struct TURNRelaySessionKey: Hashable, Sendable {
    let host: ICECandidate
    let server: ICEEndpoint
}

package enum TURNRoutingAction: Sendable {
    case allocated(TURNRelaySessionKey, relay: ICEEndpoint, lifetime: UInt32)
    case permission(TURNRelaySessionKey, peer: ICEEndpoint)
    case received(TURNRelaySessionKey, payload: Data, peer: ICEEndpoint)
    case failed(TURNRelaySessionKey)
}

package actor TURNRoutingState {
    private var sessions: [TURNRelaySessionKey: TURNRelaySession] = [:]
    private var relaySessionKeys: [ICECandidate: TURNRelaySessionKey] = [:]
    private var permittedPeers: [ICECandidate: Set<ICEEndpoint>] = [:]
    private var pendingPermissions: [ICECandidate: Set<ICEEndpoint>] = [:]
    private var pendingGathering: Set<TURNRelaySessionKey> = []

    package var gatheringComplete: Bool { pendingGathering.isEmpty }

    package func start(configurations: [TURNServerConfiguration], bindings: [ICECandidateTransportBinding])
        async -> [TURNRoutingAction]
    {
        var output: [TURNRoutingAction] = []
        for binding in bindings where binding.candidate.type == .host {
            for configuration in configurations {
                let key = TURNRelaySessionKey(host: binding.candidate, server: configuration.endpoint)
                guard sessions[key] == nil else { continue }
                let session = TURNRelaySession(
                    hostCandidate: binding.candidate,
                    transport: binding.transport,
                    configuration: configuration
                )
                sessions[key] = session
                pendingGathering.insert(key)
                do {
                    output += actions(for: try await session.start(), key: key)
                } catch {
                    pendingGathering.remove(key)
                    output.append(.failed(key))
                }
            }
        }
        return output
    }

    package func receive(_ datagram: Data, source: ICEEndpoint, host: ICECandidate) async
        -> [TURNRoutingAction]
    {
        let matching = sessions.keys.filter { $0.host == host && $0.server == source }
        guard !matching.isEmpty else { return [] }
        var output: [TURNRoutingAction] = []
        for key in matching {
            guard let session = sessions[key] else { continue }
            output += actions(for: await session.receive(datagram), key: key)
        }
        return output
    }

    package func register(relay candidate: ICECandidate, for key: TURNRelaySessionKey) {
        relaySessionKeys[candidate] = key
        permittedPeers[candidate] = []
        pendingPermissions[candidate] = []
    }

    package func requestPermissions(for remotes: [ICECandidate]) async {
        for (relay, key) in relaySessionKeys {
            guard let session = sessions[key] else { continue }
            let allowed = permittedPeers[relay, default: []]
            let waiting = pendingPermissions[relay, default: []]
            let endpoints = remotes.map(\.endpoint).filter { !allowed.contains($0) && !waiting.contains($0) }
            guard !endpoints.isEmpty else { continue }
            pendingPermissions[relay, default: []].formUnion(endpoints)
            do {
                try await session.createPermission(for: endpoints)
            } catch {
                pendingPermissions[relay, default: []].subtract(endpoints)
            }
        }
    }

    package func markPermitted(_ peer: ICEEndpoint, on key: TURNRelaySessionKey) {
        guard let relay = relaySessionKeys.first(where: { $0.value == key })?.key else { return }
        permittedPeers[relay, default: []].insert(peer)
        pendingPermissions[relay, default: []].remove(peer)
    }

    package func relayCandidate(for key: TURNRelaySessionKey) -> ICECandidate? {
        relaySessionKeys.first(where: { $0.value == key })?.key
    }

    /// Returns the UDP peer reached by the host socket for a relay candidate.
    /// A relay's selected remote is reached inside TURN encapsulation, so the
    /// outer path MTU is the host-to-TURN-server route.
    package func server(for relay: ICECandidate) -> ICEEndpoint? {
        guard let key = relaySessionKeys[relay] else { return nil }
        return key.server
    }

    package func mayCheck(local: ICECandidate, remote: ICECandidate) -> Bool {
        guard local.type == .relay else { return true }
        return permittedPeers[local, default: []].contains(remote.endpoint)
    }

    package func send(_ datagram: Data, from relay: ICECandidate, to peer: ICEEndpoint) async throws {
        guard let key = relaySessionKeys[relay], let session = sessions[key] else {
            throw TURNProtocolError.allocationRequired
        }
        try await session.send(datagram, to: peer)
    }

    package func close() async {
        for session in sessions.values { await session.close() }
        sessions.removeAll()
        relaySessionKeys.removeAll()
        permittedPeers.removeAll()
        pendingPermissions.removeAll()
    }

    private func actions(for events: [TURNEvent], key: TURNRelaySessionKey) -> [TURNRoutingAction] {
        events.compactMap { event in
            switch event {
            case .allocationCreated(let relay, let lifetime):
                pendingGathering.remove(key)
                return .allocated(key, relay: relay, lifetime: lifetime)
            case .permissionCreated(let peer): return .permission(key, peer: peer)
            case .received(let payload, let peer): return .received(key, payload: payload, peer: peer)
            case .serverError, .protocolError:
                pendingGathering.remove(key)
                return .failed(key)
            case .allocationStateChanged, .allocationReleased, .channelBound, .authenticationRequired:
                return nil
            }
        }
    }
}
