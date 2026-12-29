import CryptoKit
import Foundation
import Security
import Testing

@testable import Networking

struct SFTPClientTests {

    @Test(arguments: SSHHostKey.algorithms)
    func eachOfferedAlgorithmAuthenticatesOnlyTheSignedExchange(algorithm: String) throws {
        let hash = Data(SHA256.hash(data: Data("exchange".utf8)))
        var key = SSHWriter()
        var signed = SSHWriter()
        signed.string(algorithm)
        func ecdsa(_ curve: String, _ point: Data, _ raw: Data) {
            key.string(algorithm)
            key.string(curve)
            key.string(point)
            var pair = SSHWriter()
            pair.number(raw.prefix(raw.count / 2))
            pair.number(raw.suffix(raw.count / 2))
            signed.string(pair.data)
        }
        switch algorithm {
        case "ssh-ed25519":
            let signer = Curve25519.Signing.PrivateKey()
            key.string(algorithm)
            key.string(signer.publicKey.rawRepresentation)
            signed.string(try signer.signature(for: hash))
        case "ecdsa-sha2-nistp256":
            let signer = P256.Signing.PrivateKey()
            try ecdsa(
                "nistp256",
                signer.publicKey.x963Representation,
                signer.signature(for: hash).rawRepresentation
            )
        case "ecdsa-sha2-nistp384":
            let signer = P384.Signing.PrivateKey()
            try ecdsa(
                "nistp384",
                signer.publicKey.x963Representation,
                signer.signature(for: hash).rawRepresentation
            )
        case "ecdsa-sha2-nistp521":
            let signer = P521.Signing.PrivateKey()
            try ecdsa(
                "nistp521",
                signer.publicKey.x963Representation,
                signer.signature(for: hash).rawRepresentation
            )
        case "rsa-sha2-256", "rsa-sha2-512":
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
            ]
            let signer = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
            let publicKey = try #require(SecKeyCopyPublicKey(signer))
            let pkcs1 = try #require(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
            // Security's 2048-bit fixture has a sign-protected modulus and public exponent 65537.
            let prefix: [UInt8] = [0x30, 0x82, 1, 10, 2, 0x82, 1, 1, 0]
            try #require(pkcs1.starts(with: prefix) && pkcs1.suffix(5) == Data([2, 3, 1, 0, 1]))
            key.string("ssh-rsa")
            key.number(Data([1, 0, 1]))
            key.number(pkcs1.dropFirst(prefix.count).prefix(256))
            let scheme: SecKeyAlgorithm =
                algorithm == "rsa-sha2-256"
                ? .rsaSignatureMessagePKCS1v15SHA256 : .rsaSignatureMessagePKCS1v15SHA512
            let signature = try #require(SecKeyCreateSignature(signer, scheme, hash as CFData, nil) as Data?)
            signed.string(signature)
        default:
            Issue.record("Missing a signing fixture for \(algorithm)")
            return
        }
        let fingerprint = try SSHHostKey.verify(
            key.data,
            algorithm: algorithm,
            signature: signed.data,
            hash: hash
        )
        #expect(fingerprint.hasPrefix("SHA256:"))
        for (name, bytes, digest) in [
            (algorithm, signed.data, Data([0])), (algorithm, signed.data + Data([0]), hash),
            ("other", signed.data, hash),
        ] {
            #expect(throws: URLError.self) {
                try SSHHostKey.verify(key.data, algorithm: name, signature: bytes, hash: digest)
            }
        }
    }

    private static let login = ServerLogin(user: "name", password: "secret")

    private func logIn(to server: SSHServer, as login: ServerLogin = login) async throws -> SFTPClient {
        let address = try #require(URL(string: "sftp://example.test").flatMap(FileServerAddress.init))
        return try await SFTPClient.logIn(to: address, as: login, expected: SSHServer.fingerprint) {
            _,
            _,
            _ in server
        }
    }

    @Test(arguments: ["password", "keyboard-interactive"])
    func anUnverifiedSSHServerReceivesNoAuthentication(method: String) async throws {
        let address = try #require(URL(string: "sftp://example.test").flatMap(FileServerAddress.init))
        func attempt(expected: String?, invalidSignature: Bool = false) async throws
            -> FileServerTrustRequired?
        {
            let server = SSHServer(login: Self.login, method: method, file: Data())
            server.badSignatureAt = invalidSignature ? 1 : nil
            let pool = FileServerPool(connect: { _, _, _ in server })
            if let expected { pool.setTrustedServers([address.server: expected]) }
            defer { #expect(server.authenticationRequests == 0) }
            if invalidSignature {
                let error = await #expect(throws: URLError.self) {
                    try await pool.list(address, login: Self.login)
                }
                #expect(error?.code == .secureConnectionFailed)
                return nil
            }
            return await #expect(throws: FileServerTrustRequired.self) {
                try await pool.list(address, login: Self.login)
            }
        }
        let first = try await attempt(expected: nil)
        #expect(first?.expected == nil && first?.presented == SSHServer.fingerprint)
        let changed = try await attempt(expected: "previous")
        #expect(changed?.expected == "previous" && changed?.presented == SSHServer.fingerprint)
        _ = try await attempt(expected: SSHServer.fingerprint, invalidSignature: true)
        let accepted = SSHServer(login: Self.login, method: method, file: Data())
        let pool = FileServerPool(connect: { _, _, _ in accepted })
        var credentials = Credentials()
        credentials.trust(try #require(first))
        pool.setTrustedServers(credentials.trustedServers)
        _ = try await pool.list(address, login: Self.login)
        #expect(accepted.authenticationRequests > 0)
    }

    @Test func aBadSignatureOnRekeyStopsTheTransfer() async throws {
        let server = SSHServer(login: Self.login, file: Data(count: 3_000_001))
        server.badSignatureAt = 2
        let client = try await logIn(to: server)
        _ = try await client.open(Data("/file".utf8))
        let error = await #expect(throws: URLError.self) { try await client.read { _ in } }
        #expect(error?.code == .secureConnectionFailed)
        #expect(server.keyExchanges == 2)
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

    @Test func versionExtensionsHandlesAndSpaceQueryWorkAcrossReusedConnection() async throws {
        let file = Data("hello world".utf8)
        let server = SSHServer(
            login: Self.login,
            file: file,
            extensions: [
                "posix-rename@openssh.com": "1",
                "statvfs@openssh.com": "2",
                "copy-data": "1",
            ],
            availableSpace: (fragmentSize: 4096, availableBlocks: 1000)
        )
        let client = try await logIn(to: server)
        #expect(client.capabilities.sftpVersion == 3)
        #expect(client.capabilities.supportsPosixRename)
        #expect(client.capabilities.supportsAvailableSpace)
        #expect(client.capabilities.supportsCopyData)
        #expect(client.capabilities.hasExtension("posix-rename@openssh.com"))

        // Opening three directories on one connection logs in once and closes each handle.
        for _ in 0..<3 {
            guard case .directory(let path, _) = try await client.open(Data()) else {
                Issue.record("Expected a directory")
                return
            }
            #expect(path == Data("/home/".utf8))
        }
        #expect(server.closedHandles.count == 3)
        #expect(try await client.availableSpace(at: Data("/home".utf8)) == 4_096_000)

        // Reading a file and throwing early from the consumer still sends SSH_FXP_CLOSE.
        guard case .file = try await client.open(Data("/file".utf8)) else {
            Issue.record("Expected a file")
            return
        }
        struct Stop: Error {}
        await #expect(throws: Stop.self) {
            try await client.read { _ in throw Stop() }
        }
        #expect(server.closedHandles.count == 4)
        #expect(client.isUsable)

        // A directory read error also closes its handle without poisoning the connection.
        server.failNextReadDir = (3, "Denied")
        await #expect(throws: URLError.self) { _ = try await client.open(Data()) }
        #expect(server.closedHandles.count == 5)
        #expect(client.isUsable)
    }

    @Test func poolReusesSFTPConnectionReconnectsOnDropAndIsolatesAccounts() async throws {
        let serverState = SSHPoolHarness()
        let poolA = FileServerPool(connect: serverState.connect)
        let poolB = FileServerPool(connect: serverState.connect)
        let address = try #require(URL(string: "sftp://example.test").flatMap(FileServerAddress.init))
        for pool in [poolA, poolB] { pool.setTrustedServers([address.server: SSHServer.fingerprint]) }
        let alice = ServerLogin(user: "alice", password: "one")
        let bob = ServerLogin(user: "bob", password: "two")

        for _ in 0..<3 {
            let result = try await poolA.list(address, login: alice)
            #expect(result.path == Data("/home/".utf8))
        }
        #expect(serverState.loginCount == 1)

        // Dropped idle connection reconnects transparently on the next read.
        serverState.dropAll()
        let afterDrop = try await poolA.list(address, login: alice)
        #expect(afterDrop.path == Data("/home/".utf8))
        #expect(serverState.loginCount == 2)

        // Second account gets its own connection.
        _ = try await poolA.list(address, login: bob)
        #expect(serverState.loginCount == 3)
        #expect(await poolA.openConnectionCount() == 2)

        // A separate pool (different BrowserSession) shares no connection.
        _ = try await poolB.list(address, login: alice)
        #expect(serverState.loginCount == 4)

        // Mutating command failing due to dropped connection is never retried automatically.
        let calls = Counter()
        serverState.dropNextStatOnActive()
        await #expect(throws: URLError.self) {
            try await poolA.withWrite(for: address, login: alice) { client in
                calls.increment()
                _ = try await client.open(Data("/file".utf8))
            }
        }
        #expect(calls.value == 1)

        // Cancelled SFTP command closes/discards the connection so the next command succeeds cleanly.
        let cancelled = Task {
            try await poolA.withRead(for: address, login: alice) { client in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await client.open(Data())
            }
        }
        _ = try? await cancelled.value
        let recovered = try await poolA.list(address, login: alice)
        #expect(recovered.path == Data("/home/".utf8))
    }

    @Test func sftpMutationsSupportPosixRenameCopyDataSetStatAndRefusalCaching() async throws {
        let server = SSHServer(
            login: Self.login,
            file: Data("payload".utf8),
            extensions: [
                "posix-rename@openssh.com": "1",
                "copy-data": "1",
            ],
            initialFiles: [
                "/home/src.txt": Data("NEW".utf8),
                "/home/dst.txt": Data("OLD".utf8),
                "/home/tree/a.txt": Data("a".utf8),
                "/home/tree/sub/b.txt": Data("b".utf8),
                "/home/safe/keep.txt": Data("keep".utf8),
            ],
            initialSymlinks: [
                "/home/tree/link-to-safe": "/home/safe"
            ]
        )
        let pool = FileServerPool(connect: { _, _, _ in server })
        let mutations = FileServerMutations(pool: pool) { _ in Self.login }
        let baseURL = try #require(URL(string: "sftp://example.test/home/"))
        let baseAddress = try #require(FileServerAddress(baseURL))
        pool.setTrustedServers([baseAddress.server: SSHServer.fingerprint])

        // Capabilities expose duplicate when copy-data is advertised.
        let caps = try await pool.capabilities(for: baseAddress, login: Self.login)
        #expect(caps.fileActions.contains(.duplicate))
        #expect(caps.supportsPosixRename)

        // MKDIR
        let mkd = await mutations.perform(.makeFolder(parent: baseURL, name: Data("newdir".utf8)))
        guard case .done = mkd else {
            Issue.record("Expected MKDIR .done, got \(mkd)")
            return
        }
        #expect(server.directories.contains("/home/newdir"))

        // Pre-rename existence check catches collision BEFORE rename.
        let srcURL = try #require(URL(string: "sftp://example.test/home/src.txt"))
        let askResult = await mutations.perform(
            .rename(item: srcURL, to: Data("dst.txt".utf8), onConflict: .ask)
        )
        guard case .exists(let existing) = askResult else {
            Issue.record("Expected .exists, got \(askResult)")
            return
        }
        #expect(existing.name == Data("dst.txt".utf8))
        #expect(server.posixRenameCount == 0)
        #expect(server.standardRenameCount == 0)

        // Explicit Replace uses posix-rename@openssh.com when advertised.
        let replaceResult = await mutations.perform(
            .rename(item: srcURL, to: Data("dst.txt".utf8), onConflict: .replace)
        )
        guard case .done = replaceResult else {
            Issue.record("Expected replace .done, got \(replaceResult)")
            return
        }
        #expect(server.posixRenameCount == 1)
        #expect(server.standardRenameCount == 0)
        #expect(server.files["/home/dst.txt"] == Data("NEW".utf8))
        #expect(server.files["/home/src.txt"] == nil)

        // Copy uses copy-data when offered.
        let dstURL = try #require(URL(string: "sftp://example.test/home/dst.txt"))
        let copyResult = await mutations.perform(
            .copy(item: dstURL, toFolder: baseURL, name: Data("dst-copy.txt".utf8), onConflict: .ask)
        )
        guard case .done = copyResult else {
            Issue.record("Expected copy-data .done, got \(copyResult)")
            return
        }
        #expect(server.copyDataCount == 1)
        #expect(server.files["/home/dst-copy.txt"] == Data("NEW".utf8))

        // SETSTAT updates permissions.
        let chmod = await mutations.perform(.changePermissions(item: dstURL, mode: 0o600))
        guard case .done = chmod else {
            Issue.record("Expected SETSTAT .done, got \(chmod)")
            return
        }
        #expect(server.modes["/home/dst.txt"] == 0o600)

        // Refusal returns server's exact words and caches per (login, folder, action).
        server.refuseRenameMessage = "Permission denied by policy"
        let refused = await mutations.perform(.rename(item: dstURL, to: Data("nope.txt".utf8)))
        #expect(refused == .refused(reason: "Permission denied by policy"))
        let cached = await pool.refusals(at: Data("/home".utf8), address: baseAddress, login: Self.login)
        #expect(cached[.rename] == "Permission denied by policy")

        // Clearing refusals on forget/next login re-enables the action.
        await pool.clearRefusals(for: baseAddress, login: Self.login)
        let afterClear = await pool.refusals(
            at: Data("/home".utf8),
            address: baseAddress,
            login: Self.login
        )
        #expect(afterClear.isEmpty)

        // Recursive delete walks inside-out and never follows symlinks.
        let treeURL = try #require(URL(string: "sftp://example.test/home/tree/"))
        let report = await mutations.deleteRecursively(items: [treeURL])
        #expect(report.succeeded)
        #expect(server.symlinks["/home/tree/link-to-safe"] == nil)
        #expect(server.files["/home/safe/keep.txt"] == Data("keep".utf8))
        #expect(!server.directories.contains("/home/tree"))
    }

    @Test func sftpTransfersUploadDownloadFoldersAtomicTempResumeAndMtime() async throws {
        let localRoot = FileManager.default.temporaryDirectory
            .appending(path: "sftp-xfer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localRoot) }

        let uploadDir = localRoot.appending(path: "bundle", directoryHint: .isDirectory)
        let nestedDir = uploadDir.appending(path: "nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let expectedDate = Date(timeIntervalSince1970: 1_700_000_123)
        let topBytes = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 * 3 + 1) })
        let nestedBytes = Data("nested-sftp-payload".utf8)
        let topFile = uploadDir.appending(path: "data.bin")
        let nestedFile = nestedDir.appending(path: "note.txt")
        try topBytes.write(to: topFile)
        try nestedBytes.write(to: nestedFile)
        try FileManager.default.setAttributes([.modificationDate: expectedDate], ofItemAtPath: topFile.path)
        try FileManager.default.setAttributes(
            [.modificationDate: expectedDate],
            ofItemAtPath: nestedFile.path
        )

        let serverStore = SSHServer(
            login: Self.login,
            file: Data(),
            extensions: ["posix-rename@openssh.com": "1"],
            initialFiles: ["/home/seed.txt": Data("seed".utf8)]
        )
        let pool = FileServerPool(connect: { _, _, _ in
            SSHServer(
                login: Self.login,
                file: Data(),
                extensions: ["posix-rename@openssh.com": "1"],
                sharedStore: serverStore
            )
        })
        let server = serverStore
        let remoteFolder = try #require(FileServerAddress(URL(string: "sftp://example.test/home/")!))

        pool.setTrustedServers([remoteFolder.server: SSHServer.fingerprint])
        // 1. Recursive folder upload succeeds byte-for-byte with atomic rename & mtime preserved.
        let upState = await FileServerTransfers.upload(
            localURLs: [uploadDir],
            to: remoteFolder,
            login: Self.login,
            using: pool,
            onState: { _ in }
        )
        guard case .completed = upState else {
            Issue.record("Expected upload .completed, got \(upState)")
            return
        }
        #expect(server.files["/home/bundle/data.bin"] == topBytes)
        #expect(server.files["/home/bundle/nested/note.txt"] == nestedBytes)
        #expect(server.modifiedTimes["/home/bundle/data.bin"] == expectedDate)
        #expect(server.files.keys.allSatisfy { !$0.hasSuffix(".part") })
        #expect(server.standardRenameCount == 2)

        // 2. Recursive folder download brings everything back byte-for-byte with mtime preserved.
        let dlDir = localRoot.appending(path: "downloaded", directoryHint: .isDirectory)
        let remoteBundleURL = try #require(URL(string: "sftp://example.test/home/bundle/"))
        let dlState = await FileServerTransfers.download(
            remoteURLs: [remoteBundleURL],
            to: dlDir,
            login: Self.login,
            using: pool,
            onState: { _ in }
        )
        guard case .completed = dlState else {
            Issue.record("Expected download .completed, got \(dlState)")
            return
        }
        #expect(try Data(contentsOf: dlDir.appending(path: "bundle/data.bin")) == topBytes)
        #expect(try Data(contentsOf: dlDir.appending(path: "bundle/nested/note.txt")) == nestedBytes)
        let dlAttrs = try FileManager.default.attributesOfItem(
            atPath: dlDir.appending(path: "bundle/data.bin").path
        )
        #expect(dlAttrs[.modificationDate] as? Date == expectedDate)

        // 3. Failed mid-upload leaves NO partial file under the final name and cleans up temp.
        let brokenFile = localRoot.appending(path: "broken.bin")
        let brokenBytes = Data((0..<80_000).map { UInt8(truncatingIfNeeded: $0) })
        try brokenBytes.write(to: brokenFile)
        server.failWriteAfterOffset = 32_768
        let failedUp = await FileServerTransfers.upload(
            localURLs: [brokenFile],
            to: remoteFolder,
            login: Self.login,
            using: pool,
            onState: { _ in }
        )
        guard case .failed = failedUp else {
            Issue.record("Expected .failed, got \(failedUp)")
            return
        }
        #expect(server.files["/home/broken.bin"] == nil)
        #expect(server.files.keys.allSatisfy { !$0.contains("broken.bin") })

        // 4. SFTP resume download uses byte offset when partial size & modified time match,
        //    and restarts from 0 when modified time mismatches.
        let resumeDir = localRoot.appending(path: "resume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resumeDir, withIntermediateDirectories: true)
        let resumeRemoteURL = try #require(URL(string: "sftp://example.test/home/bundle/data.bin"))
        let partialPath = resumeDir.appending(path: ".data.bin.part")
        let metaPath = resumeDir.appending(path: ".data.bin.part.meta")
        try Data(topBytes.prefix(10_000)).write(to: partialPath)
        let matchingMeta = PartialDownloadMetadata(
            remoteURL: resumeRemoteURL.absoluteString,
            totalSize: Int64(topBytes.count),
            modifiedEpoch: Int64(expectedDate.timeIntervalSince1970)
        )
        try JSONEncoder().encode(matchingMeta).write(to: metaPath)
        server.readOffsets.removeAll()
        let resumed = await FileServerTransfers.download(
            remoteURLs: [resumeRemoteURL],
            to: resumeDir,
            login: Self.login,
            using: pool,
            onState: { _ in }
        )
        guard case .completed = resumed else {
            Issue.record("Expected resumed download .completed, got \(resumed)")
            return
        }
        #expect(server.readOffsets.first == 10_000)
        #expect(try Data(contentsOf: resumeDir.appending(path: "data.bin")) == topBytes)

        // Mismatched mtime restarts from byte 0.
        try? FileManager.default.removeItem(at: resumeDir.appending(path: "data.bin"))
        try Data(topBytes.prefix(10_000)).write(to: partialPath)
        let staleMeta = PartialDownloadMetadata(
            remoteURL: resumeRemoteURL.absoluteString,
            totalSize: Int64(topBytes.count),
            modifiedEpoch: Int64(expectedDate.timeIntervalSince1970) - 60
        )
        try JSONEncoder().encode(staleMeta).write(to: metaPath)
        server.readOffsets.removeAll()
        let restarted = await FileServerTransfers.download(
            remoteURLs: [resumeRemoteURL],
            to: resumeDir,
            login: Self.login,
            using: pool,
            onState: { _ in }
        )
        guard case .completed = restarted else {
            Issue.record("Expected restarted download .completed, got \(restarted)")
            return
        }
        #expect(server.readOffsets.first == 0)
        #expect(try Data(contentsOf: resumeDir.appending(path: "data.bin")) == topBytes)
    }
}

