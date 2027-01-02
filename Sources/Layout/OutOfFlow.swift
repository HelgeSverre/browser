import CSS
import Foundation
import Graphics

extension Engine {
    /// A containing block in page coordinates, before scrolling.
    private struct ContainingBlock {
        let area: CGRect
        var isViewport = false
        var direction: TextDirection = .ltr
        /// The scroll containers inside this block that enclose the current box.
        var scrollers: [ScrollerReference] = []

        mutating func enter(_ box: Box) {
            if !isViewport, box.isScrollContainer { scrollers.append(ScrollerReference(box: box)) }
        }

        /// The descendants of a box that some of the containers do not scroll stay with that box.
        func inside(_ box: Box) -> Self {
            guard box.outOfFlow, !box.bypassedScrollers.isEmpty else { return self }
            var block = self
            block.scrollers.removeAll { $0.box.map(box.bypasses) == true }
            return block
        }
    }

    // CSS Position 3 §2.1. Walk after normal flow so all intervening boxes have
    // final origins. Carry the nearest containing blocks in unscrolled coordinates.
    func positionOutOfFlowBoxes(
        in root: Box,
        retaining retained: Set<ObjectIdentifier> = []
    ) {
        let initial = CGRect(origin: .zero, size: viewport)
        let page = ContainingBlock(area: initial)
        let screen = ContainingBlock(area: initial, isViewport: true)
        let anchors = AnchorRegistry.collect(from: root, positionTryRules: sheet.positionTryRules)
        var pending = [(root, root.frame, page, screen)]
        while let (box, frame, outerAbsolute, outerFixed) = pending.popLast() {
            if box.skipsContents { continue }
            let content = box.formattingContent(in: frame)
            var absolute = outerAbsolute
            var fixed = outerFixed
            absolute.enter(box)
            fixed.enter(box)
            let establishesFixed = box.establishesFixedContainingBlock
            if box.positioning != .static || establishesFixed {
                absolute = ContainingBlock(
                    area: box.containingPaddingBox(in: frame),
                    direction: box.directionKind
                )
            }
            if establishesFixed { fixed = absolute }
            for child in box.children {
                let retainsPosition = retained.contains(ObjectIdentifier(child))
                let topLayer = child.isTopLayer
                let block = topLayer ? screen : child.positioning == .fixed ? fixed : absolute
                if child.outOfFlow, !child.isOutsideMarker, !retainsPosition {
                    child.isCapturedFixed = child.positioning == .fixed && !block.isViewport
                    child.bypassedScrollers = block.scrollers
                    let pageArea = block.isViewport ? initial : block.area
                    let containerDirection = block.isViewport ? root.directionKind : block.direction
                    let parentBox = topLayer ? root : box
                    let parentContent = topLayer ? initial : content

                    func place(option: AnchorRegistry.TryOption) -> (rect: CGRect, bounds: CGRect) {
                        let resolution = anchors?.resolve(
                            to: child,
                            in: pageArea,
                            containerDirection: containerDirection,
                            option: option
                        )
                        let anchorLayout = resolution?.override
                        let effectivePageArea = anchorLayout?.area ?? pageArea
                        let localAnchor = resolution?.defaultAnchor.map { anchor in
                            block.isViewport
                                ? anchor
                                : anchor.offsetBy(dx: -content.minX, dy: -content.minY)
                        }
                        // Painting and hit testing still walk the original parent chain,
                        // except top-layer elements which use the initial containing block.
                        position(
                            child,
                            in: block.isViewport
                                ? effectivePageArea
                                : effectivePageArea.offsetBy(dx: -content.minX, dy: -content.minY),
                            parent: parentBox,
                            content: parentContent,
                            overrides: anchorLayout,
                            defaultAnchor: localAnchor
                        )
                        let rect =
                            topLayer || child.isViewportFixed
                            ? child.frame
                            : child.positionedFrame(at: content.origin, containingBlockSize: content.size)
                        return (rect, effectivePageArea)
                    }

                    func fits(_ rect: CGRect, in bounds: CGRect) -> Bool {
                        let epsilon = 0.01
                        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
                            bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite,
                            bounds.maxY.isFinite
                        else { return false }
                        return rect.minX >= bounds.minX - epsilon
                            && rect.minY >= bounds.minY - epsilon
                            && rect.maxX <= bounds.maxX + epsilon
                            && rect.maxY <= bounds.maxY + epsilon
                    }

                    func fitsOption(_ attempt: (rect: CGRect, bounds: CGRect)) -> Bool {
                        fits(attempt.rect, in: pageArea) && fits(attempt.rect, in: attempt.bounds)
                    }

                    var placed = place(option: AnchorRegistry.TryOption())
                    if let anchors, !fitsOption(placed) {
                        let fallbacks = anchors.orderedTryFallbacks(
                            for: child,
                            in: pageArea,
                            containerDirection: containerDirection
                        )
                        var matched = false
                        for option in fallbacks {
                            let candidate = place(option: option)
                            if fitsOption(candidate) {
                                placed = candidate
                                matched = true
                                break
                            }
                        }
                        if !fallbacks.isEmpty, !matched {
                            placed = place(option: AnchorRegistry.TryOption())
                        }
                    }
                    anchors?.updatePositioned(child, borderBox: placed.rect)
                }
                if topLayer, let backdrop = child.backdrop {
                    position(backdrop, in: initial, parent: root, content: initial)
                }
                if retainsPosition { continue }
                guard !child.children.isEmpty else { continue }
                let local =
                    topLayer || child.isViewportFixed
                    ? child.frame
                    : child.positionedFrame(at: content.origin, containingBlockSize: content.size)
                if topLayer {
                    pending.append((child, local, page, screen))
                } else {
                    pending.append((child, local, absolute.inside(child), fixed.inside(child)))
                }
            }
        }
    }

