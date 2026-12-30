import Commands
import Foundation
import Rendering
import Web

struct Options {
    var input: URL
    var output: URL
    var width: Int
    var height: Int
    var scale: Double
    var fullPage: Bool
    var classicScrollbars: Bool
    var reducedMotion: Bool
    var metal: Bool
    var scripts: Bool
    var jitMode: WebJITMode?
    var diagnostics: Bool
    var trace: Bool
    var traceClientRects: Bool
    var scriptsToEvaluate: [String]
    var wait: Duration?
    var comparison: (reference: URL, difference: URL)?

    private static let input = Argument<String>("file-or-url", help: "Page to render.")
    private static let output = Argument<String>("output.png", help: "Where to write the image.")
    private static let width = Argument<Int>(
        "width",
        help: "Viewport width in CSS pixels.",
        transform: dimension
    )
    private static let height = Argument<Int>(
        "height",
        help: "Viewport height in CSS pixels.",
        transform: dimension
    )
    private static let scale = Option<Double>(
        "scale",
        valueName: "factor",
        help: "Positive backing scale. Defaults to 1."
    ) { text in
        Double(text).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
    private static let fullPage = Flag(
        "full-page",
        help: "Capture the whole document below the viewport."
    )
    private static let classicScrollbars = Flag(
        "classic-scrollbars",
        help: "Reserve space for classic scrollbars in native controls."
    )
    private static let reducedMotion = Flag("reduced-motion", help: "Request reduced motion for the page.")
    private static let metal = Flag("metal", help: "Render on the GPU.")
    private static let scripts = Flag("scripts", help: "Run the page's scripts.")
    private static let noJIT = Flag("no-jit", help: "Disable baseline JavaScript JIT compilation.")
    private static let jit = Option<WebJITMode>(
        "jit",
        valueName: "mode",
        help: "Baseline JavaScript JIT mode: auto, off, or force."
    ) { WebJITMode(rawValue: $0.lowercased()) }
    private static let diagnostics = Flag(
        "diagnostics",
        help: "Print fixed error categories without titles, font names or traces."
    )
    private static let trace = Flag("trace", help: "Print the frame of every element.")
    private static let traceClientRects = Flag(
        "trace-client-rects",
        help: "Print transformed client rectangles at initial scroll when tracing elements."
    )
    private static let evaluate = Option<String>(
        "eval",
        valueName: "script",
        repeatable: true,
        help: "Run a script in the page after load, as the console would. Implies --scripts."
    )
    private static let wait = Option<Int>(
        "wait",
        valueName: "ms",
        help: "Keep running the page's timers and animation frames before capturing. Implies --scripts."
    ) { text in
        Int(text).flatMap { $0 >= 0 ? $0 : nil }
    }
    private static let compare = MultiValueOption(
        "compare",
        valueNames: ["reference.png", "diff.png"],
        help: "Compare with a reference and write the differing pixels."
    )

    static let command = Command(
        "Snapshot",
        summary: "Render a page to a PNG without opening a window.",
        parameters: [
            scale, fullPage, classicScrollbars, reducedMotion, metal, scripts, noJIT, jit, diagnostics, trace,
            traceClientRects, evaluate,
            wait, compare,
            input, output, width, height,
        ],
        discussion: """
            Status 1 reports a failed load or render, 2 invalid arguments
            and 3 pixels that differ from the reference.

            Examples
              Snapshot page.html page.png 1280 900
              Snapshot https://example.com/ page.png 1280 800 --full-page --scripts
              Snapshot page.html page.png 800 600 --compare reference.png diff.png
              Snapshot page.html page.png 800 600 --eval "document.querySelector('button').click()" --wait 1000
            """
    )

    private static func dimension(_ text: String) -> Int? {
        Int(text).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Returns nil when help was requested.
    static func parse(_ arguments: [String]) throws(CommandError) -> Options? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        guard let source = parsed[input], let destination = parsed[output], let width = parsed[width],
            let height = parsed[height]
        else { throw parsed.error("Missing required arguments.") }
        let scale = parsed[scale] ?? 1
        do {
            _ = try rasterDimensions(
                size: CGSize(width: width, height: height),
                scale: scale,
                requiresTexture: false
            )
        } catch {
            throw parsed.error("A \(width) × \(height) viewport at scale \(scale) exceeds the render limits.")
        }
        guard !(parsed[noJIT] && parsed[jit] != nil) else {
            throw parsed.error("--no-jit cannot be combined with --jit.")
        }
        let files = parsed[compare]?.map { URL(fileURLWithPath: $0) }
        return Options(
            input: URL(string: source).flatMap { $0.scheme == nil ? nil : $0 }
                ?? URL(fileURLWithPath: source),
            output: URL(fileURLWithPath: destination),
            width: width,
            height: height,
            scale: scale,
            fullPage: parsed[fullPage],
            classicScrollbars: parsed[classicScrollbars],
            reducedMotion: parsed[reducedMotion],
            metal: parsed[metal],
            scripts: parsed[scripts] || parsed[wait] != nil || !parsed.values(for: evaluate).isEmpty,
            jitMode: parsed[noJIT] ? .off : parsed[jit],
            diagnostics: parsed[diagnostics],
            trace: parsed[trace],
            traceClientRects: parsed[traceClientRects],
            scriptsToEvaluate: parsed.values(for: evaluate),
            wait: parsed[wait].map { .milliseconds($0) },
            comparison: files.map { (reference: $0[0], difference: $0[1]) }
        )
    }
}
