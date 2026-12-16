import Commands
import Foundation
import Rendering

struct Options {
    var input: URL
    var output: URL
    var width: Int
    var height: Int
    var scale: Double
    var fullPage: Bool
    var classicScrollbars: Bool
    var metal: Bool
    var scripts: Bool
    var diagnostics: Bool
    var trace: Bool
    var comparison: (reference: URL, difference: URL)?

    private static let input = Argument<String>("file-or-url", help: "Page to render.")
    private static let output = Argument<String>("output.png", help: "Where to write the image.")
    private static let width = Argument<Int>(
        "width",
        help: "Viewport width in CSS pixels, from 1 to 8192.",
        transform: dimension
    )
    private static let height = Argument<Int>(
        "height",
        help: "Viewport height in CSS pixels, from 1 to 8192.",
        transform: dimension
    )
    private static let scale = Option<Double>(
        "scale",
        valueName: "factor",
        help: "Backing scale from 1 to 4. Defaults to 1."
    ) { text in
        Double(text).flatMap { (1...4).contains($0) ? $0 : nil }
    }
    private static let fullPage = Flag(
        "full-page",
        help: "Capture the whole document below the viewport."
    )
    private static let classicScrollbars = Flag(
        "classic-scrollbars",
        help: "Reserve space for classic scrollbars in native controls."
    )
    private static let metal = Flag("metal", help: "Render on the GPU.")
    private static let scripts = Flag("scripts", help: "Run the page's scripts.")
    private static let diagnostics = Flag(
        "diagnostics",
        help: "Print fixed error categories without titles, font names or traces."
    )
    private static let trace = Flag("trace", help: "Print the frame of every element.")
    private static let compare = MultiValueOption(
        "compare",
        valueNames: ["reference.png", "diff.png"],
        help: "Compare with a reference and write the differing pixels."
    )

    static let command = Command(
        "Snapshot",
        summary: "Render a page to a PNG without opening a window.",
        parameters: [
            scale, fullPage, classicScrollbars, metal, scripts, diagnostics, trace, compare,
            input, output, width, height,
        ],
        discussion: """
            Status 1 reports a failed load or render, 2 invalid arguments
            and 3 pixels that differ from the reference.

            Examples
              Snapshot page.html page.png 1280 900
              Snapshot https://example.com/ page.png 1280 800 --full-page --scripts
              Snapshot page.html page.png 800 600 --compare reference.png diff.png
            """
    )

    private static func dimension(_ text: String) -> Int? {
        Int(text).flatMap { (1...8192).contains($0) ? $0 : nil }
    }

    /// Returns nil when help was requested.
    static func parse(_ arguments: [String]) throws(CommandError) -> Options? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        guard let source = parsed[input], let destination = parsed[output], let width = parsed[width],
            let height = parsed[height]
        else { throw parsed.error("Missing required arguments.") }
        let scale = parsed[scale] ?? 1
        guard width * height <= 16_777_216,
            Double(max(width, height)) * scale <= RenderLimits.maximumDimension,
            ceil(Double(width) * scale) * ceil(Double(height) * scale) <= Double(RenderLimits.maximumPixels)
        else {
            throw parsed.error("A \(width) × \(height) viewport at scale \(scale) exceeds the render limits.")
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
            metal: parsed[metal],
            scripts: parsed[scripts],
            diagnostics: parsed[diagnostics],
            trace: parsed[trace],
            comparison: files.map { (reference: $0[0], difference: $0[1]) }
        )
    }
}
