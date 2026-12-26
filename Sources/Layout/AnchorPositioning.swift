import CSS
import DOM
import Foundation
import Graphics

/// Resolved anchor-positioning overrides and default anchor geometry for one placement attempt.
struct AnchorResolution: Sendable, Equatable {
    let override: AnchorLayoutOverride?
    /// Resolved default anchor border-box in unscrolled page coordinates, when valid.
    let defaultAnchor: CGRect?
}

/// Collects `anchor-name` border-boxes in unscrolled page coordinates and
/// resolves CSS Anchor Positioning 1 `anchor()`, `anchor-size()`, and
/// `position-area`.
final class AnchorRegistry {
    /// CSS Anchor Positioning 1 §4.1 built-in flip tactics for `position-try-fallbacks`.
    typealias FlipTactic = CSSPositionTryTactic

    private final class Entry {
        weak var box: Box?
        let node: Node
        var borderBox: CGRect?

        init(box: Box, borderBox: CGRect?) {
            self.box = box
            self.node = box.node
            self.borderBox = borderBox
        }
    }

    private static let insetProperties = ["top", "right", "bottom", "left"]
    private static let marginProperties = ["margin-top", "margin-right", "margin-bottom", "margin-left"]
    private static let sizeProperties = [
        "width", "height", "min-width", "max-width", "min-height", "max-height",
    ]
    private static let sizePairs = [
        ("width", "height"),
        ("min-width", "min-height"),
        ("max-width", "max-height"),
    ]

    /// One comma-separated `position-try-fallbacks` option: an optional `@position-try`
    /// name combined with flip tactics, or a `<position-area>` fallback.
    typealias TryOption = CSSPositionTryFallback

    /// Parses `position-try-fallbacks` options:
    /// `[ [ <dashed-ident> || <try-tactic> ] | <position-area> ]#`.
    /// Rejects malformed lists. Whether a name refers to an existing `@position-try`
    /// rule is decided by `orderedTryFallbacks(for:in:containerDirection:)`.
    static func parseTryFallbacks(_ raw: String) -> [TryOption] {
        CSSPositionTryFallbacks.parse(raw) ?? []
    }

    static func parseTryOrder(_ raw: String) -> CSSPositionTryOrder {
        CSSPositionTryOrder(cssValue: raw) ?? .normal
    }

    static func parseVisibility(_ raw: String) -> CSSPositionVisibility {
        CSSPositionVisibility(cssValue: raw) ?? .initial
    }

    /// Stably sorts fallback candidates according to CSS Anchor Positioning 1 §4.2 `position-try-order`.
    /// For `.normal`, preserves authored order. For size-based keywords, orders candidates
    /// descending by the resolved physical axis size, preserving authored order on ties.
    static func sortCandidates<T>(
        _ candidates: [(value: T, rect: CGRect)],
        order: CSSPositionTryOrder,
        isVerticalWritingMode: Bool = false
    ) -> [T] {
        guard let axis = order.axis(isVerticalWritingMode: isVerticalWritingMode) else {
            return candidates.map(\.value)
        }
        return candidates.enumerated().sorted { lhs, rhs in
            let lSize = axis == .width ? lhs.element.rect.width : lhs.element.rect.height
            let rSize = axis == .width ? rhs.element.rect.width : rhs.element.rect.height
            let lFinite = lSize.isFinite ? lSize : -.infinity
            let rFinite = rSize.isFinite ? rSize : -.infinity
            if lFinite != rFinite { return lFinite > rFinite }
            return lhs.offset < rhs.offset
        }.map(\.element.value)
    }

    private func rule(named name: String?) -> PositionTryRule? {
        name.flatMap { positionTryRules[$0] }
    }

