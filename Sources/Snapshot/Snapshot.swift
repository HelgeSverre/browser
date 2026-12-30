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
            diagnose(error.diagnostic)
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
        if let jitMode = options.jitMode { WebJITMode.setDefault(jitMode) }
        defer { if options.jitMode != nil { WebJITMode.setDefault(nil) } }
        let viewport = CGSize(width: options.width, height: options.height)
        let scrollbarStyle: ScrollbarStyle = options.classicScrollbars ? .classic : .overlay
        let page = try await Page.load(
            options.input,
            scripting: options.scripts,
            viewport: .init(size: viewport, scale: options.scale, scrollbarStyle: scrollbarStyle),
            preferences: options.reducedMotion
                ? .init(dark: false, reducedMotion: true, reducedTransparency: false) : nil,
            waitingFor: options.scripts ? .windowLoad() : .interactive
        )
        if options.wait != nil || !options.scriptsToEvaluate.isEmpty {
            try await page.settle(evaluating: options.scriptsToEvaluate, for: options.wait)
        }
        if options.diagnostics, let summary = page.detailedDiagnosticSummary { write(summary + "\n") }
        let result: LayoutResult
        var tracedClientFrames: [ObjectIdentifier: CGRect]?
        if options.fullPage || options.traceClientRects {
            let layout = page.makeLayout(
                viewport: viewport,
                scale: options.scale,
                scrollbarStyle: scrollbarStyle
            )
            let canvasHeight =
                options.fullPage ? max(viewport.height, layout.contentHeight.rounded(.up)) : nil
            result = layout.paint(scroll: 0, canvasHeight: canvasHeight)
            if options.traceClientRects {
                tracedClientFrames = clientFrameBounds(in: layout.clientBoxes(scroll: 0))
            }
        } else {
            result = page.layout(viewport: viewport, scale: options.scale, scrollbarStyle: scrollbarStyle)
        }
        if !options.diagnostics {
            write(
                "\(page.title) · \(result.frames.count) boxes · \(result.displayList.commands.count) commands · \(page.images.count) images · \(page.fonts.keys.sorted()) · height \(result.contentHeight)\n"
            )
        }
        if !options.diagnostics, options.trace {
            // The Atlas uses this opt-in trace at scroll position zero, matching its
            // static fixtures. Its client rectangles include nested transforms.
            let frames = tracedClientFrames ?? result.frames
            for node in page.document.descendants where node.tag != "#text" {
                if let frame = frames[ObjectIdentifier(node)] {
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

    private static func clientFrameBounds(in boxes: [ObjectIdentifier: ClientBox]) -> [ObjectIdentifier:
        CGRect]
    {
        boxes.reduce(into: [:]) { result, entry in
            let bounds = entry.value.rects.reduce(CGRect.null) { $0.union($1) }
            guard !bounds.isNull else { return }
            result[entry.key] = bounds
        }
    }

}
