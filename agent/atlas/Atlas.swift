import CoreGraphics
import CryptoKit
import Foundation

let out = URL(fileURLWithPath: "agent/output/layout-atlas", isDirectory: true)
let fixtures = URL(fileURLWithPath: "agent/fixtures/layout", isDirectory: true)
var fm: FileManager { FileManager.default }
let stripHeight = 144

func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
func hash(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }

// The diagnostic image drops the sign of each channel difference and the alpha magnitude.
func stripFingerprint(_ reference: CGImage, _ actual: CGImage) throws -> String {
    var digest = SHA256()
    for strip in [reference, actual] {
        digest.update(data: try PixelDifference.rgbaPixels(from: strip))
    }
    return Data(digest.finalize()).base64EncodedString()
}

func run(_ tool: URL, _ args: [String]) throws -> String {
    let task = Process()
    task.executableURL = tool
    task.arguments = args
    let pipe = Pipe()
    task.standardOutput = pipe
    try task.run()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw AtlasError("\(tool.lastPathComponent) failed: \(text)") }
    return text
}

struct Strip: Codable {
    let label: String
    let previewHeight: Int
    let pixels: Int
    let maxChannelDelta: UInt8?
    let shifts: [Shift]
    let fingerprint: String
    var known = false
    var matches: Bool { pixels == 0 && shifts.isEmpty }
}

struct Result: Codable {
    let id, title, input: String
    let width: Int
    var strips: [Strip]
}

struct Report: Codable {
    static let currentFingerprintVersion = 2
    var fingerprintVersion: Int? = currentFingerprintVersion
    let environment: String
    let stripHeight: Int?
    var pages: [Result] = []
}

