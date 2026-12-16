import Foundation
import ImageIO
import Layout
import PixelTest
import Rendering
import Web

@main
enum Snapshot {
    static func main() async {
        do { try await run() } catch {
            let message = CommandLine.arguments.contains("--diagnostics") ? "Snapshot failed\n" : "\(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let arguments = CommandLine.arguments
        let options = arguments.dropFirst(5)
        let scale: Double
        if let flag = options.firstIndex(of: "--scale") {
            guard flag + 1 < arguments.count, let value = Double(arguments[flag + 1]),
                value.isFinite, (1...4).contains(value)
            else {
                print("Expected a backing scale from 1 to 4")
                exit(2)
            }
            scale = value
        } else {
            scale = 1
        }
        guard arguments.count >= 5, let width = Int(arguments[3]), let height = Int(arguments[4]),
            (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_777_216,
            Double(max(width, height)) * scale <= RenderLimits.maximumDimension,
            ceil(Double(width) * scale) * ceil(Double(height) * scale) <= Double(RenderLimits.maximumPixels)
        else {
            print(
                "Snapshot <file-or-url> <output.png> <width> <height> [--scale factor] [--full-page] [--classic-scrollbars] [--metal] [--scripts] [--diagnostics] [--trace] [--compare reference.png diff.png]"
            )
            exit(2)
        }
        let url =
            URL(string: arguments[1]).flatMap { $0.scheme == nil ? nil : $0 }
            ?? URL(fileURLWithPath: arguments[1])
        let page = try await Page.load(
            url,
            scripting: options.contains("--scripts"),
            viewportWidth: Double(width)
        )
        let diagnostics = options.contains("--diagnostics")
        if diagnostics, let summary = page.diagnosticSummary { print(summary) }
        let viewport = CGSize(width: width, height: height)
        let scrollbarStyle: ScrollbarStyle = options.contains("--classic-scrollbars") ? .classic : .overlay
        let result: LayoutResult
        if options.contains("--full-page") {
            let layout = page.makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
            let content = max(viewport.height, layout.contentHeight.rounded(.up))
            let canvasHeight = min(content, maximumCanvasHeight(width: width, scale: scale))
            if canvasHeight < content {
                let note = "Captured the first \(Int(canvasHeight)) of \(Int(content)) page pixels\n"
                FileHandle.standardError.write(Data(note.utf8))
            }
            result = layout.paint(scroll: 0, canvasHeight: canvasHeight)
        } else {
            result = page.layout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        }
        if !diagnostics {
            print(
                "\(page.title) · \(result.frames.count) boxes · \(result.displayList.commands.count) commands · \(page.images.count) images · \(page.fonts.keys.sorted()) · height \(result.contentHeight)"
            )
        }
        if !diagnostics, options.contains("--trace") {
            for node in page.document.descendants where node.tag != "#text" {
                if let frame = result.frames[ObjectIdentifier(node)] {
                    print(node.tag, node["class"] ?? "", frame)
                }
            }
        }
        let image =
            try options.contains("--metal")
            ? MetalRenderer().render(result.displayList, scale: scale)
            : SoftwareRenderer.render(result.displayList, scale: scale)
        try PNG.write(image, to: URL(fileURLWithPath: arguments[2]))
        if let index = options.firstIndex(of: "--compare") {
            guard index + 2 < arguments.count else { throw CocoaError(.fileReadInvalidFileName) }
            let reference = try PNG.read(URL(fileURLWithPath: arguments[index + 1]))
            let delta = try PixelDifference(reference, image)
            try PNG.write(delta.image, to: URL(fileURLWithPath: arguments[index + 2]))
            print("\(delta.count) of \(image.width * image.height) pixels differ")
            if delta.count > 0 { exit(3) }
        }
    }

    /// The tallest canvas the renderers accept at this width and backing scale.
    static func maximumCanvasHeight(width: Int, scale: Double) -> Double {
        let rows = RenderLimits.maximumPixels / Int((Double(width) * scale).rounded(.up))
        return (min(RenderLimits.maximumDimension, Double(rows)) / scale).rounded(.down)
    }
}
