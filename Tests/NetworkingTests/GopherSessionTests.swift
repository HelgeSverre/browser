import ConformanceSupport
import Foundation
import Synchronization
import Testing

@testable import Networking

struct GopherSessionTests {
    @Test(.timeLimit(.minutes(1)))
    func aSplitReplyArrivesWholeAndTheRequestIsTheSelectorAlone() async throws {
        let request = Mutex(Data())
        try await withGopherServer { data in
            request.withLock { $0 = data }
            return ServerReply(Data("one\r".utf8), Data("\n.\r\n".utf8), Data("two".utf8))
        } run: { server in
            let url = try #require(URL(string: server.absoluteString + "0/a%2F..%2Fb%20?c%23%FF"))
            let response = try await BrowserSession().navigate(to: url)
            #expect(response.url == url)
            #expect(response.mimeType == "text/plain")
            #expect(response.data == Data("one\r\n.\r\ntwo".utf8))
            #expect(request.withLock { $0 } == Data("/a/../b ?c#".utf8) + [0xFF, 0x0D, 0x0A])
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aMenuEndsAtThePeriodWhenTheServerKeepsTheConnectionOpen() async throws {
        let closed = AsyncStream<Void>.makeStream()
        try await withGopherServer(closed: { closed.continuation.finish() }) { _ in
            ServerReply(Data("iHello\t\t\t0\r\n.".utf8), Data("\r\n".utf8), staysOpen: true)
        } run: { url in
            let response = try await BrowserSession().navigate(to: url)
            #expect(response.mimeType == GopherAddress.menuType)
            #expect(response.data == Data("iHello\t\t\t0\r\n.\r\n".utf8))
            for await _ in closed.stream {}
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBinaryItemIsSavedByteForByte() async throws {
        let bytes = Data([0, 0x0D, 0x0A, 0x2E, 0x0D, 0x0A, 0xFF])
        try await withGopherServer { _ in
            ServerReply(bytes.prefix(3), bytes.dropFirst(3))
        } run: { server in
            try await withFolder { folder in
                let session = BrowserSession()
                let file = server.appending(path: "9/files/data.bin")
                let download = try #require(
                    try await session.navigate(to: file, downloadFolder: folder).download
                )
                #expect(download.filename == "data.bin")
                for await _ in download.updates {}
                #expect(try Data(contentsOf: folder.appending(path: "data.bin")) == bytes)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingADownloadClosesTheConnectionAndLeavesNoFile() async throws {
        let closed = AsyncStream<Void>.makeStream()
        try await withGopherServer(closed: { closed.continuation.finish() }) { _ in
            ServerReply(Data("ab".utf8), staysOpen: true)
        } run: { server in
            try await withFolder { folder in
                // The session cancels its loads when it is released.
                let session = BrowserSession()
                defer { withExtendedLifetime(session) {} }
                let download = try #require(
                    try await session.navigate(to: server.appending(path: "9x"), downloadFolder: folder)
                        .download
                )
                var updates = download.updates.makeAsyncIterator()
                #expect(await updates.next() == .receiving(bytes: 2, total: nil))
                download.cancel()
                #expect(await updates.next() == .cancelled)
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
                for await _ in closed.stream {}
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func nothingIsSentForASearchWithoutWordsOrARejectedAddress() async throws {
        let requests = Mutex(0)
        try await withGopherServer { _ in
            requests.withLock { $0 += 1 }
            return ServerReply(Data("x".utf8))
        } run: { server in
            let session = BrowserSession()
            func load(_ path: String) async throws -> Response {
                try await session.navigate(to: #require(URL(string: server.absoluteString + path)))
            }
            #expect(try await load("7find").data.isEmpty)
            await #expect(throws: URLError.self) { try await load("0a%0D%0Ab") }
            await #expect(throws: URLError.self) { try await load("8login") }
            await #expect(throws: BrowserSessionError.policyRejected) {
                try await session.navigate(to: #require(URL(string: "gopher://127.0.0.1:25/0a")))
            }
            // Only a top-level navigation may use Gopher.
            await #expect(throws: BrowserSessionError.self) { try await session.fetch(server) }
            try await withLoopbackServer { _, _, _ in
                ("302 Found\r\nLocation: \(server.absoluteString)", "")
            } run: { web in
                await #expect(throws: BrowserSessionError.self) { try await session.navigate(to: web) }
            }
            #expect(requests.withLock { $0 } == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedConnectionFails() async throws {
        var closed: URL?
        try await withGopherServer { _ in
            ServerReply()
        } run: {
            closed = $0
        }
        let url = try #require(closed)
        await #expect(throws: URLError.self) { try await BrowserSession().navigate(to: url) }
    }
}

private func withFolder(_ run: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: UUID().uuidString,
        directoryHint: .isDirectory
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await run(folder)
}
