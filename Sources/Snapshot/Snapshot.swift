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
                "Snapshot <file-or-url> <output.png> <width> <height> [--scale factor] [--classic-scrollbars] [--metal] [--scripts] [--diagnostics] [--trace] [--compare reference.png diff.png]"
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
        let result = page.layout(
            viewport: CGSize(width: width, height: height),
            scale: scale,
            scrollbarStyle: options.contains("--classic-scrollbars") ? .classic : .overlay
        )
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

}
