import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import HTML
import Testing

@testable import Layout

@Suite("Stable decoration reuse")
struct DecorationReuseTests {
    private let viewport = CGSize(width: 96, height: 64)

    private enum Decoration: Equatable {
        case fill(CGRect, Color, CornerRadii)
        case stroke(CGRect, Color, Double, CornerRadii)
        case shadow(BoxShadow)
    }

    private func bitmap(_ color: [UInt8]) throws -> CGImage {
        let pixels = Data(color + color + color + color)
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        return try #require(
            CGImage(
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: 8,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
    }

    private func canvasData(_ result: LayoutResult) throws -> Data {
        let image = try #require(
            result.displayList.commands.compactMap { command -> CGImage? in
                guard case .image(let bitmap, _, _) = command else { return nil }
                return bitmap
            }.last
        )
        return try #require(image.dataProvider?.data) as Data
    }

    private func box(for node: Node, in root: Box) -> Box? {
        if root.node === node { return root }
        for child in root.children {
            if let result = box(for: node, in: child) { return result }
        }
        return nil
    }

    private func containsFill(_ color: Color, in commands: [DrawCommand]) -> Bool {
        commands.contains { command in
            switch command {
            case .fill(_, let candidate, _) where candidate == color:
                true
            case .group(_, _, let children):
                containsFill(color, in: children)
            default:
                false
            }
        }
    }

    private func decorations(in commands: [DrawCommand]) -> [Decoration] {
        var result: [Decoration] = []
        for command in commands {
            switch command {
            case .fill(let rect, let color, let radii):
                result.append(.fill(rect, color, radii))
            case .stroke(let rect, let color, let width, let radii):
                result.append(.stroke(rect, color, width, radii))
            case .shadow(let shadow):
                result.append(.shadow(shadow))
            case .group(_, _, let children):
                result.append(contentsOf: decorations(in: children))
            default:
                break
            }
        }
        return result
    }

    private func paint(_ engine: Engine, _ root: Box, document: Node) -> LayoutResult {
        engine.paint(
            root,
            scroll: 0,
            canvasHeight: nil,
            scale: 1,
            candidates: document.flatTreeDescendants.filter(\.canReceiveInteraction),
            embeddedContentProvider: nil
        )
    }

    @Test func staticDecorationsRemainReusableWhileCanvasPixelsChange() throws {
        let document = HTMLParser.parse("<main id='card'><canvas width='24' height='24'></canvas></main>")
        let card = try #require(document.descendants.first { $0["id"] == "card" })
        var current = try bitmap([255, 0, 0, 255])
        let style = """
            html, body { margin:0 } main { width:48px; height:48px; padding:4px;
            background:#123456; border:2px solid #fedcba; border-radius:7px;
            box-shadow:3px 2px 4px #010203 } canvas { width:24px; height:24px }
            """
        let engine = Engine(
            viewport: viewport,
            sheet: StyleSheet(author: style, userAgent: userAgentCSS, viewportWidth: viewport.width),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
        engine.canvasProvider = { _ in (CGSize(width: 24, height: 24), current) }
        let root = engine.build(document)
        engine.layoutDocument(root)

        let first = paint(engine, root, document: document)
        let box = try #require(box(for: card, in: root))
        let cached = try #require(box.cachedDecorations)
        current = try bitmap([0, 0, 255, 255])
        let second = paint(engine, root, document: document)

        #expect(box.cachedDecorations === cached)
        #expect(try canvasData(first) != canvasData(second))
        let freshEngine = Engine(
            viewport: viewport,
            sheet: StyleSheet(author: style, userAgent: userAgentCSS, viewportWidth: viewport.width),
            images: [:],
            fonts: FontBook(fonts: [:])
        )
        freshEngine.canvasProvider = { _ in (CGSize(width: 24, height: 24), current) }
        let freshRoot = freshEngine.build(document)
        freshEngine.layoutDocument(freshRoot)
        let fresh = paint(freshEngine, freshRoot, document: document)
        #expect(try canvasData(second) == canvasData(fresh))
        #expect(decorations(in: second.displayList.commands) == decorations(in: fresh.displayList.commands))
        #expect(second.frames == fresh.frames)
        #expect(second.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
    }

    @Test func actionStyleInvalidatesReusedDecoration() throws {
        let document = HTMLParser.parse("<main id='card'>content</main>")
        let card = try #require(document.descendants.first { $0["id"] == "card" })
        let style = """
            html, body { margin:0 } main { width:48px; height:48px; padding:4px;
            background:#123456; border:2px solid #fedcba; box-shadow:3px 2px 4px #010203 }
            main:hover { background:#654321; border-color:#abcdef; box-shadow:1px 4px 2px #030201 }
            """
        let layout = LayoutEngine(document, css: style, viewport: viewport, images: [:], fonts: [:])
        _ = layout.paint(scroll: 0)
        card.userActionState.insert(.hover)
        #expect(layout.updateUserActions(.hover))
        let updated = layout.paint(scroll: 0)
        let fresh = LayoutEngine(document, css: style, viewport: viewport, images: [:], fonts: [:])
            .paint(scroll: 0)

        #expect(updated.displayList.commands.count == fresh.displayList.commands.count)
        #expect(decorations(in: updated.displayList.commands) == decorations(in: fresh.displayList.commands))
        #expect(
            containsFill(
                Color(Float(0x65) / 255, Float(0x43) / 255, Float(0x21) / 255, 1),
                in: updated.displayList.commands
            )
        )
        #expect(updated.frames == fresh.frames)
        #expect(updated.hitRegions.map(\.rect) == fresh.hitRegions.map(\.rect))
    }
}
