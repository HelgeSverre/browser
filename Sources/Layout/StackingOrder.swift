import CSS
import Foundation
import Graphics

/// CSS 2 Appendix E.2, steps 3, 8 and 9. Boxes with a stacking level paint before or after the
/// in-flow content of their nearest stacking context. An auto z-index on a relative or absolute
/// ancestor leaves them in the same context.
struct PositionedOrder {
    struct Context {
        /// Negative levels, which paint right after the background of the context.
        fileprivate(set) var behind: [ObjectIdentifier] = []
        fileprivate(set) var front: [ObjectIdentifier] = []
    }

    private(set) var contexts: [ObjectIdentifier: Context] = [:]
    private(set) var deferred: Set<ObjectIdentifier> = []
    /// Lines paint the text of an inline box, so the block with those lines paints the negative
    /// levels of an inline stacking context first.
    private(set) var behindText: Set<ObjectIdentifier> = []
    private(set) var linesWithContexts: Set<ObjectIdentifier> = []
    /// Contexts below the root with blended descendants. They need a surface of their own, because an
    /// element blends only with the content of its stacking context.
    private(set) var isolated: Set<ObjectIdentifier> = []

    init(root: Box) {
        // The root element is a stacking context, and its background covers the canvas.
        let first = root.children.count == 1 ? root.children[0] : root
        var remaining = [(box: first, lines: first)]
        while let (context, lines) = remaining.popLast() {
            var pending = [(box: Box, allowStatic: Bool, lines: Box)]()
            var entries = [(id: ObjectIdentifier, level: Int)]()
            var blends = false
            func descend(_ box: Box, lines: Box) {
                guard !box.children.isEmpty else { return }
                let lines = box.isInlineContainer ? lines : box
                let allowStatic = box.allowsStaticIndex
                for child in box.children.reversed() { pending.append((child, allowStatic, lines)) }
            }
            descend(context, lines: lines)
            while let (box, allowStatic, lines) = pending.popLast() {
                if box.children.isEmpty, box.node.tag == "#text", !box.isGenerated { continue }
                // Top-layer boxes paint after the root stacking context in activation
                // order, each establishing its own independent stacking context.
                if box.isTopLayer {
                    if !box.children.isEmpty { remaining.append((box, box)) }
                    continue
                }
                let stacking = box.stacking(allowStatic: allowStatic)
                if stacking?.isolates == true {
                    if !box.children.isEmpty { remaining.append((box, lines)) }
                } else {
                    descend(box, lines: lines)
                }
                if let stacking {
                    entries.append((ObjectIdentifier(box), stacking.level))
                    blends = blends || box.blendMode != .normal
                }
            }
            guard !entries.isEmpty else { continue }
            if blends, context !== first { isolated.insert(ObjectIdentifier(context)) }
            deferred.formUnion(entries.lazy.map(\.id))
            entries.sort { $0.level < $1.level }
            let split = entries.firstIndex { $0.level >= 0 } ?? entries.count
            let order = Context(
                behind: entries[..<split].map(\.id),
                front: entries[split...].map(\.id)
            )
            contexts[ObjectIdentifier(context)] = order
            if split > 0, context.isInlineContainer {
                behindText.formUnion(order.behind)
                linesWithContexts.insert(ObjectIdentifier(lines))
            }
        }
    }
}

extension ComputedStyle {
    /// Properties that can give a box a stacking level without positioning it.
    static let stackingProperties: Set<String> = [
        "z-index", "opacity", "filter", "backdrop-filter", "transform", "translate", "rotate", "scale",
        "perspective", "transform-style", "clip-path", "mask-image", "mix-blend-mode", "isolation",
        "contain", "content-visibility", "will-change", "view-transition-name", "offset-path",
    ]

    var mayStack: Bool { Self.stackingProperties.contains { self[$0] != nil } }
}

extension Box {
    var blendMode: BlendMode {
        style["mix-blend-mode"].flatMap { BlendMode(name: $0.lowercased()) } ?? .normal
    }

    fileprivate var allowsStaticIndex: Bool { isFlex || isGrid }

    /// CSS 2 §9.9 with the properties that other modules add. A box that is not positioned but
    /// creates a stacking context paints as if it had a z-index of zero. Returns nil for a box
    /// that paints in normal flow.
    fileprivate func stacking(allowStatic: Bool) -> (level: Int, isolates: Bool)? {
        if positioning != .static || allowStatic, let level = Int(self["z-index"]) { return (level, true) }
        let isolates = positioning == .fixed || self["position"] == "sticky" || hasStackingEffect
        return isolates || positioning != .static ? (0, isolates) : nil
    }

    private var hasStackingEffect: Bool {
        if opacityEffect != nil || establishesFixedContainingBlock { return true }
        if let opacity = style["opacity"], opacity != "1", (normalizedComponent(opacity) ?? 1) < 1 {
            return true
        }
        for name in ["clip-path", "mask-image", "offset-path"] {
            if let value = style[name], value.lowercased() != "none" { return true }
        }
        if let name = style["view-transition-name"], !["none", "auto"].contains(name.lowercased()) {
            return true
        }
        if style["isolation"]?.lowercased() == "isolate" { return true }
        if blendMode != .normal { return true }
        guard let hints = style["will-change"], hints != "auto" else { return false }
        return splitTopLevel(hints.lowercased(), separator: ",").contains { hint in
            switch hint.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "opacity", "position", "clip-path", "-webkit-clip-path", "mask", "-webkit-mask",
                "mask-image", "-webkit-mask-image", "-webkit-mask-box-image", "mix-blend-mode",
                "isolation", "view-transition-name":
                return true
            case "offset", "offset-position": return !isInlineContainer
            case "z-index": return positioning != .static
            default: return false
            }
        }
    }
}

extension Array {
    /// Moves the elements from `middle` on in front of the one at `start`.
    mutating func moveTail(from middle: Int, to start: Int) {
        guard start < middle, middle < count else { return }
        let tail = Array(self[middle...])
        removeSubrange(middle...)
        insert(contentsOf: tail, at: start)
    }
}
