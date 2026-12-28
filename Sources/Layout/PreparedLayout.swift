import CSS
import DOM
import Foundation
import Graphics

/// The cascade and box tree are available before geometric layout needs font
/// metrics or pixels. Reuse that tree for the first frame if it is still current.
package final class PreparedLayout {
    let engine: Engine
    private(set) var root: Box
    // Initial asset preparation can ask for matching faces again while images
    // settle. The cascade and text are unchanged until a font refresh or a
    // rebuilt replaced subtree, so retain the first traversal's demand.
    private var cachedRequestedFonts: Set<String>?

    package init(
        _ document: Node,
        sheet: StyleSheet,
        viewport: CGSize,
        images: [String: DecodedImage] = [:],
        fontSources: [FontSource],
        scale: Double,
        scrollbarStyle: ScrollbarStyle,
        scrollOffsets: ElementScrollOffsets,
        visitedLink: ((String) -> Bool)? = nil,
        imageProvider: LayoutEngine.ImageProvider? = nil,
        canvasProvider: LayoutEngine.CanvasProvider? = nil,
        videoControlsProvider: LayoutEngine.VideoControlsProvider? = nil
    ) {
        let resizedSheet = sheet.resized(to: viewport)
        engine = Engine(
            viewport: viewport,
            sheet: resizedSheet,
            images: images,
            fonts: FontBook(
                sources: fontSources,
                viewport: viewport,
                featureValues: resizedSheet.fontFeatureValues
            ),
            scale: scale,
            scrollOffsets: scrollOffsets
        )
        engine.scrollbarStyle = scrollbarStyle
        scrollOffsets.scrollbarStyle = scrollbarStyle
        engine.visitedLink = visitedLink
        engine.imageProvider = imageProvider
        engine.canvasProvider = canvasProvider
        engine.videoControlsProvider = videoControlsProvider
        root = engine.build(document)
    }

    /// The initial load runs before line breaking. Consult the same cluster
    /// matcher used for shaping on transformed text, including pseudo boxes.
    package func requestedFonts() -> Set<String> {
        if let cachedRequestedFonts { return cachedRequestedFonts }
        let hasPendingFaces = engine.fonts.hasPendingFaces
        var stack = [root]
        while let box = stack.popLast() {
            if !box.skipsContents {
                stack.append(contentsOf: box.styleChildren)
            }
            if hasPendingFaces, box.node.tag == "svg", box.node.namespace == .svg {
                SVGBounds(box, in: nil, engine: engine).requestFonts()
                continue
            }
            let text: String
            if box.usesTextControl {
                let content = box.textControlContent
                if content.placeholder {
                    let placeholder = TextControlPlaceholderStyle(
                        box: box,
                        sheet: engine.sheet,
                        viewport: engine.viewport,
                        fonts: engine.fonts,
                        scale: engine.scale
                    )
                    if placeholder.fontCascade.hasPendingFaces {
                        placeholder.fontCascade.requestFonts(
                            in: placeholder.textTransform.apply(to: content.text)
                        )
                    }
                    continue
                }
                guard box.fontCascade.hasPendingFaces else { continue }
                text = content.text
            } else {
                guard box.fontCascade.hasPendingFaces else { continue }
                if box.node.tag == "#text", !box.isCollapsibleWhitespace {
                    text = box.textTransform.apply(to: box.node.data)
                } else {
                    continue
                }
            }
            box.fontCascade.requestFonts(in: text)
        }
        let paths = engine.fonts.demand.sources
        cachedRequestedFonts = paths
        return paths
    }

    /// A download can narrow the advertised range or fail to decode. Refresh
    /// affected cascades before looking for the next candidate.
    package func updateFonts(_ sources: [FontSource]) {
        cachedRequestedFonts = nil
        engine.fonts = FontBook(
            sources: sources,
            viewport: engine.viewport,
            featureValues: engine.sheet.fontFeatureValues
        )
        var selects: [Box] = []
        root.visitStyleTree { box in
            if box.fontCascade.hasPendingFaces { box.refreshFonts(using: engine.fonts) }
            if box.select != nil { selects.append(box) }
        }
        engine.clearTextMeasurements()
        for box in selects { box.select = SelectControl(box, engine: engine) }
    }

    package func updateImages(
        _ images: [String: DecodedImage],
        provider: @escaping LayoutEngine.ImageProvider
    ) {
        if engine.updateImages(in: root, images: images, provider: provider) == .rebuild {
            root = engine.build(root.node)
            cachedRequestedFonts = nil
        }
    }
}

extension Engine {
    enum ImageUpdate { case paint, reflow, rebuild }

    func updateImages(
        in root: Box,
        images: [String: DecodedImage],
        provider: @escaping LayoutEngine.ImageProvider
    ) -> ImageUpdate {
        self.images = images
        imageProvider = provider
        discardOtherContainerContents()
        var update = ImageUpdate.paint
        root.visitStyleTree { box in
            if box.dependsOnSVGImages { box.image = nil }
            if box.isListItem, box["list-style-image"].contains("("), !markerMatches(box) {
                update = .rebuild
            }
            let resolved =
                box.node.tag == "img" || box.node.tag == "video"
                ? provider(box.node, viewport).image : nil
            guard let image = resolved ?? box.node.imageSource.flatMap({ images[$0] }) else {
                return
            }
            let previous = box.image?.naturalSize
            box.image = image
            guard previous != image.naturalSize else { return }
            if !box.styleChildren.isEmpty {
                // Replacement suppresses fallback content, including generated boxes.
                update = .rebuild
            } else if update == .paint && !box.hasFixedImageGeometry {
                update = .reflow
            }
        }
        return update
    }
}

extension Box {
    fileprivate var hasFixedImageGeometry: Bool {
        (node.tag == "img" || node.tag == "video") && (display == "block" || display == "inline-block")
            && !measuredIntrinsicWidth && !overflow.scrollable && frame.height > 0
            && dimension("width", 0, percentagesAreAuto: true) != nil
            && dimension("height", 0, percentagesAreAuto: true) != nil
    }

    func visitStyleTree(_ body: (Box) -> Void) {
        var stack = [self]
        while let box = stack.popLast() {
            body(box)
            stack.append(contentsOf: box.styleChildren)
        }
    }
}
