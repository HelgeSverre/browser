import CoreGraphics
import DOM
import Foundation
import Graphics

/// An element that shows text or an image, as Largest Contentful Paint measures it.
package struct ContentRegion {
    package let node: Node
    /// Visible area in square CSS pixels.
    package let area: Double
    /// The source of an image. Text has none.
    package let imageSource: String?
}

extension LayoutEngine {
    /// The visible text blocks and images of a painted frame in tree order.
    package func contentRegions(in result: LayoutResult, scroll: Double) -> [ContentRegion] {
        let screen = CGRect(origin: .zero, size: engine.viewport)
        var regions: [ContentRegion] = []
        func area(_ rect: CGRect) -> Double { rect.isEmpty ? 0 : rect.width * rect.height }

        /// The clip around each scroll container, for the descendants that it does not contain.
        var outerClips: [ObjectIdentifier: CGRect] = [:]

        func visit(_ box: Box, clip: CGRect) {
            guard !box.isGenerated, let frame = result.frames[ObjectIdentifier(box.node)],
                box.groupEffects?.isAlwaysTransparent != true
            else { return }
            var clip = box.isViewportFixed ? screen : clip
            if let shape = box.clipPath(in: frame) { clip = clip.intersection(shape.bounds) }
            if let image = box.image, let source = box.node.imageSource, !box.isHidden {
                let content = box.contentBox(in: frame)
                let visible = area(content.intersection(clip))
                let natural = image.naturalSize.width * image.naturalSize.height
                // An image that fills the viewport counts as a background, and
                // enlarging an image does not make its content larger.
                if visible > 0, visible < area(screen) {
                    let scale = min(1, natural / area(content))
                    regions.append(ContentRegion(node: box.node, area: visible * scale, imageSource: source))
                }
            }
            let outerClip = clip
            if box.isScrollContainer { outerClips[ObjectIdentifier(box)] = clip }
            if box.clipsContents { clip = clip.intersection(box.overflowClip(in: frame)) }
            let content = box.scrolledContent(in: frame)
            let text = box.textSources.reduce(CGRect.null) { bounds, source in
                guard source.isVisible else { return bounds }
                let hasInk: Bool
                switch source.command {
                case .text(let text, _, let color, _, _):
                    hasInk = color.w > 0 && text.contains(where: { !$0.isWhitespace })
                case .strokedText(let text, _, let color, _, _, let stroke):
                    hasInk =
                        (color.w > 0 || (stroke.width > 0 && stroke.color.w > 0))
                        && text.contains(where: { !$0.isWhitespace })
                default:
                    hasInk = false
                }
                guard hasInk else { return bounds }
                return bounds.union(source.bounds.offsetBy(dx: content.minX, dy: content.minY))
            }
            let visible = area(text.intersection(clip))
            if visible > 0, let element = box.node.elementAncestors.first {
                regions.append(ContentRegion(node: element, area: visible, imageSource: nil))
            }
            for child in box.children {
                let scroller = child.bypassedScrollers.first?.box
                let inner = scroller.flatMap { outerClips[ObjectIdentifier($0)] } ?? clip
                visit(child, clip: child.escapesTableClip ? outerClip : inner)
            }
        }
        visit(root, clip: screen.offsetBy(dx: 0, dy: scroll))
        return regions
    }
}
