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
        for binding in candidates {
            #expect((1...32).contains(binding.candidate.foundation.utf8.count))
            #expect(binding.candidate.foundation.utf8.allSatisfy(isICEFoundationByte))
            #expect(ICEHostCandidateGatherer.isEligibleHostAddress(binding.candidate.endpoint))
            await binding.transport.close()
        }
    }

    @Test func hostCandidateAddressFilterFollowsRFC8445() {
        let ipv4 = ICEEndpoint(host: .ipv4(0xC000_0201), port: 0)
        let globalIPv6 = ICEEndpoint(
            host: .ipv6([0x20, 0x01, 0x0D, 0xB8] + Array(repeating: 0, count: 11) + [1], scopeID: 0),
            port: 0
        )
        let loopbackIPv6 = ICEEndpoint(
            host: .ipv6(Array(repeating: 0, count: 15) + [1], scopeID: 0),
            port: 0
        )
        let prohibited = [
            ICEEndpoint(host: .ipv4(0), port: 0),
            ICEEndpoint(host: .ipv4(0xE000_0001), port: 0),
            ICEEndpoint(host: .ipv4(UInt32.max), port: 0),
            ICEEndpoint(host: .ipv6(Array(repeating: 0, count: 12) + [192, 0, 2, 1], scopeID: 0), port: 0),
            ICEEndpoint(
                host: .ipv6(Array(repeating: 0, count: 10) + [0xFF, 0xFF, 192, 0, 2, 1], scopeID: 0),
                port: 0
            ),
            ICEEndpoint(
                host: .ipv6([0xFE, 0xC0] + Array(repeating: 0, count: 14), scopeID: 0),
                port: 0
            ),
            ICEEndpoint(
                host: .ipv6([0xFE, 0x80] + Array(repeating: 0, count: 14), scopeID: 7),
                port: 0
            ),
            ICEEndpoint(host: .hostname("host.local"), port: 0),
        ]

        #expect(ICEHostCandidateGatherer.isEligibleHostAddress(ipv4))
        #expect(ICEHostCandidateGatherer.isEligibleHostAddress(globalIPv6))
        // The interface policy, rather than address classification, retains
        // explicit loopback-only test and developer configurations.
        #expect(ICEHostCandidateGatherer.isEligibleHostAddress(loopbackIPv6))
        for endpoint in prohibited {
            #expect(!ICEHostCandidateGatherer.isEligibleHostAddress(endpoint))
        }
    }

    @Test func hostCandidateFoundationGroupsPortsByBaseAddress() {
        let base = ICEEndpoint(host: .ipv4(0xC000_0201), port: 0)
        let first = ICEFoundation.hostCandidate(
            interface: "en0",
            endpoint: ICEEndpoint(host: base.host, port: 40_001),
            component: 1
        )
        let second = ICEFoundation.hostCandidate(
            interface: "en0",
            endpoint: ICEEndpoint(host: base.host, port: 40_002),
            component: 1
        )
        let otherBase = ICEFoundation.hostCandidate(
            interface: "en0",
            endpoint: ICEEndpoint(host: .ipv4(0xC000_0202), port: 40_001),
            component: 1
        )

        #expect(first == second)
        #expect(first != otherBase)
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

    @Test func controlledAgentConvergesOnTheHighestPriorityRestartNomination() async throws {
        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let sockets = try [UDPDatagramSocket(bind: loopback), UDPDatagramSocket(bind: loopback)]
        let candidates = try await candidates(for: sockets, prefix: "controlled-restart")
        let initialSocket = try UDPDatagramSocket(bind: loopback)
        let initialEndpoint = try await initialSocket.localEndpoint
        let remoteSocket = try UDPDatagramSocket(bind: loopback)
        let remoteEndpoint = try await remoteSocket.localEndpoint
        let agent = ICEAgent(
            localCredentials: .init(usernameFragment: "initial", password: "initial-password"),
            role: .controlled,
            tieBreaker: 1
        )
        defer {
            Task {
                await agent.close()
                await initialSocket.close()
                await remoteSocket.close()
            }
        }

        for (socket, candidate) in zip(sockets, candidates) {
            try await agent.addLocalTransport(socket, candidate: candidate)
        }
        let initialRemoteCredentials = ICECredentials(
            usernameFragment: "initial-remote",
            password: "initial-remote-password"
        )
        try await agent.setRemoteCredentials(initialRemoteCredentials)
        let initialRequest = try nominationRequest(
            localCredentials: .init(usernameFragment: "initial", password: "initial-password"),
            remoteCredentials: initialRemoteCredentials
        )
        try await initialSocket.send(initialRequest, to: candidates[1].endpoint)
        let initialPair = try #require(
            try await withinOneSecond(
                { await selectedPair(from: agent.events) },
                onTimeout: { await agent.close() }
            )
        )
        #expect(initialPair.local == candidates[1])
        #expect(initialPair.remote.endpoint == initialEndpoint)

        try await agent.restart(
            localCredentials: .init(usernameFragment: "restart", password: "restart-password"),
            role: .controlled
        )
        let remoteCredentials = ICECredentials(
            usernameFragment: "remote",
            password: "remote-password"
        )
        try await agent.setRemoteCredentials(remoteCredentials)

        let lowerFirst = try nominationRequest(
            localCredentials: .init(usernameFragment: "restart", password: "restart-password"),
            remoteCredentials: remoteCredentials
        )
        try await remoteSocket.send(lowerFirst, to: candidates[1].endpoint)
        let lowerPair = try #require(
            try await withinOneSecond(
                { await selectedPair(from: agent.events) },
                onTimeout: { await agent.close() }
            )
        )
        #expect(lowerPair.local == candidates[1])
        #expect(lowerPair.remote.endpoint == remoteEndpoint)

        let higherSecond = try nominationRequest(
            localCredentials: .init(usernameFragment: "restart", password: "restart-password"),
            remoteCredentials: remoteCredentials
        )
        try await remoteSocket.send(higherSecond, to: candidates[0].endpoint)

        let higherPair = try #require(
            try await withinOneSecond(
                { await selectedPair(from: agent.events) },
                onTimeout: { await agent.close() }
            )
        )
        #expect(higherPair.local == candidates[0])
        #expect(higherPair.remote.endpoint == remoteEndpoint)

        // A peer may send on either nominated path. The earlier generation
        // used the same local socket, but its remote endpoint is no longer valid.
        try await initialSocket.send(Data([0x40]), to: candidates[1].endpoint)
        for pair in [lowerPair, higherPair] {
            let payload = Data([0x52, 0x53, 0x54])
            try await remoteSocket.send(payload, to: pair.local.endpoint)
            let received = try #require(
                try await withinOneSecond(
                    { await nextDatagram(from: agent.events) },
                    onTimeout: { await agent.close() }
                )
            )
            #expect(received.payload == payload)
            #expect(received.pair == pair)
            #expect(await agent.selectedPair == higherPair)
        }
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

    private func nextDatagram(from events: AsyncStream<ICEEvent>) async -> (
        payload: Data, pair: ICECandidatePair
    )? {
        for await event in events {
            if case .datagram(let payload, let pair) = event { return (payload, pair) }
        }
        return nil
    }

    private func nominationRequest(
        localCredentials: ICECredentials,
        remoteCredentials: ICECredentials
    ) throws -> Data {
        let request = STUNMessage.bindingRequest(
            transactionID: STUNTransactionID(),
            username: "\(localCredentials.usernameFragment):\(remoteCredentials.usernameFragment)",
            integrityKey: Data(localCredentials.password.utf8),
            useCandidate: true,
            priority: 2_130_706_431,
            iceControlling: 10,
            iceControlled: nil
        )
        return try request.encoded(
            integrityKey: Data(localCredentials.password.utf8),
            includeFingerprint: true
        )
    }

    private func withinOneSecond<Value: Sendable>(
        _ operation: @escaping @Sendable () async -> Value,
        onTimeout: @escaping @Sendable () async -> Void
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                await onTimeout()
                throw UDPTestError.timeout
            }
            let value = try await group.next()!
            group.cancelAll()
            return value
        }
    }

    private enum UDPTestError: Error { case timeout }

    private func isICEFoundationByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
            || (0x61...0x7A).contains(byte) || byte == 0x2B || byte == 0x2F
    }
}