    /// CSS Position 3 §4.4 and §4.5, except for the position and the automatic margins.
    func layoutOutOfFlow(
        _ box: Box,
        in area: CGSize,
        insets: (left: Double?, right: Double?, top: Double?, bottom: Double?),
        stretch: (x: Bool, y: Bool) = (true, true),
        overrides: AnchorLayoutOverride? = nil
    ) {
        func prop(_ property: String) -> String {
            overrides?.string(for: property, in: box.style) ?? box[property]
        }
        func isAutomatic(_ property: String) -> Bool {
            let value = prop(property)
            return value.isEmpty || value == "auto"
        }
        let margin = box.margin
        let available = area.width - (insets.left ?? 0) - (insets.right ?? 0) - margin.horizontal
        // Insets position a replaced element without stretching it.
        if box.isReplaced {
            layout(
                box,
                width: area.width,
                height: area.height,
                forcedWidth: replacedWidth(
                    of: box,
                    in: area,
                    available: max(0, available),
                    overrides: overrides
                ),
                overrides: overrides
            )
            return
        }
        var height: Double?
        if let top = insets.top, let bottom = insets.bottom, isAutomatic("height"), !box.isTable, stretch.y {
            let limits = box.heightLimits(in: area.height, overrides: overrides)
            let stretched = area.height - top - bottom - margin.vertical
            height = max(limits.lowerBound, min(stretched, limits.upperBound))
        }
        let hasBothSides = insets.left != nil && insets.right != nil
        var width =
            intrinsicKeywordWidth(
                of: box,
                width: area.width,
                available: max(0, available),
                overrides: overrides
            )
            ?? box.dimension("width", area.width, overrides: overrides)
        if let ratio = box.preferredRatio {
            let specified = box.dimension("height", area.height, overrides: overrides)
            if width == nil, let basis = specified ?? (hasBothSides ? nil : height) {
                width = ratio.width(forHeight: basis)
                // The automatic minimum keeps the content inside the box.
                if isAutomatic("min-width"), !box.overflow.scrollable {
                    width = max(width!, minimumContentWidth(of: box, width: area.width))
                }
            }
            // The ratio, the limits and the content set an automatic height.
            height = nil
        }
        let used =
            width
            ?? (hasBothSides && !box.isTable && stretch.x
                ? available : shrinkToFit(box, width: area.width, available: available))
        let keywordMax = IntrinsicSizeKeyword(prop("max-width")).flatMap {
            resolveWidthKeyword($0, of: box, width: area.width, available: max(0, available), forLimit: true)
        }
        let keywordMin = IntrinsicSizeKeyword(prop("min-width")).flatMap {
            resolveWidthKeyword($0, of: box, width: area.width, available: max(0, available), forLimit: true)
        }
        var clamped = box.clampWidth(
            used,
            in: area.width,
            defaultMax: keywordMax ?? used,
            overrides: overrides
        )
        if let keywordMin { clamped = max(clamped, keywordMin) }
        layout(
            box,
            width: area.width,
            height: area.height,
            forcedWidth: clamped,
            forcedHeight: height,
            overrides: overrides
        )
    }
}

