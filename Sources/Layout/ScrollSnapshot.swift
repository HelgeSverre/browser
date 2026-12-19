import CoreGraphics
import DOM
import Foundation
import Graphics

/// A committed draw list in document coordinates. Only immutable drawing
/// values and opaque identities cross the document executor. No page-sized
/// texture is needed, even when the document is taller than the GPU limit.
package struct ScrollSnapshot: Sendable {
    private let commands: [DrawCommand]
    private let anchored: IndexSet
    private let viewport: CGRect
    private let scale: Double
    private let uncachedImages: [CGRect]
    private let rotations: [CGRect]
    package let fixed: Set<ObjectIdentifier>

    init(_ list: DisplayList, recording: Recording, scale: Double) {
        commands = list.commands
        anchored = recording.anchored
        fixed = recording.fixed
        viewport = recording.viewport
        self.scale = scale
        uncachedImages = recording.uncachedImages
        rotations = recording.rotations
    }

    package func needsRasterization(at scroll: Double) -> Bool {
        let visible = viewport.offsetBy(dx: 0, dy: scroll).insetBy(dx: 0, dy: -1 / scale)
        return uncachedImages.contains(where: visible.intersects)
    }

    private func covers(scroll: Double) -> Bool {
        // Snapping each edge before translating only commutes with moving
        // it by whole backing pixels. Fractional positions need fresh paint.
        guard CGFloat(scroll).snapped(to: scale) == scroll, !needsRasterization(at: scroll) else {
            return false
        }
        let visible = viewport.offsetBy(dx: 0, dy: scroll)
        // Viewport paint culls descendants before rotating their surface.
        // At an edge it can therefore choose a different set of descendants.
        return !rotations.contains { visible.intersects($0) && !visible.contains($0) }
    }

    package func displayList(at scroll: Double) -> DisplayList? {
        guard covers(scroll: scroll) else { return nil }
        let shift = CGPoint(x: 0, y: -scroll)
        let visible = viewport.offsetBy(dx: 0, dy: scroll)
        func project(_ command: DrawCommand, in area: CGRect, by offset: CGPoint) -> DrawCommand? {
            guard command.intersectsVertically(area) else { return nil }
            // A horizontally scrolling text layer can span the whole document.
            // Cull its lines before shaping, preserving clips and restores.
            // Rotations, masks and spatial filters need their original source coordinates.
            if case .group(let bounds, let effects, let children) = command,
                !effects.needsRasterization, !effects.hasSpatialFilters
            {
                return .group(
                    bounds: bounds.offsetBy(dx: offset.x, dy: offset.y),
                    effects: effects,
                    commands: children.compactMap { project($0, in: area, by: offset) }
                )
            }
            return offset == .zero ? command : command.offset(offset)
        }
        var list = DisplayList(size: viewport.size)
        for (index, command) in commands.enumerated() {
            let fixed = anchored.contains(index)
            if let item = project(command, in: fixed ? viewport : visible, by: fixed ? .zero : shift) {
                list.commands.append(item)
            }
        }
        return list
    }

    /// The paint traversal knows the exact position of fixed stacking contexts
    /// in paint order. Preserve the ranges in place, including nested clips.
    final class Recording {
        let canvas: CGRect
        let viewport: CGRect
        private let rasterArea: CGRect
        var anchored = IndexSet()
        var fixed = Set<ObjectIdentifier>()
        var supported = true
        var uncachedImages: [CGRect] = []
        var rotations: [CGRect] = []
        var inFixedLayer = false

        init(size: CGSize, viewport: CGSize, scroll: Double) {
            canvas = CGRect(origin: .zero, size: size)
            self.viewport = CGRect(origin: .zero, size: viewport)
            // Prepare the adjacent screens for motion in either direction.
            // Distant vector graphics remain lazy even on very long pages.
            rasterArea = self.viewport.offsetBy(dx: 0, dy: scroll).insetBy(dx: 0, dy: -viewport.height)
        }

        /// Recording should only retain existing resources. Vector rasterization
        /// and expansion of patterned borders must stay viewport-limited.
        func accepts(_ box: Box, rect: CGRect) -> Bool {
            if box.style["background-attachment"]?.lowercased().contains("fixed") == true
                || (box.node.tag == "iframe" && !rect.isEmpty)
            {
                supported = false
            }
            if rect.height > viewport.height, box.border.horizontal > 0 {
                for side in ["border-left-style", "border-right-style"] {
                    if let style = box.style[side]?.lowercased(), style == "dashed" || style == "dotted" {
                        supported = false
                    }
                }
            }
            return supported
        }

        func shouldDeferImage(in rect: CGRect) -> Bool {
            if inFixedLayer { return !rect.intersects(viewport) }
            if rect.intersects(rasterArea) { return false }
            if !rect.isEmpty { uncachedImages.append(rect) }
            return true
        }

        func recordRotation(from source: CGRect, to target: CGRect) {
            let region = source.union(target)
            if inFixedLayer {
                if viewport.intersects(region) && !viewport.contains(region) { supported = false }
            } else {
                rotations.append(region)
            }
        }

        func record(_ box: Box, commands: Range<Int>, isolated: Bool) {
            if box.positioning == .fixed {
                anchored.insert(integersIn: commands)
                fixed.insert(ObjectIdentifier(box.node))
                fixed.formUnion(box.node.flatTreeDescendants.map(ObjectIdentifier.init))
            } else if isolated, let last = anchored.last, last >= commands.lowerBound {
                // The fixed and translated content share one effects surface.
                supported = false
            }
        }
    }
}
