import ConformanceSupport
import Foundation
import Synchronization
import Testing

@testable import Networking

@Suite(.timeLimit(.minutes(1)))
struct GeminiSessionTests {
    @Test func aSplitReplyArrivesWhole() async throws {
        let request = Mutex(Data())
        try await withGeminiServer { data in
            request.withLock { $0 = data }
            return ServerReply(
                Data("20 text/gemini; lang=nb\r".utf8),
                Data("\n# One\r\n".utf8),
                Data("two".utf8)
            )
        } run: { server in
            let url = try #require(URL(string: server.absoluteString + "a?b#c"))
            let response = try await BrowserSession().navigate(to: url)
            #expect(response.url == url)
            #expect(response.mimeType == "text/gemini")
            #expect(response.data == Data("# One\r\ntwo".utf8))
            #expect(response.gemini?.isIncomplete == false)
            #expect(request.withLock { $0 } == Data("\(server.absoluteString)a?b\r\n".utf8))
            #expect(response.headers.keys.allSatisfy { !$0.contains("certificate") })
        }
    }

    @Test func redirectsStayWithinGeminiAndEnd() async throws {
        let requests = Mutex<[String]>([])
        try await withGeminiServer { data in
            let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
            let path = URL(string: line)?.path ?? ""
            requests.withLock { $0.append(path) }
            return switch path {
            case "/old": ServerReply("31 new\r\n")
            case "/new": ServerReply("20 text/plain\r\nHere")
            case "/web": ServerReply("30 https://example.test/\r\n")
            default: ServerReply("30 /loop\r\n")
            }
        } run: { server in
            let session = BrowserSession()
            let moved = try await session.navigate(to: server.appending(path: "old"))
            #expect(moved.url == server.appending(path: "new"))
            #expect(moved.data == Data("Here".utf8))
            let outside = try await session.navigate(to: server.appending(path: "web"))
            #expect(outside.gemini?.reply.kind == .redirect)
            #expect(outside.gemini?.reply.message == "https://example.test/")
            requests.withLock { $0 = [] }
            await #expect(throws: BrowserSessionError.tooManyRedirects) {
                try await session.navigate(to: server.appending(path: "loop"))
            }
            // The first request and five redirects.
            #expect(requests.withLock(\.count) == 6)
        }
    }

    @Test func anotherCertificateIsRefusedUntilAccepted() async throws {
        let saved = Mutex(KnownServers())
        func session() -> BrowserSession {
            BrowserSession(
                storageDirectory: nil,
                isReadOnly: false,
                savedCookies: [],
                writeCookies: nil,
                knownServers: saved.withLock { $0 },
                writeKnownServers: { servers in
                    saved.withLock { $0 = servers }
                    return true
                }
            )
        }
        var address: URL?
        try await withGeminiServer { _ in
            ServerReply("20 text/plain\r\nFirst")
        } run: { url in
            address = url
            for _ in 1...2 {
                let response = try await session().navigate(to: url)
                #expect(response.data == Data("First".utf8))
            }
        }
        let url = try #require(address)
        let requests = Mutex(0)
        try await withGeminiServer(port: url.port) { _ in
            requests.withLock { $0 += 1 }
            return ServerReply("20 text/plain\r\nSecond")
        } run: { url in
            let change = try await #require(throws: ServerCertificateChanged.self) {
                try await session().navigate(to: url)
            }
            #expect(change.url == url && change.expected != change.presented)
            #expect(requests.withLock { $0 } == 0)
            await session().accept(change)
            #expect(try await session().navigate(to: url).data == Data("Second".utf8))
        }
    }

    @Test func aTypeThatATabCannotShowIsSaved() async throws {
        let bytes = Data([0, 0x0D, 0x0A, 0xFF])
        try await withGeminiServer { _ in
            ServerReply(Data("20 application/zip\r\n".utf8) + bytes.prefix(1), bytes.dropFirst())
        } run: { server in
            let folder = FileManager.default.temporaryDirectory.appending(
                path: UUID().uuidString,
                directoryHint: .isDirectory
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = BrowserSession()
            let download = try #require(
                try await session.navigate(to: server.appending(path: "a/b.zip"), downloadFolder: folder)
                    .download
            )
            for await _ in download.updates {}
            #expect(try Data(contentsOf: folder.appending(path: "b.zip")) == bytes)
        }
    }

    @Test func aBrokenConnectionLeavesAnIncompletePageButNoFile() async throws {
        let breakDownload = AsyncStream<Void>.makeStream()
        defer { breakDownload.continuation.finish() }
        try await withGeminiServer { data in
            let isFile = String(decoding: data, as: UTF8.self).contains("file")
            return ServerReply(
                "20 \(isFile ? "application/zip" : "text/plain")\r\nHalf",
                breaksOff: true,
                breakAfter: isFile ? breakDownload.stream : nil
            )
        } run: { server in
            let session = BrowserSession()
            let page = try await session.navigate(to: server)
            #expect(page.data == Data("Half".utf8))
            #expect(page.gemini?.isIncomplete == true)
            let folder = FileManager.default.temporaryDirectory.appending(
                path: UUID().uuidString,
                directoryHint: .isDirectory
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = server.appending(path: "file")
            let download = try #require(
                try await session.navigate(to: file, downloadFolder: folder).download
            )
            var updates = download.updates.makeAsyncIterator()
            #expect(await updates.next() == .receiving(bytes: 4, total: nil))
            breakDownload.continuation.finish()
            var last: Download.State?
            while let state = await updates.next() { last = state }
            guard case .failed = last else {
                Issue.record("Expected the broken download to fail, got \(String(describing: last))")
                return
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test(arguments: ["", "20", "20 text\r\n", "99 a\r\n", "<html>\r\n", "31\r\n"])
    func aMalformedReplyFails(reply: String) async throws {
        try await withGeminiServer { _ in
            ServerReply(reply)
        } run: { url in
            await #expect(throws: URLError.self) { try await BrowserSession().navigate(to: url) }
        }
    }

    @Test func onlyATopLevelNavigationUsesGemini() async throws {
        let requests = Mutex(0)
        try await withGeminiServer { _ in
            requests.withLock { $0 += 1 }
            return ServerReply("20 text/plain\r\n")
        } run: { server in
            let session = BrowserSession()
            await #expect(throws: BrowserSessionError.self) { try await session.fetch(server) }
            try await withLoopbackServer { _, _, _ in
                ("302 Found\r\nLocation: \(server.absoluteString)", "")
            } run: { web in
                await #expect(throws: BrowserSessionError.self) { try await session.navigate(to: web) }
            }
            #expect(requests.withLock { $0 } == 0)
        }
    }

    @Test func anIdentityIsSentOnlyWhereTheUserChoseIt() async throws {
        let session = BrowserSession()
        let identity = try ClientIdentity(named: "Reader")
        var address: URL?
        try await withGeminiServer { _ in
            ServerReply("60 Who are you?\r\n")
        } run: { server in
            address = server
            let page = server.appending(path: "private", directoryHint: .isDirectory)
            let question = try await session.navigate(to: page)
            #expect(question.gemini?.reply.kind == .certificateNeeded)
            session.credentials.withLock {
                $0.identities.add(identity)
                $0.identities.use(identity.id, for: page)
            }
            let inside = try await session.navigate(to: page)
            #expect(inside.gemini?.identity == identity.id)
            let outside = try await session.navigate(to: server)
            #expect(outside.gemini?.identity == nil)
        }
        let clients = Mutex<[Data]>([])
        let url = try #require(address)
        // Another server on this port has another certificate, so start without the known one.
        let next = BrowserSession()
        next.credentials.withLock { $0 = session.credentials.withLock { $0 } }
        try await withGeminiServer(
            port: url.port,
            client: { certificate in clients.withLock { $0.append(certificate) } }
        ) { _ in
            ServerReply("20 text/plain\r\nWelcome")
        } run: { server in
            let welcome = try await next.navigate(to: server.appending(path: "private/room"))
            #expect(welcome.data == Data("Welcome".utf8))
            #expect(clients.withLock { $0 } == [identity.certificate])
            await #expect(throws: URLError.self) { try await next.navigate(to: server) }
            #expect(clients.withLock(\.count) == 1)
        }
    }

    @Test func anIdentityIsNotSentUnencryptedWithoutConsent() async throws {
        let session = BrowserSession()
        let identity = try ClientIdentity(named: "Reader")
        let clients = Mutex(0)
        try await withGeminiServer(maximumTLS: .TLSv12, client: { _ in clients.withLock { $0 += 1 } }) { _ in
            ServerReply("20 text/plain\r\nWelcome")
        } run: { server in
            session.credentials.withLock {
                $0.identities.add(identity)
                $0.identities.use(identity.id, for: server)
            }
            await #expect(throws: IdentityWouldBeExposed(url: server)) {
                try await session.navigate(to: server)
            }
            #expect(clients.withLock { $0 } == 0)
            session.credentials.withLock { $0.identities.allowTLS12(for: server) }
            let response = try await session.navigate(to: server)
            #expect(response.data == Data("Welcome".utf8))
            #expect(clients.withLock { $0 } == 1)
        }
    }

    @Test func aProxyGetsTheAddressButNoIdentity() async throws {
        let requests = Mutex<[String]>([])
        try await withGeminiServer { data in
            requests.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            return ServerReply("20 text/plain\r\nRelayed")
        } run: { server in
            let session = BrowserSession()
            let identity = try ClientIdentity(named: "Reader")
            let url = try #require(URL(string: "gemini://example.test/a"))
            session.geminiProxy.withLock { $0 = GeminiProxy("127.0.0.1:\(server.port ?? 0)") }
            session.credentials.withLock {
                $0.identities.add(identity)
                $0.identities.use(identity.id, for: url)
            }
            let response = try await session.navigate(to: url)
            #expect(response.url == url && response.data == Data("Relayed".utf8))
            #expect(response.gemini?.proxy?.host == "127.0.0.1" && response.gemini?.identity == nil)
            #expect(requests.withLock { $0 } == ["gemini://example.test/a\r\n"])
        }
    }
}