private final class Counter: @unchecked Sendable {
    private var count = 0
    var value: Int { count }
    func increment() { count += 1 }
}

private final class SSHPoolHarness: @unchecked Sendable {
    private(set) var loginCount = 0
    private var servers: [SSHServer] = []

    var connect: StreamConnector {
        { _, _, _ in
            self.loginCount += 1
            let server = SSHServer(
                login: ServerLogin(user: "alice", password: "one"),
                file: Data("data".utf8),
                acceptAnyLogin: true
            )
            self.servers.append(server)
            return server
        }
    }

    func dropAll() {
        for server in servers { server.close() }
    }

    func dropNextStatOnActive() {
        for server in servers { server.dropNextStat() }
    }
}

/// An SSH server with one file and one directory. It answers each write at once, so a read never waits.
private final class SSHServer: ByteStream, @unchecked Sendable {
    private static let version = "SSH-2.0-Test"

    private final class BackingStore: @unchecked Sendable {
        var files: [String: Data] = [:]
        var directories: Set<String> = ["/home"]
        var symlinks: [String: String] = [:]
        var modes: [String: UInt16] = [:]
        var modifiedTimes: [String: Date] = [:]
        var posixRenameCount = 0
        var standardRenameCount = 0
        var copyDataCount = 0
        var readOffsets: [UInt64] = []
        var failWriteAfterOffset: UInt64?
        var refuseRenameMessage: String?
    }

