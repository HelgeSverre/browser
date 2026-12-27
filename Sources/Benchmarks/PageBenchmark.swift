import Foundation
import Layout
import Networking
import Rendering
import Web

/// Measure milestones from the same navigation. Separate runs for each milestone
/// would mix different responses, cache states and document executions.
enum PageBenchmark {
    struct Identity: Codable, Equatable {
        let url: URL
        let destination: URL
        let title: String
        let width: Int
        let height: Int
    }

    private static let viewport = CGSize(width: 1280, height: 900)

    private struct Sample {
        let identity: Identity
        let responseEnd: Double
        let domContentLoaded: Double
        let load: Double
        var metal: Double?

        func check(against previous: Identity?) throws {
            guard responseEnd > 0, responseEnd <= domContentLoaded, domContentLoaded <= load,
                metal.map({ $0 >= load }) ?? true
            else { throw BenchmarkError.invalidResult("Missing or out-of-order navigation milestones.") }
            if let previous, identity != previous {
                throw BenchmarkError.invalidResult(
                    "Page destination, title or viewport changed between samples."
                )
            }
        }
    }

    static func run(_ url: URL, options: Options, report: inout Report) async throws {
        if options.chrome {
            try await ChromeDevToolsClient.withBrowser { client in
                try await measure(url, options: options, report: &report, chrome: client)
            }
        } else {
            try await measure(url, options: options, report: &report, chrome: nil)
        }
    }

    private static func measure(
        _ url: URL,
        options: Options,
        report: inout Report,
        chrome: ChromeDevToolsClient?
    ) async throws {
        let renderer = try MetalRenderer()
        var identity: Identity?
        var native: [Sample] = []
        var reference: [Sample] = []
        var lastTrace: ForcedLayoutTrace?
        defer {
            if let lastTrace {
                FileHandle.standardError.write(Data((lastTrace.summary() + "\n").utf8))
            }
        }
        for round in -options.warmups..<options.samples {
            if round == 0, let seconds = options.profile {
                try await Runner.profile("page", seconds: seconds) {
                    let trace = options.traceLayouts ? ForcedLayoutTrace() : nil
                    if let trace { lastTrace = trace }
                    try await browserSample(url, renderer: renderer, trace: trace).check(against: identity)
                }
                return
            }

            // Alternate which engine goes first so a warming server doesn't always favor one.
            let chromeFirst = !round.isMultiple(of: 2)
            var other: Sample?
            if let chrome, chromeFirst { other = try await chromeSample(url, client: chrome) }
            let trace = options.traceLayouts ? ForcedLayoutTrace() : nil
            if let trace { lastTrace = trace }
            let sample = try await browserSample(url, renderer: renderer, trace: trace)
            try sample.check(against: identity)
            identity = sample.identity
            if let chrome, !chromeFirst { other = try await chromeSample(url, client: chrome) }
            try other?.check(against: identity)
            if round >= 0 {
                native.append(sample)
                if let other { reference.append(other) }
            }
        }

        let milestones: [(String, KeyPath<Sample, Double>)] = [
            ("navigation.response-end", \.responseEnd),
            ("navigation.dom-content-loaded", \.domContentLoaded),
            ("navigation.load", \.load),
        ]
        report.page = identity
        report.measurements = milestones.map { name, path in
            WorkloadResult(
                name: name,
                version: 1,
                units: 1,
                unit: "pages",
                nanoseconds: native.map { $0[keyPath: path] }
            )
        }
        report.measurements.append(
            WorkloadResult(
                name: "navigation.metal-readback",
                version: 1,
                units: 1,
                unit: "pages",
                nanoseconds: native.compactMap(\.metal)
            )
        )
        guard let chrome else { return }
        let version = try await chrome.call("Browser.getVersion").string("product")
        let results = milestones.map { name, path in
            ChromeReference.Result(name: name, batchSize: 1, nanoseconds: reference.map { $0[keyPath: path] })
        }
        report.chrome = ChromeReference(
            version: String(version.split(separator: "/").last ?? ""),
            results: results
        )
    }

    private static func browserSample(
        _ url: URL,
        renderer: MetalRenderer,
        trace: ForcedLayoutTrace? = nil
    ) async throws -> Sample {
        let log = NetworkLog()
        log.isRecording = true
        let session = BrowserSession()
        let start = ContinuousClock.now
        let page = try await Page.load(
            url,
            session: session,
            environment: Page.HostEnvironment(viewport: .init(size: viewport)),
            options: Page.LoadOptions(
                networkLog: log,
                history: NavigationHistory(),
                observeIcons: true,
                completion: .windowLoad(),
                forcedLayoutTrace: trace
            )
        )
        defer { page.close() }
        let layout = page.layout(viewport: viewport)
        let image = try renderer.render(layout.displayList)
        let elapsed = start.duration(to: .now)

        let events = log.milestones
        // A frame also records a document. The main response precedes any frame requests.
        let document = log.snapshot.first { record in
            record.kind == .document && !(300..<400).contains(record.status ?? 0)
        }
        guard let document, let status = document.status, (200..<300).contains(status),
            let duration = document.duration, let dom = events.domContentLoaded, let load = events.load,
            image.width == Int(viewport.width), image.height == Int(viewport.height)
        else {
            throw BenchmarkError.invalidResult("Missing page milestones, failed navigation or invalid image.")
        }
        func nanoseconds(_ value: Duration) -> Double {
            let parts = value.components
            return Double(parts.seconds) * 1e9 + Double(parts.attoseconds) / 1e9
        }
        return Sample(
            identity: Identity(
                url: url,
                destination: page.url,
                title: page.title,
                width: image.width,
                height: image.height
            ),
            responseEnd: nanoseconds(document.start + duration),
            domContentLoaded: nanoseconds(dom),
            load: nanoseconds(load),
            metal: nanoseconds(elapsed)
        )
    }

    private static func chromeSample(_ url: URL, client: ChromeDevToolsClient) async throws -> Sample {
        let context = try await client.call("Target.createBrowserContext").string("browserContextId")
        let session = try await client.attachPage(
            width: Int(viewport.width),
            height: Int(viewport.height),
            context: context
        )
        try await client.navigate(to: url, sessionID: session)
        let expression = """
            (() => {
              const [n] = performance.getEntriesByType("navigation");
              return { url: location.href, title: document.title || location.href, width: innerWidth, height: innerHeight,
                       status: n.responseStatus, response: n.responseEnd,
                       dom: n.domContentLoadedEventStart, load: n.loadEventStart };
            })()
            """
        let result = try await client.call(
            "Runtime.evaluate",
            parameters: ["expression": expression, "returnByValue": true],
            sessionID: session
        )
        _ = try await client.call("Target.disposeBrowserContext", parameters: ["browserContextId": context])
        guard let value = (result["result"] as? [String: Any])?["value"] as? [String: Any],
            let address = value["url"] as? String, let destination = URL(string: address),
            let title = value["title"] as? String, let width = value["width"] as? Int,
            let height = value["height"] as? Int,
            let status = value["status"] as? Int, (200..<300).contains(status),
            let response = value["response"] as? Double, let dom = value["dom"] as? Double,
            let load = value["load"] as? Double
        else { throw BenchmarkError.invalidResult("Chrome did not return a successful navigation.") }
        return Sample(
            identity: Identity(
                url: url,
                destination: destination,
                title: title,
                width: width,
                height: height
            ),
            responseEnd: response * 1e6,
            domContentLoaded: dom * 1e6,
            load: load * 1e6
        )
    }
}
