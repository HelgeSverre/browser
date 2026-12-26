import CSS
import DOM
import Foundation

/// CSS Containment 2 §4.1 `content-visibility` keyword.
enum ContentVisibility: Equatable {
    case visible
    case hidden
    case auto

    init(_ raw: String?) {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased {
        case "hidden": self = .hidden
        case "auto": self = .auto
        default: self = .visible
        }
    }

    static func applies(display: Display, isGenerated: Bool) -> Bool {
        !isGenerated && !display.isNone && !display.isContents && !display.isTable && !display.isTablePart
    }
}

/// One axis specification parsed from `contain-intrinsic-*`:
/// `none | <length> | auto <length> | auto none`.
struct ContainIntrinsicSpec: Equatable {
    let usesLastRemembered: Bool
    let fallback: Double?
}

/// CSS Containment 2 §3.1 and CSS Containment 3 §2.1. The axes in which a box ignores its contents
/// when it takes its size from them.
enum SizeContainment {
    case none, inline, both

    init(style: ComputedStyle, display: String, isGenerated: Bool) {
        let displayKind = Display(display)
        // Tables, their parts and boxes without a principal box have no size containment.
        guard !displayKind.isNone, !displayKind.isContents, !displayKind.isTable, !displayKind.isTablePart
        else {
            self = .none
            return
        }
        // CSS Containment 2 §4.1: `content-visibility: hidden` skips contents and applies size containment.
        if !isGenerated && ContentVisibility(style["content-visibility"]) == .hidden {
            self = .both
            return
        }
        let contained = style["contain"].map { splitWhitespace($0.asciiLowercased) } ?? []
        // Query containers are elements. Generated boxes ignore the property here.
        let container = isGenerated ? .normal : style.containerTypeKind
        if container.isSizeContainer || contained.contains("size") || contained.contains("strict") {
            self = .both
        } else if container == .inlineSize || contained.contains("inline-size") {
            self = .inline
        } else {
            self = .none
        }
    }
}

extension Box {
    /// Whether `content-visibility` applies to this box (CSS Containment 2 §4.1).
    var appliesContentVisibility: Bool {
        ContentVisibility.applies(display: displayKind, isGenerated: isGenerated)
    }

    /// Active size containment, including implicit `.both` containment while a
    /// `content-visibility: auto` box is offscreen and irrelevant.
    var containment: SizeContainment {
        (appliesContentVisibility && isAutoSkipped) ? .both : baseContainment
    }

    /// CSS Containment 2 §4.1. Whether this box skips layout, painting, and hit-testing of its contents.
    var skipsContents: Bool {
        appliesContentVisibility && (contentVisibility == .hidden || isAutoSkipped)
    }

    /// Whether any `contain-intrinsic-*` property on this box requests the last remembered size (`auto`).
    var usesLastRememberedSize: Bool {
        for property in [
            "contain-intrinsic-width", "contain-intrinsic-inline-size",
            "contain-intrinsic-height", "contain-intrinsic-block-size",
            "contain-intrinsic-size",
        ]
        where !self[property].isEmpty {
            if Self.parseContainIntrinsicSpecs(self[property], box: self).contains(
                where: \.usesLastRemembered
            ) {
                return true
            }
        }
        return false
    }

    /// Parses `[ none | <length> | auto <length> | auto none ]{1,2}`.
    fileprivate static func parseContainIntrinsicSpecs(_ raw: String, box: Box) -> [ContainIntrinsicSpec] {
        let tokens = splitWhitespace(raw)
        var specs: [ContainIntrinsicSpec] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index].asciiLowercased
            if token == "auto", index + 1 < tokens.count {
                let next = tokens[index + 1]
                let fallback = next.asciiLowercased == "none" ? nil : box.length(next, 0).map { max(0, $0) }
                specs.append(ContainIntrinsicSpec(usesLastRemembered: true, fallback: fallback))
                index += 2
            } else if token == "none" {
                specs.append(ContainIntrinsicSpec(usesLastRemembered: false, fallback: nil))
                index += 1
            } else {
                let fallback = box.length(tokens[index], 0).map { max(0, $0) }
                specs.append(ContainIntrinsicSpec(usesLastRemembered: false, fallback: fallback))
                index += 1
            }
        }
        return specs
    }

    /// CSS Sizing 4 §6.1–§6.2. The size that the style gives in place of the contents, using
    /// the element's last remembered content-box size when `auto` is specified and available.
    fileprivate func containedSize(
        _ axis: String,
        logical: String,
        remembered: CGSize?
    ) -> Double? {
        for property in [
            "contain-intrinsic-\(axis)", "contain-intrinsic-\(logical)", "contain-intrinsic-size",
        ]
        where !self[property].isEmpty {
            let specs = Self.parseContainIntrinsicSpecs(self[property], box: self)
            guard !specs.isEmpty else { continue }
            let isSecond = property.hasSuffix("-size") && axis == "height" && specs.count > 1
            let spec = specs[isSecond ? 1 : 0]
            if spec.usesLastRemembered, let remembered {
                let value = axis == "width" ? remembered.width : remembered.height
                return value.isFinite ? max(0, value) : spec.fallback
            }
            return spec.fallback
        }
        return nil
    }
}

