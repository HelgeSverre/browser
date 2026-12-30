import CryptoKit
import Foundation
import Testing

@testable import WebAPIInventory

struct WebrefPinTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var manifest: URL { directory.appending(path: "pin.sha256") }

    private func fixture(path: String, entries: [String]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = Data(#"{"results":[{"idlparsed":"\#(path)"},{}]}"#.utf8)
        try index.write(to: directory.appending(path: "index.json"))
        let digest = SHA256.hash(data: index).map { String(format: "%02x", $0) }.joined()
        let emptyFileHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let lines = ["\(digest)  index.json"] + entries.map { "\(emptyFileHash)  \($0)" }
        try Data(lines.joined(separator: "\n").utf8).write(to: manifest)
    }

    @Test func offlineRequiresVerifiedInputsAndDownloadNeverReplacesChangedBytes() async throws {
        let path = "idlparsed/item-1.2.json"
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixture(path: path, entries: [path])
        await #expect(throws: WebrefPin.Failure.self) {
            try await WebrefPin.prepare(directory: directory, manifest: manifest)
        }
        let file = directory.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: file)
        try await WebrefPin.prepare(directory: directory, manifest: manifest)

        let changed = Data("changed".utf8)
        try changed.write(to: file)
        await #expect(throws: WebrefPin.Failure.self) {
            try await WebrefPin.prepare(directory: directory, manifest: manifest, download: true)
        }
        #expect(try Data(contentsOf: file) == changed)
    }

    @Test(arguments: [
        ("idlparsed/item.json", []),
        ("idlparsed/item.json", ["idlparsed/item.json", "idlparsed/item.json"]),
        ("idlparsed/item.json", ["idlparsed/item.json", "idlparsed/other.json"]),
        ("idlparsed/../outside.json", ["idlparsed/../outside.json"]),
    ])
    func rejectsIncompleteDuplicateOrUnsafePins(path: String, entries: [String]) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixture(path: path, entries: entries)
        // All referenced files exist with matching bytes, even the one outside idlparsed.
        try FileManager.default.createDirectory(
            at: directory.appending(path: "idlparsed"),
            withIntermediateDirectories: true
        )
        for file in Set(entries + [path]) {
            try Data().write(to: directory.appending(path: file))
        }
        await #expect(throws: WebrefPin.Failure.self) {
            try await WebrefPin.prepare(directory: directory, manifest: manifest)
        }
    }

    private actor Origin {
        var responses: [Int]
        var paths = [String]()
        var waits = [Duration]()

        init(_ responses: [Int]) { self.responses = responses }

        func request(_ url: URL) throws -> (Data, URLResponse) {
            paths.append(url.lastPathComponent)
            let status = try #require(responses.first)
            responses.removeFirst()
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Retry-After": "17"]
            )!
            return (status == 200 ? Data() : Data("error".utf8), response)
        }

        func pause(_ delay: Duration) { waits.append(delay) }

        nonisolated var downloader: WebrefPin.Downloader {
            .init(request: { try await self.request($0) }, sleep: { await self.pause($0) })
        }
    }

    @Test func resumesAfterRateLimitWithoutRedownloadingVerifiedInputs() async throws {
        let path = "idlparsed/item.json"
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixture(path: path, entries: [path])
        let origin = Origin([429, 200])
        try await WebrefPin.prepare(directory: directory, manifest: manifest, downloader: origin.downloader)
        try await WebrefPin.prepare(directory: directory, manifest: manifest)
        #expect(await origin.paths == ["item.json", "item.json"])
        #expect(await origin.waits == [.seconds(17)])
    }

    @Test(arguments: [[429, 429], [404]])
    func failedDownloadsLeaveTheCacheResumable(statuses: [Int]) async throws {
        let path = "idlparsed/item.json"
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixture(path: path, entries: [path])
        let origin = Origin(statuses)
        await #expect(throws: WebrefPin.Failure.self) {
            try await WebrefPin.prepare(
                directory: directory,
                manifest: manifest,
                downloader: origin.downloader
            )
        }
        #expect(await origin.paths.count == statuses.count)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: path).path))
    }

    @Test func retryAfterAcceptsHTTPDatesAndWaitsWhenMissing() {
        let now = Date(timeIntervalSince1970: 0)
        let date = "Thu, 01 Jan 1970 00:01:24 GMT"
        #expect(WebrefPin.Downloader.retryDelay(date, now: now) == .seconds(84))
        #expect(WebrefPin.Downloader.retryDelay(date, now: now.addingTimeInterval(100)) == .zero)
        #expect(WebrefPin.Downloader.retryDelay(nil) == .seconds(60))
    }

    @Test func rejectsIndirectCachePaths() async throws {
        let path = "idlparsed/item.json"
        defer { try? FileManager.default.removeItem(at: directory) }
        try fixture(path: path, entries: [path])
        try Data().write(to: directory.appending(path: "item.json"))
        try FileManager.default.createSymbolicLink(
            at: directory.appending(path: "idlparsed"),
            withDestinationURL: directory
        )
        await #expect(throws: WebrefPin.Failure.self) {
            try await WebrefPin.prepare(directory: directory, manifest: manifest)
        }
    }
}
