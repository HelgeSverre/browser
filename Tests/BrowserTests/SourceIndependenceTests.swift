import Foundation
import Testing

@testable import Browser

@Suite("Production code is independent of reference pages")
struct SourceIndependenceTests {
    @Test func noSiteIdentifiersOrFixturePaths() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceRoot = root.appending(path: "Sources")
        let list = try String(
            contentsOf: root.appending(path: "agent/fixtures/site-markers.txt"), encoding: .utf8)
        let markers = list.split(whereSeparator: \.isNewline).map { $0.lowercased() }
        try #require(!markers.isEmpty)
        let files = try FileManager.default.subpathsOfDirectory(atPath: sourceRoot.path)
        try #require(files.contains("Browser/Browser.swift"))
        for path in files.sorted() {
            let url = sourceRoot.appending(path: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let source = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for marker in matches(in: path + "\n" + source, markers: markers) {
                Issue.record(
                    "Sources/\(path) contains '\(marker)'. Keep site identifiers and fixture paths in tests.")
            }
        }
    }

    @Test func catchesCommentsAndSelectorsRegardlessOfCase() {
        let markers = ["example.invalid", ".unique-test-id"]
        #expect(matches(in: "/* www.Example.Invalid */", markers: markers) == ["example.invalid"])
        #expect(matches(in: #"let selector = ".UNIQUE-test-id""#, markers: markers) == [".unique-test-id"])
        #expect(matches(in: "node.matches(selector)", markers: markers).isEmpty)
    }

    @Test func startupOnlyOpensAnExplicitAddress() {
        #expect(Browser.initialAddress(in: ["Browser"]) == nil)
        #expect(Browser.initialAddress(in: ["Browser", "-psn_0_123", ""]) == nil)
        for address in ["example.org", "https://example.net/docs?x=3#part"] {
            #expect(Browser.initialAddress(in: ["Browser", address]) == address)
        }
    }

    private func matches(in text: String, markers: [String]) -> [String] {
        let normalized = text.lowercased()
        return markers.filter { normalized.contains($0) }
    }
}
