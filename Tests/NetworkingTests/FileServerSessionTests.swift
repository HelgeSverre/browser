import ConformanceSupport
import Foundation
import Security
import Synchronization
import Testing

@testable import Networking

/// The loopback server creates a self-signed certificate. Trust only these test identities.
func loopbackPool(trusting identities: [ClientIdentity]) -> FileServerPool {
    let fingerprints = identities.map(\.fingerprint)
    return FileServerPool { host, port, security in
        try NetworkStream(host: host, port: port, security: security) { trust, name in
            guard name == "127.0.0.1",
                let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
            else { return false }
            return fingerprints.contains(ServerCertificate(leaf).fingerprint)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct FileServerSessionTests {
    private static let files = [
        "docs/notes.txt": Data("Hello".utf8),
        "docs/inner/more.txt": Data("More".utf8),
        "a #?%\u{F8}.bin": Data([0, 0x0D, 0x0A, 0xFF]),
    ]

    private func url(_ server: URL, _ path: String) throws -> URL {
        try #require(URL(string: server.absoluteString + path))
    }

    @Test func aServerThatNeedsALoginGetsTheOneTheUserGives() async throws {
        let login = ServerLogin(user: "name", password: "p@ss: w\u{F8}rd/1")
        try await withFTPServer(files: Self.files, login: login) { server in
            let session = BrowserSession()
            func question(at url: URL) async -> LoginRequired? {
                await #expect(throws: LoginRequired.self) { try await session.navigate(to: url) }
            }
            let first = try #require(await question(at: server))
            #expect(first.user == nil && first.message == "Who are you?")
            #expect("\(server)" == first.server + "/" && first.url == server)
            await session.signIn(ServerLogin(user: "name", password: "wrong"), for: first)
            #expect(await question(at: server)?.user == "name")
            await session.signIn(login, for: first)
            #expect(try await session.navigate(to: server).url == server)
            #expect(try await session.navigate(to: url(server, "docs/notes.txt")).data == Data("Hello".utf8))

            let saved = BrowserSession()
            saved.credentials.withLock { $0.save(login, for: first.server) }
            #expect(try await saved.navigate(to: server).url == server)

            let address = try #require(FileServerAddress(server)?.url(with: login))
            #expect(address != server)
            #expect(try await BrowserSession().navigate(to: address).url == server)
        }
    }

    @Test(arguments: [true, false])
    func aDirectoryIsListedWithOrWithoutTheModernCommands(isModern: Bool) async throws {
        try await withFTPServer(files: Self.files, isModern: isModern) { server in
            // The address lacks the slash that relative links need.
            let response = try await BrowserSession().navigate(to: url(server, "docs"))
            #expect(response.url == (try url(server, "docs/")))
            #expect(response.mimeType == FileListing.mediaType)
            let entries = try #require(FileListing(body: response.data)).entries
                .sorted { $0.name.count < $1.name.count }
            #expect(entries.map(\.name) == [Data("inner".utf8), Data("notes.txt".utf8)])
            #expect(entries.map(\.kind) == [.directory, .file])
            #expect(entries.last?.size == 5)
            let listing = try #require(FileListing(body: response.data))
            let place = try #require(listing.place)
            #expect(!place.isLocal)
            #expect(place.isEncrypted == false)
            #expect(place.isUnencryptedRemote)
            #expect(place.offers.contains(.download))
            #expect(place.offers.contains(.reportAccess) == isModern)
            #expect(!listing.path.isEmpty)
            #expect(listing.readAt > Date(timeIntervalSince1970: 0))
        }
    }

    @Test(arguments: ["ftps", "ftpes"])
    func anUntrustedCertificateGetsNoLogin(scheme: String) async throws {
        let controller = FTPServerController()
        let login = ServerLogin(user: "reader", password: "fixture")
        try await withFTPServer(scheme, files: Self.files, login: login, controller: controller) { server in
            let address = try #require(FileServerAddress(server))
            let session = BrowserSession()
            session.credentials.withLock { $0.save(login, for: address.server) }
            await #expect(throws: URLError.self) { try await session.navigate(to: server) }
            #expect(controller.commands.isEmpty)
        }
    }

    @Test(arguments: ["ftps", "ftpes"])
    func aFileArrivesOverTLS(scheme: String) async throws {
        let identity = try ClientIdentity(named: "loopback.test")
        let controller = FTPServerController()
        let login = ServerLogin(user: "reader", password: "fixture")
        try await withFTPServer(
            scheme,
            files: Self.files,
            login: login,
            controller: controller,
            certificate: identity
        ) { server in
            let address = try #require(FileServerAddress(server))
            let file = try url(server, "docs/notes.txt")
            let pool = loopbackPool(trusting: [identity])
            let session = BrowserSession(savedCookies: [], writeCookies: nil, fileServerPool: pool)
            session.credentials.withLock { $0.save(login, for: address.server) }
            let first = await #expect(throws: FileServerTrustRequired.self) {
                try await session.navigate(to: file)
            }
            #expect(first?.expected == nil && first?.presented == identity.fingerprint)
            let old = try ClientIdentity(named: "loopback.test").fingerprint
            pool.setTrustedServers([address.server: old])
            let changed = await #expect(throws: FileServerTrustRequired.self) {
                try await session.navigate(to: file)
            }
            let challenge = try #require(changed)
            #expect(challenge.expected == old && challenge.presented == identity.fingerprint)
            #expect(challenge.url == file)
            #expect(controller.commands.isEmpty)
            pool.setTrustedServers([challenge.server: challenge.presented])
            let response = try await session.navigate(to: file)
            #expect(controller.loginCount == 1)
            #expect(response.mimeType == "text/plain")
            #expect(response.data == Data("Hello".utf8))
        }
    }

    @Test func aDifferentCertificateOnTheDataConnectionStopsTheTransfer() async throws {
        let control = try ClientIdentity(named: "loopback.test")
        let data = try ClientIdentity(named: "loopback.test")
        try await withFTPServer("ftps", files: Self.files, certificate: control, dataCertificate: data) {
            server in
            let address = try #require(FileServerAddress(server))
            let pool = loopbackPool(trusting: [control, data])
            pool.setTrustedServers([address.server: control.fingerprint])
            let session = BrowserSession(savedCookies: [], writeCookies: nil, fileServerPool: pool)
            let error = await #expect(throws: URLError.self) {
                try await session.navigate(to: url(server, "docs/notes.txt"))
            }
            #expect(error?.code == .serverCertificateUntrusted)
        }
    }

    @Test func aFileThatNoTabCanShowIsSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withFTPServer(files: Self.files) { server in
            let file = try url(server, "a%20%23%3F%25%C3%B8.bin")
            let session = BrowserSession()
            let download = try #require(
                try await session.navigate(to: file, downloadFolder: folder).download
            )
            var last: Download.State?
            for await state in download.updates { last = state }
            guard case .saved(let place) = last else {
                Issue.record("Expected a saved file, not \(String(describing: last))")
                return
            }
            #expect(place.lastPathComponent == "a #?%\u{F8}.bin")
            #expect(try Data(contentsOf: place) == Self.files["a #?%\u{F8}.bin"])
        }
    }

    @Test func onlyANavigationToAnAllowedPortReachesTheServer() async throws {
        try await withFTPServer(files: Self.files) { server in
            let session = BrowserSession()
            await #expect(throws: BrowserSessionError.self) { try await session.fetch(server) }
            await #expect(throws: BrowserSessionError.policyRejected) {
                try await session.navigate(to: #require(URL(string: "ftp://127.0.0.1:25/")))
            }
            // The server's own words explain a missing file, distinct from permission refusal.
            let error = await #expect(throws: URLError.self) {
                try await session.navigate(to: url(server, "missing"))
            }
            #expect(error?.code == .fileDoesNotExist)
            #expect(error?.localizedDescription == "No such file")
            #expect(FTPReply(code: 550, text: "No such file").error.code == .fileDoesNotExist)
            #expect(
                FTPReply(code: 550, text: "private: Permission denied").error.code == .noPermissionsToReadFile
            )
            #expect(
                FTPReply(code: 553, text: "Access denied").error.code == .noPermissionsToReadFile
            )
        }
    }

    @Test func openingThreeFoldersLogsInOnce() async throws {
        let controller = FTPServerController(
            loginDirectory: "/home/my \"dir\"",
            extraFeatures: ["REST STREAM", "MFMT", "AVBL", "SITE CHMOD UTIME"],
            availableSpace: 42_000_000
        )
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let session = BrowserSession()
            _ = try await session.navigate(to: server)
            _ = try await session.navigate(to: url(server, "docs/"))
            _ = try await session.navigate(to: url(server, "docs/inner/"))
            // Re-opening a relative folder after CWD proves PWD reset works.
            let docs = try await session.navigate(to: url(server, "docs/"))
            let entries = try #require(FileListing(body: docs.data)).entries
            #expect(entries.map(\.name).contains(Data("notes.txt".utf8)))
            #expect(controller.loginCount == 1)

            let caps = try await session.fileServerCapabilities(for: server)
            #expect(caps.listsFacts)
            #expect(caps.supportsResume)
            #expect(caps.supportsSetModifiedTime)
            #expect(caps.supportsAvailableSpace)
            #expect(caps.supportsChangePermissions)
            #expect(try await session.fileServerAvailableSpace(for: server) == 42_000_000)
            #expect(controller.loginCount == 1)
        }
    }

    @Test func droppedIdleConnectionReconnectsOnNextRead() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let session = BrowserSession()
            _ = try await session.navigate(to: server)
            #expect(controller.loginCount == 1)
            controller.dropAllConnections()
            let docs = try await session.navigate(to: url(server, "docs/"))
            let entries = try #require(FileListing(body: docs.data)).entries
            #expect(entries.map(\.name).contains(Data("notes.txt".utf8)))
            #expect(controller.loginCount == 2)
        }
    }

    @Test func idleConnectionClosesAfterTimeout() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let pool = FileServerPool(idleTimeout: .milliseconds(80))
            let address = try #require(FileServerAddress(server))
            let login = ServerLogin(user: "anonymous", password: "anonymous@")
            _ = try await pool.list(address, login: login)
            #expect(await pool.openConnectionCount() == 1)
            try await Task.sleep(for: .milliseconds(250))
            #expect(await pool.openConnectionCount() == 0)
        }
    }

    @Test func separateAccountsAndSessionsDoNotShareConnections() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let firstAccount = try #require(
                FileServerAddress(server)?.url(with: ServerLogin(user: "alice", password: "one"))
            )
            let secondAccount = try #require(
                FileServerAddress(server)?.url(with: ServerLogin(user: "bob", password: "two"))
            )
            let sessionA = BrowserSession()
            let sessionB = BrowserSession()
            _ = try await sessionA.navigate(to: firstAccount)
            _ = try await sessionA.navigate(to: secondAccount)
            #expect(controller.loginCount == 2)
            #expect(await sessionA.fileServerPool.openConnectionCount() == 2)

            _ = try await sessionB.navigate(to: firstAccount)
            #expect(controller.loginCount == 3)
            #expect(await sessionB.fileServerPool.openConnectionCount() == 1)
        }
    }

    @Test func transferRunsConcurrentlyWithBrowsingOrWaitsAtLimit() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let session = BrowserSession()
            _ = try await session.navigate(to: server)
            #expect(controller.loginCount == 1)

            controller.setHoldNextTransfer(true)
            let fileURL = try url(server, "docs/notes.txt")
            let transferTask = Task { try await session.navigate(to: fileURL) }
            await controller.waitForHeldTransfer()

            // Browsing completes while the file transfer is still held open on its second connection.
            let browse = try await session.navigate(to: url(server, "docs/"))
            #expect(browse.mimeType == FileListing.mediaType)
            #expect(controller.loginCount == 2)

            controller.releaseHeldTransfer()
            #expect(try await transferTask.value.data == Data("Hello".utf8))
        }

        let limited = FTPServerController(maxConnections: 1)
        try await withFTPServer(files: Self.files, controller: limited) { server in
            let session = BrowserSession()
            _ = try await session.navigate(to: server)
            #expect(limited.loginCount == 1)
            // With maxConnections == 1, the second login is rejected with 421 and waits for primary.
            let file = try await session.navigate(to: url(server, "docs/notes.txt"))
            #expect(file.data == Data("Hello".utf8))
            #expect(limited.loginCount == 1)
        }
    }

    @Test func mutatingCommandIsNeverRetriedAndCancelDoesNotCorrupt() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let pool = FileServerPool()
            let address = try #require(FileServerAddress(server))
            let login = ServerLogin(user: "anonymous", password: "anonymous@")
            _ = try await pool.list(address, login: login)

            controller.dropAfterReceiving("MKD")
            await #expect(throws: URLError.self) {
                try await pool.withWrite(for: address, login: login) { client in
                    let ftp = try #require(client as? FTPClient)
                    _ = try await ftp.sendCommand("MKD", Data("newdir".utf8))
                }
            }
            #expect(controller.commands.count { $0.hasPrefix("MKD ") } == 1)

            // Cancelling a running read discards that connection so the next command succeeds cleanly.
            controller.setHoldNextTransfer(true)
            let notesAddress = try #require(FileServerAddress(url(server, "docs/notes.txt")))
            let cancelledTask = Task {
                try await pool.withTransfer(for: notesAddress, login: login, kind: .read) { client in
                    guard case .file = try await client.open(notesAddress.path) else { return Data() }
                    var collected = Data()
                    try await client.read { collected.append($0) }
                    return collected
                }
            }
            await controller.waitForHeldTransfer()
            cancelledTask.cancel()
            controller.releaseHeldTransfer()
            _ = try? await cancelledTask.value

            let after = try await pool.list(address, login: login)
            #expect(after.listing.entries.map(\.name).contains(Data("docs".utf8)))
        }
    }

    @Test func closeAllCancelsWaitersAndCanRetryPreventsDoubleDelivery() async throws {
        let controller = FTPServerController()
        try await withFTPServer(files: Self.files, controller: controller) { server in
            let pool = FileServerPool()
            let address = try #require(FileServerAddress(server))
            let login = ServerLogin(user: "anonymous", password: "anonymous@")
            _ = try await pool.list(address, login: login)

            // When canRetry returns false after delivery started, a dropped read does not retry.
            let attempts = Mutex(0)
            controller.dropAfterReceiving("CWD")
            await #expect(throws: URLError.self) {
                try await pool.withRead(
                    for: address,
                    login: login,
                    canRetry: { attempts.withLock { $0 == 0 } }
                ) { client in
                    attempts.withLock { $0 += 1 }
                    _ = try await client.open(Data("docs/".utf8))
                }
            }
            #expect(attempts.withLock { $0 } == 1)

            // Queued waiters are resumed with CancellationError when closeAll() runs.
            let notesAddress = try #require(FileServerAddress(url(server, "docs/notes.txt")))
            controller.setHoldNextTransfer(true)
            let holder = Task {
                try await pool.withRead(for: notesAddress, login: login) { client in
                    guard case .file = try await client.open(notesAddress.path) else { return Data() }
                    var collected = Data()
                    try await client.read { collected.append($0) }
                    return collected
                }
            }
            await controller.waitForHeldTransfer()
            let waiter = Task {
                try await pool.list(address, login: login)
            }
            // Wait until the waiter task has queued behind the held primary.
            try await Task.sleep(for: .milliseconds(50))
            await pool.closeAll()
            controller.releaseHeldTransfer()
            await #expect(throws: CancellationError.self) { _ = try await waiter.value }
            _ = try? await holder.value
            #expect(await pool.openConnectionCount() == 0)
        }

        // Concurrent initial browse + transfer on a 1-connection server both succeed.
        let limited = FTPServerController(maxConnections: 1)
        try await withFTPServer(files: Self.files, controller: limited) { server in
            let session = BrowserSession()
            async let folder = session.navigate(to: server)
            async let file = session.navigate(to: url(server, "docs/notes.txt"))
            let (folderResponse, fileResponse) = try await (folder, file)
            #expect(folderResponse.mimeType == FileListing.mediaType)
            #expect(fileResponse.data == Data("Hello".utf8))
            #expect(limited.loginCount == 1)
        }
    }

    @Test func capabilitiesAndPWDParsingHandleEdgeCases() {
        let reply = FTPReply(code: 257, text: "\"/dir \"\"quoted\"\"/sub\" is current directory.")
        #expect(reply.directoryPath == Data("/dir \"quoted\"/sub".utf8))
        #expect(FTPReply(code: 250, text: "\"/dir\"").directoryPath == nil)
        #expect(FTPReply(code: 257, text: "unquoted").directoryPath == nil)

        let caps = FileServerCapabilities(
            ftpFeaturesReply: "Features\n MLSTX\n RESTART\n MFMT\n SITE CHMOD UTIME\nEnd"
        )
        #expect(!caps.listsFacts)
        #expect(!caps.supportsResume)
        #expect(caps.supportsSetModifiedTime)
        #expect(!caps.supportsAvailableSpace)
        #expect(caps.supportsChangePermissions)
        #expect(caps.hasFeature("mfmt"))
        #expect(!caps.hasFeature("mlst"))
    }
}
