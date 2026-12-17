import CoreGraphics
import Foundation
import Networking
import Rendering
import Web

enum BrowserBenchmarks {
    static func make() -> [Benchmark] {
        [cookies(), transfer(inspect: false), transfer(inspect: true), document()]
    }

    private static func cookies() -> Benchmark {
        let count = 64
        return Benchmark("network.cookies.write-read", units: count, unit: "cookies") {
            let session = BrowserSession()
            guard let origin = URL(string: "https://example.test/catalog/") else {
                throw BenchmarkError.invalidResult("cookie origin")
            }
            let fields = (0..<count).map { "key\($0)=\($0)" }
            let headers = fields.map { "\($0); Secure; Path=/; SameSite=Lax" }
            let expected = fields.joined(separator: "; ")
            let initial = await session.cookieView(for: origin)
            return Trial {
                var cookies = initial
                for header in headers { cookies.set(header) }
                return cookies.value
            } check: {
                $0 == expected
            }
        }
    }

    /// Exercise the actual session and chunk collector without DNS, TLS, network or disk variability.
    private static func transfer(inspect: Bool) -> Benchmark {
        let name = inspect ? "network.memory.recorded" : "network.memory.fetch"
        let size = MemoryTransport.bytes.count
        return Benchmark(name, units: size, unit: "bytes") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MemoryTransport.self]
            configuration.urlCache = nil
            let session = BrowserSession(configuration: configuration)
            let log = NetworkLog()
            log.isRecording = inspect
            guard let url = URL(string: "https://example.test/data") else {
                throw BenchmarkError.invalidResult(name)
            }
            let source = NetworkLog.Source(log.navigate(), kind: .fetch)
            return Trial.asynchronous(
                {
                    try await session.fetch(url, topLevel: url, inspector: source)
                },
                check: { response in
                    guard response.status == 200, response.data == MemoryTransport.bytes else { return false }
                    guard inspect else { return log.snapshot.isEmpty }
                    defer { log.clear() }
                    let records = log.snapshot
                    guard records.count == 1, let record = records.first, record.state == .finished,
                        record.status == 200,
                        let body = log.body(for: record.id)
                    else { return false }
                    return record.decodedSize == size && body.truncated
                        && body.data == response.data.prefix(65_536)
                }
            )
        }
    }

    private static func document() -> Benchmark {
        Benchmark("page.script-to-bitmap", unit: "pages") {
            let items = (0..<80).map { "<article><b>Row \($0)</b><span>details</span></article>" }.joined()
            let html = """
                <!doctype html><title>Initial</title>
                <style>body{margin:0}article{display:flex;height:32px;gap:8px}
                article:nth-child(even){background:#abcdef}b{width:120px}</style>
                <main>\(items)</main>
                <script>document.title = String(document.querySelectorAll("article").length)</script>
                """
            let session = BrowserSession()
            let viewport = CGSize(width: 800, height: 600)
            guard let url = URL(string: "https://example.test/") else {
                throw BenchmarkError.invalidResult("page origin")
            }
            return Trial.asynchronous(
                {
                    let page = Page(html: html, url: url)
                    try await page.prepare(session: session)
                    let result = page.layout(viewport: viewport)
                    let image = try SoftwareRenderer.render(result.displayList)
                    return (page, result, image)
                },
                check: { page, result, image in
                    defer { page.close() }
                    guard page.title == "80", page.diagnostics.isEmpty, result.contentHeight == 80 * 32
                    else { return false }
                    return image.checkPixels(size: viewport) { pixel in
                        let stripe = SIMD4<UInt8>(171, 205, 239, 255)
                        return pixel(760, 48) == stripe && pixel(760, 16) != stripe
                            && (0..<30).contains { y in (0..<100).contains { x in pixel(x, y).x < 100 } }
                    }
                }
            )
        }
    }
}

/// A fixed sequence of 16 KiB data callbacks. The session still owns policy, headers and body limits.
private final class MemoryTransport: URLProtocol, @unchecked Sendable {
    private static let chunks = (0..<64).map { Data(repeating: UInt8($0), count: 16 * 1024) }
    static let bytes = chunks.reduce(into: Data()) { $0.append($1) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/octet-stream", "Content-Length": "\(Self.bytes.count)",
                ]
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in Self.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