extension Engine {
    /// The content width of a box that ignores its contents.
    func emptyWidth(of box: Box) -> Double {
        let remembered = lastRememberedSizes[ObjectIdentifier(box.node)]
        return box.containedSize("width", logical: "inline-size", remembered: remembered)
            ?? (box.isGrid ? emptyGridSize(of: box, axis: .column) : 0)
    }

    /// The content height of a box that ignores its contents.
    func emptyHeight(of box: Box) -> Double {
        let remembered = lastRememberedSizes[ObjectIdentifier(box.node)]
        return box.containedSize("height", logical: "block-size", remembered: remembered)
            ?? (box.isGrid ? emptyGridSize(of: box, axis: .row) : 0)
    }

    /// Initial skipped state for a newly built `content-visibility: auto` box.
    /// Unseen boxes start skipped so offscreen boxes never speculatively record
    /// a last-remembered size before becoming relevant.
    func initialAutoSkipped(for node: Node) -> Bool {
        autoSkippedNodes[ObjectIdentifier(node)] ?? true
    }

    /// Persists content-box sizes for non-skipped, non-size-contained boxes that use
    /// `contain-intrinsic-*: auto <length>` (CSS Sizing 4 §6.2).
    func recordLastRememberedSizes(in root: Box) {
        var stack = [root]
        while let box = stack.popLast() {
            if box.skipsContents { continue }
            let id = ObjectIdentifier(box.node)
            if box.usesLastRememberedSize {
                if box.containment != .both {
                    let contentWidth = max(0, box.frame.width - box.extras.width)
                    let contentHeight = max(0, box.frame.height - box.extras.height)
                    if contentWidth.isFinite && contentHeight.isFinite {
                        lastRememberedSizes[id] = CGSize(width: contentWidth, height: contentHeight)
                    }
                }
            } else if lastRememberedSizes[id] != nil {
                lastRememberedSizes.removeValue(forKey: id)
            }
            if !box.children.isEmpty {
                stack.append(contentsOf: box.children)
            }
        }
    }

    /// Evaluates CSS Containment 2 §4.1 relevance (viewport/scroll-container proximity,
    /// focus, active selection, and top-layer membership) for all `content-visibility: auto`
    /// boxes and relayouts until the relevant/skipped set converges.
    @discardableResult
    func updateContentVisibility(
        for root: Box,
        scroll: Double,
        canvasHeight: Double?,
        selection: SelectionPaint?
    ) -> Bool {
        guard hasAutoContentVisibility else { return false }
        if canvasHeight == nil && scroll.isFinite {
            lastContentVisibilityScroll = scroll
        }
        let viewportRect = CGRect(
            x: 0,
            y: 0,
            width: viewport.width,
            height: canvasHeight ?? viewport.height
        )
        let alwaysRelevant = Self.collectAlwaysRelevantAncestors(in: root, selection: selection)
        var anyChanged = false
        for _ in 0..<4 {
            let changed = applyContentVisibilityRelevance(
                in: root,
                scroll: scroll,
                viewportRect: viewportRect,
                alwaysRelevant: alwaysRelevant
            )
            guard changed else { break }
            anyChanged = true
            relayoutForAnimation(root)
        }
        return anyChanged
    }

