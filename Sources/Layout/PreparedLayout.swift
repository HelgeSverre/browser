import CSS
import DOM
import Foundation
import Graphics

/// The cascade and box tree are available before geometric layout needs font
/// metrics or pixels. Reuse that tree for the first frame if it is still current.
package final class PreparedLayout {
    let engine: Engine
    private(set) var root: Box

    package init(
        _ document: Node,
        sheet: StyleSheet,
        viewport: CGSize,
        images: [String: DecodedImage] = [:],
        fontSources: [FontSource],
        scale: Double,
        scrollbarStyle: ScrollbarStyle,
        scrollOffsets: ElementScrollOffsets,
        imageProvider: ((Node) -> DecodedImage?)? = nil,
        canvasProvider: LayoutEngine.CanvasProvider? = nil
    ) {
        engine = Engine(
            viewport: viewport,
            sheet: sheet.resized(to: viewport.width),
            images: images,
            fonts: FontBook(sources: fontSources, viewportWidth: viewport.width),
            scale: scale,
            scrollOffsets: scrollOffsets
        )
        engine.scrollbarStyle = scrollbarStyle
        engine.imageProvider = imageProvider
        engine.canvasProvider = canvasProvider
        root = engine.build(document)
    }

    /// The initial load runs before line breaking. Consult the same cluster
    /// matcher used for shaping on transformed text, including pseudo boxes.
    package func requestedFonts() -> Set<String> {
        visit { box in
            guard box.fontCascade.hasPendingFaces else { return }
            let text: String
            if box.node.tag == "#text", !box.isCollapsibleWhitespace {
                text = engine.textTransform(box.node.data, style: box["text-transform"])
            } else if box.usesTextControl {
                text = box.textControlContent.text
            } else {
                return
            }
            box.fontCascade.requestFonts(in: text)
        }
        return engine.fonts.demand.sources
    }

    /// A download can narrow the advertised range or fail to decode. Refresh
    /// affected cascades before looking for the next candidate.
    package func updateFonts(_ sources: [FontSource]) {
        engine.fonts = FontBook(sources: sources, viewportWidth: engine.viewport.width)
        var selects: [Box] = []
        visit { box in
            if box.fontCascade.hasPendingFaces { box.refreshFonts(using: engine.fonts) }
            if box.select != nil { selects.append(box) }
        }
        engine.textMeasurements.removeAll(keepingCapacity: true)
        for box in selects { box.select = SelectControl(box, engine: engine) }
    }

    package func updateImages(_ images: [String: DecodedImage], provider: @escaping (Node) -> DecodedImage?) {
        engine.images = images
        engine.imageProvider = provider
        guard !images.isEmpty else { return }
        var suppressesFallback = false
        visit { box in
            if let image = provider(box.node) ?? box.node.imageSource.flatMap({ images[$0] }) {
                box.image = image
                if !box.styleChildren.isEmpty { suppressesFallback = true }
            }
        }
        // A successful replacement can suppress an object's entire fallback
        // subtree, including any text that would otherwise demand a font.
        if suppressesFallback { root = engine.build(root.node) }
    }

    private func visit(_ body: (Box) -> Void) {
        var stack = [root]
        while let box = stack.popLast() {
            body(box)
            stack.append(contentsOf: box.styleChildren)
        }
    }
}
