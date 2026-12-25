import Foundation

/// Preserve individual clips until the observer chooses its root and scroll margin.
/// Only observed paints collect these bounds. Retained paints share the same tree.
package struct ObservationClips {
    private struct Entry {
        let parent: ObjectIdentifier?
        let position: Box.Positioning
        let establishesFixed: Bool
        let escapesTableClip: Bool
    }

    private struct Clip {
        let bounds: CGRect
        let padding: CGRect
        let scrollable: Bool
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var paths: [ObjectIdentifier: CGRect] = [:]
    private var overflow: [ObjectIdentifier: Clip] = [:]
    var offsetY: CGFloat = 0
    package var isEmpty: Bool { entries.isEmpty }

    mutating func record(_ box: Box, parent: ObjectIdentifier?, path: CGRect?) {
        let id = ObjectIdentifier(box.node)
        entries[id] = Entry(
            parent: parent,
            position: box.positioning,
            establishesFixed: box.establishesFixedContainingBlock,
            escapesTableClip: box.escapesTableClip
        )
        if let path { paths[id] = path }
    }

    mutating func recordOverflow(_ box: Box, bounds: CGRect, frame: CGRect) {
        overflow[ObjectIdentifier(box.node)] = Clip(
            bounds: bounds,
            padding: frame.inset(by: box.border),
            scrollable: box.isScrollContainer
        )
    }

    package func root(_ id: ObjectIdentifier, frame: CGRect) -> (bounds: CGRect, scrollable: Bool) {
        guard let clip = overflow[id] else { return (frame, false) }
        return (clip.padding.offsetBy(dx: 0, dy: offsetY), clip.scrollable)
    }

    /// A missing result means the chosen root is outside the containing block chain.
    /// A null rectangle represents disjoint clips, and infinite means no clipping.
    package func clip(
        for target: ObjectIdentifier,
        within root: ObjectIdentifier?,
        expanding scrollPort: (CGRect) -> CGRect
    ) -> CGRect? {
        guard var entry = entries[target] else { return nil }
        var bounds = CGRect.infinite
        var position = entry.position
        while let id = entry.parent, let parent = entries[id] {
            let escapes = entry.escapesTableClip
            entry = parent
            // Positioned descendants can bypass intervening overflow, but a
            // clip-path still applies to the entire painted subtree.
            let bypass =
                !parent.establishesFixed
                && (position == .fixed || position == .absolute && parent.position == .static)
            if id == root { return bypass ? nil : bounds }
            if let path = paths[id] {
                bounds = bounds.intersection(path.offsetBy(dx: 0, dy: offsetY))
            }
            if bypass { continue }
            if !escapes, let clip = overflow[id] {
                let rect = clip.bounds.offsetBy(dx: 0, dy: offsetY)
                bounds = bounds.intersection(clip.scrollable ? scrollPort(rect) : rect)
            }
            position = parent.position
        }
        return root == nil ? bounds : nil
    }

    package subscript(_ target: ObjectIdentifier) -> CGRect? {
        guard let bounds = clip(for: target, within: nil, expanding: { $0 }), !bounds.isInfinite else {
            return nil
        }
        return bounds
    }
}
