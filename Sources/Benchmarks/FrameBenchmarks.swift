import CoreGraphics
import CoreText
import Foundation
import Graphics
import Networking
import Rendering
import Web

enum FrameBenchmarks {
    private static let rowHeight = 24
    private static let visibleRows = 10
    private static let scrollViewport = CGSize(width: 480, height: rowHeight * visibleRows)
    private static let renderViewport = CGSize(width: 512, height: 320)

    static func make() -> [Benchmark] {
        let offscreenPixels = Int(renderViewport.width * renderViewport.height)
        return [
            scrollPaint("short", rows: 64),
            scrollPaint("long", rows: 1_024),
            decorationReuse(),
            focusOwnership("short", rows: 64),
            focusOwnership("long", rows: 1_024),
            Benchmark("render.software.offscreen", units: offscreenPixels, unit: "pixels") {
                let list = renderScene()
                return Trial {
                    try SoftwareRenderer.render(list)
                } check: { image in
                    matchesScene(image)
                }
            },
            Benchmark("render.metal.offscreen-readback", units: offscreenPixels, unit: "pixels") {
                let renderer = try metalRenderer()
                let list = renderScene()
                return Trial {
                    try renderer.render(list)
                } check: { image in
                    matchesScene(image)
                }
            },
            textFrame(metal: false),
            textFrame(metal: true),
        ]
    }

    private static func metalRenderer() throws -> MetalRenderer {
        do {
            return try MetalRenderer()
        } catch RenderingError.metalUnavailable {
            throw BenchmarkError.unavailable("This host has no Metal device")
        }
    }

    private static func textFrame(metal: Bool) -> Benchmark {
        let name = metal ? "render.metal.text-readback" : "render.software.text"
        let size = CGSize(width: 1024, height: 768)
        let columns = 12
        let labels = columns * 36
        let width = 85
        let height = 21

        func cell(_ index: Int) -> (x: Int, y: Int) {
            ((index % columns) * width + 2, (index / columns) * height + 6)
        }

        // Both the word and the number should have visible ink, with clear gutters on all sides.
        func hasLabel(_ index: Int, pixel: (Int, Int) -> SIMD4<UInt8>) -> Bool {
            let (x, y) = cell(index)
            var word = false
            var number = false
            for dy in 0..<height {
                for dx in 0..<width {
                    let color = pixel(x + dx, y + dy)
                    if color == SIMD4(repeating: 255) { continue }
                    guard color.w == 255, dy > 0, dy < height - 1, dx > 0, dx < width - 1
                    else { return false }
                    let contrast = Int(color.z) - Int(color.x)
                    if index.isMultiple(of: 2) ? contrast > 60 : contrast < -60 {
                        if dx < 32 { word = true }
                        if dx > 44 { number = true }
                    }
                }
            }
            return word && number
        }

        return Benchmark(name, units: labels, unit: "labels") {
            let renderer = metal ? try metalRenderer() : nil
            let fonts = [14, 15].map { CTFontCreateWithName("Verdana" as CFString, CGFloat($0), nil) }
            let inks = [Color(0.16, 0.35, 0.65, 1), Color(0.68, 0.24, 0.18, 1)]
            var list = DisplayList(
                size: size,
                commands: [.fill(CGRect(origin: .zero, size: size), Color(repeating: 1), radius: 0)]
            )
            for index in 0..<labels {
                let (x, y) = cell(index)
                let row = index / columns
                let origin = CGPoint(
                    x: Double(x + 7) + Double(row % 4) / 4,
                    y: Double(y + 16) + Double(row % 2) / 2
                )
                list.commands.append(
                    .text(
                        "Item \(100 + index)",
                        fonts[row % 2],
                        inks[index % 2],
                        origin: origin,
                        spacing: TextSpacing()
                    )
                )
            }
            // Compare against this renderer's first checked frame, independent of system font version.
            var reference: Data?
            return Trial {
                try renderer?.render(list) ?? SoftwareRenderer.render(list)
            } check: { image in
                guard image.width == Int(size.width), image.height == Int(size.height),
                    let bytes = image.dataProvider?.data as Data?
                else { return false }
                if let reference { return bytes == reference }
                let valid = image.checkPixels(size: size) { pixel in
                    (0..<labels).allSatisfy { hasLabel($0, pixel: pixel) }
                }
                if valid { reference = bytes }
                return valid
            }
        }
    }

    private static func linkPage(rows: Int) async throws -> Page {
        let links = (0..<rows).map { "<a href=\"#row-\($0)\">Document row</a>" }.joined()
        let page = Page(
            html: """
                <!doctype html>
                <style>
                  body { margin: 0; font: 16px/\(rowHeight)px Helvetica }
                  a { display: block; height: \(rowHeight)px }
                </style>
                <main>\(links)</main>
                """,
            url: URL(fileURLWithPath: "/benchmark.html"),
            scripting: false
        )
        try await page.prepare(session: BrowserSession(), scripting: false)
        return page
    }