extension Engine {
    /// CSS 2 §10.3.8 and §10.4. An automatic width is the natural width, however little space there
    /// is, and the limits of the height apply through the ratio. Nil if a specified size sets it.
    private func replacedWidth(
        of box: Box,
        in area: CGSize,
        available: Double,
        overrides: AnchorLayoutOverride? = nil
    ) -> Double? {
        guard
            intrinsicKeywordWidth(of: box, width: area.width, available: available, overrides: overrides)
                == nil,
            box.dimension("width", area.width, overrides: overrides) == nil
        else { return nil }
        let ratio = box.preferredRatio
        let hasHeight = box.dimension("height", area.height, overrides: overrides) != nil
        if ratio != nil, hasHeight { return nil }
        let natural = box.naturalDimensions?.size.width ?? box.embeddedViewportSize?.width ?? 0
        let width = box.fillsAvailableWidth ? available : natural + box.extras.width
        let limits = box.widthLimits(in: area.width, overrides: overrides)
        guard let ratio, !hasHeight else {
            return max(limits.lowerBound, min(width, limits.upperBound))
        }
        let heights = box.heightLimits(in: area.height, overrides: overrides)
        let minimum = max(
            limits.lowerBound,
            min(ratio.width(forHeight: heights.lowerBound), limits.upperBound)
        )
        let maximum = min(
            limits.upperBound,
            max(ratio.width(forHeight: heights.upperBound), limits.lowerBound)
        )
        return max(minimum, min(width, maximum))
    }
}

extension Box {
    /// CSS 2 §10.3.2. A replaced element with a natural ratio but no natural size, such as an SVG
    /// image that only has a `viewBox`.
    var fillsAvailableWidth: Bool {
        guard isReplaced, naturalDimensions?.ratio != nil else { return false }
        if node.tag == "svg" {
            let natural = SVGNaturalSize(node, lengths: lengths)
            return natural.width == nil && natural.height == nil
        }
        guard canvasSize == nil, let image else { return false }
        return !image.hasIntrinsicDimensions && image.hasNaturalRatio
    }
}

/// CSS Position 3 §3.5.1. Where the margin box would start with `position: static`, relative to
/// the content box of the block container.
struct StaticPosition {
    var point = CGPoint.zero
    /// In a right-to-left container the point is the top right corner.
    var startsAtRight = false
}

/// The line boxes of one inline formatting context and the inline-level boxes on each of them.
struct InlineLines {
    private(set) var edges: [(top: Double, bottom: Double)] = []
    private(set) var spans: [ObjectIdentifier: ClosedRange<Int>] = [:]

    mutating func append(top: Double, height: Double, boxes: some Sequence<Box>) {
        let line = edges.count
        edges.append((top, top + height))
        for box in boxes {
            let id = ObjectIdentifier(box)
            spans[id] = (spans[id]?.lowerBound ?? line)...line
        }
    }
}

extension Engine {
    /// Whether an inline box is the containing block of an out-of-flow descendant.
    func containsPositioned(in box: Box) -> Bool {
        guard hasAbsoluteBoxes || hasFixedBoxes,
            box.positioning != .static || box.establishesFixedContainingBlock
        else { return false }
        func search(_ box: Box) -> Bool {
            box.children.contains { $0.outOfFlow && !$0.isOutsideMarker || search($0) }
        }
        return search(box)
    }

