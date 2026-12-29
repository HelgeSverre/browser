import CryptoKit
import Foundation

/// The part of SSH that a file transfer needs: the transport of RFC 4253 with one key exchange (RFC 8731) and
/// AES in Galois/Counter Mode (RFC 5647), a login with a password (RFC 4252, RFC 4256), and one channel
/// (RFC 4254).
final class SSHConnection {
    private static let keyExchanges = ["curve25519-sha256", "curve25519-sha256@libssh.org"]
    private static let hostKeys = SSHHostKey.algorithms
    private static let ciphers = ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com"]
    /// The cipher authenticates its own packets, but some servers insist on agreeing on a name here.
    private static let authentications = ["hmac-sha2-256", "hmac-sha2-512", "hmac-sha1"]
    private static let windowSize: UInt32 = 2 << 20
    private static let maximumPacket: UInt32 = 32 << 10

    private let stream: any ByteStream
    private let reader: StreamReader
    private let trust: FileServerTrust
    private let clientVersion = "SSH-2.0-Browser"
    private var serverVersion = Data()
    /// The hash of the first key exchange names the connection for good.
    private var identifier: Data?
    private var incoming: SSHCipher?
    private var outgoing: SSHCipher?

    private var serverChannel: UInt32 = 0
    /// How much the server still accepts.
    private var outgoingWindow = 0
    private var largestOutgoing = 0
    /// How much arrived since the server last got a larger window.
    private var consumed: UInt32 = 0
    private var channelData = Data()
    private var channelEnded = false

    private init(_ stream: any ByteStream, trust: FileServerTrust) {
        self.trust = trust
        self.stream = stream
        reader = StreamReader(stream)
    }

    deinit { stream.close() }

    func close() { stream.close() }

    static func open(_ stream: any ByteStream, trust: FileServerTrust) async throws -> SSHConnection {
        let connection = SSHConnection(stream, trust: trust)
        try await connection.exchangeVersions()
        try await connection.exchangeKeys()
        return connection
    }

    // MARK: Transport

    private func exchangeVersions() async throws {
        try await stream.write(Data((clientVersion + "\r\n").utf8))
        // RFC 4253 §4.2: the server may send other lines first.
        repeat { serverVersion = try await reader.line() } while !serverVersion.starts(with: "SSH-".utf8)
        guard serverVersion.starts(with: "SSH-2.0-".utf8) || serverVersion.starts(with: "SSH-1.99-".utf8)
        else { throw URLError(.badServerResponse) }
    }

    /// RFC 4253 §6: the length, the padding's length, the payload and the padding.
    private func send(_ payload: Data) async throws {
        let block = outgoing == nil ? 8 : 16
        // The cipher leaves the length in the clear, so only the rest fills whole blocks.
        let unpadded = 1 + payload.count + (outgoing == nil ? 4 : 0)
        var padding = block - unpadded % block
        if padding < 4 { padding += block }
        var length = SSHWriter()
        length.uint32(UInt32(1 + payload.count + padding))
        let filler = Data((0..<padding).map { _ in UInt8.random(in: .min ... .max) })
        let body = Data([UInt8(padding)]) + payload + filler
        try await stream.write(length.data + (outgoing?.seal(body, length: length.data) ?? body))
    }

    private func readPacket() async throws -> Data {
        while true {
            let prefix = try await reader.bytes(4)
            var header = SSHReader(prefix)
            let length = Int(try header.uint32())
            // Every server must cope with 35000 bytes and may not send more unasked. Allow what OpenSSH does.
            // A larger length means that the two sides no longer agree on where a packet starts.
            guard length >= 2, length <= 256 << 10 else { throw URLError(.badServerResponse) }
            var body = try await reader.bytes(length + (incoming == nil ? 0 : SSHCipher.tagSize))
            if incoming != nil { body = try incoming?.open(body, length: prefix) ?? body }
            let padding = Int(body.first ?? 0)
            guard body.count > padding + 1 else { throw URLError(.badServerResponse) }
            let payload = Data(body.dropFirst().dropLast(padding))
            switch payload.first.flatMap(SSHMessage.init(rawValue:)) {
            case .ignore, .debug, .unimplemented: continue
            case .disconnect:
                var message = SSHReader(payload.dropFirst())
                _ = try message.uint32()
                throw URLError(.networkConnectionLost, saying: try message.text())
            default: return payload
            }
        }
    }

    /// The next message that is not about the connection itself.
    private func nextMessage() async throws -> (kind: SSHMessage?, body: SSHReader) {
        while true {
            let payload = try await readPacket()
            let kind = payload.first.flatMap(SSHMessage.init(rawValue:))
            var body = SSHReader(payload.dropFirst())
            switch kind {
            case .keyExchangeInit: try await exchangeKeys(answering: payload)
            case .globalRequest:
                _ = try body.string()
                if try body.bool() { try await send(SSHWriter(.requestFailure).data) }
            default: return (kind, body)
            }
        }
    }

    private func expect(_ kind: SSHMessage) async throws -> SSHReader {
        let message = try await nextMessage()
        guard message.kind == kind else { throw URLError(.badServerResponse) }
        return message.body
    }

