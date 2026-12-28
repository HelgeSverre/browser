import CWebRTCDTLS
import Foundation

public enum RTCDTLSState: Sendable, Equatable {
    case new
    case connecting
    case connected
    case failed
    case closed
}

public enum RTCDTLSEvent: Sendable, Equatable {
    case stateChanged(RTCDTLSState)
    case applicationData(Data)
    case failed(String)
    case closed
}

public enum RTCDTLSError: Error, Sendable, Equatable {
    case invalidPeerFingerprint
    case invalidMaximumDatagramSize
    case initializationFailed(String)
    case handshakeFailed(String)
    case applicationDataFailed(String)
    case unsupportedSRTPProfile(UInt16)
    case closed
    case notConnected
}

/// The two mandatory DTLS-SRTP protection profiles offered by this provider.
public enum RTCDTLSSRTPProfile: UInt16, Sendable, Equatable {
    case aes128CMHMACSHA1_80 = 0x0001
    case aes128CMHMACSHA1_32 = 0x0002

    var masterKeyLength: Int { 16 }
    var masterSaltLength: Int { 14 }
}

/// One direction of RFC 5764 DTLS-SRTP keying material.
public struct RTCDTLSSRTPKeys: Sendable, Equatable {
    public let masterKey: Data
    public let masterSalt: Data
}

/// RFC 5764 exporter output, split according to the selected SRTP profile.
///
/// This value stays within the WebRTC target. Callers must pass role-correct
/// keys directly to SRTP and never expose them to script, logs, or storage.
public struct RTCDTLSSRTPKeyingMaterial: Sendable, Equatable {
    public let profile: RTCDTLSSRTPProfile
    private let client: RTCDTLSSRTPKeys
    private let server: RTCDTLSSRTPKeys

    init(profile: RTCDTLSSRTPProfile, client: RTCDTLSSRTPKeys, server: RTCDTLSSRTPKeys) {
        self.profile = profile
        self.client = client
        self.server = server
    }

    public func localKeys(for role: RTCDTLSRole) -> RTCDTLSSRTPKeys {
        role == .client ? client : server
    }

    public func remoteKeys(for role: RTCDTLSRole) -> RTCDTLSSRTPKeys {
        role == .client ? server : client
    }
}

