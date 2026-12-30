import CoreText
import DOM
import Foundation
import Graphics

/// Layout-space metadata shared by successive viewport paints. Store a single
/// reference position, so reversing a fractional scroll never accumulates drift.
struct ScrollGeometry {
    let scroll: CGPoint
    let revision: UInt64
    let observed: Bool
    let frames: [ObjectIdentifier: CGRect]
    let clips: ObservationClips
    let overridesNativeFocus: Set<ObjectIdentifier>
    let interactions: InteractionGeometry
    let bands: [ObjectIdentifier: Band]
    let childTables: [ObjectIdentifier: ChildBandTable]
    let cachedInteractions: CachedInteractions

    /// Pre-resolved links and focus targets at the reference scroll position.
    /// Scroll reuse shifts these in flat loops and refreshes only live text inputs.
    struct CachedInteractions {
        let links: [LinkRegion]
        let programmaticFocusTargets: [FocusTarget]
        /// Indices into `programmaticFocusTargets` sorted in HTML §6.6.3 sequential focus order.
        let focusOrder: [Int]
        /// Indices into `programmaticFocusTargets` for text controls whose selection/value/lines
        /// can change between scroll frames without invalidating layout.
        let textInputs: [(index: Int, node: Node)]
    }

    /// Flat vertical index over a parent's paint-ordered children so scroll reuse
    /// visits only children whose subtree band intersects the viewport in O(log N + K).
    struct ChildBandTable {
        struct Entry {
            let childIndex: Int
            let top: CGFloat
            let bottom: CGFloat
            var prefixMaxBottom: CGFloat
        }

        let ordered: [Box]
        private let entries: [Entry]
        private let alwaysVisit: [Int]
        private let isInOrder: Bool

        init(ordered: [Box], bands: [ObjectIdentifier: Band]) {
            self.ordered = ordered
            var entries: [Entry] = []
            entries.reserveCapacity(ordered.count)
            var alwaysVisit: [Int] = []
            var monotonicTop = true
            var previousTop = -CGFloat.infinity
            for (index, child) in ordered.enumerated() {
                if let band = bands[ObjectIdentifier(child)], band.isFinite {
                    if band.top < previousTop { monotonicTop = false }
                    previousTop = band.top
                    entries.append(
                        Entry(
                            childIndex: index,
                            top: band.top,
                            bottom: band.bottom,
                            prefixMaxBottom: band.bottom
                        )
                    )
                } else {
                    alwaysVisit.append(index)
                }
            }
            if !monotonicTop {
                entries.sort {
                    if $0.top != $1.top { return $0.top < $1.top }
                    return $0.childIndex < $1.childIndex
                }
            }
            var runningMax = -CGFloat.infinity
            for i in entries.indices {
                runningMax = max(runningMax, entries[i].bottom)
                entries[i].prefixMaxBottom = runningMax
            }
            self.entries = entries
            self.alwaysVisit = alwaysVisit
            self.isInOrder = monotonicTop
        }

        func forEachVisible(in visible: CGRect, _ body: (Box) -> Void) {
            // Upper bound: first entry with top > visible.maxY.
            var hiLow = 0
            var hiHigh = entries.count
            while hiLow < hiHigh {
                let mid = hiLow + (hiHigh - hiLow) / 2
                if entries[mid].top <= visible.maxY {
                    hiLow = mid + 1
                } else {
                    hiHigh = mid
                }
            }
            let hi = hiLow

            // Lower bound: first entry in 0..<hi with prefixMaxBottom >= visible.minY.
            var loLow = 0
            var loHigh = hi
            while loLow < loHigh {
                let mid = loLow + (loHigh - loLow) / 2
                if entries[mid].prefixMaxBottom < visible.minY {
                    loLow = mid + 1
                } else {
                    loHigh = mid
                }
            }
            let lo = loLow

            if isInOrder {
                if alwaysVisit.isEmpty {
                    for i in lo..<hi where entries[i].bottom >= visible.minY {
                        body(ordered[entries[i].childIndex])
                    }
                    return
                }
                var a = lo
                var b = 0
                while a < hi || b < alwaysVisit.count {
                    while a < hi && entries[a].bottom < visible.minY { a += 1 }
                    if a < hi && b < alwaysVisit.count {
                        let aIdx = entries[a].childIndex
                        let bIdx = alwaysVisit[b]
                        if aIdx < bIdx {
                            body(ordered[aIdx])
                            a += 1
                        } else {
                            body(ordered[bIdx])
                            b += 1
                        }
                    } else if a < hi {
                        body(ordered[entries[a].childIndex])
                        a += 1
                    } else if b < alwaysVisit.count {
                        body(ordered[alwaysVisit[b]])
                        b += 1
                    }
                }
                return
            }

            var matched: [Int] = []
            matched.reserveCapacity((hi - lo) + alwaysVisit.count)
            for i in lo..<hi where entries[i].bottom >= visible.minY {
                matched.append(entries[i].childIndex)
            }
            matched.append(contentsOf: alwaysVisit)
            matched.sort()
            for childIndex in matched {
                body(ordered[childIndex])
            }
        }
    }

    /// The union of possible ink and pointer targets, including overflowing
    /// descendants. A missing band means we must visit the subtree every time.
    struct Band {
        private(set) var top: CGFloat
        private(set) var bottom: CGFloat

        var isFinite: Bool { top.isFinite && bottom.isFinite }

        private mutating func include(_ rect: CGRect, offset: CGFloat) {
            top = min(top, rect.minY + offset)
            bottom = max(bottom, rect.maxY + offset)
        }

        init?(box: Box, rect: CGRect, origin: CGPoint) {
            // These boxes publish additional per-frame state, have ink outside
            // their ordinary bounds, or can defer work to a later paint phase.
            let outlineStyle = box.style["outline-style"]?.lowercased() ?? "none"
            guard !box.embedsDocument, box.select == nil, box.textGeometry == nil,
                box.ellipsized == nil, outlineStyle == "none" || outlineStyle == "hidden",
                box.style["box-shadow"] == nil || box.style["box-shadow"] == "none"
            else { return nil }
            top = rect.minY
            bottom = rect.maxY
            for (fragment, _) in box.interactionFragments { include(fragment, offset: origin.y) }
            for source in box.textSources { include(source.bounds, offset: origin.y) }
            guard include(box.lines, offset: origin.y) else { return nil }
        }

        /// Adds the part of the lines that an inline stacking context paints. Returns false if its
        /// extent is unknown.
        mutating func include(_ layer: InlineLayer) -> Bool {
            for (fragment, _) in layer.fragments { include(fragment, offset: 0) }
            for source in layer.text { include(source.bounds, offset: 0) }
            return include(layer.commands, offset: 0)
        }

        private mutating func include(_ commands: [DrawCommand], offset: CGFloat) -> Bool {
            for command in commands {
                switch command {
                case .text(_, let font, _, let point, _):
                    let y = point.y + offset
                    let outset = CTFontGetSize(font) * 2
                    top = min(top, y - outset)
                    bottom = max(bottom, y + outset)
                case .strokedText(_, let font, _, let point, _, let stroke):
                    let y = point.y + offset
                    let outset = CTFontGetSize(font) * 2 + stroke.width * 0.5
                    top = min(top, y - outset)
                    bottom = max(bottom, y + outset)
                case .fill(let rect, _, _), .tile(_, let rect, _, _):
                    include(rect, offset: offset)
                case .group(_, let effects, let children)
                where effects.inlineLayer != nil && effects.isTrivial:
                    guard include(children, offset: offset) else { return false }
                default: return false
                }
            }
            return true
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
