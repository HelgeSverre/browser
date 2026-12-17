import Foundation
import Network
import Networking
import Testing

struct DownloadTests {
    @Test func followsRedirectCookiesAndNeverReplacesAnExistingFile() async throws {
        try await withServer { url, folder in
            let session = BrowserSession()
            let existing = folder.appending(path: "report.txt")
            try Data("old".utf8).write(to: existing)
            let link = folder.appending(path: "report (2).txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: existing)
            let response = try await session.navigate(
                to: url.appending(path: "start"),
                downloadFolder: folder
            )
            #expect(response.url.path == "/report")
            #expect(response.data.isEmpty)
            let download = try #require(response.download)
            let saved = folder.appending(path: "report (3).txt")
            #expect(await download.updates.lastState == .saved(saved))
            #expect(try Data(contentsOf: saved) == Data("ok".utf8))
            #expect(try Data(contentsOf: existing) == Data("old".utf8))
            #expect(try Data(contentsOf: link) == Data("old".utf8))
            #expect(await session.documentCookie(for: url) == "received=yes")
        }
    }

    @Test func savesTheSuggestedFilenameWhenItFitsTheDestination() async throws {
        try await withServer { url, folder in
            let session = BrowserSession()
            let response = try await session.navigate(to: url.appending(path: "long"), downloadFolder: folder)
            let download = try #require(response.download)
            let name = String(repeating: "x", count: 240) + ".txt"
            #expect(await download.updates.lastState == .saved(folder.appending(path: name)))
        }
    }

    @Test func aPartialResponseCanBeCancelledAndLeavesNoFile() async throws {
        try await withServer { url, folder in
            let session = BrowserSession()
            let response = try await session.navigate(to: url.appending(path: "slow"), downloadFolder: folder)
            let download = try #require(response.download)
            var states = download.updates.makeAsyncIterator()
            #expect(await states.next() == .receiving(bytes: 2, total: 30_000_000))
            let staged = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil
            )
            #expect(staged.count == 1)
            #expect(try Data(contentsOf: #require(staged.first)) == Data("ab".utf8))
            download.cancel()
            #expect(await states.next() == .cancelled)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test func aMissingDestinationFailsWithoutPublishingAPartialFile() async throws {
        try await withServer { url, folder in
            let session = BrowserSession()
            let response = try await session.navigate(
                to: url,
                downloadFolder: folder.appending(path: "missing")
            )
            let download = try #require(response.download)
            guard case .failed(let message) = await download.updates.lastState else {
                Issue.record("Expected a write failure")
                return
            }
            #expect(!message.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test func onlyAcceptedNavigationsMayWriteFiles() async throws {
        try await withServer { url, folder in
            let session = BrowserSession()
            let file = url.appending(path: "bytes")
            let resource = try await session.fetch(file, topLevel: url)
            #expect(resource.download == nil)
            #expect(resource.data == Data("ab".utf8))
            let policy = ResourceRequestPolicy(checkRequest: { _ in true }, checkResponse: { _ in false })
            await #expect(throws: BrowserSessionError.policyRejected) {
                try await session.navigate(to: file, requestPolicy: policy, downloadFolder: folder)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            let accepted = try await session.navigate(to: file, downloadFolder: folder)
            let download = try #require(accepted.download)
            guard case .saved(let destination) = await download.updates.lastState else {
                Issue.record("Expected a saved download")
                return
            }
            #expect(destination.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
            #expect(!destination.lastPathComponent.hasPrefix("."))
            #expect(try Data(contentsOf: destination) == Data("ab".utf8))
        }
    }
}

extension AsyncStream where Element == Download.State {
    fileprivate var lastState: Element? {
        get async {
            var latest: Element?
            for await state in self { latest = state }
            return latest
        }
    }
}

private func withServer(_ test: (URL, URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: UUID().uuidString,
        directoryHint: .isDirectory
    )
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let server = try NWListener(using: parameters)
    defer { server.cancel() }
    let queue = DispatchQueue(label: "loopback")
    server.newConnectionHandler = { connection in
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            let reply: String
            if request.hasPrefix("GET /start ") {
                reply =
                    "302 Found\r\nLocation: /report\r\nSet-Cookie: key=v; HttpOnly\r\nContent-Length: 0\r\n\r\n"
            } else if request.hasPrefix("GET /report ") && request.contains("key=v") {
                reply =
                    "200 OK\r\nContent-Disposition: attachment; filename=report.txt\r\nSet-Cookie: received=yes\r\nContent-Length: 2\r\n\r\nok"
            } else if request.hasPrefix("GET /long ") {
                let name = String(repeating: "x", count: 240) + ".txt"
                reply =
                    "200 OK\r\nContent-Disposition: attachment; filename=\(name)\r\nContent-Length: 2\r\n\r\nok"
            } else if request.hasPrefix("GET /slow ") {
                reply =
                    "200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 30000000\r\n\r\nab"
            } else {
                reply =
                    "200 OK\r\nContent-Disposition: attachment; filename=\"../.hidden\"\r\nContent-Length: 2\r\n\r\nab"
            }
            connection.send(
                content: Data("HTTP/1.1 \(reply)".utf8),
                completion: .contentProcessed { _ in
                    guard request.hasPrefix("GET /slow ") else {
                        connection.cancel()
                        return
                    }
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                        connection.cancel()
                    }
                }
            )
        }
    }
    let ready = AsyncThrowingStream<NWEndpoint.Port, Error> { continuation in
        server.stateUpdateHandler = { [weak server] state in
            switch state {
            case .ready:
                if let port = server?.port { continuation.yield(port) }
                continuation.finish()
            case .failed(let error): continuation.finish(throwing: error)
            default: break
            }
        }
        server.start(queue: queue)
    }
    var iterator = ready.makeAsyncIterator()
    let port = try #require(try await iterator.next())
    let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/"))
    try await test(url, folder)
}
