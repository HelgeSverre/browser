import CoreGraphics
import Foundation
import Networking
import PixelTest
import Rendering
import WPTSupport
import Web

// Allow only the controller's loopback origin and its optional second HTTP port.
final class BlockExternal: URLProtocol, @unchecked Sendable {
    static let base = URL(string: CommandLine.arguments[1])!
    static let alternatePort = ProcessInfo.processInfo.environment["BROWSER_WPT_ALTERNATE_PORT"]
        .flatMap(UInt16.init).map(Int.init)
    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url, url.scheme == base.scheme, url.host == base.host else { return true }
        if url.port == base.port { return false }
        guard let alternatePort else { return true }
        return url.port != alternatePort
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
    }
    override func stopLoading() {}
}

struct Job: Decodable {
    let url: String
    let kind: String
    let refs: [ReftestReference]
    let seconds: Int
    let testdriver: Bool?
}
struct ResultRow: Codable {
    var status: String
    var passed: Int = 0
    var total: Int = 0
}
@main struct Worker {
    static let size = CGSize(width: 800, height: 600)
    static func execute(_ job: Job) async throws -> ResultRow {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BlockExternal.self]
        let session = BrowserSession(configuration: config)
        func load(_ path: String, _ context: AuxiliaryContext? = nil) async throws -> sending Page {
            guard let url = URL(string: path, relativeTo: BlockExternal.base)?.absoluteURL else {
                throw URLError(.badURL)
            }
            return try await Page.load(
                url,
                session: session,
                environment: Page.HostEnvironment(viewport: .init(size: size)),
                options: Page.LoadOptions(
                    history: NavigationHistory(),
                    context: context
                )
            )
        }
        if job.kind == "reftest" || job.kind == "crashtest" {
            let page = try await load(job.url)
            defer { page.close() }
            guard page.diagnostics.isEmpty else { return ResultRow(status: "ERROR") }
            if job.kind == "crashtest" { return ResultRow(status: "LOADED") }
            func draw(_ page: Page) throws -> CGImage {
                try SoftwareRenderer.render(page.layout(viewport: size).displayList)
            }
            let actual = try draw(page)
            var comparisons: [ReftestOutcome.Comparison] = []
            for link in job.refs {
                let other = try await load(link.url)
                defer { other.close() }
                guard other.diagnostics.isEmpty else { return ResultRow(status: "ERROR") }
                let diff = try PixelDifference(actual, draw(other))
                let matches = link.matches(maximum: Int(diff.maximumChannelDifference), count: diff.count)
                let solid =
                    matches
                    && (actual.dataProvider?.data as Data?).map {
                        data in !data.enumerated().contains { offset, byte in byte != data[offset % 4] }
                    } == true
                comparisons.append(.init(relation: link.relation, matches: matches, solid: solid))
            }
            return ResultRow(status: ReftestOutcome.evaluate(comparisons).rawValue)
        }
        var diagnostics = false
        let windows = OfflineWindows(
            session: session,
            viewport: size,
            timeout: .seconds(job.seconds),
            checkResources: {},
            checkRetired: { if !$0.diagnostics.isEmpty { diagnostics = true } }
        )
        var row: ResultRow = try await windows.run(
            testDriver: job.testdriver == true,
            load: { _, ctx in try await load(job.url, ctx) },
            report: { page in
                guard page.title.hasPrefix("WPT_RESULT:") else { return nil }
                return try? JSONDecoder().decode(ResultRow.self, from: Data(page.title.dropFirst(11).utf8))
            },
            finish: { page, _ in
                diagnostics = diagnostics || !page.diagnostics.isEmpty || page.hasHostRuntimeFailure
                page.close()
            }
        )
        if diagnostics && row.status == "PASS" { row.status = "ERROR" }
        return row
    }
    static func main() async throws {
        while let line = readLine() {
            let job = try JSONDecoder().decode(Job.self, from: Data(line.utf8))
            let row: ResultRow
            do { row = try await execute(job) } catch { row = ResultRow(status: "ERROR") }
            var data = Data("WPT:".utf8)
            data.append(try JSONEncoder().encode(row))
            data.append(10)
            FileHandle.standardOutput.write(data)
        }
    }
}
