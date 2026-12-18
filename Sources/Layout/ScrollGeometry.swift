import CoreText
import Foundation
import Graphics

/// Layout-space metadata shared by successive viewport paints. Store a single
/// reference position, so reversing a fractional scroll never accumulates drift.
struct ScrollGeometry {
    let scroll: Double
    let revision: UInt64
    let observed: Bool
    let frames: [ObjectIdentifier: CGRect]
    let clips: [ObjectIdentifier: CGRect]
    let overridesNativeFocus: Set<ObjectIdentifier>
    let interactions: InteractionGeometry
    let bands: [ObjectIdentifier: Band]

    /// The union of possible ink and pointer targets, including overflowing
    /// descendants. A missing band means we must visit the subtree every time.
    struct Band {
        private var top: CGFloat
        private var bottom: CGFloat

        private mutating func include(_ rect: CGRect, offset: CGFloat) {
            top = min(top, rect.minY + offset)
            bottom = max(bottom, rect.maxY + offset)
        }

        init?(box: Box, rect: CGRect, origin: CGPoint) {
            // These boxes publish additional per-frame state, have ink outside
            // their ordinary bounds, or can defer work to a later paint phase.
            guard box.node.tag != "iframe", box.select == nil, box.textGeometry == nil,
                box.ellipsized == nil, box.style["outline-style"]?.lowercased() != "solid",
                box.style["box-shadow"] == nil || box.style["box-shadow"] == "none"
            else { return nil }
            top = rect.minY
            bottom = rect.maxY
            for (fragment, _) in box.interactionFragments { include(fragment, offset: origin.y) }
            for source in box.textSources { include(source.bounds, offset: origin.y) }
            for command in box.lines {
                switch command {
                case .text(_, let font, _, let point, _):
                    let y = point.y + origin.y
                    let outset = CTFontGetSize(font) * 2
                    top = min(top, y - outset)
                    bottom = max(bottom, y + outset)
                case .fill(let rect, _, _):
                    include(rect, offset: origin.y)
                default: return nil
                }
            }
        }

        /// A stacking context may paint a positioned descendant long after
        /// its parent returns. Fold the bounds only once all phases are done.
        static func includeDescendants(of parents: [Box], in bands: inout [ObjectIdentifier: Band]) {
            nextParent: for parent in parents.reversed() {
                let id = ObjectIdentifier(parent)
                guard var band = bands[id] else { continue }
                for child in parent.children {
                    guard let other = bands[ObjectIdentifier(child)] else {
                        bands[id] = nil
                        continue nextParent
                    }
                    band.top = min(band.top, other.top)
                    band.bottom = max(band.bottom, other.bottom)
                }
                bands[id] = band
            }
        }

        func misses(_ visible: CGRect) -> Bool {
            bottom < visible.minY || top > visible.maxY
        }
    }
}
