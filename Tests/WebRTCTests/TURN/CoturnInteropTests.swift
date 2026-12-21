import Foundation
import Testing

@testable import WebRTC

/// Runs only when `BROWSER_COTURN_INTEROP=1`. `BROWSER_TURNSERVER` may override the Homebrew
/// executable path. Coturn is a developer-only interoperability endpoint; it is not a Browser
/// package or runtime dependency.
@Suite("coturn TURN interoperability") struct CoturnInteropTests {
    @Test(.enabled(if: CoturnHarness.isEnabled))
    func authenticatedAllocationAndReleaseUseRealUDP() async throws {
        let server = try await CoturnHarness.start()
        defer { server.stop() }

        let loopback = ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        let transport = try UDPDatagramSocket(bind: loopback)
        let endpoint = try await transport.localEndpoint
        let candidate = ICECandidate(
            foundation: "coturnhost",
            priority: 2_130_706_431,
            endpoint: endpoint,
            type: .host
        )
        let session = TURNRelaySession(
            hostCandidate: candidate,
            transport: transport,
            configuration: TURNServerConfiguration(
                endpoint: server.endpoint,
                credentials: CoturnHarness.credentials
            )
        )
        defer {
            Task {
                await session.close()
                await transport.close()
            }
        }

        _ = try await session.start()
        let allocated = try await receiveEvents(
            from: session,
            on: transport,
            until: { event in
                if case .allocationCreated = event { return true }
                return false
            }
        )
        #expect(
            allocated.contains { event in
                if case .allocationCreated = event { return true }
                return false
            }
        )

        _ = try await session.release()
        let released = try await receiveEvents(
            from: session,
            on: transport,
            until: { $0 == .allocationReleased }
        )
        #expect(released.contains(.allocationReleased))
    }

    @Test(.enabled(if: CoturnHarness.isEnabled))
    func relayOnlyAgentsNominateAndRelayDataThroughCoturn() async throws {
        let server = try await CoturnHarness.start()
        defer { server.stop() }

        let controlling = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "coturncontrol",
                password: "coturncontrolpassword"
            ),
            role: .controlling,
            tieBreaker: 10
        )
        let controlled = ICEAgent(
            localCredentials: ICECredentials(
                usernameFragment: "coturncontrolled",
                password: "coturncontrolledpassword"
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

        let configuration = TURNServerConfiguration(
            endpoint: server.endpoint,
            credentials: CoturnHarness.credentials
        )
        let options = ICEGatheringOptions(
            interfacePolicy: .loopbackOnly,
            candidatePolicy: .relayOnly
        )
        let controllingRelay = Task { await coturnRelayCandidate(from: controlling.events) }
        let controlledRelay = Task { await coturnRelayCandidate(from: controlled.events) }

        try await controlling.startGathering(options: options, turnServers: [configuration])
        try await controlled.startGathering(options: options, turnServers: [configuration])
        let localRelay = try #require(try await coturnWithinFiveSeconds { await controllingRelay.value })
        let remoteRelay = try #require(try await coturnWithinFiveSeconds { await controlledRelay.value })

        try await controlling.setRemoteCredentials(
            ICECredentials(
                usernameFragment: "coturncontrolled",
                password: "coturncontrolledpassword"
            )
        )
        try await controlled.setRemoteCredentials(
            ICECredentials(
                usernameFragment: "coturncontrol",
                password: "coturncontrolpassword"
            )
        )
        let controllingSelection = Task { await coturnSelectedPair(from: controlling.events) }
        let controlledSelection = Task { await coturnSelectedPair(from: controlled.events) }
        try await controlling.addRemoteCandidate(remoteRelay)
        try await controlled.addRemoteCandidate(localRelay)

        let first = try #require(try await coturnWithinFiveSeconds { await controllingSelection.value })
        let second = try #require(try await coturnWithinFiveSeconds { await controlledSelection.value })
        #expect(first.local.type == .relay)
        #expect(first.remote == remoteRelay)
        #expect(second.local.type == .relay)
        #expect(second.remote == localRelay)

        let delivered = Task { await coturnReceivedDatagram(from: controlled.events) }
        let payload = Data([0x43, 0x4F, 0x54, 0x55, 0x52, 0x4E])
        try await controlling.send(payload)
        #expect(try await coturnWithinFiveSeconds { await delivered.value } == payload)
    }
}

private func coturnRelayCandidate(from events: AsyncStream<ICEEvent>) async -> ICECandidate? {
    for await event in events {
        if case .localCandidate(let candidate) = event, candidate.type == .relay {
            return candidate
        }
    }
    return nil
}

private func coturnSelectedPair(from events: AsyncStream<ICEEvent>) async -> ICECandidatePair? {
    for await event in events {
        if case .selectedPair(let pair) = event { return pair }
    }
    return nil
}

private func coturnReceivedDatagram(from events: AsyncStream<ICEEvent>) async -> Data? {
    for await event in events {
        if case .datagram(let payload, _) = event { return payload }
    }
    return nil
}

private func receiveEvents(
    from session: TURNRelaySession,
    on transport: UDPDatagramSocket,
    until matching: @escaping @Sendable (TURNEvent) -> Bool
) async throws -> [TURNEvent] {
    while true {
        let datagram = try await coturnWithinFiveSeconds { try await transport.receive() }
        let events = await session.receive(datagram.payload)
        if events.contains(where: matching) { return events }
    }
}

private func coturnWithinFiveSeconds<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            throw CoturnInteropError.timedOut
        }
        guard let first = try await group.next() else { throw CoturnInteropError.timedOut }
        group.cancelAll()
        return first
    }
}

private enum CoturnInteropError: Error {
    case timedOut
    case turnserverUnavailable
}

private final class CoturnHarness {
    static let credentials = TURNCredentials(username: "browser", password: "turninteroppassword")
    static let isEnabled = ProcessInfo.processInfo.environment["BROWSER_COTURN_INTEROP"] == "1"

    let endpoint: ICEEndpoint
    private let process: Process

    private init(endpoint: ICEEndpoint, process: Process) {
        self.endpoint = endpoint
        self.process = process
    }

    static func start() async throws -> CoturnHarness {
        let executable = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["BROWSER_TURNSERVER"]
                ?? "/opt/homebrew/bin/turnserver"
        )
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CoturnInteropError.turnserverUnavailable
        }
        let port = try await reserveLoopbackPort()
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-n",
            "-L", "127.0.0.1",
            "-E", "127.0.0.1",
            "-p", String(port),
            "-a",
            "-u", "\(credentials.username):\(credentials.password)",
            "-r", "browserturntest",
            "-f",
            "--allow-loopback-peers",
            "--no-tcp",
            "--no-tls",
            "--no-stdout-log",
            "-l", "/dev/null",
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return CoturnHarness(
            endpoint: ICEEndpoint(host: .ipv4(0x7F00_0001), port: port),
            process: process
        )
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }

    private static func reserveLoopbackPort() async throws -> UInt16 {
        let socket = try UDPDatagramSocket(
            bind: ICEEndpoint(host: .ipv4(0x7F00_0001), port: 0)
        )
        let endpoint = try await socket.localEndpoint
        await socket.close()
        return endpoint.port
    }
}
