import CoreGraphics
import CoreText
import Foundation
import PixelTest

struct AcidComparison {
    let name: String
    let actual: CGImage
    let reference: CGImage
    let difference: PixelDifference
    let progress: Acid3Progress?
    /// Largest channel difference that strict mode accepts in any pixel.
    let tolerance: UInt8

    var displaySize: (width: Int, height: Int) {
        let scale = min(actual.width <= 250 ? 2.0 : 1.0, 525.0 / Double(actual.width))
        return (Int((Double(actual.width) * scale).rounded()), Int((Double(actual.height) * scale).rounded()))
    }

    var area: Int { actual.width * actual.height }

    init(
        name: String,
        actual: CGImage,
        reference: CGImage,
        progress: Acid3Progress? = nil,
        tolerance: UInt8 = 0
    ) throws {
        self.name = name
        self.tolerance = tolerance
        self.progress = progress
        self.actual = actual
        self.reference = reference
        self.difference = try PixelDifference(reference, actual)
    }
}

/// A single lossless sheet, opened in Preview by the interactive test command.
/// The full-resolution images and unmodified channel differences remain separate.
enum AcidReport {
    static func write(_ results: [AcidComparison], to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scores = directory.appending(path: "previous.json")
        let previous = (try? JSONDecoder().decode([String: Int].self, from: Data(contentsOf: scores))) ?? [:]
        for result in results {
            let name = result.name.lowercased()
            if let progress = result.progress {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(progress).write(
                    to: directory.appending(path: "\(name).json"),
                    options: .atomic
                )
            }
            try PNG.write(result.actual, to: directory.appending(path: "\(name)-browser.png"))
            try PNG.write(result.reference, to: directory.appending(path: "\(name)-reference.png"))
            try PNG.write(result.difference.image, to: directory.appending(path: "\(name)-diff.png"))
        }
        try PNG.write(sheet(results, previous: previous), to: directory.appending(path: "report.png"))
        let latest = Dictionary(uniqueKeysWithValues: results.map { ($0.name, $0.difference.count) })
        try JSONEncoder().encode(latest).write(to: scores, options: .atomic)
        print("Visual report saved to \(directory.appending(path: "report.png").path)")
    }

    private static func sheet(_ results: [AcidComparison], previous: [String: Int]) throws -> CGImage {
        let w = 1743
        let h = 220 + results.reduce(0) { $0 + $1.displaySize.height + 112 }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let cg = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 4 * w,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { throw PixelDifferenceError.cannotCreateBitmapContext }
        let ink = CGColor(srgbRed: 0.09, green: 0.13, blue: 0.20, alpha: 1)
        let muted = CGColor(srgbRed: 0.32, green: 0.37, blue: 0.46, alpha: 1)
        let paper = CGColor(srgbRed: 0.96, green: 0.967, blue: 0.98, alpha: 1)
        let line = CGColor(srgbRed: 0.84, green: 0.86, blue: 0.90, alpha: 1)
        let rose = CGColor(srgbRed: 0.92, green: 0.15, blue: 0.31, alpha: 1)
        let green = CGColor(srgbRed: 0.03, green: 0.47, blue: 0.33, alpha: 1)
        let white = CGColor(gray: 1, alpha: 1)
        func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> CGRect {
            CGRect(x: x, y: h - y - height, width: width, height: height)
        }
        func fill(_ bounds: CGRect, _ color: CGColor) {
            cg.setFillColor(color)
            cg.fill(bounds)
        }
        func label(
            _ string: String,
            _ x: Int,
            _ baseline: Int,
            _ size: CGFloat,
            color: CGColor,
            bold: Bool = false,
            right: Bool = false
        ) {
            let font = CTFontCreateWithName(
                (bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString,
                size,
                nil
            )
            let attributed = NSAttributedString(
                string: string,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                ]
            )
            let text = CTLineCreateWithAttributedString(attributed)
            let width = right ? CTLineGetTypographicBounds(text, nil, nil, nil) : 0
            cg.textPosition = CGPoint(x: Double(x) - width, y: Double(h - baseline))
            CTLineDraw(text, cg)
        }
        fill(rect(0, 0, w, h), paper)
        fill(rect(0, 0, w, 91), ink)
        label("Acid tests", 36, 58, 36, color: white, bold: true)
        label(
            "Browser     /     Software renderer     /     sRGB     /     1×",
            w - 36,
            55,
            20,
            color: white,
            right: true
        )
        for (i, title) in ["Browser", "Reference", "Different pixels"].enumerated() {
            label(title, 36 + 565 * i, 138, 23, color: ink, bold: true)
        }
        fill(rect(1134, 120, 18, 18), rose)
        var y = 163
        for result in results {
            let count = result.difference.count
            let (width, height) = result.displaySize
            fill(rect(36, y, w - 72, 1), line)
            label(result.name, 36, y + 43, 27, color: ink, bold: true)
            let dimensions = "\(result.actual.width) × \(result.actual.height) px"
            label(dimensions, 138, y + 42, 19, color: muted)
            if let progress = result.progress {
                label(
                    progress.label,
                    323,
                    y + 42,
                    21,
                    color: progress.state == .complete ? ink : rose,
                    bold: true
                )
            } else if width > result.actual.width {
                label("2× view", 323, y + 42, 19, color: muted)
            }
            let percent = 100.0 * Double(result.area - count) / Double(result.area)
            let formatted = String(format: "%.2f%% match", percent)
            label(formatted, 601, y + 42, 22, color: count == 0 ? green : ink, bold: true)
            label(
                "\(count.formatted()) of \(result.area.formatted()) pixels differ",
                804,
                y + 42,
                19,
                color: muted
            )
            if let last = previous[result.name] {
                let delta = count - last
                let summary =
                    delta == 0
                    ? "Unchanged since last run"
                    : "\(abs(delta).formatted()) \(delta > 0 ? "more" : "fewer") differences since last run"
                label(
                    summary,
                    w - 36,
                    y + 42,
                    19,
                    color: delta == 0 ? muted : delta > 0 ? rose : green,
                    right: true
                )
            }
            y += 64
            for (column, bitmap) in [result.actual, result.reference, result.difference.image].enumerated() {
                let x = 36 + 565 * column
                let box = rect(x, y, 541, height + 16)
                fill(box.insetBy(dx: -1, dy: -1), line)
                fill(box, white)
                let target = rect(x + (541 - width) / 2, y + 8, width, height)
                cg.saveGState()
                cg.interpolationQuality = width < result.actual.width ? .high : .none
                if column == 2 {
                    cg.clip(to: target, mask: bitmap)
                    fill(target, rose)
                } else {
                    cg.draw(bitmap, in: target)
                }
                cg.restoreGState()
            }
            y += height + 48
        }
        label(
            "Any change in a red, green, blue or alpha channel marks the pixel in pink.",
            36,
            h - 26,
            18,
            color: muted
        )
        guard let result = cg.makeImage() else { throw PixelDifferenceError.cannotCreateImage }
        return result
    }
}