func compare(_ page: Page, id: String, width: Int, environment: String, refresh: Bool) throws -> Result {
    let dir = out.appendingPathComponent(id)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("page.html")
    let chrome = dir.appendingPathComponent("chrome.png")
    let dump = dir.appendingPathComponent("chrome.json")
    let browser = dir.appendingPathComponent("browser.png")
    let stamp = dir.appendingPathComponent("reference.key")
    let height = stripHeight * page.labels.count
    let input = hash(Data(page.html.utf8))
    let key = "\(environment) \(width)x\(height) \(input)"
    try page.html.write(to: file, atomically: true, encoding: .utf8)
    if refresh || (try? read(stamp)) != key || !fm.fileExists(atPath: chrome.path)
        || !fm.fileExists(atPath: dump.path)
    {
        if fm.fileExists(atPath: stamp.path) { try fm.removeItem(at: stamp) }
        var args = [file.path, chrome.path, dump.path, String(width), String(height), "--client-rects"]
        if page.html.contains(#"<meta name="show-scrollbars">"#) { args.append("--show-scrollbars") }
        _ = try run(out.appendingPathComponent("capture"), args)
        try key.write(to: stamp, atomically: true, encoding: .utf8)
    }
    let trace = try run(
        URL(fileURLWithPath: ".build/debug/Snapshot"),
        [file.path, browser.path, String(width), String(height), "--trace", "--trace-client-rects"]
    )
    if page.usesAhem, trace.split(separator: "\n").first?.contains("\"Ahem\"") != true {
        throw AtlasError("Snapshot did not load Ahem")
    }
    try trace.write(to: dir.appendingPathComponent("browser.trace"), atomically: true, encoding: .utf8)
    let expected = try chromeFrames(dump)
    let actual = try browserFrames(trace)
    let a = try PNG.read(chrome)
    let b = try PNG.read(browser)
    guard a.width == width, a.height == height else { throw AtlasError("Unexpected capture size") }
    let diff = try PixelDifference(a, b)
    try PNG.write(diff.image, to: dir.appendingPathComponent("diff.png"))
    var strips: [Strip] = []
    for i in page.labels.indices {
        let rect = CGRect(x: 0, y: i * stripHeight, width: width, height: stripHeight)
        let keys = page.probes[i]
        guard expected[keys[0]] == rect,
            let left = a.cropping(to: rect), let right = b.cropping(to: rect)
        else {
            throw AtlasError("Invalid reference strip \(i+1)")
        }
        let delta = try PixelDifference(left, right)
        let geometry = try shifts(keys, expected, actual)
        // Trim only unused space in the overview. The inspector and comparisons use the entire strip.
        let bottoms = keys.dropFirst().flatMap { [expected[$0]!.maxY, actual[$0]!.maxY] }
        let preview = min(Double(stripHeight), max(56, (bottoms.max()! - rect.minY + 16).rounded(.up)))
        strips.append(
            Strip(
                label: page.labels[i],
                previewHeight: Int(preview),
                pixels: delta.count,
                maxChannelDelta: delta.maximumChannelDifference,
                shifts: geometry,
                fingerprint: try stripFingerprint(left, right)
            )
        )
    }
    guard strips.map(\.pixels).reduce(0, +) == diff.count else {
        throw AtlasError("Strip totals differ from page")
    }
    return Result(id: id, title: page.title, input: input, width: width, strips: strips)
}

@main struct Atlas {
    private static let refreshFlag = Flag("refresh", help: "Recapture Chrome reference outputs.")
    private static let baselineOption = Option<String>(
        "baseline",
        valueName: "file",
        help: "Compare differences against a previous results.json report."
    )
    private static let pagesArgument = RemainingArguments(
        "pages",
        help: "Page IDs to check (for example F01 G04). Defaults to all pages."
    )
    private static let command = Command(
        "layout-atlas",
        summary: "Compare Browser layout and paint output against Chrome on Layout Atlas pages.",
        parameters: [refreshFlag, baselineOption, pagesArgument]
    )

    static func main() {
        do { try check() } catch let error as CommandError {
            FileHandle.standardError.write(Data(error.diagnostic.utf8))
            exit(2)
        } catch {
            FileHandle.standardError.write(Data("Atlas: \(error)\n".utf8))
            exit(1)
        }
    }

    static func check() throws {
        let parsed = try command.parse(Array(CommandLine.arguments.dropFirst()))
        if parsed.helpRequested {
            print(command.help)
            return
        }
        let refresh = parsed[refreshFlag]
        let args = parsed[pagesArgument]
        var baseline: Report?
        if let baselinePath = parsed[baselineOption] {
            baseline = try JSONDecoder().decode(
                Report.self,
                from: Data(contentsOf: URL(fileURLWithPath: baselinePath))
            )
            guard baseline?.fingerprintVersion == Report.currentFingerprintVersion,
                baseline?.stripHeight == stripHeight
            else {
                throw AtlasError("Incompatible baseline format. Rerun the unchanged engine with this Atlas.")
            }
        }
        let chrome =
            Bundle(path: "/Applications/Google Chrome.app")?.infoDictionary?["CFBundleShortVersionString"]
            as? String
        guard let chrome else { throw AtlasError("Install Google Chrome in /Applications") }
        let capture = try hash(
            Data(contentsOf: URL(fileURLWithPath: "agent/capture-chrome-cdp.swift"))
                + Data(contentsOf: URL(fileURLWithPath: "Sources/Benchmarks/ChromeDevToolsClient.swift"))
        )
        let environment =
            "Chrome \(chrome) · \(ProcessInfo.processInfo.operatingSystemVersionString) · sRGB 1× · \(capture)"
        guard baseline == nil || baseline?.environment == environment else {
            throw AtlasError("Baseline environment changed")
        }
        var report = Report(environment: environment, stripHeight: stripHeight)
        let font = try Data(contentsOf: fixtures.appendingPathComponent("../acid/fonts/Ahem.ttf"))
            .base64EncodedString()
        let css = try read(fixtures.appendingPathComponent("common.css")).replacingOccurrences(
            of: "../acid/fonts/Ahem.ttf",
            with: "data:font/ttf;base64,\(font)"
        )
        var sources = generatedPages()
        for folder in ["flex", "grid", "text", "mixed"] {
            let files = try fm.contentsOfDirectory(
                at: fixtures.appendingPathComponent(folder),
                includingPropertiesForKeys: nil
            ).filter { $0.pathExtension == "html" }
            guard !files.isEmpty else { throw AtlasError("No pages in \(folder)") }
            for file in files {
                let id = String(file.lastPathComponent.prefix(3))
                guard id.wholeMatch(of: /[FGTM][0-9]{2}/) != nil, sources[id] == nil else {
                    throw AtlasError("Invalid or duplicate \(id)")
                }
                sources[id] = try read(file)
            }
        }
        let selected = sources.keys.sorted().filter { args.isEmpty || args.contains($0) }
        guard Set(args).isSubset(of: selected) else {
            throw AtlasError("Usage: agent/layout-atlas [--refresh] [--baseline previous.json] [F01 G04 …]")
        }
        var failures = 0
        for name in selected {
            let page = try Page(sources[name]!, css: css)
            for width in name.hasPrefix("M") ? [390, 1024, 1280] : [640] {
                let id = "\(name)-\(width)"
                var result: Result
                do {
                    result = try compare(
                        page,
                        id: id,
                        width: width,
                        environment: environment,
                        refresh: refresh
                    )
                } catch { throw AtlasError("\(id): \(error)") }
                let prior = baseline?.pages.first { $0.id == id }
                if baseline != nil
                    && (prior?.input != result.input || prior?.strips.count != result.strips.count)
                {
                    throw AtlasError("Missing or incompatible baseline for \(id)")
                }
                for (i, strip) in result.strips.enumerated() where !strip.matches {
                    let known =
                        prior?.strips[i].fingerprint == strip.fingerprint
                        && prior?.strips[i].shifts == strip.shifts
                    result.strips[i].known = known
                    if !known { failures += 1 }
                    let maxDelta =
                        strip.pixels > 0
                        ? strip.maxChannelDelta.map { " (max Δ \($0)/255)" } ?? "" : ""
                    print(
                        "\(id).\(i+1) \(known ? "known" : "diff"): \(strip.pixels) pixels\(maxDelta), \(strip.shifts.count) boxes · \(strip.label)"
                    )
                }
                report.pages.append(result)
            }
        }
        if args.isEmpty, let baseline, Set(baseline.pages.map(\.id)) != Set(report.pages.map(\.id)) {
            throw AtlasError("Page set changed since baseline")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(report)
        try data.write(to: out.appendingPathComponent("results.json"), options: .atomic)
        let template = try read(URL(fileURLWithPath: "agent/atlas/report.html"))
        var pictures: [String: String] = [:]
        for page in report.pages {
            for type in ["chrome", "browser", "diff"] {
                let path = "\(page.id)/\(type).png"
                pictures[path] = try Data(contentsOf: out.appendingPathComponent(path)).base64EncodedString()
            }
        }
        let images = try encoder.encode(pictures)
        let html = template.replacingOccurrences(
            of: "/*RESULTS*/",
            with: String(decoding: data, as: UTF8.self)
        )
        .replacingOccurrences(of: "/*IMAGES*/", with: String(decoding: images, as: UTF8.self))
        try html.write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let strips = report.pages.flatMap(\.strips)
        print(
            "\(strips.filter(\.matches).count)/\(strips.count) match, \(failures) unapproved differences. Open \(out.path)/index.html"
        )
        if failures > 0 { exit(3) }
    }
}
