import CoreGraphics
import CoreText
import Foundation
import Graphics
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
                let renderer: MetalRenderer
                do {
                    renderer = try MetalRenderer()
                } catch RenderingError.metalUnavailable {
                    throw BenchmarkError.unavailable("This host has no Metal device")
                }
                let list = renderScene()
                return Trial {
                    try renderer.render(list)
                } check: { image in
                    matchesScene(image)
                }
            },
        ]
    }

    private static func linkPage(rows: Int) -> Page {
        let links = (0..<rows).map { "<a href=\"#row-\($0)\">Document row</a>" }.joined()
        return Page(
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
    }

    private static func scrollPaint(_ size: String, rows: Int) -> Benchmark {
        Benchmark("scroll.paint.\(size)", units: rows, unit: "rows") {
            let page = linkPage(rows: rows)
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
                return visible.count == visibleRows
                    && visible.enumerated().allSatisfy { index, link in
                        link.href == "#row-\(first + index)"
                            && link.rect.minY == CGFloat(index * rowHeight)
                            && link.rect.height == CGFloat(rowHeight)
                    }
            }
        }
    }

    private static func focusOwnership(_ size: String, rows: Int) -> Benchmark {
        Benchmark("scroll.focus-ownership.\(size)", units: rows, unit: "rows") {
            let page = linkPage(rows: rows)
            let layout = page.makeLayout(viewport: scrollViewport)
            let result = layout.paint(scroll: Double(8 * rowHeight))
            let targets = page.compositedFocusTargets(in: result).programmatic
            guard targets.count == rows else {
                throw BenchmarkError.invalidResult("Expected one focus target per link")
            }
            let pageID = ObjectIdentifier(page.document)
            return Trial {
                [ObjectIdentifier: ObjectIdentifier](
                    uniqueKeysWithValues: targets.compactMap { target in
                        page.documentID(forFocusTarget: target.id).map { (target.id, $0) }
                    }
                )
            } check: { owners in
                owners.count == rows && targets.allSatisfy { owners[$0.id] == pageID }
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
        guard image.width == Int(renderViewport.width), image.height == Int(renderViewport.height),
            image.bitsPerPixel == 32, let data = image.dataProvider?.data,
            CFDataGetLength(data) >= image.bytesPerRow * image.height,
            let bytes = CFDataGetBytePtr(data)
        else { return false }
        func pixel(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
            let index = y * image.bytesPerRow + x * 4
            return SIMD4(bytes[index], bytes[index + 1], bytes[index + 2], bytes[index + 3])
        }
        return pixel(1, 1) == SIMD4(repeating: 255)
            && pixel(8, 8) == SIMD4(0, 0, 255, 255)
            && (12...26).contains { y in (9...49).contains { x in pixel(x, y).x > 127 } }
    }
}