    private let store: BackingStore
    private static let signingKey = Curve25519.Signing.PrivateKey()
    static let hostKey: Data = {
        var key = SSHWriter()
        key.string("ssh-ed25519")
        key.string(signingKey.publicKey.rawRepresentation)
        return key.data
    }()
    static let fingerprint = "SHA256:" + Data(SHA256.hash(data: hostKey)).base64EncodedString().dropLast()
    var badSignatureAt: Int?
    private(set) var keyExchanges = 0
    private(set) var authenticationRequests = 0
    private(set) var closedHandles: [Data] = []
    var files: [String: Data] {
        get { store.files }
        set { store.files = newValue }
    }
    var directories: Set<String> {
        get { store.directories }
        set { store.directories = newValue }
    }
    var symlinks: [String: String] {
        get { store.symlinks }
        set { store.symlinks = newValue }
    }
    var modes: [String: UInt16] {
        get { store.modes }
        set { store.modes = newValue }
    }
    var modifiedTimes: [String: Date] {
        get { store.modifiedTimes }
        set { store.modifiedTimes = newValue }
    }
    var posixRenameCount: Int {
        get { store.posixRenameCount }
        set { store.posixRenameCount = newValue }
    }
    var standardRenameCount: Int {
        get { store.standardRenameCount }
        set { store.standardRenameCount = newValue }
    }
    var copyDataCount: Int {
        get { store.copyDataCount }
        set { store.copyDataCount = newValue }
    }
    var readOffsets: [UInt64] {
        get { store.readOffsets }
        set { store.readOffsets = newValue }
    }
    var failWriteAfterOffset: UInt64? {
        get { store.failWriteAfterOffset }
        set { store.failWriteAfterOffset = newValue }
    }
    var refuseRenameMessage: String? {
        get { store.refuseRenameMessage }
        set { store.refuseRenameMessage = newValue }
    }
    var failNextReadDir: (UInt32, String)?
    private let login: ServerLogin
    private let method: String
    private let file: Data
    private let extensions: [String: String]
    private let availableSpace: (fragmentSize: UInt64, availableBlocks: UInt64)?
    private let acceptAnyLogin: Bool
    private var dropOnNextStat: Bool
    private var closed = false
    private var handleSequence = 0
    private var openFileHandles: [Data: (path: String, isWrite: Bool)] = [:]
    private var openDirPaths: [Data: String] = [:]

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
    private var listedHandles: Set<Data> = []

