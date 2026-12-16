import Foundation
import Testing

@testable import Browser

@Suite("Engine and behavior tests are independent of reference pages")
struct SourceIndependenceTests {
    @Test(arguments: ["Sources", "Tests"])
    func noSiteIdentifiersOrFixturePaths(in directory: String) throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceRoot = root.appending(path: directory)
        let list = try String(
            contentsOf: root.appending(path: "agent").appending(path: "fixtures/site-markers.txt"),
            encoding: .utf8
        )
        let markers = list.split(whereSeparator: \.isNewline).map { $0.lowercased() }
        try #require(!markers.isEmpty)
        let files = try FileManager.default.subpathsOfDirectory(atPath: sourceRoot.path)
        try #require(files.contains { $0.hasSuffix(".swift") })
        for path in files.sorted() {
            // The conformance runner verifies and compares its upstream inputs directly.
            if directory == "Tests", path.hasPrefix("AcidTests/") { continue }
            let url = sourceRoot.appending(path: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let source = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for marker in matches(in: path + "\n" + source, markers: markers) {
                Issue.record(
                    "\(directory)/\(path) contains '\(marker)'. Reduce the case to neutral inputs."
                )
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