    /// Returns `box`'s `position-try-fallbacks` options that refer to defined
    /// `@position-try` rules, ordered by `position-try-order` using each candidate's
    /// `position-area` rect in `containingBlock`. A candidate without a usable
    /// `position-area` is measured as the whole containing block.
    func orderedTryFallbacks(
        for box: Box,
        in containingBlock: CGRect,
        containerDirection: TextDirection
    ) -> [TryOption] {
        let fallbacks = Self.parseTryFallbacks(box["position-try-fallbacks"]).filter {
            $0.rule == nil || rule(named: $0.rule) != nil
        }
        let order = Self.parseTryOrder(box["position-try-order"])
        guard fallbacks.count > 1, order != .normal else { return fallbacks }
        let containerRTL = containerDirection.isRTL
        let selfRTL = box.directionKind.isRTL
        let isVertical = box.writingModeKind.isVertical
        let scored = fallbacks.map { option in
            let declarations = rule(named: option.rule)?.declarations ?? [:]
            guard
                let positionArea = option.positionArea
                    ?? CSSPositionArea(declarations["position-area"] ?? box["position-area"]),
                let name = CSSPositionAnchor.name(
                    from: declarations["position-anchor"] ?? box["position-anchor"]
                ),
                let anchor = acceptableAnchor(named: name, for: box)
            else {
                return (value: option, rect: containingBlock)
            }
            let baseRanges = Self.gridRanges(
                for: positionArea,
                containerRTL: containerRTL,
                selfRTL: selfRTL
            )
            let ranges = Self.applyFlipTactics(option.tactics, to: baseRanges, containerRTL: containerRTL)
            let area = Self.areaRect(
                rowRange: ranges.row,
                colRange: ranges.column,
                in: containingBlock,
                anchor: anchor
            )
            return (value: option, rect: area)
        }
        return Self.sortCandidates(scored, order: order, isVerticalWritingMode: isVertical)
    }

    /// Evaluates CSS Anchor Positioning 1 §5 `position-visibility` for `box`.
    /// `anchorClipRects` carries any enclosing scroll/clip rects in the same coordinate space
    /// as `containingBlock` and `placed` (in addition to `containingBlock` itself).
    func isVisible(
        _ box: Box,
        placed: CGRect,
        containingBlock: CGRect,
        anchorClipRects: [CGRect] = []
    ) -> Bool {
        let visibility = Self.parseVisibility(box["position-visibility"])
        guard !visibility.isEmpty else { return true }
        let referencedNames = Self.anchorReferenceNames(for: box)
        if visibility.contains(.anchorsValid) {
            for name in referencedNames {
                guard acceptableAnchor(named: name, for: box) != nil else { return false }
            }
        }
        if visibility.contains(.anchorsVisible),
            let defaultName = CSSPositionAnchor.name(from: box["position-anchor"])
        {
            guard let anchor = acceptableAnchor(named: defaultName, for: box) else { return false }
            let clips = anchorClipRects.isEmpty ? [containingBlock] : anchorClipRects
            for clip in clips {
                guard Self.rectVisible(anchor, in: clip) else { return false }
            }
        }
        if visibility.contains(.noOverflow) {
            guard Self.rectContained(placed, in: containingBlock) else { return false }
        }
        return true
    }