    init(
        login: ServerLogin,
        method: String = "password",
        file: Data,
        extensions: [String: String] = [:],
        availableSpace: (fragmentSize: UInt64, availableBlocks: UInt64)? = nil,
        acceptAnyLogin: Bool = false,
        dropOnNextStat: Bool = false,
        initialFiles: [String: Data]? = nil,
        initialSymlinks: [String: String] = [:],
        sharedStore: SSHServer? = nil
    ) {
        self.store = sharedStore?.store ?? BackingStore()
        self.login = login
        self.method = method
        self.file = file
        self.extensions = extensions
        self.availableSpace = availableSpace
        self.acceptAnyLogin = acceptAnyLogin
        self.dropOnNextStat = dropOnNextStat
        if sharedStore == nil, let initialFiles {
            self.files = initialFiles
            for path in initialFiles.keys {
                let parts = path.split(separator: "/")
                var prefix = ""
                for part in parts.dropLast() {
                    prefix += "/\(part)"
                    directories.insert(prefix)
                }
            }
        }
        if sharedStore == nil {
            self.symlinks = initialSymlinks
            for path in initialSymlinks.keys {
                let parts = path.split(separator: "/")
                var prefix = ""
                for part in parts.dropLast() {
                    prefix += "/\(part)"
                    directories.insert(prefix)
                }
            }
        }
    }

