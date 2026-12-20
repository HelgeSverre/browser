import Foundation
import Testing

@testable import WebRTC

@Suite struct UDPDatagramSocketTests {
    @Test @MainActor func idleSocketsLeaveWorkersAvailableForUnrelatedTasks() throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let sockets = try (0..<(ProcessInfo.processInfo.activeProcessorCount * 2)).map { _ in
            try UDPDatagramSocket(bind: loopback)
        }
        // A timeout on the cooperative pool cannot fire if all its workers are blocked.
        let completed = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { completed.signal() }
        withExtendedLifetime(sockets) {
            #expect(completed.wait(timeout: .now() + 3) == .success)
        }
    }

    @Test func boundSocketsDeliverDatagramsOverTheirRealLoopbackTuple() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let sender = try UDPDatagramSocket(bind: loopback)
        let receiver = try UDPDatagramSocket(bind: loopback)
        let senderEndpoint = try await sender.localEndpoint
        let receiverEndpoint = try await receiver.localEndpoint
        for expected in [Data([0x49, 0x43, 0x45]), Data()] {
            try await sender.send(expected, to: receiverEndpoint)
            let datagram = try await receiver.receive()
            #expect(datagram.payload == expected)
            #expect(datagram.source == senderEndpoint)
        }

        let pending = Task { try await receiver.receive() }
        await receiver.close()
        await #expect(throws: ICETransportError.closed) { try await pending.value }
        await #expect(throws: ICETransportError.closed) {
            try await receiver.send(Data(), to: senderEndpoint)
        }
        await sender.close()
    }

    @Test func hostCandidateGatheringCanIncludeLoopbackOnlyWhenRequested() async throws {
        let candidates = try await ICEHostCandidateGatherer.gather(policy: .includingLoopback)
        #expect(!candidates.isEmpty)
        for binding in candidates { await binding.transport.close() }
    }

    @Test func pairedAgentsAuthenticateCheckNominateAndSelectOneRealUDPRoute() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let controllingSocket = try UDPDatagramSocket(bind: loopback)
        let controlledSocket = try UDPDatagramSocket(bind: loopback)
        let controllingEndpoint = try await controllingSocket.localEndpoint
        let controlledEndpoint = try await controlledSocket.localEndpoint
        let controllingCandidate = ICECandidate(
            foundation: "controlling-host",
            priority: 2_130_706_431,
            endpoint: controllingEndpoint,
            type: .host
        )
        let controlledCandidate = ICECandidate(
            foundation: "controlled-host",
            priority: 2_130_706_430,
            endpoint: controlledEndpoint,
            type: .host
        )
        let controlling = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "controlling",
                password: "controlling-password"
            ),
            role: .controlling,
            tieBreaker: 10
        )
        let controlled = ICEAgent(
            localCredentials: ICECredentials(usernameFragment: "controlled", password: "controlled-password"),
            role: .controlled,
            tieBreaker: 1
        )
        defer {
            Task {
                await controlling.close()
                await controlled.close()
            }
        }

        async let controllingSelection = selectedPair(from: controlling.events)
        async let controlledSelection = selectedPair(from: controlled.events)

        try await controlling.addLocalTransport(controllingSocket, candidate: controllingCandidate)
        try await controlled.addLocalTransport(controlledSocket, candidate: controlledCandidate)
        try await controlling.setRemoteCredentials(
            ICECredentials(usernameFragment: "controlled", password: "controlled-password")
        )
        try await controlled.setRemoteCredentials(
            ICECredentials(usernameFragment: "controlling", password: "controlling-password")
        )
        try await controlling.addRemoteCandidate(controlledCandidate)
        try await controlled.addRemoteCandidate(controllingCandidate)

        let (first, second) = await (controllingSelection, controlledSelection)
        #expect(first?.remote == controlledCandidate)
        #expect(second?.remote == controllingCandidate)
    }

    @Test func pairedAgentsWithSeveralValidRoutesAgreeOnTheNominatedTuple() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let controllingSockets = try [
            UDPDatagramSocket(bind: loopback),
            UDPDatagramSocket(bind: loopback),
        ]
        let controlledSockets = try [
            UDPDatagramSocket(bind: loopback),
            UDPDatagramSocket(bind: loopback),
        ]
        let controllingCandidates = try await candidates(
            for: controllingSockets,
            prefix: "controlling"
        )
        let controlledCandidates = try await candidates(for: controlledSockets, prefix: "controlled")
        let controlling = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "controlling-multi",
                password: "controlling-multi-password"
            ),
            role: .controlling,
            tieBreaker: 10
        )
        let controlled = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "controlled-multi",
                password: "controlled-multi-password"
            ),
            role: .controlled,
            tieBreaker: 1
        )
        defer {
            Task {
                await controlling.close()
                await controlled.close()
            }
        }

        async let controllingSelection = selectedPair(from: controlling.events)
        async let controlledSelection = selectedPair(from: controlled.events)

        for (socket, candidate) in zip(controllingSockets, controllingCandidates) {
            try await controlling.addLocalTransport(socket, candidate: candidate)
        }
        for (socket, candidate) in zip(controlledSockets, controlledCandidates) {
            try await controlled.addLocalTransport(socket, candidate: candidate)
        }
        try await controlling.setRemoteCredentials(
            ICECredentials(usernameFragment: "controlled-multi", password: "controlled-multi-password")
        )
        try await controlled.setRemoteCredentials(
            ICECredentials(usernameFragment: "controlling-multi", password: "controlling-multi-password")
        )
        for candidate in controlledCandidates { try await controlling.addRemoteCandidate(candidate) }
        for candidate in controllingCandidates { try await controlled.addRemoteCandidate(candidate) }

        let controllingPair = try #require(await controllingSelection)
        let controlledPair = try #require(await controlledSelection)
        #expect(controllingPair.local.endpoint == controlledPair.remote.endpoint)
        #expect(controllingPair.remote.endpoint == controlledPair.local.endpoint)
    }

    private func candidates(for sockets: [UDPDatagramSocket], prefix: String) async throws -> [ICECandidate] {
        var candidates: [ICECandidate] = []
        for (index, socket) in sockets.enumerated() {
            candidates.append(
                ICECandidate(
                    foundation: "\(prefix)-\(index)",
                    priority: 2_130_706_431 - UInt32(index),
                    endpoint: try await socket.localEndpoint,
                    type: .host
                )
            )
        }
        return candidates
    }

    private func selectedPair(from events: AsyncStream<ICEEvent>) async -> ICECandidatePair? {
        for await event in events {
            if case .selectedPair(let pair) = event { return pair }
        }
        return nil
    }
}
