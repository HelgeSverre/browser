import CryptoKit
import Foundation

public struct TURNCredentials: Sendable, Hashable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

package struct TURNOutbound: Sendable {
    package let destination: ICEEndpoint
    package let datagram: Data
    package let transactionID: STUNTransactionID?
}

package enum TURNAllocationState: Sendable, Equatable {
    case idle
    case allocating
    case allocated(relay: ICEEndpoint, lifetime: UInt32)
    case refreshing
    case closed
}

package enum TURNEvent: Sendable, Equatable {
    case allocationStateChanged(TURNAllocationState)
    case allocationCreated(relay: ICEEndpoint, lifetime: UInt32)
    case allocationReleased
    case permissionCreated(ICEEndpoint)
    case channelBound(UInt16, ICEEndpoint)
    case received(Data, from: ICEEndpoint)
    case authenticationRequired(realm: String?)
    case serverError(code: UInt16, reason: String)
    case protocolError(TURNProtocolError)
}

package enum TURNProtocolError: Error, Sendable, Equatable {
    case invalidMessage
    case unsupportedAddress
    case channelOutOfRange
    case channelAlreadyBound
    case allocationRequired
    case unexpectedResponse
    case missingRelayAddress
    case missingLifetime
    case messageTooLarge
    case emptyPeerSet
    case permissionRequired
    case transactionTimedOut
}

package struct TURNReceiveResult: Sendable {
    package let outbound: [TURNOutbound]
    package let events: [TURNEvent]
    package let completedTransaction: STUNTransactionID?
}

