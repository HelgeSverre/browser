import CryptoKit
import Foundation
import Testing

@testable import Networking

struct SFTPClientTests {
    private static let login = ServerLogin(user: "name", password: "secret")

    private func logIn(to server: SSHServer, as login: ServerLogin = login) async throws -> SFTPClient {
        let address = try #require(URL(string: "sftp://example.test/").flatMap(FileServerAddress.init))
        return try await SFTPClient.logIn(to: address, as: login) { _, _, _ in server }
    }

    @Test(arguments: ["password", "keyboard-interactive"])
    func aFileArrivesWholeWhileTheServerChangesItsKeys(method: String) async throws {
        // More than one round of requests, and not a multiple of their size.
        let file = Data((0..<3_000_001).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let server = SSHServer(login: Self.login, method: method, file: file)
        let client = try await logIn(to: server)
        guard case .file(let size) = try await client.open(Data("/file".utf8)) else {
            Issue.record("Expected a file")
            return
        }
        #expect(size == Int64(file.count))
        var received = Data()
        try await client.read { received.append($0) }
        #expect(received == file)
        #expect(server.keyExchanges == 2)
    }

    @Test func theLoginDirectoryIsListedUnderItsFullPath() async throws {
        let server = SSHServer(login: Self.login, file: Data())
        guard case .directory(let path, let listing) = try await logIn(to: server).open(Data()) else {
            Issue.record("Expected a directory")
            return
        }
        #expect(path == Data("/home/".utf8))
        #expect(listing.entries.map(\.name) == [Data("file".utf8), Data("sub".utf8)])
        #expect(listing.entries.map(\.kind) == [.file, .directory])
        #expect(listing.entries.allSatisfy { $0.modified == .instant(Date(timeIntervalSince1970: 60)) })
        #expect(listing.entries.map(\.mode) == [0o644, 0o755])
        // Only the line for people has names. The numbers stand in when a server leaves it out.
        #expect(listing.entries.map(\.owner) == ["owner", "501"])
        #expect(listing.entries.map(\.group) == ["group", "20"])
        // The protocol reports no rights, and the mode does not decide them.
        #expect(listing.entries.allSatisfy { $0.access == .unknown })
    }

    @Test func aWrongPasswordAndAMissingFileAreToldApart() async throws {
        let wrong = await #expect(throws: URLError.self) {
            try await logIn(
                to: SSHServer(login: Self.login, file: Data()),
                as: ServerLogin(user: "name", password: "wrong")
            )
        }
        #expect(wrong?.code == .userAuthenticationRequired)
        let client = try await logIn(to: SSHServer(login: Self.login, file: Data()))
        let missing = await #expect(throws: URLError.self) { try await client.open(Data("/none".utf8)) }
        #expect(missing?.code == .fileDoesNotExist && missing?.localizedDescription == "Not here")
    }
}

/// An SSH server with one file and one directory. It answers each write at once, so a read never waits.
private final class SSHServer: ByteStream, @unchecked Sendable {
    private static let version = "SSH-2.0-Test"

    private(set) var keyExchanges = 0
    private let login: ServerLogin
    private let method: String
    private let file: Data

    private var input = Data()
    private var output = Data("A line before the version\r\n\(version)\r\n".utf8)
    private var clientVersion: Data?
    private var ourOffer = Data()
    private var theirOffer = Data()
    private var identifier = Data()
    private var incoming: SSHCipher?
    private var outgoing: SSHCipher?
    private var nextIncoming: SSHCipher?
    /// Messages that wait for the end of a key exchange.
    private var held: [Data]?
    private var channelInput = Data()
    private var hasListed = false

    init(login: ServerLogin, method: String = "password", file: Data) {
        self.login = login
        self.method = method
        self.file = file
    }

    func close() {}

    func read() async throws -> Data? {
        defer { output = Data() }
        return output.isEmpty ? nil : output
    }

