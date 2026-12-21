import CryptoKit
import Foundation
import Testing

@testable import WebRTC

@Suite("TURN") struct TURNTests {
    @Test("STUN framing preserves TURN allocation attributes and validates integrity")
    func messageRoundTrip() throws {
        let transaction = STUNTransactionID(Array(0...11))
        let key = Data("shared-key".utf8)
        let message = STUNMessage(
            type: try STUNMessageType(method: 0x003, messageClass: .request),
            transactionID: transaction,
            attributes: [.username("user"), .requestedTransport(17)]
        )

        let wire = try message.encoded(integrityKey: key, includeFingerprint: true)
        let decoded = try STUNCodec.decode(wire)

        #expect(decoded.type.method == 0x003)
        #expect(decoded.type.messageClass == .request)
        #expect(decoded.transactionID == transaction)
        #expect(decoded.attributes.contains(.username("user")))
        try decoded.validate(integrityKey: key, requireIntegrity: true, requireFingerprint: true)
    }

    @Test("XOR peer address round-trips for IPv4 and IPv6")
    func xorAddressesRoundTrip() throws {
        let transaction = STUNTransactionID(Array(0...11))
        let ipv4 = try STUNAddress(family: .ipv4, port: 3478, address: [192, 0, 2, 1])
        let ipv6 = try STUNAddress(family: .ipv6, port: 3478, address: Array(0..<16))
        for address in [ipv4, ipv6] {
            let message = STUNMessage(
                type: try STUNMessageType(method: 0x008, messageClass: .request),
                transactionID: transaction,
                attributes: [.xorPeerAddress(address)]
            )
            let decoded = try STUNCodec.decode(try message.encoded())
            #expect(decoded.attributes.contains(.xorPeerAddress(address)))
        }
    }

    @Test("Long-term credentials retry allocation and authenticate accepted response")
    func allocationAuthentication() async throws {
        let server = ICEEndpoint(host: .ipv4(0xC000_0201), port: 3478)
        let client = TURNClient(
            server: server,
            credentials: TURNCredentials(username: "user", password: "pass")
        )
        let first = try await client.allocate()
        let request = try STUNCodec.decode(first.datagram)
        let challenge = STUNMessage(
            type: try STUNMessageType(method: 0x003, messageClass: .errorResponse),
            transactionID: request.transactionID,
            attributes: [
                .errorCode(try STUNErrorCode(code: 401, reason: "Unauthorized")),
                .realm("example.org"),
                .nonce("nonce"),
            ]
        )
        let response = await client.receive(try challenge.encoded(includeFingerprint: true))
        #expect(response.outbound.count == 1)
        let retry = try STUNCodec.decode(response.outbound[0].datagram)
        #expect(retry.attributes.contains(.username("user")))
        #expect(retry.attributes.contains(.realm("example.org")))
        #expect(retry.attributes.contains(.nonce("nonce")))

        let key = Data(Insecure.MD5.hash(data: Data("user:example.org:pass".utf8)))
        let relay = try STUNAddress(family: .ipv4, port: 50000, address: [192, 0, 2, 2])
        let accepted = STUNMessage(
            type: try STUNMessageType(method: 0x003, messageClass: .successResponse),
            transactionID: retry.transactionID,
            attributes: [.xorRelayedAddress(relay), .lifetime(600)]
        )
        let acceptedResult = await client.receive(
            try accepted.encoded(integrityKey: key, includeFingerprint: true)
        )
        #expect(
            acceptedResult.events.contains(
                .allocationCreated(relay: ICEEndpoint(host: .ipv4(0xC000_0202), port: 50000), lifetime: 600)
            )
        )

