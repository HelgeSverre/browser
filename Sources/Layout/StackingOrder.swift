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
    /// The elements of inline stacking contexts. Each paints its own part of the lines of its block.
    private(set) var inlineContexts: Set<ObjectIdentifier> = []
    /// Contexts below the root with blended descendants. They need a surface of their own, because an
    /// element blends only with the content of its stacking context.
    private(set) var isolated: Set<ObjectIdentifier> = []

    init(root: Box) {
        // The root element is a stacking context, and its background covers the canvas.
        let first = root.children.count == 1 ? root.children[0] : root
        var remaining = [first]
        while let context = remaining.popLast() {
            var pending = [(box: Box, allowStatic: Bool)]()
            var entries = [(id: ObjectIdentifier, level: Int)]()
            var blends = false
            func descend(_ box: Box) {
                guard !box.children.isEmpty else { return }
                let allowStatic = box.allowsStaticIndex
                for child in box.children.reversed() { pending.append((child, allowStatic)) }
            }
            descend(context)
            while let (box, allowStatic) = pending.popLast() {
                if box.children.isEmpty, box.node.tag == "#text", !box.isGenerated { continue }
                // Top-layer boxes paint after the root stacking context in activation
                // order, each establishing its own independent stacking context.
                if box.isTopLayer {
                    if !box.children.isEmpty { remaining.append(box) }
                    continue
                }
                let stacking = box.stacking(allowStatic: allowStatic)
                if stacking?.isolates == true {
                    if !box.children.isEmpty { remaining.append(box) }
                    if box.isInlineContainer { inlineContexts.insert(ObjectIdentifier(box.node)) }
                } else {
                    descend(box)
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
            contexts[ObjectIdentifier(context)] = Context(
                behind: entries[..<split].map(\.id),
                front: entries[split...].map(\.id)
            )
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

    var mayStack: Bool { hasStackingProperty }
}

extension Box {
    var blendMode: BlendMode {
        switch style.mixBlendModeValue {
        case .normal, .plusDarker: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .hardLight: .hardLight
        case .softLight: .softLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        case .plusLighter: .plusLighter
        }
    }

    /// Whether an inline box paints its text and backgrounds at a level of its own.
    var isInlineStackingContext: Bool {
        isInlineContainer && stacking(allowStatic: false)?.isolates == true
    }

    /// Whether a part of a table paints apart from the table's own backgrounds and borders.
    var leavesTableLayer: Bool { stacking(allowStatic: false) != nil }

    fileprivate var allowsStaticIndex: Bool { isFlex || isGrid }

    /// CSS 2 §9.9 with the properties that other modules add. A box that is not positioned but
    /// creates a stacking context paints as if it had a z-index of zero. Returns nil for a box
    /// that paints in normal flow.
    fileprivate func stacking(allowStatic: Bool) -> (level: Int, isolates: Bool)? {
        if positioning != .static || allowStatic, let level = style.zIndexIntValue { return (level, true) }
        let isolates = positioning == .fixed || positioning == .sticky || hasStackingEffect
        return isolates || positioning != .static ? (0, isolates) : nil
    }

    private var hasStackingEffect: Bool {
        if opacityEffect != nil || establishesFixedContainingBlock { return true }
        if style.opacityValue < 1 {
            return true
        }
        if hasClipPath || hasImageMask { return true }
        if let path = style["offset-path"], path.lowercased() != "none" { return true }
        if let name = style["view-transition-name"], !["none", "auto"].contains(name.lowercased()) {
            return true
        }
        if style.isolationKind == .isolate { return true }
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