    func write(_ data: Data) async throws {
        input.append(data)
        if clientVersion == nil, let end = input.firstIndex(of: 0x0A) {
            clientVersion = Data(input[..<end].dropLast())
            input = Data(input[input.index(after: end)...])
            offerKeys()
        }
        while clientVersion != nil, let payload = try nextPacket() {
            var body = SSHReader(payload.dropFirst())
            try answer(SSHMessage(rawValue: payload[0]), &body, payload)
        }
    }

    // MARK: Transport

    private func nextPacket() throws -> Data? {
        guard input.count >= 4 else { return nil }
        let prefix = Data(input.prefix(4))
        var header = SSHReader(prefix)
        let size = Int(try header.uint32()) + (incoming == nil ? 0 : SSHCipher.tagSize)
        guard input.count >= 4 + size else { return nil }
        var body = Data(input.dropFirst(4).prefix(size))
        input = Data(input.dropFirst(4 + size))
        body = try incoming?.open(body, length: prefix) ?? body
        return Data(body.dropFirst().dropLast(Int(body[body.startIndex])))
    }

    private func send(_ message: SSHWriter, duringKeyExchange: Bool = false) throws {
        if held != nil, !duringKeyExchange {
            held?.append(message.data)
        } else {
            try send(message.data)
        }
    }

    private func send(_ payload: Data) throws {
        var padding = 4
        while (1 + payload.count + padding + (outgoing == nil ? 4 : 0)) % 16 != 0 { padding += 1 }
        let body = Data([UInt8(padding)]) + payload + Data(count: padding)
        var length = SSHWriter()
        length.uint32(UInt32(body.count))
        output += length.data + (try outgoing?.seal(body, length: length.data) ?? body)
    }

    private func offerKeys() {
        var offer = SSHWriter(.keyExchangeInit)
        for _ in 0..<16 { offer.byte(0) }
        let cipher = ["other", "aes128-gcm@openssh.com"]
        for names in [
            ["curve25519-sha256"], ["ssh-ed25519"], cipher, cipher, [], [], ["none"], ["none"], [], [],
        ] { offer.names(names) }
        offer.bool(false)
        offer.uint32(0)
        ourOffer = offer.data
        try? send(offer.data)
        held = []
    }