    /// Give each out-of-flow box in a run its place between the surrounding content. An inline
    /// containing block without a line box of its own starts at such a place too.
    func placeStaticBoxes(
        in run: [InlineContent],
        of container: Box,
        lines: InlineLines,
        sources: ArraySlice<TextSource>,
        end: Double,
        width: Double,
        floats: FloatContext?,
        earlierFloats: Int
    ) {
        let rtl = container.directionKind.isRTL
        var text: [ObjectIdentifier: (start: Double, end: Double)] = [:]
        for source in sources {
            guard let box = source.styleSource else { continue }
            let id = ObjectIdentifier(box)
            text[id] = (text[id]?.start ?? source.bounds.minX, source.bounds.maxX)
        }

        /// The horizontal extent of a box in the first and last line it reaches.
        func extent(_ box: Box, in context: InlineContext?) -> (start: Double, end: Double)? {
            if box.node.tag != "#text" {
                return (box.frame.minX - box.margin.left, box.frame.maxX + box.margin.right)
            }
            let shift = context?.offset.x ?? 0
            return text[ObjectIdentifier(box)].map { ($0.start - shift, $0.end - shift) }
        }

        // Content that follows directly on the same line, for boxes at the start of a line.
        var following: [Int: (line: Int, x: Double)] = [:]
        var next: (line: Int, x: Double)?
        for index in run.indices.reversed() {
            switch run[index] {
            case .float, .wordBreak: break
            case .outOfFlow: following[index] = next
            case .edge(let edge, let context):
                next?.x -= edge.advance(in: context.box)
                if edge == .start, context.isContainingBlock { following[index] = next }
            case .box(let box, let context):
                if box.node.tag == "br" {
                    next = nil
                } else if let span = lines.spans[ObjectIdentifier(box)] {
                    next = extent(box, in: context).map { (span.lowerBound, $0.start) }
                }
            }
        }

        var line = 0
        /// The floats that come before this place in the source.
        var floatCount = earlierFloats
        /// The end of the preceding content on this line.
        var preceding: Double?
        /// The edges since then, or since the start of the line.
        var advance = 0.0

        func startX(at index: Int) -> Double {
            if let preceding { return preceding + advance }
            if let next = following[index], next.line == line { return next.x }
            let top = line < lines.edges.count ? lines.edges[line].top : end
            let span = floats?.span(at: top, lineHeight: container.lineHeight, before: floatCount)
            let left = span?.left ?? 0
            let free = span?.width ?? width
            switch container.textAlignKind {
            case .center: return left + free / 2 + advance
            case .right, .end: return left + free + advance
            case .left: return left + advance
            default: return (rtl ? left + free : left) + advance
            }
        }

        for (index, item) in run.enumerated() {
            let edges = line < lines.edges.count ? lines.edges[line] : (top: end, bottom: end)
            switch item {
            case .float: floatCount += 1
            case .wordBreak: break
            case .outOfFlow(let box, _):
                let point: CGPoint
                if box.displayKind == .inline || box.displayKind.isInlinePrefixed {
                    point = CGPoint(x: startX(at: index), y: edges.top)
                } else {
                    // A block-level box would end the line that it follows.
                    point = CGPoint(x: rtl ? width : 0, y: preceding == nil ? edges.top : edges.bottom)
                }
                box.staticPosition = StaticPosition(point: point, startsAtRight: rtl)
            case .edge(let edge, let context):
                advance += edge.advance(in: context.box)
                if edge == .start, context.isContainingBlock, context.box.inlineFragments == nil {
                    let origin = CGPoint(x: startX(at: index), y: edges.top)
                    context.box.includeInlineFragment(CGRect(origin: origin, size: .zero))
                }
            case .box(let box, let context):
                if box.node.tag == "br" {
                    line += 1
                    preceding = nil
                    advance = 0
                    continue
                }
                if let span = lines.spans[ObjectIdentifier(box)] {
                    line = span.upperBound
                    if let extent = extent(box, in: context) {
                        preceding = extent.end
                        advance = 0
                    }
                }
                guard box.node.tag == "#text", box.node.data.hasSuffix("\n"), box.preservesLineBreaks
                else { continue }
                // Preserved breaks after the last word make lines without content.
                line += box.node.data.reversed().prefix { $0 == "\n" }.count
                preceding = nil
                advance = 0
            }
        }
    }
}

/// Weak because a scroll container owns the boxes that refer to it.
struct ScrollerReference {
    weak var box: Box?
}

extension ComputedStyle {
    /// CSS Will Change 1 §2 with the properties that make a containing block for fixed boxes, and
    /// CSS Containment 2 §3. A transform or containment does not apply to an inline box.
    var fixedContainingBlockHint: (inline: Bool, block: Bool) {
        var block = hasLayoutContainment || transformStyleKind == .preserve3D
        if let value = self["will-change"], value != "auto" {
            for name in splitTopLevel(value.lowercased(), separator: ",") {
                switch name.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "filter", "-webkit-filter", "backdrop-filter", "-webkit-backdrop-filter":
                    return (true, true)
                case "transform", "translate", "rotate", "scale", "perspective", "transform-style",
                    "-webkit-transform", "-webkit-perspective", "-webkit-transform-style",
                    "offset-path", "contain":
                    block = true
                default: break
                }
            }
        }
        return (false, block)
    }
}

extension Box {
    /// Whether the viewport positions this box, so that the page scrolls beneath it.
    var isViewportFixed: Bool { positioning == .fixed && !isCapturedFixed }

    var establishesFixedContainingBlock: Bool {
        let isInline = isInlineContainer
        let hasEffect = transformEffect != nil
        if let cached = cachedFixedContainingBlock,
            cached.generation == styleGeneration,
            cached.inline == isInline,
            cached.hasTransformEffect == hasEffect
        {
            return cached.value
        }
        let value = computeEstablishesFixedContainingBlock(isInline: isInline, hasTransformEffect: hasEffect)
        cachedFixedContainingBlock = (styleGeneration, isInline, hasEffect, value)
        return value
    }

    private func computeEstablishesFixedContainingBlock(isInline: Bool, hasTransformEffect: Bool) -> Bool {
        if !isInline {
            if hasTransformEffect { return true }
            if style.hasTransformProperties {
                if let value = style["translate"], value != "none" { return true }
                if let value = style["transform"], value != "none" { return true }
                if let value = style["rotate"], value != "none" { return true }
                if let value = style["scale"], value != "none" { return true }
                if let value = style["perspective"], value != "none" { return true }
            }
        }
        if isInline ? fixedContainingBlockHint.inline : fixedContainingBlockHint.block {
            return true
        }
        if style.hasFilterProperty, let value = style["filter"], value != "none" {
            return node.parent?.tag != "#document"
        }
        if style.hasBackdropFilterProperty, let value = style["backdrop-filter"], value != "none" {
            return node.parent?.tag != "#document"
        }
        return false
    }