/// An OpenSSL-backed DTLS 1.2 association over the UDP tuple selected by ICE.
///
/// The session owner forwards every selected-pair datagram to
/// `receiveDatagram(_:)`. Outgoing records go solely through `sendDatagram`,
/// which keeps DTLS on the already-nominated ICE tuple.
public actor OpenSSLDTLSAssociation {
    public nonisolated let events: AsyncStream<RTCDTLSEvent>

    private let continuation: AsyncStream<RTCDTLSEvent>.Continuation
    private let sendDatagram: @Sendable (Data) async throws -> Void
    nonisolated let maximumDatagramSize: Int
    private var native: NativeSession?
    private var retransmissionTask: Task<Void, Never>?
    public private(set) var state: RTCDTLSState = .new

    public init(
        identity: RTCDTLSIdentity,
        role: RTCDTLSRole,
        remoteFingerprint: Data,
        maximumDatagramSize: Int = 1_200,
        sendDatagram: @escaping @Sendable (Data) async throws -> Void
    ) throws {
        guard remoteFingerprint.count == 32 else { throw RTCDTLSError.invalidPeerFingerprint }
        guard maximumDatagramSize > 0, maximumDatagramSize <= Int(Int32.max) else {
            throw RTCDTLSError.invalidMaximumDatagramSize
        }
        var capturedContinuation: AsyncStream<RTCDTLSEvent>.Continuation?
        events = AsyncStream { capturedContinuation = $0 }
        guard let capturedContinuation else {
            throw RTCDTLSError.initializationFailed("Could not create DTLS event stream")
        }
        continuation = capturedContinuation
        self.sendDatagram = sendDatagram
        self.maximumDatagramSize = maximumDatagramSize

        let nativeRole = rtc_dtls_role_t(rawValue: role == .client ? 0 : 1)
        var initializationError = [CChar](repeating: 0, count: 256)
        let session = initializationError.withUnsafeMutableBufferPointer { errorBuffer in
            identity.certificateDER.withUnsafeBytes { certificate in
                identity.privateKeyRepresentation.withUnsafeBytes { privateKey in
                    remoteFingerprint.withUnsafeBytes { fingerprint in
                        rtc_dtls_create(
                            nativeRole,
                            certificate.bindMemory(to: UInt8.self).baseAddress,
                            certificate.count,
                            privateKey.bindMemory(to: UInt8.self).baseAddress,
                            privateKey.count,
                            fingerprint.bindMemory(to: UInt8.self).baseAddress,
                            fingerprint.count,
                            maximumDatagramSize,
                            errorBuffer.baseAddress,
                            errorBuffer.count
                        )
                    }
                }
            }
        }
        guard let session else {
            let message = String(
                decoding: initializationError.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            throw RTCDTLSError.initializationFailed(message)
        }
        native = NativeSession(session)
    }

    public func start() async throws {
        try requireState(.new)
        transition(to: .connecting)
        try await processHandshakeResult(rtc_dtls_handshake(try nativeSession()))
    }

    public func receiveDatagram(_ datagram: Data) async throws {
        guard !datagram.isEmpty else { return }
        guard state != .closed else { throw RTCDTLSError.closed }
        guard state != .failed else { throw RTCDTLSError.handshakeFailed(nativeError()) }
        let result = try datagram.withUnsafeBytes { bytes in
            rtc_dtls_receive_datagram(
                try nativeSession(),
                bytes.bindMemory(to: UInt8.self).baseAddress,
                bytes.count
            )
        }
        try await processHandshakeResult(result)
        if state == .connected {
            try await drainApplicationData()
        }
    }

    public func sendApplicationData(_ payload: Data) async throws {
        guard state == .connected else { throw RTCDTLSError.notConnected }
        var written = 0
        let result = try payload.withUnsafeBytes { bytes in
            rtc_dtls_write_application_data(
                try nativeSession(),
                bytes.bindMemory(to: UInt8.self).baseAddress,
                bytes.count,
                &written
            )
        }
        guard result.rawValue == 1, written == payload.count else {
            throw fail(.applicationDataFailed(nativeError()))
        }
        try await drainOutboundDatagrams()
    }

    public func exportSRTPKeyingMaterial(length: Int) throws -> Data {
        guard state == .connected else { throw RTCDTLSError.notConnected }
        guard length > 0 else { return Data() }
        var output = Data(repeating: 0, count: length)
        let result = try output.withUnsafeMutableBytes { bytes in
            rtc_dtls_export_srtp_keying_material(
                try nativeSession(),
                bytes.bindMemory(to: UInt8.self).baseAddress,
                bytes.count
            )
        }
        guard result.rawValue == 1 else { throw fail(.applicationDataFailed(nativeError())) }
        return output
    }

    /// Exports and splits the negotiated DTLS-SRTP master keys for RFC 5764.
    public func exportSRTPKeyingMaterial() throws -> RTCDTLSSRTPKeyingMaterial {
        guard state == .connected else { throw RTCDTLSError.notConnected }
        let profileValue = rtc_dtls_selected_srtp_profile(try nativeSession())
        guard let profile = RTCDTLSSRTPProfile(rawValue: profileValue) else {
            throw RTCDTLSError.unsupportedSRTPProfile(profileValue)
        }
        let keyLength = profile.masterKeyLength
        let saltLength = profile.masterSaltLength
        let material = try exportSRTPKeyingMaterial(length: 2 * (keyLength + saltLength))
        let clientKey = Data(material[0..<keyLength])
        let serverKeyStart = keyLength
        let serverKey = Data(material[serverKeyStart..<(serverKeyStart + keyLength)])
        let clientSaltStart = 2 * keyLength
        let clientSalt = Data(material[clientSaltStart..<(clientSaltStart + saltLength)])
        let serverSaltStart = clientSaltStart + saltLength
        let serverSalt = Data(material[serverSaltStart..<(serverSaltStart + saltLength)])
        return RTCDTLSSRTPKeyingMaterial(
            profile: profile,
            client: RTCDTLSSRTPKeys(masterKey: clientKey, masterSalt: clientSalt),
            server: RTCDTLSSRTPKeys(masterKey: serverKey, masterSalt: serverSalt)
        )
    }

    public func close() async {
        guard state != .closed else { return }
        await sendCloseNotify()
        finishClosing()
    }

    private func sendCloseNotify() async {
        guard let native else { return }
        let result = rtc_dtls_shutdown(native.pointer)
        guard result.rawValue >= 0 else { return }
        try? await drainOutboundDatagrams()
    }

    private func finishClosing() {
        guard state != .closed else { return }
        retransmissionTask?.cancel()
        retransmissionTask = nil
        native = nil
        transition(to: .closed)
        continuation.yield(.closed)
        continuation.finish()
    }

    func peerCertificate() -> Data? {
        guard let session = try? nativeSession() else { return nil }
        let count = rtc_dtls_peer_certificate(session, nil, 0)
        guard count > 0 else { return nil }
        var bytes = Data(count: count)
        let copied = bytes.withUnsafeMutableBytes {
            rtc_dtls_peer_certificate(session, $0.bindMemory(to: UInt8.self).baseAddress, count)
        }
        return copied == count ? bytes : nil
    }

    private func processHandshakeResult(_ result: rtc_dtls_result_t) async throws {
        if result.rawValue < 0 { throw fail(.handshakeFailed(nativeError())) }
        try await drainOutboundDatagrams()
        if rtc_dtls_is_handshake_complete(try nativeSession()) {
            guard rtc_dtls_has_webrtc_alpn(try nativeSession()) else {
                throw fail(.handshakeFailed("DTLS peer did not negotiate the required webrtc ALPN"))
            }
            retransmissionTask?.cancel()
            retransmissionTask = nil
            transition(to: .connected)
        } else {
            scheduleRetransmission()
        }
    }

    private func scheduleRetransmission() {
        retransmissionTask?.cancel()
        retransmissionTask = nil
        guard state == .connecting else { return }
        guard let native else { return }
        var milliseconds: Int64 = 0
        guard rtc_dtls_get_timeout(native.pointer, &milliseconds), milliseconds >= 0 else {
            return
        }
        let delay = Duration.milliseconds(milliseconds)
        retransmissionTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.handleRetransmissionTimeout()
        }
    }

    private func handleRetransmissionTimeout() async {
        guard state == .connecting else { return }
        retransmissionTask = nil
        do {
            try await processHandshakeResult(rtc_dtls_handle_timeout(try nativeSession()))
        } catch {
            if state != .failed {
                _ = fail(.handshakeFailed(String(describing: error)))
            }
        }
    }

    private func drainOutboundDatagrams() async throws {
        var buffer = Data(repeating: 0, count: maximumDatagramSize)
        while true {
            let count = try buffer.withUnsafeMutableBytes { bytes in
                rtc_dtls_drain_datagram(
                    try nativeSession(),
                    bytes.bindMemory(to: UInt8.self).baseAddress,
                    bytes.count
                )
            }
            if count == 0 { return }
            if count < 0 { throw fail(.handshakeFailed(nativeError())) }
            try await sendDatagram(Data(buffer.prefix(Int(count))))
        }
    }

    private func drainApplicationData() async throws {
        var buffer = Data(repeating: 0, count: 65_535)
        while true {
            let count = try buffer.withUnsafeMutableBytes { bytes in
                rtc_dtls_read_application_data(
                    try nativeSession(),
                    bytes.bindMemory(to: UInt8.self).baseAddress,
                    bytes.count
                )
            }
            if count == 0 {
                if rtc_dtls_received_close_notify(try nativeSession()) {
                    finishClosing()
                }
                return
            }
            if count < 0 { throw fail(.applicationDataFailed(nativeError())) }
            continuation.yield(.applicationData(Data(buffer.prefix(Int(count)))))
        }
    }

    private func nativeSession() throws -> OpaquePointer {
        guard let native else { throw RTCDTLSError.closed }
        return native.pointer
    }

    private func nativeError() -> String {
        guard let native, let error = rtc_dtls_last_error(native.pointer) else {
            return "DTLS session is unavailable"
        }
        return String(cString: error)
    }

    private func requireState(_ expected: RTCDTLSState) throws {
        guard state == expected else {
            if state == .closed { throw RTCDTLSError.closed }
            throw RTCDTLSError.notConnected
        }
    }

    private func transition(to next: RTCDTLSState) {
        guard state != next else { return }
        state = next
        continuation.yield(.stateChanged(next))
    }

    private func fail(_ error: RTCDTLSError) -> RTCDTLSError {
        retransmissionTask?.cancel()
        retransmissionTask = nil
        transition(to: .failed)
        continuation.yield(.failed(String(describing: error)))
        return error
    }
}

/// Owns the native allocation independently of actor teardown. The pointer
/// stays within this reference and is released exactly once when it dies.
private final class NativeSession: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        rtc_dtls_free(pointer)
    }
}