    private static func scrollPaint(_ size: String, rows: Int) -> Benchmark {
        Benchmark("scroll.paint.\(size)", units: rows, unit: "rows") {
            let page = try await linkPage(rows: rows)
            let layout = page.makeLayout(viewport: scrollViewport)
            let viewport = CGRect(origin: .zero, size: scrollViewport)
            let startRows = [8, 16, 24, 32]
            var position = 0
            return Trial {
                let first = startRows[position]
                position = (position + 1) % startRows.count
                let offset = Double(first * rowHeight)
                let result = withExtendedLifetime(page) { layout.paint(scroll: offset) }
                return (result, first)
            } check: { sample in
                let (result, first) = sample
                guard result.contentHeight == Double(rows * rowHeight) else { return false }
                let visible = result.links.filter { !$0.rect.intersection(viewport).isEmpty }
                let paintedRows = Set(
                    result.displayList.commands.compactMap { command -> Int? in
                        guard case .text(let text, _, _, let origin, _) = command, !text.isEmpty,
                            viewport.contains(origin)
                        else { return nil }
                        return Int(origin.y) / rowHeight
                    }
                )
                return visible.count == visibleRows && paintedRows == Set(0..<visibleRows)
                    && visible.enumerated().allSatisfy { index, link in
                        link.href == "#row-\(first + index)"
                            && link.rect.minY == CGFloat(index * rowHeight)
                            && link.rect.height == CGFloat(rowHeight)
                    }
            }
        }
    }

    /// A full document paint with many unchanged backgrounds, borders and shadows.
    /// The trial starts after layout and the first paint so it measures steady frames.
    private static func decorationReuse() -> Benchmark {
        let columns = 16
        let rows = 16
        let cards = columns * rows
        let viewport = CGSize(width: 512, height: 512)
        let content = (0..<cards).map { _ in "<i></i>" }.joined()
        return Benchmark("paint.reuse.decorations", units: cards, unit: "cards") {
            let page = Page(
                html: """
                    <!doctype html><style>
                    html,body { margin:0 } main { display:grid; grid-template-columns:repeat(16, 1fr); gap:2px }
                    i { display:block; height:28px; background:#123456; border:2px solid #fedcba;
                    border-radius:7px; box-shadow:3px 2px 4px #010203 }
                    </style><main>\(content)</main>
                    """,
                url: URL(fileURLWithPath: "/paint-reuse.html"),
                scripting: false
            )
            try await page.prepare(session: BrowserSession(), scripting: false)
            let layout = page.makeLayout(viewport: viewport)
            let first = layout.paint(scroll: 0)
            let expectedCommands = first.displayList.commands.count
            guard expectedCommands > cards else {
                throw BenchmarkError.invalidResult("Missing decorated card commands")
            }
            return Trial {
                withExtendedLifetime(page) { layout.paint(scroll: 0) }
            } check: { result in
                result.displayList.commands.count == expectedCommands
                    && result.contentHeight >= viewport.height
                    && result.frames.count >= cards
            }
        }
    }

    private static func focusOwnership(_ size: String, rows: Int) -> Benchmark {
        Benchmark("scroll.focus-ownership.\(size)", units: rows, unit: "rows") {
            let page = try await linkPage(rows: rows)
            let layout = page.makeLayout(viewport: scrollViewport)
            let result = layout.paint(scroll: Double(8 * rowHeight))
            let expected = page.compositedFocusTargets(in: result).programmatic.map(\.id)
            guard expected.count == rows, Set(expected).count == rows else {
                throw BenchmarkError.invalidResult("Expected one focus target per link")
            }
            let pageID = ObjectIdentifier(page.document)
            return Trial {
                page.compositedFocusTargets(in: result)
            } check: { targets in
                let owners = targets.documentOwners
                return targets.focus.map(\.id) == expected && targets.programmatic.map(\.id) == expected
                    && owners.count == rows && expected.allSatisfy { owners[$0] == pageID }
            }
        }
    }

    private static func renderScene() -> DisplayList {
        let white = Color(repeating: 1)
        let blue = Color(0, 0, 1, 1)
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        var list = DisplayList(
            size: renderViewport,
            commands: [.fill(CGRect(origin: .zero, size: renderViewport), white, radius: 0)]
        )
        for row in 0..<8 {
            for column in 0..<8 {
                let x = column * 64 + 4
                let y = row * 40 + 4
                list.commands.append(.fill(CGRect(x: x, y: y, width: 56, height: 32), blue, radius: 0))
                list.commands.append(
                    .text(
                        "Tile \(row * 8 + column)",
                        font,
                        white,
                        origin: CGPoint(x: x + 5, y: y + 21),
                        spacing: TextSpacing()
                    )
                )
            }
        }
        return list
    }

    private static func matchesScene(_ image: CGImage) -> Bool {
        image.checkPixels(size: renderViewport) { pixel in
            for row in 0..<8 {
                for column in 0..<8 {
                    let x = column * 64
                    let y = row * 40
                    guard pixel(x + 1, y + 1) == SIMD4(repeating: 255),
                        pixel(x + 8, y + 8) == SIMD4(0, 0, 255, 255),
                        (12...26).contains(where: { dy in
                            (9...49).contains { dx in pixel(x + dx, y + dy).x > 127 }
                        })
                    else { return false }
                }
            }
            return true
        }
    }
}

extension CGImage {
    func checkPixels(size: CGSize, _ check: ((Int, Int) -> SIMD4<UInt8>) -> Bool) -> Bool {
        guard width == Int(size.width), height == Int(size.height), bitsPerPixel == 32,
            bytesPerRow >= width * 4, let data = dataProvider?.data,
            CFDataGetLength(data) >= bytesPerRow * height, let bytes = CFDataGetBytePtr(data)
        else { return false }
        return withExtendedLifetime(data) {
            check { x, y in
                let index = y * bytesPerRow + x * 4
                return SIMD4(bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3])
            }
        }
    }
}