        let peer = ICEEndpoint(host: .ipv4(0xC000_0203), port: 50_001)
        let permission = try await client.createPermission(for: [peer])
        let permissionRequest = try STUNCodec.decode(permission.datagram)
        let unsignedSuccess = STUNMessage(
            type: try STUNMessageType(method: 0x008, messageClass: .successResponse),
            transactionID: permissionRequest.transactionID
        )
        let rejected = await client.receive(try unsignedSuccess.encoded(includeFingerprint: true))
        #expect(rejected.events.contains(.protocolError(.invalidMessage)))
        #expect(await client.retransmit(permissionRequest.transactionID)?.datagram == permission.datagram)
    }

    @Test("ChannelData accepts aligned UDP padding and close releases allocation")
    func channelDataPaddingAndRelease() async throws {
        let server = ICEEndpoint(host: .ipv4(0xC000_0201), port: 3478)
        let client = TURNClient(server: server, credentials: nil)
        let request = try await client.allocate()
        let allocationRequest = try STUNCodec.decode(request.datagram)
        let relay = try STUNAddress(family: .ipv4, port: 50_000, address: [192, 0, 2, 2])
        let allocated = STUNMessage(
            type: try STUNMessageType(method: 0x003, messageClass: .successResponse),
            transactionID: allocationRequest.transactionID,
            attributes: [.xorRelayedAddress(relay), .lifetime(600)]
        )
        _ = await client.receive(try allocated.encoded(includeFingerprint: true))

        let peer = ICEEndpoint(host: .ipv4(0xC000_0203), port: 50_001)
        let binding = try await client.bind(channel: 0x4000, to: peer)
        let bindRequest = try STUNCodec.decode(binding.datagram)
        let bound = STUNMessage(
            type: try STUNMessageType(method: 0x009, messageClass: .successResponse),
            transactionID: bindRequest.transactionID
        )
        _ = await client.receive(try bound.encoded(includeFingerprint: true))

        let padded = Data([0x40, 0x00, 0, 3, 1, 2, 3, 0])
        let delivered = await client.receive(padded)
        #expect(delivered.events == [.received(Data([1, 2, 3]), from: peer)])

        let release = await client.close()
        #expect(release != nil)
        #expect(try STUNCodec.decode(release!.datagram).type.method == 0x004)
        #expect(await client.allocationState == .closed)
    }

    @Test("Relay sessions issue allocation through their bound host transport")
    func relaySessionUsesHostTransport() async throws {
        let host = ICEEndpoint(host: .ipv4(0xC000_020A), port: 50_100)
        let server = ICEEndpoint(host: .ipv4(0xC000_0201), port: 3478)
        let candidate = ICECandidate(
            foundation: "host-a",
            priority: 2_130_706_431,
            endpoint: host,
            type: .host
        )
        let transport = RecordingDatagramTransport(endpoint: host)
        let session = TURNRelaySession(
            hostCandidate: candidate,
            transport: transport,
            configuration: TURNServerConfiguration(endpoint: server, credentials: nil)
        )

        let events = try await session.start()
        let sent = await transport.sentDatagrams()

        #expect(events == [.allocationStateChanged(.allocating)])
        #expect(sent.count == 1)
        #expect(sent[0].destination == server)
        #expect(try STUNCodec.decode(sent[0].payload).type.method == 0x003)
    }

    @Test("Relay-only agents select a pair through a bound TURN endpoint")
    func relayOnlyAgentsSelectPairThroughTURN() async throws {
        let server = try await LocalTURNEndpoint.start()
        let controlling = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "controllingrelay",
                password: "controllingrelaypassword"
            ),
            role: .controlling,
            tieBreaker: 10
        )
        let controlled = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "controlledrelay",
                password: "controlledrelaypassword"
            ),
            role: .controlled,
            tieBreaker: 1
        )
        defer {
            Task {
                await controlling.close()
                await controlled.close()
                await server.close()
            }
        }

        let configuration = TURNServerConfiguration(endpoint: server.endpoint, credentials: nil)
        let options = ICEGatheringOptions(
            interfacePolicy: .loopbackOnly,
            candidatePolicy: .relayOnly
        )
        let controllingRelay = Task { await relayCandidate(from: controlling.events) }
        let controlledRelay = Task { await relayCandidate(from: controlled.events) }

        try await controlling.startGathering(options: options, turnServers: [configuration])
        try await controlled.startGathering(options: options, turnServers: [configuration])
        let localRelay = try #require(try await withinTwoSeconds { await controllingRelay.value })
        let remoteRelay = try #require(try await withinTwoSeconds { await controlledRelay.value })

        try await controlling.setRemoteCredentials(
            ICECredentials(
                usernameFragment: "controlledrelay",
                password: "controlledrelaypassword"
            )
        )
        try await controlled.setRemoteCredentials(
            ICECredentials(
                usernameFragment: "controllingrelay",
                password: "controllingrelaypassword"
            )
        )
        let controllingSelection = Task { await selectedPair(from: controlling.events) }
        let controlledSelection = Task { await selectedPair(from: controlled.events) }
        try await controlling.addRemoteCandidate(remoteRelay)
        try await controlled.addRemoteCandidate(localRelay)

        let first = try #require(try await withinTwoSeconds { await controllingSelection.value })
        let second = try #require(try await withinTwoSeconds { await controlledSelection.value })
        #expect(first.local.type == .relay)
        #expect(first.remote == remoteRelay)
        #expect(second.local.type == .relay)
        #expect(second.remote == localRelay)

        let delivered = Task { await receivedDatagram(from: controlled.events) }
        let payload = Data([0x52, 0x45, 0x4C, 0x41, 0x59])
        try await controlling.send(payload)
        #expect(try await withinTwoSeconds { await delivered.value } == payload)
    }
}