    /// The content origin for the frames of the children, before scrolling.
    func formattingContent(in frame: CGRect) -> CGRect {
        isInlineContainer && frame.size == .zero ? frame : flowContent(in: frame)
    }

    /// The place in a block container, or the start corner of any other container.
    func staticPosition(in parent: Box, content: CGRect) -> StaticPosition {
        if isTopLayer { return StaticPosition() }
        guard parent.isGrid || parent.isTable, parent.directionKind.isRTL else {
            return staticPosition ?? StaticPosition()
        }
        return StaticPosition(point: CGPoint(x: content.width, y: 0), startsAtRight: true)
    }

    func bypasses(_ scroller: Box) -> Bool {
        bypassedScrollers.contains { $0.box === scroller }
    }

    /// The origin for this box in a parent whose content has scrolled to `origin`.
    func attachmentOrigin(_ origin: CGPoint) -> CGPoint {
        var origin = origin
        for reference in bypassedScrollers {
            guard let scroller = reference.box else { continue }
            let scroll = scroller.contentScroll
            origin.x += scroll.x
            origin.y += scroll.y
        }
        return origin
    }

    /// CSS Position 3 §3.4 with percentages of the containing block. A percentage of an
    /// automatic height leaves the box in place.
    func relativeOffset(width: Double, height: Double?) -> CGPoint {
        func inset(_ property: String) -> Double? {
            if height == nil, self[property].contains("%") { return nil }
            return value(property, height ?? 0)
        }
        return CGPoint(
            x: value("left", width) ?? -(value("right", width) ?? 0),
            y: inset("top") ?? -(inset("bottom") ?? 0)
        )
    }

    func resolveInlineOffset(in width: Double, height: Double?) {
        inlineOffset = positioning == .relative ? relativeOffset(width: width, height: height) : .zero
    }

    func includeInlineFragment(_ fragment: CGRect) {
        inlineFragments = inlineFragments ?? []
        inlineFragments?.append(fragment)
    }

    /// The baseline of the first or last line, which relative offsets do not move.
    func textBaseline(last: Bool = false) -> Double? {
        if let unshiftedBaselines { return last ? unshiftedBaselines.last : unshiftedBaselines.first }
        return lines.textBaseline(last: last)
    }

    /// Move the text painted since these indices by its relative offset.
    func finishText(baseline: Double, offset: CGPoint, lines start: Int, sources sourceStart: Int) {
        guard offset != .zero || unshiftedBaselines != nil else { return }
        let first = unshiftedBaselines?.first ?? lines[..<start].textBaseline() ?? baseline
        unshiftedBaselines = (first, baseline)
        guard offset != .zero else { return }
        for index in start..<lines.count { lines[index] = lines[index].offset(offset) }
        for index in sourceStart..<textSources.count { textSources[index].offset(offset) }
    }

    /// CSS 2 §10.1. The padding box that contains absolutely positioned descendants. For an
    /// inline box it runs from the start of the first fragment to the end of the last one.
    func containingPaddingBox(in frame: CGRect) -> CGRect {
        guard let first = inlineFragments?.first, let last = inlineFragments?.last else {
            return frame.inset(by: border)
        }
        let origin = CGPoint(x: first.minX + border.left, y: first.minY + border.top)
        let size = CGSize(
            width: max(0, last.maxX - border.right - origin.x),
            height: max(0, last.maxY - border.bottom - origin.y)
        )
        return CGRect(origin: origin, size: size).offsetBy(dx: frame.minX, dy: frame.minY)
    }
}

extension ArraySlice where Element == DrawCommand {
    fileprivate func textBaseline() -> Double? { Array(self).textBaseline() }
}

