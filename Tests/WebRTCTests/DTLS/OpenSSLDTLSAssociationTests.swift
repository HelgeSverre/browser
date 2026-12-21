import CWebRTCDTLS
import Foundation
import Testing

@testable import WebRTC

@Suite("OpenSSL WebRTC DTLS")
struct OpenSSLDTLSAssociationTests {
    @Test("accepts legacy WebRTC peers without an ALPN selection")
    func acceptsLegacyALPNAbsenceButRejectsAnUnrelatedProtocol() {
        #expect(rtc_dtls_is_compatible_webrtc_alpn(nil, 0))
        let webRTC = Array("webrtc".utf8)
        let other = Array("other".utf8)
        #expect(
            webRTC.withUnsafeBufferPointer {
                rtc_dtls_is_compatible_webrtc_alpn($0.baseAddress, $0.count)
            }
        )
        #expect(
            !other.withUnsafeBufferPointer {
                rtc_dtls_is_compatible_webrtc_alpn($0.baseAddress, $0.count)
            }
        )
    }

    @Test func authenticatedPeersHandshakeAndDeliverApplicationData() async throws {
        let clientIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let serverIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let relay = DTLSRelay()
        let client = try OpenSSLDTLSAssociation(
            identity: clientIdentity,
            role: .client,
            remoteFingerprint: fingerprintBytes(serverIdentity),
            sendDatagram: { try await relay.sendToServer($0) }
        )
        let server = try OpenSSLDTLSAssociation(
            identity: serverIdentity,
            role: .server,
            remoteFingerprint: fingerprintBytes(clientIdentity),
            sendDatagram: { try await relay.sendToClient($0) }
        )
        await relay.install(client: client, server: server)
        var serverEvents = server.events.makeAsyncIterator()

        #expect(await client.peerCertificate() == nil)
        try await server.start()
        try await client.start()

        #expect(await client.state == .connected)
        #expect(await server.state == .connected)
        #expect(await client.peerCertificate() == serverIdentity.certificateDER)
        #expect(await server.peerCertificate() == clientIdentity.certificateDER)
        let clientSRTP = try await client.exportSRTPKeyingMaterial()
        let serverSRTP = try await server.exportSRTPKeyingMaterial()
        #expect(clientSRTP.profile == .aes128CMHMACSHA1_80)
        #expect(clientSRTP.profile == serverSRTP.profile)
        #expect(clientSRTP.localKeys(for: .client) == serverSRTP.remoteKeys(for: .server))
        #expect(clientSRTP.remoteKeys(for: .client) == serverSRTP.localKeys(for: .server))

        let message = Data("payload through authenticated DTLS".utf8)
        try await client.sendApplicationData(message)
        while let event = await serverEvents.next() {
            if case .applicationData(let received) = event {
                #expect(received == message)
                return
            }
        }
        Issue.record("DTLS event stream ended before application data arrived")
    }

    @Test func aMismatchedFingerprintRejectsThePeerCertificate() async throws {
        let clientIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let serverIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let wrongIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let relay = DTLSRelay()
        let client = try OpenSSLDTLSAssociation(
            identity: clientIdentity,
            role: .client,
            remoteFingerprint: fingerprintBytes(wrongIdentity),
            sendDatagram: { try await relay.sendToServer($0) }
        )
        let server = try OpenSSLDTLSAssociation(
            identity: serverIdentity,
            role: .server,
            remoteFingerprint: fingerprintBytes(clientIdentity),
            sendDatagram: { try await relay.sendToClient($0) }
        )
        await relay.install(client: client, server: server)

        try await server.start()
        await #expect(throws: RTCDTLSError.self) {
            try await client.start()
        }
        #expect(await client.state == .failed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aPeerCloseNotifyClosesTheReceivingAssociation() async throws {
        let clientIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let serverIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let relay = DTLSRelay()
        let client = try OpenSSLDTLSAssociation(
            identity: clientIdentity,
            role: .client,
            remoteFingerprint: fingerprintBytes(serverIdentity),
            sendDatagram: { try await relay.sendToServer($0) }
        )
        let server = try OpenSSLDTLSAssociation(
            identity: serverIdentity,
            role: .server,
            remoteFingerprint: fingerprintBytes(clientIdentity),
            sendDatagram: { try await relay.sendToClient($0) }
        )
        await relay.install(client: client, server: server)
        var serverEvents = server.events.makeAsyncIterator()

        try await server.start()
        try await client.start()
        await relay.deliverSubsequentDatagramsAsynchronously()
        await client.close()

        while let event = await serverEvents.next() {
            if case .closed = event {
                #expect(await server.state == .closed)
                return
            }
        }
        Issue.record("DTLS event stream ended before a peer close notification")
    }

    @Test func retransmitsAHandshakeFlightAfterDatagramLoss() async throws {
        let clientIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let serverIdentity = try RTCDTLSIdentity.makeEphemeral(validFor: .seconds(60))
        let relay = DTLSRelay()
        let client = try OpenSSLDTLSAssociation(
            identity: clientIdentity,
            role: .client,
            remoteFingerprint: fingerprintBytes(serverIdentity),
            sendDatagram: { try await relay.sendToServer($0) }
        )
        let server = try OpenSSLDTLSAssociation(
            identity: serverIdentity,
            role: .server,
            remoteFingerprint: fingerprintBytes(clientIdentity),
            sendDatagram: { try await relay.sendToClient($0) }
        )
        await relay.install(client: client, server: server)
        await relay.dropNextClientDatagram()

        let connection = Task {
            for await event in client.events {
                if case .stateChanged(.connected) = event {
                    return
                }
            }
            throw RTCDTLSError.closed
        }
        defer { connection.cancel() }

        try await server.start()
        try await client.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await connection.value }
            group.addTask {
                try await Task.sleep(for: .seconds(4))
                throw RTCDTLSError.handshakeFailed("DTLS retransmission did not complete")
            }
            _ = try await group.next()
            group.cancelAll()
        }

        #expect(await client.state == .connected)
        #expect(await server.state == .connected)
    }

    private func fingerprintBytes(_ identity: RTCDTLSIdentity) -> Data {
        Data(
            identity.fingerprint.split(separator: ":").compactMap {
                UInt8($0, radix: 16)
            }
        )
    }
}

private actor DTLSRelay {
    private var client: OpenSSLDTLSAssociation?
    private var server: OpenSSLDTLSAssociation?
    private var dropsNextClientDatagram = false
    private var deliversSubsequentDatagramsAsynchronously = false

    func install(client: OpenSSLDTLSAssociation, server: OpenSSLDTLSAssociation) {
        self.client = client
        self.server = server
    }

    func dropNextClientDatagram() {
        dropsNextClientDatagram = true
    }

    func deliverSubsequentDatagramsAsynchronously() {
        deliversSubsequentDatagramsAsynchronously = true
    }

    func sendToClient(_ datagram: Data) async throws {
        guard let client else { throw RTCDTLSError.closed }
        if deliversSubsequentDatagramsAsynchronously {
            Task { try? await client.receiveDatagram(datagram) }
            return
        }
        try await client.receiveDatagram(datagram)
    }

    func sendToServer(_ datagram: Data) async throws {
        if dropsNextClientDatagram {
            dropsNextClientDatagram = false
            return
        }
        guard let server else { throw RTCDTLSError.closed }
        if deliversSubsequentDatagramsAsynchronously {
            Task { try? await server.receiveDatagram(datagram) }
            return
        }
        try await server.receiveDatagram(datagram)
    }
}