private func relayCandidate(from events: AsyncStream<ICEEvent>) async -> ICECandidate? {
    for await event in events {
        if case .localCandidate(let candidate) = event, candidate.type == .relay {
            return candidate
        }
    }
    return nil
}

private func selectedPair(from events: AsyncStream<ICEEvent>) async -> ICECandidatePair? {
    for await event in events {
        if case .selectedPair(let pair) = event { return pair }
    }
    return nil
}

private func receivedDatagram(from events: AsyncStream<ICEEvent>) async -> Data? {
    for await event in events {
        if case .datagram(let payload, _) = event { return payload }
    }
    return nil
}

private func withinTwoSeconds<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(2))
            throw TURNProbeError.timedOut
        }
        guard let first = try await group.next() else { throw TURNProbeError.timedOut }
        group.cancelAll()
        return first
    }
}

private enum TURNProbeError: Error {
    case timedOut
}

/// A deliberately small, bound UDP TURN endpoint used only to test the wire boundary. It does
/// not use the production TURN client or routing state, so relay-only ICE must traverse actual
/// socket I/O and TURN Data Indications to select a pair.
private actor LocalTURNEndpoint {
    let endpoint: ICEEndpoint

    private let socket: UDPDatagramSocket
    private var task: Task<Void, Never>?
    private var allocations: [ICEEndpoint: ICEEndpoint] = [:]
    private var allocationHosts: [ICEEndpoint: ICEEndpoint] = [:]
    private var nextRelayPort: UInt16 = 50_000

    private init(socket: UDPDatagramSocket, endpoint: ICEEndpoint) {
        self.socket = socket
        self.endpoint = endpoint
    }

    static func start() async throws -> LocalTURNEndpoint {
        let socket = try UDPDatagramSocket(bind: ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0))
        let endpoint = try await socket.localEndpoint
        let server = LocalTURNEndpoint(socket: socket, endpoint: endpoint)
        await server.beginServing()
        return server
    }

    func close() async {
        task?.cancel()
        task = nil
        await socket.close()
    }

    private func beginServing() {
        task = Task { [weak self] in await self?.serve() }
    }

    private func serve() async {
        while !Task.isCancelled {
            guard let datagram = try? await socket.receive() else { return }
            await handle(datagram)
        }
    }

    private func handle(_ datagram: ICEDatagram) async {
        guard let message = try? STUNCodec.decode(datagram.payload) else { return }
        switch (message.type.method, message.type.messageClass) {
        case (0x003, .request):
            await handleAllocate(message, from: datagram.source)
        case (0x008, .request):
            await sendSuccess(for: message, to: datagram.source)
        case (0x006, .indication):
            await forward(message, from: datagram.source)
        default:
            return
        }
    }

    private func handleAllocate(_ request: STUNMessage, from host: ICEEndpoint) async {
        let relay: ICEEndpoint
        if let existing = allocations[host] {
            relay = existing
        } else {
            relay = ICEEndpoint(host: .ipv4(0x7F00_0001), port: nextRelayPort)
            nextRelayPort &+= 1
            allocations[host] = relay
            allocationHosts[relay] = host
        }
        guard let address = stunAddress(relay) else { return }
        guard let type = try? STUNMessageType(method: 0x003, messageClass: .successResponse) else {
            return
        }
        let response = STUNMessage(
            type: type,
            transactionID: request.transactionID,
            attributes: [.xorRelayedAddress(address), .lifetime(600)]
        )
        await send(response, to: host)
    }

    private func sendSuccess(for request: STUNMessage, to host: ICEEndpoint) async {
        guard let type = try? STUNMessageType(method: request.type.method, messageClass: .successResponse)
        else { return }
        let response = STUNMessage(
            type: type,
            transactionID: request.transactionID
        )
        await send(response, to: host)
    }

    private func forward(_ indication: STUNMessage, from sourceHost: ICEEndpoint) async {
        guard
            let sourceRelay = allocations[sourceHost],
            let peerAddress = indication.attributes.compactMap({ attribute -> STUNAddress? in
                if case .xorPeerAddress(let address) = attribute { return address }
                return nil
            }).first,
            let peerRelay = iceEndpoint(peerAddress),
            let destinationHost = allocationHosts[peerRelay],
            let payload = indication.attributes.compactMap({ attribute -> Data? in
                if case .data(let value) = attribute { return value }
                return nil
            }).first,
            let sourceAddress = stunAddress(sourceRelay)
        else { return }
        guard let type = try? STUNMessageType(method: 0x007, messageClass: .indication) else { return }
        let dataIndication = STUNMessage(
            type: type,
            attributes: [.xorPeerAddress(sourceAddress), .data(payload)]
        )
        await send(dataIndication, to: destinationHost)
    }

    private func send(_ message: STUNMessage, to destination: ICEEndpoint) async {
        guard let packet = try? message.encoded(includeFingerprint: true) else { return }
        try? await socket.send(packet, to: destination)
    }

    private func stunAddress(_ endpoint: ICEEndpoint) -> STUNAddress? {
        guard case .ipv4(let value) = endpoint.host else { return nil }
        return try? STUNAddress(
            family: .ipv4,
            port: endpoint.port,
            address: [
                UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
            ]
        )
    }

    private func iceEndpoint(_ address: STUNAddress) -> ICEEndpoint? {
        guard address.family == .ipv4, address.address.count == 4 else { return nil }
        let value = address.address.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return ICEEndpoint(host: .ipv4(value), port: address.port)
    }
}

private actor RecordingDatagramTransport: ICEDatagramTransport {
    let endpoint: ICEEndpoint
    private var sent: [(payload: Data, destination: ICEEndpoint)] = []

    init(endpoint: ICEEndpoint) {
        self.endpoint = endpoint
    }

    var localEndpoint: ICEEndpoint {
        get async throws { endpoint }
    }

    func send(_ payload: Data, to destination: ICEEndpoint) async throws {
        sent.append((payload, destination))
    }

    func receive() async throws -> ICEDatagram {
        throw ICETransportError.closed
    }

    func close() async {}

    func sentDatagrams() -> [(payload: Data, destination: ICEEndpoint)] {
        sent
    }
}