    private func exchangeKeys(with theirPoint: Data) throws {
        keyExchanges += 1
        let key = Curve25519.KeyAgreement.PrivateKey()
        let ourPoint = key.publicKey.rawRepresentation
        let hostKey = Data("key".utf8)
        var reply = SSHWriter(.keyExchangeECDHReply)
        for part in [hostKey, ourPoint, Data("signature".utf8)] { reply.string(part) }
        try send(reply, duringKeyExchange: true)
        try send(SSHWriter(.newKeys), duringKeyExchange: true)

        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirPoint))
        var transcript = SSHWriter()
        for part in [
            clientVersion ?? Data(), Data(Self.version.utf8), theirOffer, ourOffer, hostKey, theirPoint,
            ourPoint,
        ] { transcript.string(part) }
        var shared = SSHWriter()
        shared.number(secret.withUnsafeBytes { Data($0) })
        let hash = Data(SHA256.hash(data: transcript.data + shared.data))
        if identifier.isEmpty { identifier = hash }
        func derive(_ letter: String, _ size: Int) -> Data {
            Data(SHA256.hash(data: shared.data + hash + Data(letter.utf8) + identifier)).prefix(size)
        }
        outgoing = SSHCipher(key: derive("D", 16), nonce: derive("B", 12))
        nextIncoming = SSHCipher(key: derive("C", 16), nonce: derive("A", 12))
    }

    // MARK: Messages

    private func answer(_ kind: SSHMessage?, _ body: inout SSHReader, _ payload: Data) throws {
        switch kind {
        case .keyExchangeInit: theirOffer = payload
        case .keyExchangeECDHInit: try exchangeKeys(with: body.string())
        case .newKeys:
            incoming = nextIncoming
            let waiting = held ?? []
            held = nil
            for message in waiting { try send(message) }
        case .serviceRequest:
            var accept = SSHWriter(.serviceAccept)
            accept.string(try body.string())
            try send(accept)
        case .userAuthRequest:
            let user = try body.text()
            _ = try body.string()
            switch try body.text() {
            case "password" where method == "password":
                _ = try body.bool()
                try finishLogin(user == login.user && body.text() == login.password)
            case "keyboard-interactive" where method == "keyboard-interactive":
                var question = SSHWriter(.userAuthInfoRequest)
                for _ in 0..<3 { question.string("") }
                question.uint32(1)
                question.string("Password:")
                question.bool(false)
                try send(question)
            default: try finishLogin(false)
            }
        case .userAuthInfoResponse:
            _ = try body.uint32()
            try finishLogin(body.text() == login.password)
        case .channelOpen:
            var confirmation = SSHWriter(.channelOpenConfirmation)
            for number: UInt32 in [0, 7, 1 << 20, 1 << 15] { confirmation.uint32(number) }
            try send(confirmation)
        case .channelRequest:
            var success = SSHWriter(.channelSuccess)
            success.uint32(0)
            try send(success)
        case .channelData:
            _ = try body.uint32()
            channelInput += try body.string()
            while channelInput.count >= 4 {
                var reader = SSHReader(channelInput)
                let size = Int(try reader.uint32())
                guard channelInput.count >= 4 + size else { return }
                var request = SSHReader(try reader.take(size))
                channelInput = Data(channelInput.dropFirst(4 + size))
                try serve(&request)
            }
        default: break
        }
    }

    private func finishLogin(_ isRight: Bool) throws {
        var reply = SSHWriter(isRight ? .userAuthSuccess : .userAuthFailure)
        if !isRight {
            reply.names([method])
            reply.bool(false)
        }
        try send(reply)
    }

    // MARK: Files

    private func serve(_ request: inout SSHReader) throws {
        let kind = try request.byte()
        let number = try request.uint32()
        func reply(_ kind: UInt8, _ write: (inout SSHWriter) -> Void) throws {
            var packet = SSHWriter()
            packet.byte(kind)
            packet.uint32(number)
            write(&packet)
            // The packet starts with its length, and the message with that of the whole.
            var framed = SSHWriter()
            framed.string(packet.data)
            var message = SSHWriter(.channelData)
            message.uint32(0)
            message.string(framed.data)
            try send(message)
        }
        func fail(_ code: UInt32, _ text: String) throws {
            try reply(101) {
                $0.uint32(code)
                $0.string(text)
                $0.string("")
            }
        }
        func attributes(_ writer: inout SSHWriter, isDirectory: Bool) {
            writer.uint32(1 | 2 | 4 | 8)
            writer.uint64(isDirectory ? 0 : UInt64(file.count))
            writer.uint32(501)
            writer.uint32(20)
            writer.uint32(isDirectory ? 0o040755 : 0o100644)
            writer.uint32(60)
            writer.uint32(60)
        }
        switch kind {
        case 1:
            // The number is the version, and the reply has the same form.
            try reply(2) { _ in }
        case 16:
            try reply(104) {
                $0.uint32(1)
                $0.string("/home")
                $0.string("")
                $0.uint32(0)
            }
        case 17:
            let path = try request.text()
            guard path == "/file" || path == "/home" else { return try fail(2, "Not here") }
            try reply(105) { attributes(&$0, isDirectory: path == "/home") }
        case 3:
            try reply(102) { $0.string("handle") }
            offerKeys()
        case 11: try reply(102) { $0.string("handle") }
        case 12:
            guard !hasListed else { return try fail(1, "End") }
            hasListed = true
            try reply(104) {
                $0.uint32(2)
                for name in ["file", "sub"] {
                    $0.string(name)
                    $0.string(name == "file" ? "-rw-r--r-- 1 owner group 0 Jan 1 1970 file" : "")
                    attributes(&$0, isDirectory: name == "sub")
                }
            }
        case 5:
            _ = try request.string()
            let start = Int(try request.uint64())
            let count = Int(try request.uint32())
            guard start < file.count else { return try fail(1, "End") }
            // A server may send less than was asked for.
            let part = file.dropFirst(start).prefix(min(count, 30_000))
            try reply(103) { $0.string(part) }
        default: try fail(0, "")
        }
    }
}
