import Foundation
import Testing

@testable import WebRTC

@Suite("ICE response authentication")
struct ICEAuthenticationTests {
    @Test func forgedSuccessCannotConsumeTheAuthenticatedCheckTransaction() async throws {
        let localEndpoint = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 41_001)
        let remoteEndpoint = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 41_002)
        let transport = InMemoryDatagramTransport(endpoint: localEndpoint)
        let local = ICECandidate(foundation: "local", priority: 100, endpoint: localEndpoint, type: .host)
        let remote = ICECandidate(foundation: "remote", priority: 99, endpoint: remoteEndpoint, type: .host)
        let agent = ICEAgent(
            localCredentials: ICECredentials(usernameFragment: "local", password: "local-password"),
            role: .controlling,
            tieBreaker: 1
        )
        defer { Task { await agent.close() } }

        let connectivityDatagram = Task { await transport.nextOutgoing() }
        try await agent.addLocalTransport(transport, candidate: local)
        try await agent.setRemoteCredentials(
            ICECredentials(usernameFragment: "remote", password: "remote-password")
        )
        try await agent.addRemoteCandidate(remote)

        let connectivity = try STUNCodec.decode(await connectivityDatagram.value)
        let forged = try STUNMessage(
            type: .bindingSuccess,
            transactionID: connectivity.transactionID,
            attributes: [.xorMappedAddress(stunAddress(remoteEndpoint))]
        ).encoded()
        await transport.inject(forged, from: remoteEndpoint)

        let nominationDatagram = Task { await transport.nextOutgoing() }
        let authenticatedConnectivity = try STUNMessage(
            type: .bindingSuccess,
            transactionID: connectivity.transactionID,
            attributes: [.xorMappedAddress(stunAddress(remoteEndpoint))]
        ).encoded(integrityKey: Data("remote-password".utf8), includeFingerprint: true)
        await transport.inject(authenticatedConnectivity, from: remoteEndpoint)

        let nomination = try STUNCodec.decode(try await withinOneSecond { await nominationDatagram.value })
        let selected = Task { await selectedPair(from: agent.events) }
        let authenticatedNomination = try STUNMessage(
            type: .bindingSuccess,
            transactionID: nomination.transactionID,
            attributes: [.xorMappedAddress(stunAddress(remoteEndpoint))]
        ).encoded(integrityKey: Data("remote-password".utf8), includeFingerprint: true)
        await transport.inject(authenticatedNomination, from: remoteEndpoint)

        #expect(
            try await withinOneSecond { await selected.value }
                == ICECandidatePair(local: local, remote: remote)
        )
    }

    private func stunAddress(_ endpoint: ICEEndpoint) throws -> STUNAddress {
        guard case .ipv4(let value) = endpoint.host else { throw TestError.invalidEndpoint }
        return try STUNAddress(
            family: .ipv4,
            port: endpoint.port,
            address: [
                UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
            ]
        )
    }

    private func selectedPair(from events: AsyncStream<ICEEvent>) async -> ICECandidatePair? {
        for await event in events {
            if case .selectedPair(let pair) = event { return pair }
        }
        return nil
    }

    private func withinOneSecond<Value: Sendable>(
        _ operation: @escaping @Sendable () async -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                throw TestError.timeout
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    private enum TestError: Error {
        case invalidEndpoint
        case timeout
    }
}

private actor InMemoryDatagramTransport: ICEDatagramTransport {
    let endpoint: ICEEndpoint
    private let incoming: AsyncThrowingStream<ICEDatagram, Error>
    private let incomingContinuation: AsyncThrowingStream<ICEDatagram, Error>.Continuation
    private let outgoing: AsyncStream<Data>
    private let outgoingContinuation: AsyncStream<Data>.Continuation

    init(endpoint: ICEEndpoint) {
        self.endpoint = endpoint
        let incoming = AsyncThrowingStream<ICEDatagram, Error>.makeStream()
        self.incoming = incoming.stream
        incomingContinuation = incoming.continuation
        let outgoing = AsyncStream<Data>.makeStream()
        self.outgoing = outgoing.stream
        outgoingContinuation = outgoing.continuation
    }

    var localEndpoint: ICEEndpoint {
        get async throws { endpoint }
    }

    func send(_ payload: Data, to destination: ICEEndpoint) async throws {
        outgoingContinuation.yield(payload)
    }

    func receive() async throws -> ICEDatagram {
        for try await datagram in incoming { return datagram }
        throw ICETransportError.closed
    }

    func close() async {
        incomingContinuation.finish()
        outgoingContinuation.finish()
    }

    func inject(_ payload: Data, from source: ICEEndpoint) {
        incomingContinuation.yield(ICEDatagram(payload: payload, source: source))
    }

    func nextOutgoing() async -> Data {
        for await payload in outgoing { return payload }
        return Data()
    }
}