    // MARK: Keys

    /// - Parameter offer: The server's first message when the server wants new keys during the session.
    private func exchangeKeys(answering offer: Data? = nil) async throws {
        let ours = Self.offer()
        try await send(ours)
        var theirs = offer ?? Data()
        if offer == nil { theirs = try await readPacket() }
        let (ciphers, hostAlgorithm, guessedWrong) = try Self.agree(on: theirs)

        let key = Curve25519.KeyAgreement.PrivateKey()
        let ourPoint = key.publicKey.rawRepresentation
        var start = SSHWriter(.keyExchangeECDHInit)
        start.string(ourPoint)
        try await send(start.data)
        // RFC 4253 §7: the server may guess our choice and send its next message at once.
        if guessedWrong { _ = try await readPacket() }
        let answer = try await readPacket()
        guard answer.first == SSHMessage.keyExchangeECDHReply.rawValue
        else { throw URLError(.badServerResponse) }
        var reply = SSHReader(answer.dropFirst())
        let hostKey = try reply.string()
        let theirPoint = try reply.string()
        let signature = try reply.string()
        guard !reply.hasRemaining else { throw URLError(.badServerResponse) }

        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirPoint))
        var shared = SSHWriter()
        shared.number(secret.withUnsafeBytes { Data($0) })
        var transcript = SSHWriter()
        transcript.string(clientVersion)
        for part in [serverVersion, ours, theirs, hostKey, ourPoint, theirPoint] { transcript.string(part) }
        let hash = Data(SHA256.hash(data: transcript.data + shared.data))
        let fingerprint = try SSHHostKey.verify(
            hostKey,
            algorithm: hostAlgorithm,
            signature: signature,
            hash: hash
        )
        try trust.verify(fingerprint)
        let identifier = identifier ?? hash
        self.identifier = identifier

        /// RFC 4253 §7.2. The digest is as long as the longest key.
        func derive(_ letter: Character, _ size: Int) -> Data {
            let input = shared.data + hash + Data(String(letter).utf8) + identifier
            return Data(SHA256.hash(data: input)).prefix(size)
        }
        func cipher(_ name: String, nonce: Character, key: Character) -> SSHCipher {
            SSHCipher(key: derive(key, name.hasPrefix("aes256") ? 32 : 16), nonce: derive(nonce, 12))
        }
        try await send(SSHWriter(.newKeys).data)
        outgoing = cipher(ciphers.outgoing, nonce: "A", key: "C")
        guard try await readPacket().first == SSHMessage.newKeys.rawValue
        else { throw URLError(.badServerResponse) }
        incoming = cipher(ciphers.incoming, nonce: "B", key: "D")
    }

    /// RFC 4253 §7.1.
    private static func offer() -> Data {
        var message = SSHWriter(.keyExchangeInit)
        for _ in 0..<16 { message.byte(.random(in: .min ... .max)) }
        let compressions = ["none"]
        for names in [
            keyExchanges, hostKeys, ciphers, ciphers, authentications, authentications, compressions,
            compressions, [], [],
        ] { message.names(names) }
        message.bool(false)
        message.uint32(0)
        return message.data
    }

    private static func agree(on offer: Data) throws -> (
        ciphers: (outgoing: String, incoming: String), hostAlgorithm: String, guessedWrong: Bool
    ) {
        guard offer.first == SSHMessage.keyExchangeInit.rawValue else { throw URLError(.badServerResponse) }
        var message = SSHReader(offer.dropFirst(17))
        var lists: [[String]] = []
        for _ in 0..<10 { lists.append(try message.names()) }
        func choose(_ ours: [String], _ theirs: [String]) throws -> String {
            if let name = ours.first(where: theirs.contains) { return name }
            throw URLError(
                .secureConnectionFailed,
                saying:
                    "The server offers no encryption that Browser knows: \(theirs.joined(separator: ", "))"
            )
        }
        let exchange = try choose(keyExchanges, lists[0])
        let hostAlgorithm = try choose(hostKeys, lists[1])
        let ciphers = (try choose(ciphers, lists[2]), try choose(ciphers, lists[3]))
        let guesses = try message.bool()
        return (
            ciphers, hostAlgorithm, guesses && (lists[0].first != exchange || lists[1].first != hostAlgorithm)
        )
    }

    // MARK: Login

    func logIn(_ login: ServerLogin) async throws {
        var service = SSHWriter(.serviceRequest)
        service.string("ssh-userauth")
        try await send(service.data)
        _ = try await expect(.serviceAccept)

        func request(_ method: String, _ details: (inout SSHWriter) -> Void = { _ in }) async throws {
            var message = SSHWriter(.userAuthRequest)
            message.string(login.user)
            message.string("ssh-connection")
            message.string(method)
            details(&message)
            try await send(message.data)
        }

        // RFC 4252 §5.2: this fails, unless the user needs no password, and names the methods that work.
        try await request("none")
        guard let methods = try await refusedMethods(login) else { return }
        // Both ask for the same password, so a server that refuses it for one refuses it for the other.
        if methods.contains("password") {
            try await request("password") {
                $0.bool(false)
                $0.string(login.password)
            }
        } else if methods.contains("keyboard-interactive") {
            try await request("keyboard-interactive") {
                $0.string("")
                $0.string("")
            }
        } else {
            throw URLError(
                .badServerResponse,
                saying: "The server accepts no passwords, only: \(methods.joined(separator: ", "))"
            )
        }
        guard try await refusedMethods(login) == nil else {
            throw URLError(.userAuthenticationRequired, saying: "The user name or password is wrong.")
        }
    }

    /// Nil once the user is logged in, else the methods that remain.
    private func refusedMethods(_ login: ServerLogin) async throws -> [String]? {
        while true {
            var (kind, body) = try await nextMessage()
            switch kind {
            case .userAuthSuccess: return nil
            case .userAuthFailure: return try body.names()
            case .userAuthBanner: break
            case .userAuthInfoRequest:
                // RFC 4256 §3.2: a title, instructions and a language precede the questions.
                for _ in 0..<3 { _ = try body.string() }
                let questions = try body.uint32()
                var answer = SSHWriter(.userAuthInfoResponse)
                answer.uint32(questions)
                for _ in 0..<questions { answer.string(login.password) }
                try await send(answer.data)
            default: throw URLError(.badServerResponse)
            }
        }
    }

    // MARK: Channel

    func startSubsystem(_ name: String) async throws {
        var open = SSHWriter(.channelOpen)
        open.string("session")
        open.uint32(0)
        open.uint32(Self.windowSize)
        open.uint32(Self.maximumPacket)
        try await send(open.data)
        var confirmation = try await expect(.channelOpenConfirmation)
        _ = try confirmation.uint32()
        serverChannel = try confirmation.uint32()
        outgoingWindow = Int(try confirmation.uint32())
        largestOutgoing = Int(try confirmation.uint32())

        var request = SSHWriter(.channelRequest)
        request.uint32(serverChannel)
        request.string("subsystem")
        request.bool(true)
        request.string(name)
        try await send(request.data)
        while true {
            let (kind, body) = try await nextMessage()
            switch kind {
            case .channelSuccess: return
            case .channelFailure:
                throw URLError(.badServerResponse, saying: "The server does not offer file transfers.")
            default: try await receive(kind, body)
            }
        }
    }

    func write(_ data: Data) async throws {
        var rest = data[...]
        while !rest.isEmpty {
            while outgoingWindow == 0 { try await receiveNext() }
            let part = rest.prefix(min(outgoingWindow, largestOutgoing))
            var message = SSHWriter(.channelData)
            message.uint32(serverChannel)
            message.string(part)
            try await send(message.data)
            outgoingWindow -= part.count
            rest = rest.dropFirst(part.count)
        }
    }

    func read(_ count: Int) async throws -> Data {
        while channelData.count < count { try await receiveNext() }
        defer { channelData.removeFirst(count) }
        return Data(channelData.prefix(count))
    }

    private func receiveNext() async throws {
        guard !channelEnded else { throw URLError(.networkConnectionLost) }
        let (kind, body) = try await nextMessage()
        try await receive(kind, body)
    }

    private func receive(_ kind: SSHMessage?, _ message: SSHReader) async throws {
        var body = message
        _ = try body.uint32()
        switch kind {
        case .channelWindowAdjust: outgoingWindow += Int(try body.uint32())
        case .channelData, .channelExtendedData:
            if kind == .channelExtendedData { _ = try body.uint32() }
            let data = try body.string()
            if kind == .channelData { channelData.append(data) }
            consumed += UInt32(data.count)
            guard consumed >= Self.windowSize / 2 else { return }
            var adjust = SSHWriter(.channelWindowAdjust)
            adjust.uint32(serverChannel)
            adjust.uint32(consumed)
            consumed = 0
            try await send(adjust.data)
        case .channelEOF, .channelClose: channelEnded = true
        // Such as the exit status of the server's program.
        case .channelRequest: break
        default: throw URLError(.badServerResponse)
        }
    }
}

/// AES-GCM as RFC 5647 §7 uses it. The packet's length is authenticated but not encrypted, and the last eight
/// bytes of the nonce count the packets.
struct SSHCipher {
    static let tagSize = 16

    private let key: SymmetricKey
    private var nonce: Data

    init(key: Data, nonce: Data) {
        self.key = SymmetricKey(data: key)
        self.nonce = Data(nonce)
    }

    mutating func seal(_ body: Data, length: Data) throws -> Data {
        let box = try AES.GCM.seal(body, using: key, nonce: next(), authenticating: length)
        return box.ciphertext + box.tag
    }

    mutating func open(_ body: Data, length: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(
            nonce: next(),
            ciphertext: body.dropLast(Self.tagSize),
            tag: body.suffix(Self.tagSize)
        )
        return try AES.GCM.open(box, using: key, authenticating: length)
    }

    private mutating func next() throws -> AES.GCM.Nonce {
        defer {
            for index in nonce.indices.suffix(8).reversed() {
                nonce[index] &+= 1
                if nonce[index] != 0 { break }
            }
        }
        return try AES.GCM.Nonce(data: nonce)
    }
}
