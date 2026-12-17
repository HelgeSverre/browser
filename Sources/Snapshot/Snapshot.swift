import Foundation
import ImageIO
import Layout
import PixelTest
import Rendering
import Web

@main
enum Snapshot {
    static func main() async {
        let status = await run(
            Array(CommandLine.arguments.dropFirst()),
            write: { FileHandle.standardOutput.write(Data($0.utf8)) },
            diagnose: { FileHandle.standardError.write(Data($0.utf8)) }
        )
        exit(status)
    }

    static func run(
        _ arguments: [String],
        write: @Sendable (String) -> Void,
        diagnose: @Sendable (String) -> Void
    ) async -> Int32 {
        let options: Options
        do {
            guard let parsed = try Options.parse(arguments) else {
                write(Options.command.help + "\n")
                return 0
            }
            options = parsed
        } catch {
            diagnose("Snapshot: \(error)\n\(error.command.usage)\nTry 'Snapshot --help' for options.\n")
            return 2
        }
        do {
            return try await withTaskExecutorPreference(DocumentExecutor.shared) {
                try await render(options, write: write, diagnose: diagnose)
            }
        } catch {
            diagnose(options.diagnostics ? "Snapshot failed\n" : "\(error)\n")
            return 1
        }
    }

    private static func render(
        _ options: Options,
        write: @Sendable (String) -> Void,
        diagnose: @Sendable (String) -> Void
    ) async throws -> Int32 {
        let viewport = CGSize(width: options.width, height: options.height)
        let scrollbarStyle: ScrollbarStyle = options.classicScrollbars ? .classic : .overlay
        let page = try await Page.load(
            options.input,
            scripting: options.scripts,
            viewport: .init(size: viewport, scale: options.scale, scrollbarStyle: scrollbarStyle),
            waitingForLoad: options.scripts ? .seconds(15) : nil
        )
        if options.diagnostics, let summary = page.detailedDiagnosticSummary { write(summary + "\n") }
        let result: LayoutResult
        if options.fullPage {
            let layout = page.makeLayout(
                viewport: viewport,
                scale: options.scale,
                scrollbarStyle: scrollbarStyle
            )
            let content = max(viewport.height, layout.contentHeight.rounded(.up))
            let canvasHeight = min(content, maximumCanvasHeight(width: options.width, scale: options.scale))
            if canvasHeight < content {
                diagnose("Captured the first \(Int(canvasHeight)) of \(Int(content)) page pixels\n")
            }
            result = layout.paint(scroll: 0, canvasHeight: canvasHeight)
        } else {
            result = page.layout(viewport: viewport, scale: options.scale, scrollbarStyle: scrollbarStyle)
        }
        if !options.diagnostics {
            write(
                "\(page.title) · \(result.frames.count) boxes · \(result.displayList.commands.count) commands · \(page.images.count) images · \(page.fonts.keys.sorted()) · height \(result.contentHeight)\n"
            )
        }
        if !options.diagnostics, options.trace {
            for node in page.document.descendants where node.tag != "#text" {
                if let frame = result.frames[ObjectIdentifier(node)] {
                    write("\(node.tag) \(node["class"] ?? "") \(frame)\n")
                }
            }
        }
        let image =
            try options.metal
            ? MetalRenderer().render(result.displayList, scale: options.scale)
            : SoftwareRenderer.render(result.displayList, scale: options.scale)
        try PNG.write(image, to: options.output)
        guard let comparison = options.comparison else { return 0 }
        let delta = try PixelDifference(PNG.read(comparison.reference), image)
        try PNG.write(delta.image, to: comparison.difference)
        write("\(delta.count) of \(image.width * image.height) pixels differ\n")
        return delta.count > 0 ? 3 : 0
    }

    /// The tallest canvas the renderers accept at this width and backing scale.
    static func maximumCanvasHeight(width: Int, scale: Double) -> Double {
        let rows = RenderLimits.maximumPixels / Int((Double(width) * scale).rounded(.up))
        return (min(RenderLimits.maximumDimension, Double(rows)) / scale).rounded(.down)
    }
}