    private static func anchorReferenceNames(for box: Box) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        func add(_ name: String?) {
            guard let name, seen.insert(name).inserted else { return }
            names.append(name)
        }
        let defaultName = CSSPositionAnchor.name(from: box["position-anchor"])
        if let defaultName {
            add(defaultName)
        }
        for property in insetProperties {
            CSSAnchorExpression.forEachCall(in: box[property]) { call in
                switch call {
                case .anchor(let function): add(function.name ?? defaultName)
                case .anchorSize(let function): add(function.name ?? defaultName)
                }
            }
        }
        for property in marginProperties {
            CSSAnchorExpression.forEachCall(in: box[property]) { call in
                if case .anchorSize(let function) = call {
                    add(function.name ?? defaultName)
                }
            }
        }
        for property in sizeProperties {
            CSSAnchorExpression.forEachCall(in: box[property]) { call in
                if case .anchorSize(let function) = call {
                    add(function.name ?? defaultName)
                }
            }
        }
        return names
    }

    private static func rectVisible(_ rect: CGRect, in clip: CGRect) -> Bool {
        let epsilon = 0.01
        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
            clip.minX.isFinite, clip.minY.isFinite, clip.maxX.isFinite, clip.maxY.isFinite
        else { return false }
        return rect.maxX >= clip.minX - epsilon
            && rect.minX <= clip.maxX + epsilon
            && rect.maxY >= clip.minY - epsilon
            && rect.minY <= clip.maxY + epsilon
    }

    private static func rectContained(_ rect: CGRect, in bounds: CGRect) -> Bool {
        let epsilon = 0.01
        guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
            bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite
        else { return false }
        return rect.minX >= bounds.minX - epsilon
            && rect.minY >= bounds.minY - epsilon
            && rect.maxX <= bounds.maxX + epsilon
            && rect.maxY <= bounds.maxY + epsilon
    }

    private static func areaRect(
        rowRange: ClosedRange<Int>,
        colRange: ClosedRange<Int>,
        in containingBlock: CGRect,
        anchor: CGRect
    ) -> CGRect {
        let xs = [containingBlock.minX, anchor.minX, anchor.maxX, containingBlock.maxX]
        let ys = [containingBlock.minY, anchor.minY, anchor.maxY, containingBlock.maxY]
        let minX = xs[colRange.lowerBound]
        let maxX = xs[colRange.upperBound]
        let minY = ys[rowRange.lowerBound]
        let maxY = ys[rowRange.upperBound]
        return CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
    }

    private static func applyFlipTactics(
        _ tactics: [FlipTactic],
        to ranges: (row: ClosedRange<Int>, column: ClosedRange<Int>),
        containerRTL: Bool
    ) -> (row: ClosedRange<Int>, column: ClosedRange<Int>) {
        var (rowRange, colRange) = ranges
        for tactic in tactics {
            switch tactic {
            case .flipBlock:
                rowRange = flipRange(rowRange)
            case .flipInline:
                colRange = flipRange(colRange)
            case .flipStart:
                if containerRTL {
                    let logicalCol = flipRange(colRange)
                    colRange = flipRange(rowRange)
                    rowRange = logicalCol
                } else {
                    swap(&rowRange, &colRange)
                }
            }
        }
        return (rowRange, colRange)
    }

    private var entriesByName: [String: [Entry]] = [:]
    private var entriesByBox: [ObjectIdentifier: [Entry]] = [:]
    private let scopesByNode: [ObjectIdentifier: CSSAnchorScope]
    private let positionTryRules: [String: PositionTryRule]
    let hasAnchors: Bool

    private init(
        entriesByName: [String: [Entry]],
        entriesByBox: [ObjectIdentifier: [Entry]],
        scopesByNode: [ObjectIdentifier: CSSAnchorScope],
        positionTryRules: [String: PositionTryRule]
    ) {
        self.entriesByName = entriesByName
        self.entriesByBox = entriesByBox
        self.scopesByNode = scopesByNode
        self.positionTryRules = positionTryRules
        self.hasAnchors = !entriesByName.isEmpty
    }

    static func collect(
        from root: Box,
        positionTryRules: [String: PositionTryRule] = [:]
    ) -> AnchorRegistry? {
        var needsAnchors = false
        var byName: [String: [Entry]] = [:]
        var byBox: [ObjectIdentifier: [Entry]] = [:]

        func visit(_ box: Box, frame: CGRect) {
            let names = CSSAnchorName.parseList(box["anchor-name"])
            if !names.isEmpty {
                let borderBox: CGRect? = box.outOfFlow ? nil : frame
                let entry = Entry(box: box, borderBox: borderBox)
                for name in names {
                    byName[name, default: []].append(entry)
                }
                if box.outOfFlow {
                    byBox[ObjectIdentifier(box), default: []].append(entry)
                }
            }
            if !needsAnchors, box.outOfFlow {
                let positionArea = box["position-area"]
                if !positionArea.isEmpty, positionArea != "none" {
                    needsAnchors = true
                } else if CSSPositionAnchor.name(from: box["position-anchor"]) != nil {
                    needsAnchors = true
                } else if !parseTryFallbacks(box["position-try-fallbacks"]).isEmpty {
                    needsAnchors = true
                } else if insetProperties.contains(where: {
                    CSSAnchorExpression.containsAnchorReference(box[$0])
                }) {
                    needsAnchors = true
                } else if marginProperties.contains(where: {
                    CSSAnchorExpression.containsAnchorSize(box[$0])
                }) {
                    needsAnchors = true
                } else if sizeProperties.contains(where: {
                    CSSAnchorExpression.containsAnchorSize(box[$0])
                }) {
                    needsAnchors = true
                }
            }
            guard !box.children.isEmpty else { return }
            let content = box.formattingContent(in: frame)
            for child in box.children {
                let local =
                    child.isTopLayer || child.isViewportFixed
                    ? child.frame
                    : child.positionedFrame(at: content.origin, parentSize: frame.size)
                visit(child, frame: local)
            }
        }

        visit(root, frame: root.frame)
        guard needsAnchors else { return nil }
        var scopesByNode: [ObjectIdentifier: CSSAnchorScope] = [:]
        if !byName.isEmpty {
            func collectScopes(_ box: Box) {
                let raw = box["anchor-scope"]
                if !raw.isEmpty, let scope = CSSAnchorScope.parse(raw), scope != .none {
                    scopesByNode[ObjectIdentifier(box.node)] = scope
                }
                for child in box.styleChildren {
                    collectScopes(child)
                }
            }
            collectScopes(root)
        }
        return AnchorRegistry(
            entriesByName: byName,
            entriesByBox: byBox,
            scopesByNode: scopesByNode,
            positionTryRules: positionTryRules
        )
    }

    func updatePositioned(_ box: Box, borderBox: CGRect) {
        guard let entries = entriesByBox[ObjectIdentifier(box)] else { return }
        for entry in entries {
            entry.borderBox = borderBox
        }
    }

    /// Resolves `position-area`, `anchor()` insets, `anchor-size()` sizing, and
    /// the default anchor rect on `box` against `containingBlock` (in unscrolled
    /// page coordinates), optionally applying a `position-try-fallbacks`
    /// flip-tactic sequence. Returns an immutable `AnchorResolution` without
    /// mutating `box.style`, so subsequent attempts and relayouts keep the
    /// original specified expressions.
    func resolve(
        to box: Box,
        in containingBlock: CGRect,
        containerDirection: TextDirection,
        option: TryOption = TryOption()
    ) -> AnchorResolution? {
        let tactics = option.tactics
        let tryRule = rule(named: option.rule)
        // A `<position-area>` fallback acts as a `@position-try` setting `position-area`,
        // and a `@position-try` rule replaces the box's own values before any flip tactic applies.
        func specified(_ property: String) -> String? {
            if property == "position-area", let fallbackArea = option.positionArea {
                return fallbackArea.serialized
            }
            return tryRule?.declarations[property] ?? box.style[property]
        }
        let defaultAnchor = CSSPositionAnchor.name(from: specified("position-anchor") ?? "")
        let resolvedDefaultAnchor = defaultAnchor.flatMap { acceptableAnchor(named: $0, for: box) }
        let containerRTL = containerDirection.isRTL
        let selfRTL = box.directionKind.isRTL
        var properties: [String: String?] = [:]
        func override(_ property: String, with value: String?) {
            properties[property] = value
        }
        func current(_ property: String) -> String {
            if let entry = properties[property] {
                return entry ?? ""
            }
            return specified(property) ?? ""
        }

        // Capture base alignment, insets, margins, and sizes before applying any flip tactics.
        var justifySelf = specified("justify-self")
        var alignSelf = specified("align-self")

        var effectiveArea: CGRect?
        let rawArea = specified("position-area") ?? ""
        if let positionArea = option.positionArea
            ?? (!rawArea.isEmpty && rawArea != "none" ? CSSPositionArea(rawArea) : nil),
            let anchor = resolvedDefaultAnchor
        {
            let baseRanges = Self.gridRanges(
                for: positionArea,
                containerRTL: containerRTL,
                selfRTL: selfRTL
            )
            let (rowRange, colRange) = Self.applyFlipTactics(
                tactics,
                to: baseRanges,
                containerRTL: containerRTL
            )
            effectiveArea = Self.areaRect(
                rowRange: rowRange,
                colRange: colRange,
                in: containingBlock,
                anchor: anchor
            )
            let justifyAlignment = BoxAlignment(justifySelf ?? "")
            if justifyAlignment.position.isEmpty
                || (!justifyAlignment.isSafe && !justifyAlignment.isUnsafe
                    && (justifyAlignment.kind == .auto || justifyAlignment.kind == .normal))
            {
                override("justify-self", with: Self.defaultAlignment(for: colRange, horizontal: true))
                justifySelf = nil
            }
            let alignAlignment = BoxAlignment(alignSelf ?? "")
            if alignAlignment.position.isEmpty
                || (!alignAlignment.isSafe && !alignAlignment.isUnsafe
                    && (alignAlignment.kind == .auto || alignAlignment.kind == .normal))
            {
                override("align-self", with: Self.defaultAlignment(for: rowRange, horizontal: false))
                alignSelf = nil
            }
        }

        // Capture specified inset, margin, and size expressions so flip tactics rewrite
        // embedded anchor() and anchor-size() calls before final resolution.
        var insets: [String: String?] = [:]
        var margins: [String: String?] = [:]
        var sizes: [String: String?] = [:]
        for property in Self.insetProperties {
            insets[property] = specified(property)
        }
        for property in Self.marginProperties {
            margins[property] = specified(property)
        }
        for property in Self.sizeProperties {
            sizes[property] = specified(property)
        }

        for tactic in tactics {
            Self.applyTactic(
                tactic,
                containerRTL: containerRTL,
                insets: &insets,
                margins: &margins,
                sizes: &sizes,
                justifySelf: &justifySelf,
                alignSelf: &alignSelf
            )
        }

        let insetArea = effectiveArea ?? containingBlock
        let forceOverride = !tactics.isEmpty || tryRule != nil
        for property in Self.insetProperties {
            let raw = insets[property] ?? nil
            if let text = raw, CSSAnchorExpression.containsAnchorReference(text) {
                override(
                    property,
                    with: resolveExpression(
                        text,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor,
                        in: insetArea,
                        containerDirection: containerDirection,
                        allowAnchor: true
                    )
                )
            } else if forceOverride {
                override(property, with: raw)
            }
        }
        for property in Self.marginProperties {
            let raw = margins[property] ?? nil
            if let text = raw, CSSAnchorExpression.containsAnchorSize(text) {
                override(
                    property,
                    with: resolveExpression(
                        text,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor,
                        in: insetArea,
                        containerDirection: containerDirection,
                        allowAnchor: false
                    )
                )
            } else if forceOverride, raw != box.style[property] {
                override(property, with: raw)
            }
        }
        for property in Self.sizeProperties {
            let raw = sizes[property] ?? nil
            if let text = raw, CSSAnchorExpression.containsAnchorSize(text) {
                override(
                    property,
                    with: resolveExpression(
                        text,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor,
                        in: insetArea,
                        containerDirection: containerDirection,
                        allowAnchor: false
                    )
                )
            } else if forceOverride, raw != box.style[property] {
                override(property, with: raw)
            }
        }
        if forceOverride {
            if justifySelf != box.style["justify-self"] {
                override("justify-self", with: justifySelf)
            }
            if alignSelf != box.style["align-self"] {
                override("align-self", with: alignSelf)
            }
        }

        if effectiveArea != nil {
            for property in Self.insetProperties {
                let value = current(property)
                if value.isEmpty || value == "auto" {
                    override(property, with: "0px")
                }
            }
        }

        let hasOverride = !properties.isEmpty || effectiveArea != nil
        guard hasOverride || resolvedDefaultAnchor != nil else { return nil }
        return AnchorResolution(
            override: hasOverride ? AnchorLayoutOverride(area: effectiveArea, properties: properties) : nil,
            defaultAnchor: resolvedDefaultAnchor
        )
    }

    private static func gridRanges(
        for area: CSSPositionArea,
        containerRTL: Bool,
        selfRTL: Bool
    ) -> (row: ClosedRange<Int>, column: ClosedRange<Int>) {
        // Probe with non-degenerate synthetic coordinates so degenerate real
        // anchors (touching containing block edges) never make ranges ambiguous.
        let sample = area.resolve(
            in: CGRect(x: 0, y: 0, width: 300, height: 300),
            anchor: CGRect(x: 100, y: 100, width: 100, height: 100),
            containerRTL: containerRTL,
            selfRTL: selfRTL
        ).area
        let col = Int((sample.minX / 100).rounded())...Int((sample.maxX / 100).rounded())
        let row = Int((sample.minY / 100).rounded())...Int((sample.maxY / 100).rounded())
        return (row, col)
    }

    private static func flipRange(_ range: ClosedRange<Int>) -> ClosedRange<Int> {
        (3 - range.upperBound)...(3 - range.lowerBound)
    }

    private static func defaultAlignment(for range: ClosedRange<Int>, horizontal: Bool) -> String {
        switch (range.lowerBound, range.upperBound) {
        case (0, 1), (0, 2): horizontal ? "right" : "bottom"
        case (2, 3), (1, 3): horizontal ? "left" : "top"
        default: "center"
        }
    }

    private static func applyTactic(
        _ tactic: FlipTactic,
        containerRTL: Bool,
        insets: inout [String: String?],
        margins: inout [String: String?],
        sizes: inout [String: String?],
        justifySelf: inout String?,
        alignSelf: inout String?
    ) {
        func swapPair(_ dict: inout [String: String?], _ a: String, _ b: String, rewrite: Bool) {
            let first = dict[b] ?? nil
            let second = dict[a] ?? nil
            dict[a] =
                rewrite ? first.map { flipExpression($0, tactic: tactic, containerRTL: containerRTL) } : first
            dict[b] =
                rewrite
                ? second.map { flipExpression($0, tactic: tactic, containerRTL: containerRTL) } : second
        }
        switch tactic {
        case .flipBlock:
            swapPair(&insets, "top", "bottom", rewrite: true)
            swapPair(&margins, "margin-top", "margin-bottom", rewrite: false)
            alignSelf = alignSelf.map { flipAlignment($0, horizontal: false) }
        case .flipInline:
            swapPair(&insets, "left", "right", rewrite: true)
            swapPair(&margins, "margin-left", "margin-right", rewrite: false)
            justifySelf = justifySelf.map { flipAlignment($0, horizontal: true) }
        case .flipStart:
            if containerRTL {
                swapPair(&insets, "top", "right", rewrite: true)
                swapPair(&insets, "bottom", "left", rewrite: true)
                swapPair(&margins, "margin-top", "margin-right", rewrite: true)
                swapPair(&margins, "margin-bottom", "margin-left", rewrite: true)
            } else {
                swapPair(&insets, "top", "left", rewrite: true)
                swapPair(&insets, "bottom", "right", rewrite: true)
                swapPair(&margins, "margin-top", "margin-left", rewrite: true)
                swapPair(&margins, "margin-bottom", "margin-right", rewrite: true)
            }
            for (w, h) in sizePairs {
                swapPair(&sizes, w, h, rewrite: true)
            }
            let oldJustify = justifySelf
            justifySelf = alignSelf.map {
                transposeAlignment($0, toHorizontal: true, containerRTL: containerRTL)
            }
            alignSelf = oldJustify.map {
                transposeAlignment($0, toHorizontal: false, containerRTL: containerRTL)
            }
        }
    }

    private static func flipExpression(
        _ expression: String,
        tactic: FlipTactic,
        containerRTL: Bool
    ) -> String {
        guard CSSAnchorExpression.containsAnchorReference(expression) else { return expression }
        return CSSAnchorExpression.rewrite(expression) { call in
            switch call {
            case .anchor(let function):
                return CSSAnchorFunction(
                    name: function.name,
                    side: flipSide(function.side, tactic: tactic, containerRTL: containerRTL),
                    fallback: function.fallback
                ).serialized
            case .anchorSize(let function):
                return CSSAnchorSizeFunction(
                    name: function.name,
                    size: function.size.map { flipAnchorSize($0, tactic: tactic) },
                    fallback: function.fallback
                ).serialized
            }
        } ?? expression
    }

    private static func flipAnchorSize(
        _ size: CSSAnchorSizeFunction.Size,
        tactic: FlipTactic
    ) -> CSSAnchorSizeFunction.Size {
        guard tactic == .flipStart else { return size }
        return switch size {
        case .width: .height
        case .height: .width
        case .inline: .block
        case .block: .inline
        case .selfInline: .selfBlock
        case .selfBlock: .selfInline
        }
    }

    private static func flipSide(
        _ side: CSSAnchorFunction.Side,
        tactic: FlipTactic,
        containerRTL: Bool
    ) -> CSSAnchorFunction.Side {
        switch tactic {
        case .flipBlock:
            switch side {
            case .top: .bottom
            case .bottom: .top
            case .start: .end
            case .end: .start
            case .selfStart: .selfEnd
            case .selfEnd: .selfStart
            case .percentage(let p): .percentage(100 - p)
            default: side
            }
        case .flipInline:
            switch side {
            case .left: .right
            case .right: .left
            case .start: .end
            case .end: .start
            case .selfStart: .selfEnd
            case .selfEnd: .selfStart
            case .percentage(let p): .percentage(100 - p)
            default: side
            }
        case .flipStart:
            if containerRTL {
                switch side {
                case .top: .right
                case .right: .top
                case .bottom: .left
                case .left: .bottom
                default: side
                }
            } else {
                switch side {
                case .top: .left
                case .left: .top
                case .bottom: .right
                case .right: .bottom
                default: side
                }
            }
        }
    }

    private static func flipAlignment(_ value: String, horizontal: Bool) -> String {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "start": return "end"
        case "end": return "start"
        case "self-start": return "self-end"
        case "self-end": return "self-start"
        case "flex-start": return "flex-end"
        case "flex-end": return "flex-start"
        case "left" where horizontal: return "right"
        case "right" where horizontal: return "left"
        case "top" where !horizontal: return "bottom"
        case "bottom" where !horizontal: return "top"
        default: return value
        }
    }

    private static func transposeAlignment(
        _ value: String,
        toHorizontal: Bool,
        containerRTL: Bool
    ) -> String {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if toHorizontal {
            switch lower {
            case "top": return containerRTL ? "right" : "left"
            case "bottom": return containerRTL ? "left" : "right"
            default: return value
            }
        } else {
            switch lower {
            case "left": return containerRTL ? "bottom" : "top"
            case "right": return containerRTL ? "top" : "bottom"
            default: return value
            }
        }
    }

    private static func isHorizontalProperty(_ property: String) -> Bool {
        property.hasSuffix("width")
            || property == "left" || property == "right"
            || property == "margin-left" || property == "margin-right"
    }

    private static func initialFallback(for property: String) -> String {
        if property.hasPrefix("max-") { return "none" }
        if property.hasPrefix("margin-") { return "0px" }
        return "auto"
    }

    private func resolveExpression(
        _ expression: String,
        for property: String,
        of box: Box,
        defaultAnchor: String?,
        in area: CGRect,
        containerDirection: TextDirection,
        allowAnchor: Bool
    ) -> String {
        let fallback = Self.initialFallback(for: property)
        if allowAnchor, let function = CSSAnchorFunction(expression) {
            return resolveAnchorValue(
                function,
                for: property,
                of: box,
                defaultAnchor: defaultAnchor,
                in: area,
                containerDirection: containerDirection
            ) ?? fallback
        }
        if let function = CSSAnchorSizeFunction(expression, allowNegativeFallback: true) {
            return resolveSizeValue(
                function,
                for: property,
                of: box,
                defaultAnchor: defaultAnchor
            ) ?? fallback
        }
        return CSSAnchorExpression.rewrite(
            expression,
            allowAnchor: allowAnchor,
            allowAnchorSize: true,
            allowNegativeAnchorSizeFallback: true
        ) { call in
            let resolved: String? =
                switch call {
                case .anchor(let function):
                    resolveAnchorValue(
                        function,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor,
                        in: area,
                        containerDirection: containerDirection
                    )
                case .anchorSize(let function):
                    resolveSizeValue(
                        function,
                        for: property,
                        of: box,
                        defaultAnchor: defaultAnchor
                    )
                }
            return resolved.map { "(\($0))" }
        } ?? fallback
    }

    private func resolveSizeValue(
        _ function: CSSAnchorSizeFunction,
        for property: String,
        of box: Box,
        defaultAnchor: String?
    ) -> String? {
        guard let name = function.name ?? defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        else {
            return function.fallback
        }
        let dimension: Double =
            switch function.size {
            case .width, .inline, .selfInline: anchor.width
            case .height, .block, .selfBlock: anchor.height
            case nil: Self.isHorizontalProperty(property) ? anchor.width : anchor.height
            }
        guard dimension.isFinite else { return function.fallback }
        return "\(cssOMNumber(dimension))px"
    }

    private func resolveAnchorValue(
        _ function: CSSAnchorFunction,
        for property: String,
        of box: Box,
        defaultAnchor: String?,
        in area: CGRect,
        containerDirection: TextDirection
    ) -> String? {
        guard let name = function.name ?? defaultAnchor,
            let anchor = acceptableAnchor(named: name, for: box)
        else {
            return function.fallback
        }
        let isHorizontal = property == "left" || property == "right"
        let containerRTL = containerDirection.isRTL
        let selfRTL = box.directionKind.isRTL

        let coordinate: Double
        if isHorizontal {
            switch function.side {
            case .top, .bottom:
                return function.fallback
            case .left:
                coordinate = anchor.minX
            case .right:
                coordinate = anchor.maxX
            case .inside:
                coordinate = property == "left" ? anchor.minX : anchor.maxX
            case .outside:
                coordinate = property == "left" ? anchor.maxX : anchor.minX
            case .start:
                coordinate = containerRTL ? anchor.maxX : anchor.minX
            case .end:
                coordinate = containerRTL ? anchor.minX : anchor.maxX
            case .selfStart:
                coordinate = selfRTL ? anchor.maxX : anchor.minX
            case .selfEnd:
                coordinate = selfRTL ? anchor.minX : anchor.maxX
            case .center:
                coordinate = anchor.midX
            case .percentage(let percent):
                let fraction = percent / 100.0
                coordinate =
                    containerRTL
                    ? anchor.maxX - fraction * anchor.width
                    : anchor.minX + fraction * anchor.width
            }
            let offset = property == "left" ? coordinate - area.minX : area.maxX - coordinate
            guard offset.isFinite else { return function.fallback }
            return "\(cssOMNumber(offset))px"
        } else {
            switch function.side {
            case .left, .right:
                return function.fallback
            case .top:
                coordinate = anchor.minY
            case .bottom:
                coordinate = anchor.maxY
            case .inside:
                coordinate = property == "top" ? anchor.minY : anchor.maxY
            case .outside:
                coordinate = property == "top" ? anchor.maxY : anchor.minY
            case .start, .selfStart:
                coordinate = anchor.minY
            case .end, .selfEnd:
                coordinate = anchor.maxY
            case .center:
                coordinate = anchor.midY
            case .percentage(let percent):
                coordinate = anchor.minY + (percent / 100.0) * anchor.height
            }
            let offset = property == "top" ? coordinate - area.minY : area.maxY - coordinate
            guard offset.isFinite else { return function.fallback }
            return "\(cssOMNumber(offset))px"
        }
    }

    /// Returns the nearest ancestor (inclusive when `includeSelf` is true) whose
    /// `anchor-scope` captures `name`, or `nil` for the document scope.
    private func scopeRoot(for node: Node, named name: String, includeSelf: Bool) -> ObjectIdentifier? {
        guard !scopesByNode.isEmpty else { return nil }
        var current: Node? = includeSelf ? node : node.flatTreeParent
        while let candidate = current {
            let id = ObjectIdentifier(candidate)
            if let scope = scopesByNode[id], scope.scopes(name) {
                return id
            }
            current = candidate.flatTreeParent
        }
        return nil
    }

    /// CSS Anchor Positioning 1 §2.3 & §3.1: among acceptable anchors matching `name`
    /// in the same `anchor-scope` as `box`, the last one in tree order wins.
    /// The positioned element itself and its descendants are never acceptable anchors.
    private func acceptableAnchor(named name: String, for box: Box) -> CGRect? {
        guard let entries = entriesByName[name] else { return nil }
        let positionedNode = box.node
        let targetScope = scopeRoot(for: positionedNode, named: name, includeSelf: false)
        for entry in entries.reversed() {
            guard let borderBox = entry.borderBox,
                entry.box !== box,
                entry.node !== positionedNode,
                !positionedNode.contains(entry.node),
                scopeRoot(for: entry.node, named: name, includeSelf: true) == targetScope
            else { continue }
            return borderBox
        }
        return nil
    }
}
