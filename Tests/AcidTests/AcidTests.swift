import CryptoKit
import Foundation
import Graphics
import ImageIO
import PixelTest
import Rendering
import Testing
import Web

@Suite("Historic Acid fixtures", .serialized)
struct AcidTests {
    static let fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appending(path: "agent/fixtures/acid")

    @Test("pinned sources retain their expected bytes")
    func provenance() throws {
        _ = try Acid3Transport.files.get()
        for (path, expected) in [
            ("LICENSE.md", "5fac07febb0e2a97fb0d7b0def149ec08b642e1ba4b9c345283ab1cbd2af6570"),
            ("acid2/test.html", "d67fcd46f17158857f20e803edef646b0465ec3a5a6acd748cd1c174ed2ce860"),
            ("acid2/reference.html", "4be7b25bd09d37cef1cb82e7a0fa717caafe24e81097b4095576ac4bc55d2920"),
            ("acid2/reference.png", "e2c329b59178c40a12ebc8a2bf5765206dd458a18a5ca49f427bec5d225ee524"),
            ("acid1/test.xht", "88e240973c5233486ad90a187313bc2c45dc88662b1e41e434c636dad0511305"),
            ("acid1/reference.png", "0b7bfd24a4d382b9e07cfef8c00caad15e35a3f74438e80de78a7620c234aea0"),
        ] {
            let data = try Data(contentsOf: Self.fixtureRoot.appending(path: path))
            #expect(sha256(data) == expected)
        }
    }

    @Test("Render the historical pages and check scripted progress against the WPT reference")
    func rendering() async throws {
        let acid1 = try await compareAcid1()
        let acid2 = try await compareAcid2()
        let acid3 = try await compareAcid3()
        let results = [acid3, acid2, acid1]
        let environment = ProcessInfo.processInfo.environment
        let strict = environment["BROWSER_STRICT_ACID"] == "1"

        if strict || environment["BROWSER_WRITE_ACID"] == "1" {
            let directory = Self.fixtureRoot.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "output/acid")
            try AcidReport.write(results, to: directory)
        }
        for result in results {
            print("\(result.name) differs in \(result.difference.count) of \(result.area) pixels")
            if strict {
                #expect(
                    result.difference.maximumChannelDifference <= result.tolerance,
                    "\(result.name) allows a channel difference of \(result.tolerance)"
                )
            }
        }

        let progress = try #require(acid3.progress)
        #expect(progress.state == .complete)
        #expect(progress.outcomes.map(\.test) == Array(0..<100))
        #expect(progress.score == progress.outcomes.count(where: \.passed))
        #expect(progress.score == 100)
        if strict { #expect(progress.diagnostics.isEmpty) }

        // Separate regression limits from the strict conformance check.
        #expect(acid1.difference.count < 25_000)
        #expect(acid2.difference.count <= 16)
        #expect(acid3.difference.count == 0)
    }

    private func compareAcid1() async throws -> AcidComparison {
        let page = try await Page.load(Self.fixtureRoot.appending(path: "acid1/test.xht"), scripting: false)
        // WPT preserves an illustration of an old browser window. The content
        // viewport begins after its 6 pixel frame and 72 pixel toolbar.
        let viewport = CGRect(x: 6, y: 72, width: 525, height: 429)
        let illustration = try PNG.read(Self.fixtureRoot.appending(path: "acid1/reference.png"))
        let reference = try #require(illustration.cropping(to: viewport))
        let result = page.layout(viewport: viewport.size)
        let rendered = try SoftwareRenderer.render(result.displayList)
        #expect(page.diagnostics.isEmpty)
        return try AcidComparison(name: "Acid1", actual: rendered, reference: reference)
    }

    private func compareAcid2() async throws -> AcidComparison {
        let page = try await Page.load(Self.fixtureRoot.appending(path: "acid2/test.html"), scripting: false)
        let engine = page.makeLayout(viewport: CGSize(width: 800, height: 600))
        let offset = engine.scrollOffset(forFragment: "#top")
        #expect(offset > 0)
        let result = engine.paint(scroll: offset)
        let rendered = try SoftwareRenderer.render(result.displayList)
        // Both CGImage and the document's viewport count rows from the top.
        let face = try #require(rendered.cropping(to: CGRect(x: 72, y: 108, width: 168, height: 168)))
        let reference = try PNG.read(Self.fixtureRoot.appending(path: "acid2/reference.png"))
        #expect(page.diagnostics.isEmpty)
        let anchor = try #require(page.document.descendants.first { $0["id"] == "top" })
        #expect(result.frames[ObjectIdentifier(anchor)]?.minY == 0)
        // The reference truncates blended channels. Core Graphics rounds them to the nearest level.
        return try AcidComparison(name: "Acid2", actual: face, reference: reference, tolerance: 1)
    }
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