    func close() {
        closed = true
        output = Data()
    }

    func dropNextStat() {
        dropOnNextStat = true
    }

    func read() async throws -> Data? {
        if closed { return nil }
        defer { output = Data() }
        return output.isEmpty ? nil : output
    }

    func write(_ data: Data) async throws {
        if closed { throw URLError(.networkConnectionLost) }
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
        let hostKey = Self.hostKey

        let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirPoint))
        var transcript = SSHWriter()
        for part in [
            clientVersion ?? Data(), Data(Self.version.utf8), theirOffer, ourOffer, hostKey, theirPoint,
            ourPoint,
        ] { transcript.string(part) }
        var shared = SSHWriter()
        shared.number(secret.withUnsafeBytes { Data($0) })
        let hash = Data(SHA256.hash(data: transcript.data + shared.data))
        var signature = SSHWriter()
        signature.string("ssh-ed25519")
        let signer = badSignatureAt == keyExchanges ? Curve25519.Signing.PrivateKey() : Self.signingKey
        signature.string(try signer.signature(for: hash))
        var reply = SSHWriter(.keyExchangeECDHReply)
        for part in [hostKey, ourPoint, signature.data] { reply.string(part) }
        try send(reply, duringKeyExchange: true)
        try send(SSHWriter(.newKeys), duringKeyExchange: true)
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
            authenticationRequests += 1
            let user = try body.text()
            _ = try body.string()
            switch try body.text() {
            case "password" where method == "password":
                _ = try body.bool()
                let password = try body.text()
                try finishLogin(acceptAnyLogin || (user == login.user && password == login.password))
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
        func attributes(
            _ writer: inout SSHWriter,
            kind: FileListing.Entry.Kind,
            size: Int64,
            mode: UInt16? = nil,
            modified: Date? = nil
        ) {
            let perms: UInt32 =
                switch kind {
                case .directory: 0o040000 | UInt32(mode ?? 0o755)
                case .link: 0o120000 | UInt32(mode ?? 0o777)
                default: 0o100000 | UInt32(mode ?? 0o644)
                }
            let epoch = UInt32(
                clamping: Int64((modified ?? Date(timeIntervalSince1970: 60)).timeIntervalSince1970)
            )
            writer.uint32(1 | 2 | 4 | 8)
            writer.uint64(kind == .directory ? 0 : UInt64(max(0, size)))
            writer.uint32(501)
            writer.uint32(20)
            writer.uint32(perms)
            writer.uint32(epoch)
            writer.uint32(epoch)
        }
        func trim(_ raw: String) -> String {
            var s = raw
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }
        func hasCustomTree() -> Bool { !files.isEmpty || !symlinks.isEmpty || directories.count > 1 }
        switch kind {
        case 1:
            // The number is the version, followed by optional extension name/data pairs.
            try reply(2) { writer in
                for (name, value) in extensions.sorted(by: { $0.key < $1.key }) {
                    writer.string(name)
                    writer.string(value)
                }
            }
        case 4:
            let handle = try request.string()
            closedHandles.append(handle)
            listedHandles.remove(handle)
            openFileHandles.removeValue(forKey: handle)
            openDirPaths.removeValue(forKey: handle)
            try fail(0, "OK")
        case 7, 17:
            if dropOnNextStat {
                dropOnNextStat = false
                close()
                throw URLError(.networkConnectionLost)
            }
            let path = trim(try request.text())
            if hasCustomTree() {
                if kind == 7, symlinks[path] != nil {
                    return try reply(105) { attributes(&$0, kind: .link, size: 0, mode: modes[path]) }
                }
                if let data = files[path] {
                    return try reply(105) {
                        attributes(
                            &$0,
                            kind: .file,
                            size: Int64(data.count),
                            mode: modes[path],
                            modified: modifiedTimes[path]
                        )
                    }
                }
                if directories.contains(path) {
                    return try reply(105) {
                        attributes(
                            &$0,
                            kind: .directory,
                            size: 0,
                            mode: modes[path],
                            modified: modifiedTimes[path]
                        )
                    }
                }
                return try fail(2, "Not here")
            }
            guard path == "/file" || path == "/home" else { return try fail(2, "Not here") }
            try reply(105) {
                attributes(
                    &$0,
                    kind: path == "/home" ? .directory : .file,
                    size: path == "/home" ? 0 : Int64(file.count)
                )
            }
        case 9:  // SSH_FXP_SETSTAT
            let path = trim(try request.text())
            let flags = try request.uint32()
            if flags & 0x1 != 0 { _ = try request.uint64() }
            if flags & 0x2 != 0 {
                _ = try request.uint32()
                _ = try request.uint32()
            }
            if flags & 0x4 != 0 {
                let perms = try request.uint32()
                modes[path] = UInt16(perms & 0o7777)
            }
            if flags & 0x8 != 0 {
                _ = try request.uint32()  // atime
                let mtime = try request.uint32()
                modifiedTimes[path] = Date(timeIntervalSince1970: Double(mtime))
            }
            try fail(0, "OK")
        case 13:  // SSH_FXP_REMOVE
            let path = trim(try request.text())
            if files.removeValue(forKey: path) != nil || symlinks.removeValue(forKey: path) != nil {
                try fail(0, "OK")
            } else {
                try fail(2, "No such file")
            }
        case 14:  // SSH_FXP_MKDIR
            let path = trim(try request.text())
            _ = try? request.uint32()
            if directories.contains(path) || files[path] != nil {
                try fail(4, "Already exists")
            } else {
                directories.insert(path)
                try fail(0, "OK")
            }
        case 15:  // SSH_FXP_RMDIR
            let path = trim(try request.text())
            guard directories.contains(path) else { return try fail(2, "No such directory") }
            let prefix = path + "/"
            let nonEmpty =
                files.keys.contains { $0.hasPrefix(prefix) }
                || directories.contains { $0.hasPrefix(prefix) }
                || symlinks.keys.contains { $0.hasPrefix(prefix) }
            if nonEmpty { return try fail(4, "Directory not empty") }
            directories.remove(path)
            try fail(0, "OK")
        case 16:
            try reply(104) {
                $0.uint32(1)
                $0.string("/home")
                $0.string("")
                $0.uint32(0)
            }
        case 18:  // SSH_FXP_RENAME
            let source = trim(try request.text())
            let dest = trim(try request.text())
            standardRenameCount += 1
            if let message = refuseRenameMessage { return try fail(3, message) }
            if files[dest] != nil || directories.contains(dest) { return try fail(4, "Exists") }
            if let data = files.removeValue(forKey: source) {
                files[dest] = data
                if let mt = modifiedTimes.removeValue(forKey: source) { modifiedTimes[dest] = mt }
                try fail(0, "OK")
            } else {
                try fail(2, "No such file")
            }
        case 19:  // SSH_FXP_READLINK
            let path = trim(try request.text())
            guard let target = symlinks[path] else { return try fail(2, "Not a link") }
            try reply(104) {
                $0.uint32(1)
                $0.string(target)
                $0.string("")
                $0.uint32(0)
            }
        case 3:
            let path = trim(try request.text())
            let flags = try request.uint32()
            _ = try? request.uint32()
            handleSequence += 1
            let handle = Data("file-\(handleSequence)".utf8)
            let isWrite = (flags & 0x2) != 0
            let isTrunc = (flags & 0x10) != 0
            openFileHandles[handle] = (path: path, isWrite: isWrite)
            if isWrite {
                if isTrunc || files[path] == nil {
                    files[path] = Data()
                }
            }
            try reply(102) { $0.string(handle) }
            if !hasCustomTree() { offerKeys() }
        case 11:
            let path = trim(try request.text())
            handleSequence += 1
            let handle = Data("dir-\(handleSequence)".utf8)
            openDirPaths[handle] = path
            try reply(102) { $0.string(handle) }
        case 12:
            let handle = try request.string()
            if let failure = failNextReadDir {
                failNextReadDir = nil
                return try fail(failure.0, failure.1)
            }
            guard listedHandles.insert(handle).inserted else { return try fail(1, "End") }
            if hasCustomTree(), let dirPath = openDirPaths[handle] {
                let prefix = dirPath == "/" ? "/" : dirPath + "/"
                var listed: [(String, FileListing.Entry.Kind, Int64, UInt16?)] = []
                var seen: Set<String> = []
                for (fp, data) in files where fp.hasPrefix(prefix) {
                    let rest = fp.dropFirst(prefix.count)
                    let name = String(rest.split(separator: "/")[0])
                    if seen.insert(name).inserted {
                        let isSub = rest.contains("/")
                        listed.append(
                            (name, isSub ? .directory : .file, isSub ? 0 : Int64(data.count), modes[fp])
                        )
                    }
                }
                for dp in directories where dp.hasPrefix(prefix) {
                    let rest = dp.dropFirst(prefix.count)
                    guard let first = rest.split(separator: "/").first else { continue }
                    let name = String(first)
                    if seen.insert(name).inserted {
                        listed.append((name, .directory, 0, modes[prefix + name]))
                    }
                }
                for (lp, _) in symlinks where lp.hasPrefix(prefix) {
                    let rest = lp.dropFirst(prefix.count)
                    guard let first = rest.split(separator: "/").first else { continue }
                    let name = String(first)
                    if seen.insert(name).inserted {
                        listed.append((name, rest.contains("/") ? .directory : .link, 0, modes[lp]))
                    }
                }
                listed.sort { $0.0 < $1.0 }
                try reply(104) { writer in
                    writer.uint32(UInt32(listed.count))
                    for item in listed {
                        let itemPath = prefix + item.0
                        writer.string(item.0)
                        writer.string("")
                        attributes(
                            &writer,
                            kind: item.1,
                            size: item.2,
                            mode: item.3,
                            modified: modifiedTimes[itemPath]
                        )
                    }
                }
            } else {
                try reply(104) {
                    $0.uint32(2)
                    for name in ["file", "sub"] {
                        $0.string(name)
                        $0.string(name == "file" ? "-rw-r--r-- 1 owner group 0 Jan 1 1970 file" : "")
                        attributes(
                            &$0,
                            kind: name == "sub" ? .directory : .file,
                            size: name == "sub" ? 0 : Int64(file.count)
                        )
                    }
                }
            }
        case 5:
            let handle = try request.string()
            let startU64 = try request.uint64()
            readOffsets.append(startU64)
            let start = Int(startU64)
            let count = Int(try request.uint32())
            let sourceData: Data =
                if hasCustomTree(), let info = openFileHandles[handle], let stored = files[info.path] {
                    stored
                } else {
                    file
                }
            guard start < sourceData.count else { return try fail(1, "End") }
            // A server may send less than was asked for.
            let part = sourceData.dropFirst(start).prefix(min(count, 30_000))
            try reply(103) { $0.string(part) }
        case 6:  // SSH_FXP_WRITE
            let handle = try request.string()
            let offsetU64 = try request.uint64()
            let data = try request.string()
            guard let info = openFileHandles[handle], info.isWrite else {
                return try fail(4, "Bad handle")
            }
            if let limit = failWriteAfterOffset, offsetU64 >= limit {
                failWriteAfterOffset = nil
                return try fail(4, "Simulated write break")
            }
            var existing = files[info.path] ?? Data()
            let offset = Int(offsetU64)
            if offset > existing.count {
                existing.append(Data(count: offset - existing.count))
            }
            let endOffset = offset + data.count
            if endOffset > existing.count {
                existing.replaceSubrange(offset..<existing.count, with: data.prefix(existing.count - offset))
                existing.append(data.dropFirst(existing.count - offset))
            } else {
                existing.replaceSubrange(offset..<endOffset, with: data)
            }
            files[info.path] = existing
            try fail(0, "OK")
        case 200:
            let name = try request.text()
            switch name {
            case "statvfs@openssh.com":
                guard let space = availableSpace else { return try fail(8, "Unsupported") }
                try reply(201) { writer in
                    writer.uint64(4096)  // f_bsize
                    writer.uint64(space.fragmentSize)  // f_frsize
                    writer.uint64(10_000)  // f_blocks
                    writer.uint64(space.availableBlocks)  // f_bfree
                    writer.uint64(space.availableBlocks)  // f_bavail
                    for _ in 0..<6 { writer.uint64(0) }
                }
            case "posix-rename@openssh.com":
                let source = trim(try request.text())
                let dest = trim(try request.text())
                posixRenameCount += 1
                if let message = refuseRenameMessage { return try fail(3, message) }
                if let data = files.removeValue(forKey: source) {
                    files[dest] = data
                    try fail(0, "OK")
                } else {
                    try fail(2, "No such file")
                }
            case "copy-data":
                let readHandle = try request.string()
                _ = try request.uint64()
                _ = try request.uint64()
                let writeHandle = try request.string()
                _ = try request.uint64()
                copyDataCount += 1
                guard let readInfo = openFileHandles[readHandle],
                    let writeInfo = openFileHandles[writeHandle],
                    let data = files[readInfo.path]
                else { return try fail(2, "No such file") }
                files[writeInfo.path] = data
                try fail(0, "OK")
            default:
                try fail(8, "Unsupported")
            }
        default: try fail(0, "")
        }
    }
}
