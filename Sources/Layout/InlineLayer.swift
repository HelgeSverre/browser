import CSS
import CoreGraphics
import DOM
import Graphics

/// CSS 2 Appendix E.2, step 7.2. The part of the lines of a block that belongs to an inline stacking
/// context. The block lays it out, and the box of the context paints it at its own level.
struct InlineLayer {
    var commands: [DrawCommand] = []
    /// Whether to leave out text beyond the viewport.
    var canCull = true
    var fragments: [(rect: CGRect, node: Node)] = []
    var text: [TextSource] = []
}

extension GroupEffects {
    /// Whether the group paints the same without a surface of its own.
    var isTrivial: Bool {
        opacity == 1 && opacityEffect == nil && filters.isEmpty && blendMode == .normal && !needsRasterization
            && backdrop == nil
    }
}

extension Array where Element == DrawCommand {
    /// Groups the commands of an inline stacking context, whose box applies the effects when it paints.
    mutating func gatherInlineLayer(_ effects: GroupEffects, from start: Int) {
        guard start < count else { return }
        let contents = Array(self[start...])
        removeSubrange(start...)
        append(
            .group(
                bounds: DrawCommand.paintBounds(of: contents) ?? .null,
                effects: effects,
                commands: contents
            )
        )
    }
}

extension Box {
    /// The inline stacking context that paints an element in the lines of this block.
    func inlineLayer(of node: Node) -> ObjectIdentifier? {
        guard !inlineLayers.isEmpty else { return nil }
        var current: Node? = node
        while let candidate = current, candidate !== self.node {
            if inlineLayers.contains(ObjectIdentifier(candidate)) { return ObjectIdentifier(candidate) }
            current = candidate.flatTreeParent
        }
        return nil
    }

    /// The areas that a mask covers in a frame. The fragments of an inline box share one positioning
    /// area, as if they were on one line (CSS Fragmentation 3 §5.4). It is empty for an inline box
    /// that has no line box.
    func maskAreas(in frame: CGRect) -> [(whole: CGRect, fragment: CGRect)] {
        guard isInlineContainer else { return [(frame, frame)] }
        let fragments = (inlineFragments ?? []).filter { !$0.isEmpty }
        let width = fragments.reduce(0) { $0 + $1.width }
        var start = 0.0
        return fragments.map { fragment in
            let fragment = fragment.offsetBy(dx: frame.minX, dy: frame.minY)
            defer { start += fragment.width }
            let whole = CGRect(
                x: fragment.minX - start,
                y: fragment.minY,
                width: width,
                height: fragment.height
            )
            return (whole, fragment)
        }
    }
}