    private func applyContentVisibilityRelevance(
        in root: Box,
        scroll: Double,
        viewportRect: CGRect,
        alwaysRelevant: Set<ObjectIdentifier>
    ) -> Bool {
        var changed = false

        func visit(_ box: Box, frame: CGRect, clip: CGRect?) {
            if box.appliesContentVisibility {
                if box.contentVisibility == .hidden { return }
                if box.contentVisibility == .auto {
                    let id = ObjectIdentifier(box.node)
                    let isViewportRelevant = clip.map { Self.rectsOverlap(frame, $0) } ?? false
                    let isRelevant = isViewportRelevant || alwaysRelevant.contains(id)
                    let shouldSkip = !isRelevant
                    if box.isAutoSkipped != shouldSkip {
                        box.isAutoSkipped = shouldSkip
                        changed = true
                    }
                    autoSkippedNodes[id] = shouldSkip
                    if shouldSkip { return }
                }
            }
            guard !box.children.isEmpty else { return }
            let content = box.formattingContent(in: frame)
            let scrolledOrigin =
                box.isScrollContainer
                ? CGPoint(x: content.minX - box.scrollOffset.x, y: content.minY - box.scrollOffset.y)
                : content.origin
            let scrolledClip: CGRect? =
                if box.isScrollContainer {
                    clip.flatMap { Self.rectIntersection($0, frame.inset(by: box.border)) }
                } else {
                    clip
                }
            for child in box.children {
                if child.isTopLayer || child.isViewportFixed {
                    visit(child, frame: child.frame, clip: viewportRect)
                } else if box.isScrollContainer && child.bypasses(box) {
                    let local = child.positionedFrame(at: content.origin, parentSize: frame.size)
                    visit(child, frame: local, clip: clip)
                } else {
                    let local = child.positionedFrame(at: scrolledOrigin, parentSize: frame.size)
                    visit(child, frame: local, clip: scrolledClip)
                }
            }
        }

        let rootFrame = root.frame.offsetBy(dx: 0, dy: -scroll)
        visit(root, frame: rootFrame, clip: viewportRect)
        return changed
    }

    private static func collectAlwaysRelevantAncestors(
        in root: Box,
        selection: SelectionPaint?
    ) -> Set<ObjectIdentifier> {
        var relevant = Set<ObjectIdentifier>()
        func markAncestors(of node: Node) {
            var current: Node? = node
            while let candidate = current {
                if !relevant.insert(ObjectIdentifier(candidate)).inserted { break }
                current = candidate.flatTreeParent
            }
        }
        for element in root.node.topLayerElements {
            markAncestors(of: element)
        }
        let selectedIDs = selection?.selectedNodeIDs ?? []
        var stack = [root.node]
        while let node = stack.popLast() {
            let id = ObjectIdentifier(node)
            if node.userActionState.contains(.focus) || selectedIDs.contains(id) {
                markAncestors(of: node)
            }
            if let shadow = node.shadowRoot {
                stack.append(shadow)
            }
            if !node.children.isEmpty {
                stack.append(contentsOf: node.children)
            }
        }
        return relevant
    }

    /// Inclusive overlap check that also handles zero-width or zero-height boxes
    /// (such as a skipped `content-visibility: auto` box with no intrinsic size).
    private static func rectsOverlap(_ a: CGRect, _ b: CGRect) -> Bool {
        guard a.minX.isFinite, a.minY.isFinite, a.maxX.isFinite, a.maxY.isFinite,
            b.minX.isFinite, b.minY.isFinite, b.maxX.isFinite, b.maxY.isFinite
        else { return false }
        let overlapX =
            a.width > 0 ? (a.maxX > b.minX && a.minX < b.maxX) : (a.minX >= b.minX && a.minX < b.maxX)
        let overlapY =
            a.height > 0 ? (a.maxY > b.minY && a.minY < b.maxY) : (a.minY >= b.minY && a.minY < b.maxY)
        return overlapX && overlapY
    }

    private static func rectIntersection(_ a: CGRect, _ b: CGRect) -> CGRect? {
        guard a.minX.isFinite, a.minY.isFinite, a.maxX.isFinite, a.maxY.isFinite,
            b.minX.isFinite, b.minY.isFinite, b.maxX.isFinite, b.maxY.isFinite
        else { return nil }
        let minX = max(a.minX, b.minX)
        let minY = max(a.minY, b.minY)
        let maxX = min(a.maxX, b.maxX)
        let maxY = min(a.maxY, b.maxY)
        guard maxX >= minX && maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
