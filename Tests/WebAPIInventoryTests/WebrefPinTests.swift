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
