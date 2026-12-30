import Foundation
import Testing

@testable import WebRTC

@Suite("ICE consent recovery")
struct ICEConsentRecoveryTests {
    @Test func defaultProbesDetectAnUnresponsivePeerBeforeConsentExpires() {
        let timing = ICEConsentTiming.standard
        var delay = timing.nextProbeDelay()
        #expect((Duration.seconds(4)...Duration.seconds(6)).contains(delay))
        for _ in 0...timing.maximumRetransmissions {
            let timeout = timing.retransmissionInterval ?? timing.nextProbeDelay()
            #expect((Duration.seconds(4)...Duration.seconds(6)).contains(timeout))
            delay += timeout
        }
        #expect(delay < .seconds(30))
    }

    @Test(.timeLimit(.minutes(1)))
    func realUDPConsentLossDisconnectsThenRestoresTheSelectedRoute() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let controllingSocket = try UDPDatagramSocket(bind: loopback)
        let controlledSocket = try UDPDatagramSocket(bind: loopback)
        let controllingEndpoint = try await controllingSocket.localEndpoint
        let controlledEndpoint = try await controlledSocket.localEndpoint
        let bridge = try await ConsentDatagramBridge(
            controllingEndpoint: controllingEndpoint,
            controlledEndpoint: controlledEndpoint
        )
        await bridge.start()
        let controllingRemoteEndpoint = try await bridge.controllingRemoteEndpoint
        let controlledRemoteEndpoint = try await bridge.controlledRemoteEndpoint
        var timing = ICEConsentTiming(
            interval: .milliseconds(50),
            retransmissionInterval: .milliseconds(50),
            maximumRetransmissions: 0
        )
        timing.expiry = .milliseconds(800)
        let controllingCredentials = ICECredentials(
            usernameFragment: "controlling",
            password: "controlling-password"
        )
        let controlledCredentials = ICECredentials(
            usernameFragment: "controlled",
            password: "controlled-password"
        )
        let controlling = ICEAgent(
            localCredentials: controllingCredentials,
            role: .controlling,
            tieBreaker: 10,
            consentTiming: timing
        )
        let controlled = ICEAgent(
            localCredentials: controlledCredentials,
            role: .controlled,
            tieBreaker: 1,
            consentTiming: timing
        )
        let (events, output) = AsyncStream<ConsentEvent>.makeStream()
        let observers = [
            observe(controlling.events, side: .controlling, output: output),
            observe(controlled.events, side: .controlled, output: output),
        ]
        defer {
            for observer in observers { observer.cancel() }
            output.finish()
            Task {
                await controlling.close()
                await controlled.close()
                await bridge.close()
            }
        }

        try await controlling.addLocalTransport(
            controllingSocket,
            candidate: candidate(named: "controlling", endpoint: controllingEndpoint)
        )
        try await controlled.addLocalTransport(
            controlledSocket,
            candidate: candidate(named: "controlled", endpoint: controlledEndpoint)
        )
        try await controlling.setRemoteCredentials(controlledCredentials)
        try await controlled.setRemoteCredentials(controllingCredentials)
        try await controlling.addRemoteCandidate(
            candidate(named: "controlled-via-bridge", endpoint: controllingRemoteEndpoint)
        )
        try await controlled.addRemoteCandidate(
            candidate(named: "controlling-via-bridge", endpoint: controlledRemoteEndpoint)
        )

        try await waitForState(.connected, from: [.controlling, .controlled], events: events)
        await bridge.pause()
        try await waitForState(.disconnected, from: [.controlling, .controlled], events: events)
        await bridge.resume()
        try await waitForState(.connected, from: [.controlling, .controlled], events: events)
        await bridge.pause()
        try await waitForState(.failed, from: [.controlling, .controlled], events: events)
        #expect(await controlling.selectedPair == nil)
        #expect(await controlled.selectedPair == nil)
    }

    private func candidate(named foundation: String, endpoint: ICEEndpoint) -> ICECandidate {
        ICECandidate(
            foundation: foundation,
            priority: 2_130_706_431,
            endpoint: endpoint,
            type: .host
        )
    }

    private func observe(
        _ source: AsyncStream<ICEEvent>,
        side: ConsentPeerSide,
        output: AsyncStream<ConsentEvent>.Continuation
    ) -> Task<Void, Never> {
        Task {
            for await event in source {
                if case .connectionStateChanged(let state) = event {
                    output.yield(.init(side: side, state: state))
                }
            }
        }
    }

    private func waitForState(
        _ expected: ICEConnectionState,
        from peers: Set<ConsentPeerSide>,
        events: AsyncStream<ConsentEvent>
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var observed = Set<ConsentPeerSide>()
                for await event in events {
                    guard event.state == expected else { continue }
                    observed.insert(event.side)
                    if observed == peers { return }
                }
                throw ConsentRecoveryFailure.eventStreamEnded
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw ConsentRecoveryFailure.timedOut
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }
}

private enum ConsentPeerSide: Sendable, Hashable {
    case controlling
    case controlled
}

private struct ConsentEvent: Sendable {
    let side: ConsentPeerSide
    let state: ICEConnectionState
}

private enum ConsentRecoveryFailure: Error {
    case eventStreamEnded
    case timedOut
}

/// A pair of real UDP sockets placed between two ICE peers. Each socket
/// preserves the source tuple expected by the opposite peer, and forwarding
/// can be paused without replacing either peer's selected route.
private actor ConsentDatagramBridge {
    private let towardControlled: UDPDatagramSocket
    private let towardControlling: UDPDatagramSocket
    private let controllingEndpoint: ICEEndpoint
    private let controlledEndpoint: ICEEndpoint
    private var forwarding = true
    private var tasks: [Task<Void, Never>] = []

    var controllingRemoteEndpoint: ICEEndpoint {
        get async throws { try await towardControlled.localEndpoint }
    }

    var controlledRemoteEndpoint: ICEEndpoint {
        get async throws { try await towardControlling.localEndpoint }
    }

    init(controllingEndpoint: ICEEndpoint, controlledEndpoint: ICEEndpoint) async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        towardControlled = try UDPDatagramSocket(bind: loopback)
        towardControlling = try UDPDatagramSocket(bind: loopback)
        self.controllingEndpoint = controllingEndpoint
        self.controlledEndpoint = controlledEndpoint
    }

    func start() {
        guard tasks.isEmpty else { return }
        tasks = [
            Task { [weak self] in await self?.forwardToControlled() },
            Task { [weak self] in await self?.forwardToControlling() },
        ]
    }

    func pause() { forwarding = false }

    func resume() { forwarding = true }

    func close() async {
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await towardControlled.close()
        await towardControlling.close()
    }

    private func forwardToControlled() async {
        while !Task.isCancelled {
            do {
                let datagram = try await towardControlled.receive()
                guard forwarding else { continue }
                try await towardControlling.send(datagram.payload, to: controlledEndpoint)
            } catch { return }
        }
    }

    private func forwardToControlling() async {
        while !Task.isCancelled {
            do {
                let datagram = try await towardControlling.receive()
                guard forwarding else { continue }
                try await towardControlled.send(datagram.payload, to: controllingEndpoint)
            } catch { return }
        }
    }
}