/// RFC 8656 allocation state. ICE owns the UDP socket and sends every returned datagram over its
/// configured TURN candidate. The client merely speaks STUN/TURN on that candidate path.
package actor TURNClient {
    package let server: ICEEndpoint
    package let credentials: TURNCredentials?
    package private(set) var allocationState: TURNAllocationState = .idle

    private var realm: String?
    private var nonce: String?
    private var transactions: [STUNTransactionID: Request] = [:]
    private var channelPeers: [UInt16: ICEEndpoint] = [:]
    private var peerChannels: [ICEEndpoint: UInt16] = [:]
    private var permittedPeers: Set<ICEEndpoint> = []

    package init(server: ICEEndpoint, credentials: TURNCredentials?) {
        self.server = server
        self.credentials = credentials
    }

    package func allocate(lifetime: UInt32? = nil, reserveNextPort: Bool = false) throws -> TURNOutbound {
        guard allocationState != .closed else { throw TURNProtocolError.allocationRequired }
        let priorState = allocationState
        allocationState = .allocating
        return try issue(
            .allocate(lifetime: lifetime, reserveNextPort: reserveNextPort),
            priorState: priorState
        )
    }

    package func refresh(lifetime: UInt32? = nil) throws -> TURNOutbound {
        guard case .allocated = allocationState else { throw TURNProtocolError.allocationRequired }
        let priorState = allocationState
        allocationState = .refreshing
        return try issue(.refresh(lifetime: lifetime), priorState: priorState)
    }

    package func release() throws -> TURNOutbound {
        guard case .allocated = allocationState else { throw TURNProtocolError.allocationRequired }
        let priorState = allocationState
        allocationState = .refreshing
        return try issue(.release, priorState: priorState)
    }

    /// Produces a best-effort Refresh(LIFETIME=0) before discarding local allocation state.
    package func close() -> TURNOutbound? {
        let release: TURNOutbound?
        if case .allocated = allocationState {
            let priorState = allocationState
            allocationState = .refreshing
            release = try? issue(.release, priorState: priorState)
        } else {
            release = nil
        }
        transactions.removeAll()
        channelPeers.removeAll()
        peerChannels.removeAll()
        permittedPeers.removeAll()
        allocationState = .closed
        return release
    }

    package func createPermission(for peers: [ICEEndpoint]) throws -> TURNOutbound {
        guard case .allocated = allocationState else { throw TURNProtocolError.allocationRequired }
        guard !peers.isEmpty else { throw TURNProtocolError.emptyPeerSet }
        return try issue(.permission(peers), priorState: allocationState)
    }

    package func bind(channel: UInt16, to peer: ICEEndpoint) throws -> TURNOutbound {
        guard case .allocated = allocationState else { throw TURNProtocolError.allocationRequired }
        guard (0x4000...0x7FFF).contains(channel) else { throw TURNProtocolError.channelOutOfRange }
        guard channelPeers[channel] == nil || channelPeers[channel] == peer,
            peerChannels[peer] == nil || peerChannels[peer] == channel
        else {
            throw TURNProtocolError.channelAlreadyBound
        }
        return try issue(.bind(channel, peer), priorState: allocationState)
    }

    /// ChannelData is available only after ChannelBind succeeds. Before that, this sends an authenticated
    /// TURN Send indication, which has no acknowledgement by design.
    package func send(_ payload: Data, to peer: ICEEndpoint) throws -> TURNOutbound {
        guard case .allocated = allocationState else { throw TURNProtocolError.allocationRequired }
        guard payload.count <= Int(UInt16.max) else { throw TURNProtocolError.messageTooLarge }
        guard permittedPeers.contains(peer) || peerChannels[peer] != nil else {
            throw TURNProtocolError.permissionRequired
        }
        if let channel = peerChannels[peer] {
            var datagram = Data()
            datagram.appendNetwork(channel)
            datagram.appendNetwork(UInt16(payload.count))
            datagram.append(payload)
            return TURNOutbound(destination: server, datagram: datagram, transactionID: nil)
        }
        return try issue(.send(peer, payload), priorState: allocationState)
    }

    package func retransmit(_ transactionID: STUNTransactionID) -> TURNOutbound? {
        transactions[transactionID]?.outbound
    }

    package func expire(_ transactionID: STUNTransactionID) -> [TURNEvent] {
        guard let request = transactions.removeValue(forKey: transactionID) else { return [] }
        allocationState = request.priorState
        return [.allocationStateChanged(allocationState), .protocolError(.transactionTimedOut)]
    }

    /// Decodes a TURN response, indication or UDP ChannelData frame. The caller sends every returned retry.
    package func receive(_ datagram: Data) -> TURNReceiveResult {
        if Self.isChannelData(datagram) { return receiveChannelData(datagram) }
        guard let message = try? STUNCodec.decode(datagram) else {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.invalidMessage)],
                completedTransaction: nil
            )
        }
        if message.type.messageClass == .indication, message.type.method == Method.data.rawValue {
            guard let peer = message.xorPeerAddress.flatMap(Self.iceEndpoint), let payload = message.data
            else {
                return TURNReceiveResult(
                    outbound: [],
                    events: [.protocolError(.invalidMessage)],
                    completedTransaction: nil
                )
            }
            guard permittedPeers.contains(peer) else {
                return TURNReceiveResult(
                    outbound: [],
                    events: [.protocolError(.permissionRequired)],
                    completedTransaction: nil
                )
            }
            return TURNReceiveResult(
                outbound: [],
                events: [.received(payload, from: peer)],
                completedTransaction: nil
            )
        }
        guard let request = transactions[message.transactionID] else {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.unexpectedResponse)],
                completedTransaction: nil
            )
        }
        if request.authenticated, let key = integrityKey(),
            (try? message.validate(integrityKey: key, requireIntegrity: true, requireFingerprint: true))
                == nil
        {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.invalidMessage)],
                completedTransaction: nil
            )
        }
        transactions[message.transactionID] = nil
        let response: (outbound: [TURNOutbound], events: [TURNEvent])
        switch message.type.messageClass {
        case .errorResponse:
            response = receiveError(message, request: request)
        case .successResponse:
            response = receiveSuccess(message, request: request)
        case .request, .indication:
            response = ([], [.protocolError(.unexpectedResponse)])
        }
        return TURNReceiveResult(
            outbound: response.outbound,
            events: response.events,
            completedTransaction: message.transactionID
        )
    }

    private func receiveChannelData(_ datagram: Data) -> TURNReceiveResult {
        guard datagram.count >= 4, let channel = datagram.rtcUInt16(at: 0),
            let length = datagram.rtcUInt16(at: 2),
            let peer = channelPeers[channel]
        else {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.invalidMessage)],
                completedTransaction: nil
            )
        }
        let payloadEnd = 4 + Int(length)
        let paddedEnd = payloadEnd + ((4 - Int(length) % 4) % 4)
        guard datagram.count == payloadEnd || datagram.count == paddedEnd else {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.invalidMessage)],
                completedTransaction: nil
            )
        }
        guard permittedPeers.contains(peer) else {
            return TURNReceiveResult(
                outbound: [],
                events: [.protocolError(.permissionRequired)],
                completedTransaction: nil
            )
        }
        return TURNReceiveResult(
            outbound: [],
            events: [.received(Data(datagram[4..<payloadEnd]), from: peer)],
            completedTransaction: nil
        )
    }

    private func receiveError(_ message: STUNMessage, request: Request) -> (
        outbound: [TURNOutbound], events: [TURNEvent]
    ) {
        let error = message.errorCode
        if error?.code == 401 || error?.code == 438 {
            guard let receivedRealm = message.realm, let receivedNonce = message.nonce, credentials != nil
            else {
                return ([], [.authenticationRequired(realm: message.realm)])
            }
            realm = receivedRealm
            nonce = receivedNonce
            do {
                let outbound = try issue(request.operation, priorState: request.priorState)
                return ([outbound], [.authenticationRequired(realm: receivedRealm)])
            } catch {
                return ([], [.protocolError(.invalidMessage)])
            }
        }
        return ([], [.serverError(code: error?.code ?? 0, reason: error?.reason ?? "")])
    }

    private func receiveSuccess(_ message: STUNMessage, request: Request) -> (
        outbound: [TURNOutbound], events: [TURNEvent]
    ) {
        switch request.operation {
        case .allocate:
            guard let relay = message.xorRelayedAddress.flatMap(Self.iceEndpoint),
                let lifetime = message.lifetime
            else {
                return ([], [.protocolError(.missingRelayAddress)])
            }
            allocationState = .allocated(relay: relay, lifetime: lifetime)
            return (
                [],
                [
                    .allocationStateChanged(allocationState),
                    .allocationCreated(relay: relay, lifetime: lifetime),
                ]
            )
        case .refresh:
            guard let lifetime = message.lifetime else { return ([], [.protocolError(.missingLifetime)]) }
            if lifetime == 0 {
                resetAllocation()
                return ([], [.allocationStateChanged(allocationState), .allocationReleased])
            }
            guard case .allocated(let relay, _) = allocationState else {
                return ([], [.protocolError(.unexpectedResponse)])
            }
            allocationState = .allocated(relay: relay, lifetime: lifetime)
            return ([], [.allocationStateChanged(allocationState)])
        case .release:
            resetAllocation()
            return ([], [.allocationStateChanged(allocationState), .allocationReleased])
        case .permission(let peers):
            permittedPeers.formUnion(peers)
            return ([], peers.map(TURNEvent.permissionCreated))
        case .bind(let channel, let peer):
            channelPeers[channel] = peer
            peerChannels[peer] = channel
            permittedPeers.insert(peer)
            return ([], [.channelBound(channel, peer)])
        case .send:
            return ([], [])
        }
    }

    private func issue(_ operation: Operation, priorState: TURNAllocationState) throws -> TURNOutbound {
        let transactionID = STUNTransactionID()
        let attributes = try authenticated(operation.attributes())
        let type = try STUNMessageType(
            method: operation.method.rawValue,
            messageClass: operation.isIndication ? .indication : .request
        )
        let message = STUNMessage(type: type, transactionID: transactionID, attributes: attributes)
        let key = integrityKey()
        let encoded: Data
        do {
            encoded = try message.encoded(integrityKey: key, includeFingerprint: true)
        } catch {
            throw TURNProtocolError.messageTooLarge
        }
        if !operation.isIndication {
            let outbound = TURNOutbound(destination: server, datagram: encoded, transactionID: transactionID)
            transactions[transactionID] = Request(
                operation: operation,
                authenticated: key != nil,
                priorState: priorState,
                outbound: outbound
            )
            return outbound
        }
        return TURNOutbound(
            destination: server,
            datagram: encoded,
            transactionID: operation.isIndication ? nil : transactionID
        )
    }

    private func authenticated(_ attributes: [STUNAttribute]) throws -> [STUNAttribute] {
        guard let credentials, let realm, let nonce else { return attributes }
        return attributes + [.username(credentials.username), .realm(realm), .nonce(nonce)]
    }

    private func integrityKey() -> Data? {
        guard let credentials, let realm else { return nil }
        let source =
            Data(credentials.username.utf8) + Data(":".utf8) + Data(realm.utf8) + Data(":".utf8)
            + Data(credentials.password.utf8)
        return Data(Insecure.MD5.hash(data: source))
    }

    private func resetAllocation() {
        allocationState = .idle
        channelPeers.removeAll()
        peerChannels.removeAll()
        permittedPeers.removeAll()
    }

    private static func turnAddress(_ endpoint: ICEEndpoint) throws -> STUNAddress {
        switch endpoint.host {
        case .ipv4(let value):
            return try STUNAddress(
                family: .ipv4,
                port: endpoint.port,
                address: [
                    UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                    UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
                ]
            )
        case .ipv6(let bytes, _):
            return try STUNAddress(family: .ipv6, port: endpoint.port, address: bytes)
        case .hostname:
            throw TURNProtocolError.unsupportedAddress
        }
    }

    private static func iceEndpoint(_ address: STUNAddress) -> ICEEndpoint? {
        switch address.family {
        case .ipv4:
            return ICEEndpoint(
                host: .ipv4(
                    UInt32(address.address[0]) << 24 | UInt32(address.address[1]) << 16 | UInt32(
                        address.address[2]
                    ) << 8 | UInt32(address.address[3])
                ),
                port: address.port
            )
        case .ipv6:
            return ICEEndpoint(host: .ipv6(address.address, scopeID: 0), port: address.port)
        }
    }

    private static func isChannelData(_ data: Data) -> Bool {
        guard let type = data.rtcUInt16(at: 0) else { return false }
        return (0x4000...0x7FFF).contains(type)
    }

    private struct Request: Sendable {
        let operation: Operation
        let authenticated: Bool
        let priorState: TURNAllocationState
        let outbound: TURNOutbound
    }

    private enum Method: UInt16, Sendable {
        case allocate = 0x003
        case refresh = 0x004
        case send = 0x006
        case data = 0x007
        case createPermission = 0x008
        case channelBind = 0x009
    }

    private enum Operation: Sendable {
        case allocate(lifetime: UInt32?, reserveNextPort: Bool)
        case refresh(lifetime: UInt32?)
        case release
        case permission([ICEEndpoint])
        case bind(UInt16, ICEEndpoint)
        case send(ICEEndpoint, Data)

        var method: Method {
            switch self {
            case .allocate: .allocate
            case .refresh, .release: .refresh
            case .permission: .createPermission
            case .bind: .channelBind
            case .send: .send
            }
        }

        var isIndication: Bool {
            if case .send = self { return true }
            return false
        }

        func attributes() throws -> [STUNAttribute] {
            switch self {
            case .allocate(let lifetime, let reserveNextPort):
                var attributes: [STUNAttribute] = [.requestedTransport(17)]
                if let lifetime { attributes.append(.lifetime(lifetime)) }
                if reserveNextPort { attributes.append(.evenPort(reserveNext: true)) }
                return attributes
            case .refresh(let lifetime):
                return lifetime.map { [.lifetime($0)] } ?? []
            case .release:
                return [.lifetime(0)]
            case .permission(let peers):
                return try peers.map { .xorPeerAddress(try TURNClient.turnAddress($0)) }
            case .bind(let channel, let peer):
                return [.channelNumber(channel), .xorPeerAddress(try TURNClient.turnAddress(peer))]
            case .send(let peer, let payload):
                return [.xorPeerAddress(try TURNClient.turnAddress(peer)), .data(payload)]
            }
        }
    }
}