extension Engine {
    func position(
        _ child: Box,
        in area: CGRect,
        parent: Box,
        content: CGRect,
        overrides: AnchorLayoutOverride? = nil,
        defaultAnchor: CGRect? = nil
    ) {
        let fixed = child.isViewportFixed
        let usesGridArea =
            parent.isGrid && !child.isTopLayer && child.positioning != .fixed
            && (parent.positioning != .static || parent.establishesFixedContainingBlock)
        let area =
            usesGridArea
            ? gridAbsoluteContainingBlock(for: child, in: parent, paddingBox: area)
            : area
        let w = area.width
        let h = area.height
        definiteHeight.value = h
        defer { definiteHeight.value = nil }
        prepare(child, width: w, overrides: overrides)
        let margin = child.margin
        var left = child.value("left", w, overrides: overrides)
        var right = child.value("right", w, overrides: overrides)
        var top = child.value("top", h, overrides: overrides)
        var bottom = child.value("bottom", h, overrides: overrides)
        let justifySelf = absposSelfAlignment(
            child,
            in: parent,
            property: "justify-self",
            overrides: overrides
        )
        let alignSelf = absposSelfAlignment(
            child,
            in: parent,
            property: "align-self",
            overrides: overrides
        )
        // CSS Anchor Positioning 1 §3.2: when a default anchor exists, `anchor-center` resolves
        // `auto` insets in its axis to `0px`; otherwise it behaves as `center`.
        let isAnchorCenterX = justifySelf.kind == .anchorCenter
        let isAnchorCenterY = alignSelf.kind == .anchorCenter
        if isAnchorCenterX, defaultAnchor != nil {
            if left == nil { left = 0 }
            if right == nil { right = 0 }
        }
        if isAnchorCenterY, defaultAnchor != nil {
            if top == nil { top = 0 }
            if bottom == nil { bottom = 0 }
        }
        let isStatic = (x: left == nil && right == nil, y: top == nil && bottom == nil)
        if !parent.isFlex {
            if usesGridArea {
                if isStatic.x {
                    if parent.directionKind.isRTL { right = 0 } else { left = 0 }
                }
                if isStatic.y { top = 0 }
            } else {
                let place = child.staticPosition(in: parent, content: content)
                let origin = fixed ? CGPoint(x: content.minX, y: content.minY) : .zero
                if isStatic.x {
                    let x = origin.x + place.point.x - area.minX
                    if place.startsAtRight { right = w - x } else { left = x }
                }
                if isStatic.y { top = origin.y + place.point.y - area.minY }
            }
        }
        let stretchX =
            !justifySelf.isSafe && !justifySelf.isUnsafe
            && (justifySelf.kind == .normal || justifySelf.kind == .stretch)
        let stretchY =
            !alignSelf.isSafe && !alignSelf.isUnsafe
            && (alignSelf.kind == .normal || alignSelf.kind == .stretch)
        layoutOutOfFlow(
            child,
            in: area.size,
            insets: (left, right, top, bottom),
            stretch: (stretchX, stretchY),
            overrides: overrides
        )
        func childProp(_ key: String) -> String {
            overrides?.string(for: key, in: child.style) ?? child[key]
        }
        var resolvedMargin = margin
        var alignOffsetX = 0.0
        if let left, let right {
            let remaining = w - left - right - child.frame.width
            let autoLeft = childProp("margin-left") == "auto"
            let autoRight = childProp("margin-right") == "auto"
            if isAnchorCenterX, defaultAnchor != nil {
                if autoLeft { resolvedMargin.left = 0 }
                if autoRight { resolvedMargin.right = 0 }
                alignOffsetX = absposAnchorCenterOffset(
                    justifySelf,
                    cbStart: area.minX + left,
                    cbEnd: area.maxX - right,
                    used: Double(child.frame.width),
                    marginStart: resolvedMargin.left,
                    marginEnd: resolvedMargin.right,
                    anchorMid: defaultAnchor!.midX,
                    containerRTL: parent.directionKind.isRTL,
                    isInline: true
                )
            } else if autoLeft && autoRight {
                if remaining >= 0 {
                    resolvedMargin.left = (remaining / 2).layoutUnit()
                    resolvedMargin.right = remaining - resolvedMargin.left
                } else if parent.directionKind.isRTL {
                    resolvedMargin.right = 0
                    resolvedMargin.left = remaining
                } else {
                    resolvedMargin.left = 0
                    resolvedMargin.right = remaining
                }
            } else if autoLeft {
                resolvedMargin.left = remaining - resolvedMargin.right
            } else if autoRight {
                resolvedMargin.right = remaining - resolvedMargin.left
            } else if !isStatic.x {
                alignOffsetX = absposAlignOffset(
                    justifySelf,
                    available: w - left - right - resolvedMargin.horizontal,
                    used: Double(child.frame.width),
                    containerRTL: parent.directionKind.isRTL,
                    selfRTL: child.directionKind.isRTL,
                    isInline: true
                )
            }
        }
        var alignOffsetY = 0.0
        if let top, let bottom {
            let remaining = h - top - bottom - child.frame.height
            let autoTop = childProp("margin-top") == "auto"
            let autoBottom = childProp("margin-bottom") == "auto"
            if isAnchorCenterY, defaultAnchor != nil {
                if autoTop { resolvedMargin.top = 0 }
                if autoBottom { resolvedMargin.bottom = 0 }
                alignOffsetY = absposAnchorCenterOffset(
                    alignSelf,
                    cbStart: area.minY + top,
                    cbEnd: area.maxY - bottom,
                    used: Double(child.frame.height),
                    marginStart: resolvedMargin.top,
                    marginEnd: resolvedMargin.bottom,
                    anchorMid: defaultAnchor!.midY,
                    containerRTL: false,
                    isInline: false
                )
            } else if autoTop && autoBottom {
                let half = max(0, remaining / 2).layoutUnit()
                resolvedMargin.top = half
                resolvedMargin.bottom = max(0, remaining - half)
            } else if autoTop {
                resolvedMargin.top = remaining - resolvedMargin.bottom
            } else if autoBottom {
                resolvedMargin.bottom = remaining - resolvedMargin.top
            } else if !isStatic.y {
                alignOffsetY = absposAlignOffset(
                    alignSelf,
                    available: h - top - bottom - resolvedMargin.vertical,
                    used: Double(child.frame.height),
                    containerRTL: false,
                    selfRTL: false,
                    isInline: false
                )
            }
        }
        child.margin = resolvedMargin
        child.preparedState = nil
        var staticOrigin = CGPoint.zero
        if parent.isFlex, isStatic.x || isStatic.y {
            staticOrigin = staticFlexOffset(of: child, in: parent, size: content.size)
            if fixed {
                staticOrigin.x += content.minX
                staticOrigin.y += content.minY
            }
        }
        let x =
            left.map { area.minX + $0 + resolvedMargin.left + alignOffsetX }
            ?? right.map { area.maxX - $0 - child.frame.width - resolvedMargin.right }
            ?? (staticOrigin.x + resolvedMargin.left)
        let y =
            top.map { area.minY + $0 + resolvedMargin.top + alignOffsetY }
            ?? bottom.map { area.maxY - $0 - child.frame.height - resolvedMargin.bottom }
            ?? (staticOrigin.y + resolvedMargin.top)
        child.frame.origin = CGPoint(x: x, y: y)
        if parent.isGrid, !child.isTopLayer {
            let shift = staticGridOffset(
                of: child,
                in: parent,
                size: usesGridArea ? area.size : content.size
            )
            if isStatic.x { child.frame.origin.x += shift.x }
            if isStatic.y { child.frame.origin.y += shift.y }
        }
    }

