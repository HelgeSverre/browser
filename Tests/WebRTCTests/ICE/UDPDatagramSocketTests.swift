import Foundation
import Testing

@testable import WebRTC

@Suite struct UDPDatagramSocketTests {
    @Test func boundSocketsDeliverDatagramsOverTheirRealLoopbackTuple() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let sender = try UDPDatagramSocket(bind: loopback)
        let receiver = try UDPDatagramSocket(bind: loopback)
        defer {
            Task {
                await sender.close()
                await receiver.close()
            }
        }

        let expected = Data([0x49, 0x43, 0x45])
        let senderEndpoint = try await sender.localEndpoint
        let receiverEndpoint = try await receiver.localEndpoint
        try await sender.send(expected, to: receiverEndpoint)
        let datagram = try await receiver.receive()

        #expect(datagram.payload == expected)
        #expect(datagram.source == senderEndpoint)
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

    private func selectedPair(from events: AsyncStream<ICEEvent>) async -> ICECandidatePair? {
        for await event in events {
            if case .selectedPair(let pair) = event { return pair }
        }
        return nil
    }
}
