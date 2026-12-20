import ConformanceSupport
import Foundation
import JavaScript
import Networking
import Rendering
import Synchronization
import Testing

@testable import Web

/// An unfinished page may display "JS" or a running score. Neither is a final result.
struct Acid3Progress: Codable {
    enum State: String, Codable { case complete, startup, stalled, timedOut }
    struct Outcome: Codable {
        let test: Int
        let passed: Bool
        let message: String?
    }
    let state: State
    let score: Int?
    let tasks: Int
    let outcomes: [Outcome]
    let diagnostics: [String]

    var label: String {
        let points = score.map { "\($0)/100" }
        switch state {
        case .complete: return points.map { "\($0) tests" } ?? "No score"
        case .startup: return "Startup incomplete"
        case .stalled: return points.map { "\($0) · Stalled" } ?? "Stalled"
        case .timedOut: return points.map { "\($0) · Timeout" } ?? "Timed out"
        }
    }
}

final class Acid3Transport: OfflineFixtureTransport, @unchecked Sendable {
    override class var origin: URL { URL(string: "http://web-platform.test")! }

    // WPT's status pipe changes the response status while preserving its body.
    override class func statusCode(for request: URLRequest) -> Int {
        guard let url = request.url,
            let pipe = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "pipe" })?.value,
            pipe.hasPrefix("status("), pipe.hasSuffix(")"),
            let status = Int(pipe.dropFirst(7).dropLast()), (100...599).contains(status)
        else { return 200 }
        return status
    }

    static let files = Result { () throws -> [String: Data] in
        let root = AcidTests.fixtureRoot
        let manifest = try Data(contentsOf: root.appending(path: "SHA256SUMS"))
        guard sha256(manifest) == "69b906e9d309970f76ce454af9bb388efccc8ac9accaf2408efd940580ff3605"
        else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: "SHA256SUMS"])
        }
        var files: [String: Data] = [:]
        for line in String(decoding: manifest, as: UTF8.self).split(separator: "\n") {
            let name = String(line.dropFirst(66))
            let data = try Data(contentsOf: root.appending(path: name))
            guard sha256(data) == line.prefix(64) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: name])
            }
            let path = (name.hasPrefix("fonts/") ? "/" : "/acid/") + name
            files[path] = data
        }
        return files
    }

    override class func responseBody(path: String) throws -> Data? {
        guard let bytes = try files.get()[path] else { return nil }
        if path.hasSuffix(".sub.html") {
            let template = String(decoding: bytes, as: UTF8.self)
            return Data(template.replacingOccurrences(of: "{{host}}", with: origin.host!).utf8)
        }
        return bytes
    }
}

extension AcidTests {
    func compareAcid3() async throws -> AcidComparison {
        let session = Acid3Transport.session()
        let base = Acid3Transport.origin.appending(path: "acid/acid3")
        let viewport = CGSize(width: 800, height: 600)
        let response = try await session.fetch(base.appending(path: "test.html"))
        let page = Page(html: String(decoding: response.data, as: UTF8.self), url: response.url)
        defer { page.close() }

        // Fast-forward document timers, including retry delays, without changing the scripts.
        // Bound both virtual time and real work even if a callback reschedules indefinitely.
        let start = ContinuousClock.now
        let clock = Mutex(start)
        // Observe the same queued messages as WPT's numbered-tests.html. No scripts are added to the page.
        var count: Int?
        var outcomes: [Acid3Progress.Outcome] = []
        let listener = page.windowTarget.addEventListener("message") { [weak page] event in
            guard let scripts = page?.scripts,
                case .object(let data) = try? scripts.context.property(
                    "data",
                    of: .object(scripts.wrap(event))
                )
            else { return }
            if case .number(let total) = data["num_tests"] {
                count = Int(exactly: total)
            } else if case .number(let index) = data["test"], let test = Int(exactly: index),
                case .string(let result) = data["result"], result == "pass" || result == "fail"
            {
                outcomes.append(
                    .init(test: test, passed: result == "pass", message: data["message"]?.description)
                )
            }
        }
        defer { page.windowTarget.removeEventListener("message", token: listener) }
        try await page.prepare(
            session: session,
            viewport: .init(size: viewport),
            now: { clock.withLock { $0 } }
        )
        let root = try #require(page.document.descendants.first { $0.tag == "html" })
        var tasks = 0
        var timedOut = false
        func waiting() -> Bool {
            root["class"]?.split(whereSeparator: \.isWhitespace).contains("reftest-wait") == true
        }
        while waiting(), let deadline = page.nextTaskDeadline {
            guard tasks < 4096, deadline <= start + .seconds(30), ContinuousClock.now < start + .seconds(15)
            else {
                timedOut = true
                break
            }
            clock.withLock { $0 = max($0, deadline) }
            guard try await page.runDueTask(session: session) != nil else { break }
            tasks += 1
        }
        let scoreText = try #require(page.document.descendants.first { $0["id"] == "score" }).textContent
        let score = Int(scoreText)
        if let score { #expect((0...100).contains(score)) }
        let state: Acid3Progress.State
        if timedOut {
            state = .timedOut
        } else if score == nil || count == nil {
            state = .startup
        } else {
            state = waiting() || outcomes.count != count ? .stalled : .complete
        }
        let progress = Acid3Progress(
            state: state,
            score: score,
            tasks: tasks,
            outcomes: outcomes,
            diagnostics: page.diagnostics.map(\.summary)
        )
        print("Acid3 \(progress.label), \(tasks) tasks. \(page.diagnosticSummary ?? "No diagnostics")")

        // The PNG is only a background. The WPT reference document adds text and the completed score.
        let reference = try await Page.load(
            base.appending(path: "reference.sub.html"),
            session: session,
            scripting: false,
            viewport: .init(size: viewport)
        )
        defer { reference.close() }
        #expect(reference.diagnostics.isEmpty)
        #expect(reference.document.textContent.contains("100/100"))
        return try AcidComparison(
            name: "Acid3",
            actual: SoftwareRenderer.render(page.layout(viewport: viewport).displayList),
            reference: SoftwareRenderer.render(reference.layout(viewport: viewport).displayList),
            progress: progress
        )
    }
}