    /// Recomputes only the origin and resolved auto margins of an already-laid-out
    /// out-of-flow box whose size is known not to change under updated inset styles.
    func repositionOutOfFlowOrigin(
        _ child: Box,
        in area: CGRect,
        parent: Box,
        content: CGRect
    ) -> (origin: CGPoint, margin: Edges) {
        let fixed = child.isViewportFixed
        let w = area.width
        let h = area.height
        let marginFallback = child.value("margin", w) ?? 0
        var resolvedMargin = Edges(
            top: child.value("margin-top", w) ?? marginFallback,
            right: child.value("margin-right", w) ?? marginFallback,
            bottom: child.value("margin-bottom", w) ?? marginFallback,
            left: child.value("margin-left", w) ?? marginFallback
        )
        var left = child.value("left", w)
        var right = child.value("right", w)
        var top = child.value("top", h)
        let bottom = child.value("bottom", h)
        let isStatic = (x: left == nil && right == nil, y: top == nil && bottom == nil)
        if !parent.isFlex {
            let place = child.staticPosition(in: parent, content: content)
            let origin = fixed ? CGPoint(x: content.minX, y: content.minY) : .zero
            if isStatic.x {
                let x = origin.x + place.point.x - area.minX
                if place.startsAtRight { right = w - x } else { left = x }
            }
            if isStatic.y { top = origin.y + place.point.y - area.minY }
        }
        let justifySelf = absposSelfAlignment(child, in: parent, property: "justify-self")
        let alignSelf = absposSelfAlignment(child, in: parent, property: "align-self")
        var alignOffsetX = 0.0
        if let left, let right {
            let remaining = w - left - right - child.frame.width
            let autoLeft = child["margin-left"] == "auto"
            let autoRight = child["margin-right"] == "auto"
            if autoLeft && autoRight {
                if remaining >= 0 {
                    resolvedMargin.left = (remaining / 2).layoutUnit()
                    resolvedMargin.right = remaining - resolvedMargin.left
                } else if parent.directionKind.isRTL {
                    resolvedMargin.right = 0
                    resolvedMargin.left = remaining
                } else {
                    resolvedMargin.left = 0
                    resolvedMargin.right = remaining
                }
            } else if autoLeft {
                resolvedMargin.left = remaining - resolvedMargin.right
            } else if autoRight {
                resolvedMargin.right = remaining - resolvedMargin.left
            } else if !isStatic.x {
                alignOffsetX = absposAlignOffset(
                    justifySelf,
                    available: w - left - right - resolvedMargin.horizontal,
                    used: Double(child.frame.width),
                    containerRTL: parent.directionKind.isRTL,
                    selfRTL: child.directionKind.isRTL,
                    isInline: true
                )
            }
        }
        var alignOffsetY = 0.0
        if let top, let bottom {
            let remaining = h - top - bottom - child.frame.height
            let autoTop = child["margin-top"] == "auto"
            let autoBottom = child["margin-bottom"] == "auto"
            if autoTop && autoBottom {
                let half = max(0, remaining / 2).layoutUnit()
                resolvedMargin.top = half
                resolvedMargin.bottom = max(0, remaining - half)
            } else if autoTop {
                resolvedMargin.top = remaining - resolvedMargin.bottom
            } else if autoBottom {
                resolvedMargin.bottom = remaining - resolvedMargin.top
            } else if !isStatic.y {
                alignOffsetY = absposAlignOffset(
                    alignSelf,
                    available: h - top - bottom - resolvedMargin.vertical,
                    used: Double(child.frame.height),
                    containerRTL: false,
                    selfRTL: false,
                    isInline: false
                )
            }
        }
        var staticOrigin = CGPoint.zero
        if parent.isFlex, isStatic.x || isStatic.y {
            staticOrigin = staticFlexOffset(of: child, in: parent, size: content.size)
            if fixed {
                staticOrigin.x += content.minX
                staticOrigin.y += content.minY
            }
        }
        let x =
            left.map { area.minX + $0 + resolvedMargin.left + alignOffsetX }
            ?? right.map { area.maxX - $0 - child.frame.width - resolvedMargin.right }
            ?? (staticOrigin.x + resolvedMargin.left)
        let y =
            top.map { area.minY + $0 + resolvedMargin.top + alignOffsetY }
            ?? bottom.map { area.maxY - $0 - child.frame.height - resolvedMargin.bottom }
            ?? (staticOrigin.y + resolvedMargin.top)
        return (CGPoint(x: x, y: y), resolvedMargin)
    }