extension STUNMessage {
    fileprivate var xorPeerAddress: STUNAddress? {
        address { if case .xorPeerAddress = $0 { true } else { false } }
    }
    fileprivate var xorRelayedAddress: STUNAddress? {
        address { if case .xorRelayedAddress = $0 { true } else { false } }
    }
    fileprivate var lifetime: UInt32? {
        firstAttribute { if case .lifetime = $0 { true } else { false } }.flatMap {
            if case .lifetime(let value) = $0 { value } else { nil }
        }
    }
    fileprivate var realm: String? { string { if case .realm = $0 { true } else { false } } }
    fileprivate var nonce: String? { string { if case .nonce = $0 { true } else { false } } }
    fileprivate var data: Data? {
        firstAttribute { if case .data = $0 { true } else { false } }.flatMap {
            if case .data(let value) = $0 { value } else { nil }
        }
    }
    fileprivate var errorCode: STUNErrorCode? {
        firstAttribute { if case .errorCode = $0 { true } else { false } }.flatMap {
            if case .errorCode(let value) = $0 { value } else { nil }
        }
    }

    private func address(_ matches: (STUNAttribute) -> Bool) -> STUNAddress? {
        firstAttribute(matching: matches).flatMap {
            switch $0 {
            case .xorPeerAddress(let value), .xorRelayedAddress(let value): value
            default: nil
            }
        }
    }

    private func string(_ matches: (STUNAttribute) -> Bool) -> String? {
        firstAttribute(matching: matches).flatMap {
            switch $0 {
            case .realm(let value), .nonce(let value): value
            default: nil
            }
        }
    }
}
