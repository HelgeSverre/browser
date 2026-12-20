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