    private func absposSelfAlignment(
        _ child: Box,
        in parent: Box,
        property: String,
        overrides: AnchorLayoutOverride? = nil
    ) -> BoxAlignment {
        let raw = overrides?.string(for: property, in: child.style) ?? child[property]
        let alignment = BoxAlignment(raw)
        if alignment.position.isEmpty
            || (!alignment.isSafe && !alignment.isUnsafe && alignment.kind == .auto)
        {
            let itemsProperty = property == "justify-self" ? "justify-items" : "align-items"
            let containerRaw = parent[itemsProperty].trimmingCharacters(in: .whitespacesAndNewlines)
            if !containerRaw.isEmpty {
                let stripped =
                    containerRaw.asciiLowercased.hasPrefix("legacy ")
                    ? String(containerRaw.dropFirst("legacy ".count))
                    : containerRaw
                let inherited = BoxAlignment(stripped)
                if !inherited.position.isEmpty,
                    inherited.position != "legacy",
                    inherited.kind != .other
                {
                    return inherited
                }
            }
            return BoxAlignment("normal")
        }
        return alignment
    }

    /// CSS Anchor Positioning 1 §3.2: centers the margin box on the default anchor's axis midpoint,
    /// clamping within the inset-modified containing block `[cbStart, cbEnd]` unless `unsafe`.
    private func absposAnchorCenterOffset(
        _ alignment: BoxAlignment,
        cbStart: Double,
        cbEnd: Double,
        used: Double,
        marginStart: Double,
        marginEnd: Double,
        anchorMid: Double,
        containerRTL: Bool,
        isInline: Bool
    ) -> Double {
        let outer = used + marginStart + marginEnd
        let desiredStart = anchorMid - outer / 2
        if alignment.isUnsafe {
            return desiredStart - cbStart
        }
        let available = cbEnd - cbStart
        let free = available - outer
        if free < 0 {
            return (isInline && containerRTL) ? free : 0
        }
        let clampedStart = min(max(desiredStart, cbStart), cbEnd - outer)
        return clampedStart - cbStart
    }

    private func absposAlignOffset(
        _ alignment: BoxAlignment,
        available: Double,
        used: Double,
        containerRTL: Bool,
        selfRTL: Bool,
        isInline: Bool
    ) -> Double {
        let free = available - used
        if alignment.isSafe, free < 0 {
            return (isInline && containerRTL) ? free : 0
        }
        switch alignment.kind {
        case .center, .anchorCenter:
            return free / 2
        case .start, .flexStart:
            return (isInline && containerRTL) ? free : 0
        case .end, .flexEnd:
            return (isInline && containerRTL) ? 0 : free
        case .selfStart:
            return (isInline && selfRTL) ? free : 0
        case .selfEnd:
            return (isInline && selfRTL) ? 0 : free
        case .left, .top:
            return 0
        case .right, .bottom:
            return free
        default:
            return 0
        }
    }
}
