import CSS
import CoreGraphics
import DOM

/// CSS Flexbox Level 1 layout for a single flex formatting context.
///
/// The surrounding `Engine` owns construction of `Box` values and block
/// layout. This extension deliberately keeps flex-specific state ephemeral so
/// that a box can be laid out again after a style or viewport change.
extension Engine {
    func preferredFlexWidth(
        of box: Box,
        width: Double,
        percentagesAreAuto: Bool,
        constraint: WidthConstraint
    ) -> Double {
        // A percentage item width depends on the container width we measure
        // under an intrinsic constraint (CSS Sizing §5.2.1).
        let cyclic = percentagesAreAuto || constraint != .available
        let (isColumn, isReverse) = flexDirection(of: box)
        let wrap = box.flexWrapKind
        let wrapsColumn = isColumn && wrap.wraps
        let containerTrim = flexPhysicalTrimmedEdges(of: box)
        let hasTrim = !containerTrim.isEmpty
        if wrapsColumn, box.usesPercentageHeight || definiteHeight.value != nil {
            definiteHeight.isUsed = true
        }
        let wrapHeight = wrapsColumn ? definiteHeight.value : nil
        // Flexbox §9.9.1.3: a wrapping row can put each item on its own
        // line at min-content, so no inter-item gaps contribute to its width.
        let takeLargest = isColumn || (constraint == .minContent && wrap.wraps)
        let items =
            (wrapsColumn || (!isColumn && hasTrim)) ? box.flow.sorted { $0.order < $1.order } : box.flow
        let mainRunsReversed = isReverse != (!isColumn && box.directionKind.isRTL)
        let stretches = !isColumn && !wrap.wraps
        let alignment = box["align-items"].lowercased()
        let gap = takeLargest ? 0 : box.gap(vertical: false, basis: width)
        var preferred = gap * Double(max(0, items.count - 1))
        var columns: [(items: [(width: Double, left: Double, right: Double)], mainUsed: Double)] = []
        let mainGap = wrapHeight.map { box.gap(vertical: true, basis: $0) } ?? 0
        for (index, item) in items.enumerated() {
            if !item.trimmedMargins.isEmpty {
                item.trimmedMargins = []
                item.preparedState = nil
            }
            prepare(item, width: width)
            let flex = isColumn ? (grow: 0.0, shrink: 1.0, basis: "") : flexProperties(of: item)
            let intrinsic = isColumn ? nil : intrinsicFlexBasis(flex.basis)
            let stretched = widthFromStretch(
                of: item,
                stretches: stretches && flexItemStretches(item, default: alignment),
                height: definiteHeight.value,
                width: width,
                percentagesAreAuto: cyclic
            )
            var itemWidth: Double
            if let stretched {
                // CSS Sizing 3 §5.2.2: a percentage maximum compresses the minimum contribution.
                let compresses = constraint == .minContent && item["max-width"].contains("%")
                itemWidth =
                    compresses
                    ? item.clampWidth(stretched, in: 0)
                    : item.clampWidth(
                        stretched,
                        through: nil,
                        in: width,
                        height: nil,
                        percentagesAreAuto: cyclic
                    )
            } else if intrinsic != nil {
                itemWidth =
                    constraint == .minContent
                    ? minimumContentWidth(of: item, width: width)
                    : intrinsicContentWidth(
                        of: item,
                        width: width,
                        percentagesAreAuto: true,
                        maxContent: constraint == .maxContent
                    ).layoutUnit(.up, scale: scale)
            } else if constraint == .minContent {
                itemWidth = minimumIntrinsicWidth(of: item, width: width)
            } else {
                itemWidth =
                    flexWidth(
                        of: item,
                        width: width,
                        percentagesAreAuto: cyclic,
                        maxContent: constraint == .maxContent
                    ).size
            }
            if !isColumn, constraint != .available || intrinsic != nil {
                let resolvedBasis =
                    definiteFlexBasis(
                        item,
                        flex.basis,
                        available: width,
                        definite: false,
                        extra: item.extras.width
                    )
                    ?? intrinsic.flatMap {
                        $0.isContent
                            ? nil
                            : resolveIntrinsicFlexBasisWidth(
                                $0,
                                of: item,
                                available: width,
                                definite: false,
                                constraint: constraint
                            )
                    }
                if let basis = resolvedBasis {
                    let minimum = flexRowMinimum(
                        of: item,
                        width: width,
                        percentagesAreAuto: cyclic,
                        measured: constraint == .minContent && intrinsic == nil ? itemWidth : nil
                    )
                    if flex.grow == 0 { itemWidth = min(itemWidth, basis) }
                    if flex.shrink == 0 { itemWidth = max(itemWidth, basis) }
                    let limits = item.widthLimits(in: width, percentagesAreAuto: cyclic)
                    itemWidth = max(minimum, min(itemWidth, limits.upperBound))
                }
            }
            let leftMargin = flexMargin(item, isColumn: false, start: true)
            let rightMargin = flexMargin(item, isColumn: false, start: false)
            if let wrapHeight, wrapHeight > 0 {
                let mainSize = wrappedColumnItemMainSize(
                    item,
                    width: itemWidth,
                    availableMain: wrapHeight
                )
                let topMargin = flexMargin(item, isColumn: true, start: true)
                let bottomMargin = flexMargin(item, isColumn: true, start: false)
                let firstTrim =
                    isReverse
                    ? (containerTrim.contains(.bottom) ? bottomMargin : 0)
                    : (containerTrim.contains(.top) ? topMargin : 0)
                let lastTrim =
                    isReverse
                    ? (containerTrim.contains(.top) ? topMargin : 0)
                    : (containerTrim.contains(.bottom) ? bottomMargin : 0)
                if let last = columns.last, last.mainUsed + mainGap + mainSize - lastTrim <= wrapHeight {
                    columns[columns.count - 1].items.append((itemWidth, leftMargin, rightMargin))
                    columns[columns.count - 1].mainUsed = last.mainUsed + mainGap + mainSize
                } else {
                    columns.append(
                        (items: [(itemWidth, leftMargin, rightMargin)], mainUsed: mainSize - firstTrim)
                    )
                }
            } else {
                let trimLeft: Bool
                let trimRight: Bool
                if takeLargest {
                    trimLeft = containerTrim.contains(.left)
                    trimRight = containerTrim.contains(.right)
                } else {
                    let firstMainIndex = mainRunsReversed ? items.count - 1 : 0
                    let lastMainIndex = mainRunsReversed ? 0 : items.count - 1
                    trimLeft = index == firstMainIndex && containerTrim.contains(.left)
                    trimRight = index == lastMainIndex && containerTrim.contains(.right)
                }
                let contribution = itemWidth + (trimLeft ? 0 : leftMargin) + (trimRight ? 0 : rightMargin)
                preferred = takeLargest ? max(preferred, contribution) : preferred + contribution
            }
        }
        if let wrapHeight, wrapHeight > 0 {
            let columnGap = box.gap(vertical: false, basis: width)
            let crossRunsReversed = wrap.isReversed != box.directionKind.isRTL
            let firstCross = crossRunsReversed ? columns.count - 1 : 0
            let lastCross = crossRunsReversed ? 0 : columns.count - 1
            var total = 0.0
            for (colIndex, column) in columns.enumerated() {
                let trimLeft = colIndex == firstCross && containerTrim.contains(.left)
                let trimRight = colIndex == lastCross && containerTrim.contains(.right)
                let colWidth = column.items.reduce(0.0) { maximum, entry in
                    max(maximum, entry.width + (trimLeft ? 0 : entry.left) + (trimRight ? 0 : entry.right))
                }
                total += colWidth
            }
            return total + columnGap * Double(max(0, columns.count - 1))
        }
        return preferred
    }

    func flex(_ box: Box, width: Double, height: Double?, heightLimits: ClosedRange<Double>) -> Double {
        let (isColumn, isReverse) = flexDirection(of: box)
        let mainIsDefinite = !isColumn || height != nil
        let availableMain = max(0, isColumn ? (height ?? 0) : width)
        let availableCross = max(0, isColumn ? width : (height ?? 0))
        let definiteCross = isColumn ? true : height != nil
        let gap = box.gap(vertical: isColumn, basis: availableMain)

        let defaultAlignment = box["align-items"].lowercased()
        var items = box.flow.sorted { $0.order < $1.order }.map { FlexItem(box: $0) }
        let wrap = box.flexWrapKind
        let shouldWrap = mainIsDefinite && wrap.wraps
        let containerTrim = flexPhysicalTrimmedEdges(of: box)
        let isRightToLeftRow = !isColumn && box.directionKind.isRTL
        let isRightToLeftColumn = isColumn && box.directionKind.isRTL
        let mainRunsReversed = isReverse != isRightToLeftRow
        let crossRunsReversed = wrap.isReversed != isRightToLeftColumn
        let mainStartEdge: TrimmedEdges = isColumn ? .top : .left
        let mainEndEdge: TrimmedEdges = isColumn ? .bottom : .right
        let crossStartEdge: TrimmedEdges = isColumn ? .left : .top
        let crossEndEdge: TrimmedEdges = isColumn ? .right : .bottom
        let preTrimSingleLine = !shouldWrap && !containerTrim.isEmpty && !items.contains(where: \.isCollapsed)

        if !containerTrim.isEmpty || box.trimsChildMargins {
            box.trimsChildMargins = !containerTrim.isEmpty
            for child in box.children where !child.trimmedMargins.isEmpty {
                child.trimmedMargins = []
                child.preparedState = nil
            }
        }
        if preTrimSingleLine {
            let firstMainIndex = mainRunsReversed ? items.count - 1 : 0
            let lastMainIndex = mainRunsReversed ? 0 : items.count - 1
            for index in items.indices {
                var edges: TrimmedEdges = []
                if index == firstMainIndex, containerTrim.contains(mainStartEdge) {
                    edges.insert(mainStartEdge)
                }
                if index == lastMainIndex, containerTrim.contains(mainEndEdge) {
                    edges.insert(mainEndEdge)
                }
                if containerTrim.contains(crossStartEdge) { edges.insert(crossStartEdge) }
                if containerTrim.contains(crossEndEdge) { edges.insert(crossEndEdge) }
                if items[index].box.trimmedMargins != edges {
                    items[index].box.trimmedMargins = edges
                    items[index].box.preparedState = nil
                }
            }
        }

        for index in items.indices {
            items[index].box.isInCollapsedTrack = false
            prepare(items[index].box, width: width)
            items[index].mainStartMargin = flexMargin(items[index].box, isColumn: isColumn, start: true)
            items[index].mainEndMargin = flexMargin(items[index].box, isColumn: isColumn, start: false)
            items[index].crossStartMargin = flexMargin(items[index].box, isColumn: !isColumn, start: true)
            items[index].crossEndMargin = flexMargin(items[index].box, isColumn: !isColumn, start: false)
            items[index].mainStartAutoMargin = flexAutoMargin(
                items[index].box,
                isColumn: isColumn,
                start: true
            )
            items[index].mainEndAutoMargin = flexAutoMargin(
                items[index].box,
                isColumn: isColumn,
                start: false
            )
            items[index].crossStartAutoMargin = flexAutoMargin(
                items[index].box,
                isColumn: !isColumn,
                start: true
            )
            items[index].crossEndAutoMargin = flexAutoMargin(
                items[index].box,
                isColumn: !isColumn,
                start: false
            )
            let item = items[index].box
            let alignment = flexAlignment(of: item, default: defaultAlignment)
            if !alignment.isEmpty, alignment != "normal" { items[index].alignment = alignment }
            items[index].isInMultilineContainer = wrap.wraps
            items[index].fillsWidth = isColumn && !items[index].fitsCrossContent
            let extra = isColumn ? item.extras.height : item.extras.width
            let properties = flexProperties(of: item)
            items[index].grow = properties.grow
            let stretched = widthFromStretch(
                of: item,
                stretches: !isColumn && !items[index].fitsCrossContent,
                height: height,
                width: width
            )
            let intrinsic = intrinsicFlexBasis(properties.basis)
            let basis = definiteFlexBasis(
                item,
                properties.basis,
                available: availableMain,
                definite: mainIsDefinite,
                extra: extra
            )
            let base = flexBase(
                items[index],
                basis: basis,
                intrinsic: intrinsic,
                isColumn: isColumn,
                mainIsDefinite: mainIsDefinite,
                availableMain: availableMain,
                cross: availableCross,
                height: height,
                stretched: stretched,
                fitsContainer: box.isLegacyFlexbox
            )
            items[index].base = base.size
            // Flexbox §9.7 scales shrink by the inner base size.
            items[index].scaledShrink = properties.shrink * max(0, base.size - extra)
            items[index].mainIsDefinite = mainIsDefinite || base.definite
            if isColumn {
                let limits = item.heightLimits(in: height)
                items[index].minimum = limits.lowerBound
                items[index].maximum = limits.upperBound
                // A definite flex basis does not replace the content-based
                // minimum of an auto-height item (Flexbox §4.5).
                if item["min-height"].isEmpty || item["min-height"] == "auto",
                    !item.hasNoAutomaticMinimum,
                    item.dimension("height", availableMain, percentagesAreAuto: !mainIsDefinite) == nil
                {
                    let content = base.definite ? columnMinimum(of: items[index], width: width) : base.size
                    items[index].minimum = min(content, limits.upperBound)
                }
            } else {
                let limits = item.widthLimits(in: width)
                items[index].minimum = min(
                    flexRowMinimum(of: item, width: width, measured: stretched),
                    limits.upperBound
                )
                items[index].maximum = limits.upperBound
            }
            items[index].hypothetical = min(
                items[index].maximum,
                max(items[index].minimum, items[index].base)
            )
        }

        var lines = makeFlexLines(
            items,
            availableMain: availableMain,
            gap: gap,
            shouldWrap: shouldWrap,
            trimMainStart: !preTrimSingleLine && containerTrim.contains(mainStartEdge),
            trimMainEnd: !preTrimSingleLine && containerTrim.contains(mainEndEdge),
            mainRunsReversed: mainRunsReversed
        )
        if !preTrimSingleLine, !containerTrim.isEmpty {
            applyFlexMarginTrim(
                &lines,
                containerTrim: containerTrim,
                isColumn: isColumn,
                mainRunsReversed: mainRunsReversed,
                crossReversed: crossRunsReversed,
                containerWidth: width
            )
        }
        // An auto-height column can run out of space at its max-height.
        // Flex within that limit without turning it into a percentage basis.
        var naturalMain =
            mainIsDefinite ? availableMain : lines[0].occupiedMain(gap: gap, using: \.outerHypothetical)
        var usedMain =
            mainIsDefinite
            ? availableMain : max(heightLimits.lowerBound, min(naturalMain, heightLimits.upperBound))
        for lineIndex in lines.indices {
            if mainIsDefinite || usedMain != naturalMain {
                resolveFlexibleLengths(&lines[lineIndex], availableMain: usedMain, gap: gap)
            } else {
                for itemIndex in lines[lineIndex].items.indices {
                    lines[lineIndex].items[itemIndex].target = lines[lineIndex].items[itemIndex].hypothetical
                }
            }
            layoutFlexItems(
                &lines[lineIndex],
                isColumn: isColumn,
                containerWidth: width,
                containerHeight: height
            )
        }

        // CSS Flexbox §4.4: collapsed flex items preserve their line's cross-size strut
        // and then collapse to zero main size with no gap in a single bounded pass.
        if items.contains(where: \.isCollapsed) {
            let struts = lines.map { line in
                line.items.reduce(0.0) { maximum, item in
                    guard item.isCollapsed else { return maximum }
                    return max(maximum, item.crossStartMargin + item.cross + item.crossEndMargin)
                }
            }
            for item in items where item.isCollapsed {
                item.box.frame = .zero
                item.box.isInCollapsedTrack = true
            }
            let visibleItems = items.filter { !$0.isCollapsed }
            if visibleItems.isEmpty {
                lines = struts.compactMap { $0 > 0 ? FlexLine(items: [], cross: $0) : nil }
                naturalMain = 0
                usedMain =
                    mainIsDefinite
                    ? availableMain : max(heightLimits.lowerBound, min(0, heightLimits.upperBound))
            } else {
                for item in visibleItems where !item.box.trimmedMargins.isEmpty {
                    item.box.trimmedMargins = []
                    item.box.preparedState = nil
                }
                var visibleLines = makeFlexLines(
                    visibleItems,
                    availableMain: availableMain,
                    gap: gap,
                    shouldWrap: shouldWrap,
                    trimMainStart: containerTrim.contains(mainStartEdge),
                    trimMainEnd: containerTrim.contains(mainEndEdge),
                    mainRunsReversed: mainRunsReversed
                )
                if !containerTrim.isEmpty {
                    applyFlexMarginTrim(
                        &visibleLines,
                        containerTrim: containerTrim,
                        isColumn: isColumn,
                        mainRunsReversed: mainRunsReversed,
                        crossReversed: crossRunsReversed,
                        containerWidth: width
                    )
                }
                naturalMain =
                    mainIsDefinite
                    ? availableMain : visibleLines[0].occupiedMain(gap: gap, using: \.outerHypothetical)
                usedMain =
                    mainIsDefinite
                    ? availableMain : max(heightLimits.lowerBound, min(naturalMain, heightLimits.upperBound))
                for lineIndex in visibleLines.indices {
                    if mainIsDefinite || usedMain != naturalMain {
                        resolveFlexibleLengths(&visibleLines[lineIndex], availableMain: usedMain, gap: gap)
                    } else {
                        for itemIndex in visibleLines[lineIndex].items.indices {
                            visibleLines[lineIndex].items[itemIndex].target =
                                visibleLines[lineIndex].items[itemIndex].hypothetical
                        }
                    }
                    layoutFlexItems(
                        &visibleLines[lineIndex],
                        isColumn: isColumn,
                        containerWidth: width,
                        containerHeight: height
                    )
                }
                for (index, strut) in struts.enumerated() where strut > 0 {
                    if index < visibleLines.count {
                        visibleLines[index].cross = max(visibleLines[index].cross, strut)
                    } else {
                        visibleLines.append(FlexLine(items: [], cross: strut))
                    }
                }
                lines = visibleLines
            }
        }

        let crossGap = box.gap(vertical: !isColumn, basis: availableCross)
        let naturalCross = trackTotal(lines.map(\.cross), gap: crossGap)
        let usedCross =
            definiteCross
            ? availableCross : max(heightLimits.lowerBound, min(naturalCross, heightLimits.upperBound))
        distributeFlexLines(
            &lines,
            box: box,
            isColumn: isColumn,
            wraps: wrap.wraps,
            usedCross: usedCross,
            gap: crossGap,
            reverse: wrap.isReversed
        )

        for lineIndex in lines.indices {
            positionFlexItems(
                &lines[lineIndex],
                box: box,
                isColumn: isColumn,
                reverse: isReverse,
                availableMain: usedMain,
                containerWidth: width,
                containerHeight: height,
                lineCrossStart: lines[lineIndex].crossStart,
                lineCrossSize: lines[lineIndex].cross,
                gap: gap
            )
        }
        box.firstFlexBaseline = exportedFirstBaseline(
            from: lines,
            in: box,
            isColumn: isColumn
        )
        box.lastFlexBaseline = exportedLastBaseline(
            from: lines,
            in: box,
            isColumn: isColumn
        )

        return isColumn ? usedMain : usedCross
    }

    private func flexAlignment(of item: Box, default alignment: String) -> String {
        let own = item["align-self"].lowercased()
        return own.isEmpty || own == "auto" ? alignment : own
    }

    private func flexItemStretches(_ item: Box, default alignment: String) -> Bool {
        let own = flexAlignment(of: item, default: alignment)
        return (own.isEmpty || own == "normal" || own == "stretch")
            && !flexAutoMargin(item, isColumn: true, start: true)
            && !flexAutoMargin(item, isColumn: true, start: false)
    }

    // Flexbox §4.1. The static position treats the child's margin box as
    // the only item in the content box, without flexing or sharing free space.
    func staticFlexOffset(of child: Box, in box: Box, size: CGSize) -> CGPoint {
        let (column, reverse) = flexDirection(of: box)
        let width = size.width - child.frame.width - child.margin.horizontal
        let height = size.height - child.frame.height - child.margin.vertical
        func offset(_ alignment: String, horizontal: Bool, reversed: Bool) -> Double {
            let free = horizontal ? width : height
            let rtl = horizontal && box.directionKind.isRTL
            let childRTL = horizontal && child.directionKind.isRTL
            let value = BoxAlignment(alignment)
            switch value.isSafe && free < 0 ? .start : value.kind {
            case .start: return rtl ? free : 0
            case .end: return rtl ? 0 : free
            case .selfStart: return childRTL ? free : 0
            case .selfEnd: return childRTL ? 0 : free
            case .left where horizontal: return 0
            case .right where horizontal: return free
            default:
                let start = Self.distributeContent(alignment, free: free, count: 1, baseGap: 0).start
                return reversed != rtl ? free - start : start
            }
        }
        let main = offset(box["justify-content"].lowercased(), horizontal: !column, reversed: reverse)
        let cross = offset(
            flexAlignment(of: child, default: box["align-items"].lowercased()),
            horizontal: column,
            reversed: box.flexWrapKind.isReversed
        )
        return column ? CGPoint(x: cross, y: main) : CGPoint(x: main, y: cross)
    }

    static func distributeContent(
        _ rawAlignment: String,
        free: Double,
        count: Int,
        baseGap: Double
    ) -> (start: Double, gap: Double) {
        let alignment = BoxAlignment(rawAlignment)
        // Box Alignment §4.4. A position can overflow both sides unless it is safe. The values that
        // share out the space fall back to the start.
        if free < 0,
            alignment.isSafe || alignment.kind == .spaceBetween || alignment.kind == .spaceAround
                || alignment.kind == .spaceEvenly
        {
            return (0, baseGap)
        }
        switch alignment.kind {
        case .end, .flexEnd, .right, .bottom:
            return (free, baseGap)
        case .center:
            return (free / 2, baseGap)
        case .spaceBetween where count > 1:
            return (0, baseGap + free / Double(count - 1))
        case .spaceAround where count > 0:
            let extra = free / Double(count)
            return (extra / 2, baseGap + extra)
        case .spaceEvenly where count > 0:
            let extra = free / Double(count + 1)
            return (extra, baseGap + extra)
        default:
            return (0, baseGap)
        }
    }
}

extension Engine {
    fileprivate static let flexViolationTolerance = 0.000_001

    fileprivate struct FlexItem {
        let box: Box
        var base = 0.0
        var mainIsDefinite = false
        var hypothetical = 0.0
        var target = 0.0
        var minimum = 0.0
        var maximum = Double.greatestFiniteMagnitude
        var grow = 0.0
        var scaledShrink = 0.0
        var frozen = false
        var mainStartMargin = 0.0
        var mainEndMargin = 0.0
        var crossStartMargin = 0.0
        var crossEndMargin = 0.0
        var mainStartAutoMargin = false
        var mainEndAutoMargin = false
        var crossStartAutoMargin = false
        var crossEndAutoMargin = false
        var cross = 0.0
        var alignment = "stretch"
        var baseline: Double?
        var isLastBaseline = false
        // Flexbox §9.4. The width of the only column is known before the heights of its items, so an
        // item that stretches takes its width at once and transfers it through a ratio.
        var fillsWidth = false

        var isInMultilineContainer = false

        // Flexbox §9.2 and §9.4: an item's automatic cross size fits its
        // contents unless it stretches. Auto cross margins prevent stretch.
        // A container that can wrap sizes its lines before it stretches items.
        var fitsCrossContent: Bool {
            alignment != "stretch" || crossStartAutoMargin || crossEndAutoMargin || isInMultilineContainer
        }

        var outerHypothetical: Double { hypothetical + mainStartMargin + mainEndMargin }
        var outerTarget: Double { target + mainStartMargin + mainEndMargin }
        var isCollapsed: Bool { box.visibilityKind == .collapse }
    }

    fileprivate struct FlexLine {
        var items: [FlexItem]
        var cross = 0.0
        var crossStart = 0.0
        var baseline = 0.0
        var lastBaselineFromEnd = 0.0

        func occupiedMain(gap: Double, using size: (FlexItem) -> Double = \.outerTarget) -> Double {
            items.reduce(0) { $0 + size($1) } + Double(max(0, items.count - 1)) * gap
        }
    }

    private func flexDirection(of box: Box) -> (isColumn: Bool, isReverse: Bool) {
        let direction = box.flexDirectionKind
        return (direction.isColumn, direction.isReversed)
    }

    private func flexProperties(of item: Box) -> (grow: Double, shrink: Double, basis: String) {
        let shorthand = flexComponents(item["flex"])
        func factor(_ key: String, default fallback: Double) -> Double {
            if let dim = item.style.sizingDimension(key) {
                switch dim {
                case .zero: return 0
                case .number(let n): return max(0, n)
                default: return fallback
                }
            }
            return max(0, Double(item[key].trimmingCharacters(in: .whitespacesAndNewlines)) ?? fallback)
        }
        return (
            factor("flex-grow", default: shorthand.grow),
            factor("flex-shrink", default: shorthand.shrink),
            item["flex-basis"].isEmpty ? shorthand.basis : item["flex-basis"]
        )
    }

    fileprivate func marginKey(isColumn: Bool, start: Bool) -> String {
        if isColumn { return start ? "margin-top" : "margin-bottom" }
        return start ? "margin-left" : "margin-right"
    }

    fileprivate func flexMargin(_ box: Box, isColumn: Bool, start: Bool) -> Double {
        let key = marginKey(isColumn: isColumn, start: start)
        if let dim = box.style.spacingDimension(key) {
            guard dim != .auto else { return 0 }
        } else {
            guard box[key].lowercased() != "auto" else { return 0 }
        }
        return isColumn
            ? (start ? box.margin.top : box.margin.bottom) : (start ? box.margin.left : box.margin.right)
    }

    fileprivate func flexAutoMargin(_ box: Box, isColumn: Bool, start: Bool) -> Bool {
        let key = marginKey(isColumn: isColumn, start: start)
        if let dim = box.style.spacingDimension(key) {
            return dim == .auto
        }
        return box[key].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
    }

    // The automatic minimum depends on overflow and content regardless of
    // the flex basis. A definite preferred width caps it (Flexbox §4.5).
    private func flexRowMinimum(
        of item: Box,
        width: Double,
        percentagesAreAuto: Bool = false,
        measured: Double? = nil
    ) -> Double {
        if let minimum = item.dimension("min-width", width) { return minimum }
        if item.hasNoAutomaticMinimum { return 0 }
        // A ratio alone fills the row, but contributes nothing while the row itself is measured.
        let filled =
            percentagesAreAuto
            ? nil
            : item.widthFromRatio(
                filling: max(0, width - item.margin.horizontal),
                height: definiteHeight.value
            )
        if let specified = item.dimension("width", width, percentagesAreAuto: percentagesAreAuto) {
            return min(specified, filled ?? minimumContentWidth(of: item, width: width))
        }
        let content = measured ?? filled ?? minimumContentWidth(of: item, width: width)
        return content.layoutUnit(.up, scale: scale)
    }

    fileprivate enum IntrinsicFlexBasis {
        case content
        case minContent
        case maxContent
        case fitContent(limit: String?)

        var isContent: Bool {
            if case .content = self { return true }
            return false
        }
    }

    fileprivate func intrinsicFlexBasis(_ raw: String) -> IntrinsicFlexBasis? {
        let basis = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch basis {
        case "content": return .content
        case "min-content": return .minContent
        case "max-content": return .maxContent
        case "fit-content": return .fitContent(limit: nil)
        default:
            guard basis.hasPrefix("fit-content("), basis.hasSuffix(")") else { return nil }
            let start = basis.index(basis.startIndex, offsetBy: "fit-content(".count)
            let end = basis.index(before: basis.endIndex)
            let limit = basis[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            return limit.isEmpty ? nil : .fitContent(limit: limit)
        }
    }

    private func resolveIntrinsicFlexBasisWidth(
        _ intrinsic: IntrinsicFlexBasis,
        of box: Box,
        available: Double,
        definite: Bool,
        constraint: WidthConstraint
    ) -> Double {
        switch intrinsic {
        case .minContent:
            return minimumContentWidth(of: box, width: available).layoutUnit(.up, scale: scale)
        case .maxContent:
            return intrinsicContentWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                maxContent: true
            ).layoutUnit(.up, scale: scale)
        case .content:
            if constraint == .minContent {
                return minimumContentWidth(of: box, width: available).layoutUnit(.up, scale: scale)
            }
            return intrinsicContentWidth(
                of: box,
                width: available,
                percentagesAreAuto: true,
                maxContent: constraint == .maxContent
            ).layoutUnit(.up, scale: scale)
        case .fitContent(let limit):
            if let limit, definite || !limit.contains("%"),
                let resolved = box.length(limit, available)
            {
                let borderBoxLimit = box.borderBoxLength(resolved, extra: box.extras.width)
                return shrinkToFit(
                    box,
                    width: available,
                    available: borderBoxLimit,
                    percentagesAreAuto: true
                ).layoutUnit(.up, scale: scale)
            }
            switch constraint {
            case .minContent:
                return minimumContentWidth(of: box, width: available).layoutUnit(.up, scale: scale)
            case .maxContent:
                return intrinsicContentWidth(
                    of: box,
                    width: available,
                    percentagesAreAuto: true,
                    maxContent: true
                ).layoutUnit(.up, scale: scale)
            case .available:
                return shrinkToFit(
                    box,
                    width: available,
                    available: max(0, available - box.margin.horizontal),
                    percentagesAreAuto: true
                ).layoutUnit(.up, scale: scale)
            }
        }
    }

    private func wrappedColumnItemMainSize(
        _ item: Box,
        width: Double,
        availableMain: Double
    ) -> Double {
        let properties = flexProperties(of: item)
        let intrinsic = intrinsicFlexBasis(properties.basis)
        let basis = definiteFlexBasis(
            item,
            properties.basis,
            available: availableMain,
            definite: true,
            extra: item.extras.height
        )
        let base: Double
        let baseIsDefinite: Bool
        if let basis {
            base = basis
            baseIsDefinite = true
        } else if intrinsic == nil,
            let explicit = item.dimension("height", availableMain, percentagesAreAuto: false)
        {
            base = max(0, explicit)
            baseIsDefinite = true
        } else {
            layout(
                item,
                width: width,
                forcedWidth: width,
                ignoreSpecifiedHeight: intrinsic != nil
            )
            base = max(0, Double(item.frame.height))
            baseIsDefinite = false
        }
        let limits = item.heightLimits(in: availableMain)
        var minimum = limits.lowerBound
        if item["min-height"].isEmpty || item["min-height"] == "auto",
            !item.hasNoAutomaticMinimum,
            item.dimension("height", availableMain, percentagesAreAuto: false) == nil
        {
            let content: Double
            if baseIsDefinite {
                layout(
                    item,
                    width: width,
                    forcedWidth: width,
                    ignoreSpecifiedHeight: true
                )
                content = max(0, Double(item.frame.height))
            } else {
                content = base
            }
            minimum = min(content, limits.upperBound)
        }
        let hypothetical = min(limits.upperBound, max(minimum, base))
        return hypothetical
            + flexMargin(item, isColumn: true, start: true)
            + flexMargin(item, isColumn: true, start: false)
    }

    private func definiteFlexBasis(
        _ box: Box,
        _ raw: String,
        available: Double,
        definite: Bool,
        extra: Double
    ) -> Double? {
        let basis = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !basis.isEmpty, basis != "auto", intrinsicFlexBasis(basis) == nil,
            definite || !basis.contains("%"),
            let resolved = box.length(basis, available)
        else { return nil }
        return box.borderBoxLength(resolved, extra: extra)
    }

    fileprivate func flexBase(
        _ item: FlexItem,
        basis: Double?,
        intrinsic: IntrinsicFlexBasis?,
        isColumn: Bool,
        mainIsDefinite: Bool,
        availableMain: Double,
        cross: Double,
        height: Double?,
        stretched: Double?,
        fitsContainer: Bool
    ) -> (size: Double, definite: Bool) {
        let box = item.box
        if let basis { return (basis, true) }
        if !isColumn {
            // Shrink factors scale by the full inner base, even when one
            // item alone would overflow the row (Flexbox §9.2 and §9.7).
            if let stretched { return (stretched, false) }
            if let filled = box.widthFromRatio(
                filling: availableMain - box.margin.horizontal,
                height: height
            ),
                intrinsic != nil
                    || box.dimension("width", availableMain, percentagesAreAuto: !mainIsDefinite) == nil
            {
                return (filled, false)
            }
            if let intrinsic {
                let size = resolveIntrinsicFlexBasisWidth(
                    intrinsic,
                    of: box,
                    available: availableMain,
                    definite: mainIsDefinite,
                    constraint: intrinsic.isContent && !fitsContainer ? .maxContent : .available
                )
                return (size, false)
            }
            // The items of a legacy box do not shrink, but wrap at its width.
            return flexWidth(
                of: box,
                width: availableMain,
                percentagesAreAuto: !mainIsDefinite,
                maxContent: !fitsContainer
            )
        }
        if intrinsic == nil,
            let explicit = box.dimension("height", availableMain, percentagesAreAuto: !mainIsDefinite)
        {
            return (max(0, explicit), true)
        }
        // Measure the content without supplying a percentage height basis.
        // The post-flexing main size is definite only if the container is
        // definite or we resolved a definite basis above (Flexbox §9.8).
        layout(
            box,
            width: cross,
            stretch: (item.fillsWidth, false),
            fitContentWidth: item.fitsCrossContent,
            ignoreSpecifiedHeight: intrinsic != nil
        )
        return (max(0, Double(box.frame.height)), false)
    }

    // Nested columns measure descendants again during final layout. Reuse
    // the minimum at the same width for the duration of this layout pass.
    private func columnMinimum(of item: FlexItem, width: Double) -> Double {
        let id = ObjectIdentifier(item.box)
        if let cached = columnMinimums[id], cached.width == width { return cached.height }
        layout(
            item.box,
            width: width,
            stretch: (item.fillsWidth, false),
            fitContentWidth: item.fitsCrossContent
        )
        let height = Double(item.box.frame.height)
        columnMinimums[id] = (width, height)
        return height
    }

    private func flexWidth(of item: Box, width: Double, percentagesAreAuto: Bool, maxContent: Bool)
        -> (
            size: Double, definite: Bool
        )
    {
        if let specified = item.dimension("width", width, percentagesAreAuto: percentagesAreAuto) {
            return (specified, true)
        }
        // The item can resolve its own width against the row. Its descendants
        // depend on the width we are measuring, so their percentages are cyclic
        // until final layout (CSS Sizing §5.2.1).
        let measured = intrinsicContentWidth(
            of: item,
            width: width,
            percentagesAreAuto: true,
            maxContent: maxContent
        )
        // A font advance can fall between layout units. Round each item up in
        // both passes so a max-content row fits the sum of its flex bases.
        return (max(0, measured).layoutUnit(.up, scale: scale), false)
    }

    /// Decomposes the common `flex` shorthand forms. The CSS cascade normally
    /// emits longhands, but retaining this small parser makes layout robust for
    /// a DOM style mutation that still carries an unexpanded shorthand.
    fileprivate func flexComponents(_ shorthand: String) -> (grow: Double, shrink: Double, basis: String) {
        let tokens = splitWhitespace(shorthand)
        guard !tokens.isEmpty else { return (0, 1, "auto") }
        if tokens.count == 1 {
            switch tokens[0].lowercased() {
            case "none": return (0, 0, "auto")
            case "auto": return (1, 1, "auto")
            case "initial": return (0, 1, "auto")
            default:
                if let grow = Double(tokens[0]) { return (max(0, grow), 1, "0%") }
                return (1, 1, tokens[0])
            }
        }
        guard let grow = Double(tokens[0]) else { return (0, 1, "auto") }
        if tokens.count == 2 {
            if let shrink = Double(tokens[1]) { return (max(0, grow), max(0, shrink), "0%") }
            return (max(0, grow), 1, tokens[1])
        }
        let shrink = Double(tokens[1]).map { max(0, $0) } ?? 1
        return (max(0, grow), shrink, tokens.dropFirst(2).joined(separator: " "))
    }

    private func flexPhysicalTrimmedEdges(of box: Box) -> TrimmedEdges {
        guard !box.style.writingModeKind.isVertical else { return [] }
        let trim = box.style.marginTrimKind
        guard !trim.isEmpty else { return [] }
        let rtl = box.style.directionKind.isRTL
        var edges: TrimmedEdges = []
        if trim.contains(.blockStart) { edges.insert(.top) }
        if trim.contains(.blockEnd) { edges.insert(.bottom) }
        if trim.contains(.inlineStart) { edges.insert(rtl ? .right : .left) }
        if trim.contains(.inlineEnd) { edges.insert(rtl ? .left : .right) }
        return edges
    }

    private func applyFlexMarginTrim(
        _ lines: inout [FlexLine],
        containerTrim: TrimmedEdges,
        isColumn: Bool,
        mainRunsReversed: Bool,
        crossReversed: Bool,
        containerWidth: Double
    ) {
        guard !containerTrim.isEmpty, !lines.isEmpty else { return }
        let mainStartEdge: TrimmedEdges = isColumn ? .top : .left
        let mainEndEdge: TrimmedEdges = isColumn ? .bottom : .right
        let crossStartEdge: TrimmedEdges = isColumn ? .left : .top
        let crossEndEdge: TrimmedEdges = isColumn ? .right : .bottom
        let firstCrossLine = crossReversed ? lines.count - 1 : 0
        let lastCrossLine = crossReversed ? 0 : lines.count - 1

        for lineIndex in lines.indices {
            let count = lines[lineIndex].items.count
            guard count > 0 else { continue }
            let trimCrossStart = lineIndex == firstCrossLine && containerTrim.contains(crossStartEdge)
            let trimCrossEnd = lineIndex == lastCrossLine && containerTrim.contains(crossEndEdge)
            let firstMainIndex = mainRunsReversed ? count - 1 : 0
            let lastMainIndex = mainRunsReversed ? 0 : count - 1

            for itemIndex in 0..<count {
                var item = lines[lineIndex].items[itemIndex]
                var edges: TrimmedEdges = []
                if itemIndex == firstMainIndex, containerTrim.contains(mainStartEdge) {
                    edges.insert(mainStartEdge)
                    if !item.mainStartAutoMargin { item.mainStartMargin = 0 }
                }
                if itemIndex == lastMainIndex, containerTrim.contains(mainEndEdge) {
                    edges.insert(mainEndEdge)
                    if !item.mainEndAutoMargin { item.mainEndMargin = 0 }
                }
                if trimCrossStart {
                    edges.insert(crossStartEdge)
                    if !item.crossStartAutoMargin { item.crossStartMargin = 0 }
                }
                if trimCrossEnd {
                    edges.insert(crossEndEdge)
                    if !item.crossEndAutoMargin { item.crossEndMargin = 0 }
                }
                if item.box.trimmedMargins != edges {
                    item.box.trimmedMargins = edges
                    item.box.preparedState = nil
                    prepare(item.box, width: containerWidth)
                }
                lines[lineIndex].items[itemIndex] = item
            }
        }
    }

    fileprivate func makeFlexLines(
        _ items: [FlexItem],
        availableMain: Double,
        gap: Double,
        shouldWrap: Bool,
        trimMainStart: Bool = false,
        trimMainEnd: Bool = false,
        mainRunsReversed: Bool = false
    ) -> [FlexLine] {
        guard shouldWrap, availableMain > 0 else { return [FlexLine(items: items)] }
        func firstTrim(of item: FlexItem) -> Double {
            if mainRunsReversed { return trimMainEnd ? item.mainEndMargin : 0 }
            return trimMainStart ? item.mainStartMargin : 0
        }
        func lastTrim(of item: FlexItem) -> Double {
            if mainRunsReversed { return trimMainStart ? item.mainStartMargin : 0 }
            return trimMainEnd ? item.mainEndMargin : 0
        }
        var result: [FlexLine] = []
        var current: [FlexItem] = []
        var used = 0.0
        for item in items {
            let required = item.outerHypothetical + (current.isEmpty ? 0 : gap)
            if !current.isEmpty, used + required - lastTrim(of: item) > availableMain {
                result.append(FlexLine(items: current))
                current = [item]
                used = item.outerHypothetical - firstTrim(of: item)
            } else {
                if current.isEmpty {
                    used = item.outerHypothetical - firstTrim(of: item)
                } else {
                    used += required
                }
                current.append(item)
            }
        }
        if !current.isEmpty || result.isEmpty { result.append(FlexLine(items: current)) }
        return result
    }

    fileprivate func resolveFlexibleLengths(_ line: inout FlexLine, availableMain: Double, gap: Double) {
        guard !line.items.isEmpty else { return }
        // Flexbox §9.7. Clamped sizes decide whether the line grows or shrinks, and an item that was
        // clamped the other way keeps its size.
        let useGrow = line.occupiedMain(gap: gap, using: \.outerHypothetical) < availableMain
        for index in line.items.indices {
            let item = line.items[index]
            let frozen =
                useGrow
                ? item.grow == 0 || item.base > item.hypothetical
                : item.scaledShrink == 0 || item.base < item.hypothetical
            line.items[index].frozen = frozen
            line.items[index].target = frozen ? item.hypothetical : item.base
        }

        while line.items.contains(where: { !$0.frozen }) {
            let used = line.occupiedMain(gap: gap)
            let free = availableMain - used
            let unfrozen = line.items.indices.filter { !line.items[$0].frozen }
            guard !unfrozen.isEmpty else { break }
            let factor =
                useGrow
                ? unfrozen.reduce(0) { $0 + line.items[$1].grow }
                : unfrozen.reduce(0) { $0 + line.items[$1].scaledShrink }
            if factor <= 0 {
                for index in unfrozen { line.items[index].frozen = true }
                break
            }
            var totalViolation = 0.0
            for index in unfrozen {
                let share =
                    useGrow
                    ? line.items[index].grow / factor
                    : line.items[index].scaledShrink / factor
                let proposed = line.items[index].target + free * share
                let clamped = min(line.items[index].maximum, max(line.items[index].minimum, proposed))
                totalViolation += clamped - proposed
                line.items[index].target = clamped
            }
            if abs(totalViolation) < Self.flexViolationTolerance {
                for index in unfrozen { line.items[index].frozen = true }
            } else if totalViolation > 0 {
                // A positive violation means one or more items were clamped
                // upward at their minimum.  Freeze exactly those items, then
                // redistribute the remaining space among the rest.
                for index in unfrozen
                where abs(line.items[index].target - line.items[index].minimum) < Self.flexViolationTolerance
                {
                    line.items[index].frozen = true
                }
            } else {
                // Likewise, a negative violation identifies max-constrained
                // items.  Leaving them unfrozen would repeat this iteration.
                for index in unfrozen
                where abs(line.items[index].target - line.items[index].maximum) < Self.flexViolationTolerance
                {
                    line.items[index].frozen = true
                }
            }
        }
        // A flex item cannot end up negative even when a malformed style input
        // gives a negative basis.
        for index in line.items.indices { line.items[index].target = max(0, line.items[index].target) }
    }

    fileprivate func layoutFlexItems(
        _ line: inout FlexLine,
        isColumn: Bool,
        containerWidth: Double,
        containerHeight: Double?
    ) {
        var firstDescent = 0.0
        var lastAscent = 0.0
        for index in line.items.indices {
            var item = line.items[index]
            if isColumn {
                // An indefinite content basis was measured at this width.
                // Preserve the measurement unless flexing changed the size,
                // established a percentage basis or could transfer a ratio.
                if item.mainIsDefinite || item.target != item.base || item.box.preferredRatio != nil {
                    layout(
                        item.box,
                        width: containerWidth,
                        stretch: (item.fillsWidth, false),
                        fitContentWidth: item.fitsCrossContent,
                        forcedHeight: item.target,
                        forcedHeightIsDefinite: item.mainIsDefinite
                    )
                }
                item.cross = item.box.frame.width
            } else {
                layout(item.box, width: item.target, height: containerHeight, forcedWidth: item.target)
                item.cross = item.box.frame.height
            }
            line.cross = max(line.cross, item.crossStartMargin + item.cross + item.crossEndMargin)
            if !isColumn, !item.crossStartAutoMargin, !item.crossEndAutoMargin {
                let position = BoxAlignment(item.alignment).kind
                if position == .baseline || position == .firstBaseline {
                    // An empty item's baseline is synthesized from its bottom border edge.
                    let baseline = item.box.firstBaseline ?? item.cross
                    item.baseline = baseline
                    item.isLastBaseline = false
                    line.baseline = max(line.baseline, item.crossStartMargin + baseline)
                    firstDescent = max(firstDescent, item.cross - baseline + item.crossEndMargin)
                } else if position == .lastBaseline {
                    let baseline = item.box.lastBaseline ?? item.cross
                    item.baseline = baseline
                    item.isLastBaseline = true
                    lastAscent = max(lastAscent, item.crossStartMargin + baseline)
                    line.lastBaselineFromEnd = max(
                        line.lastBaselineFromEnd,
                        item.cross - baseline + item.crossEndMargin
                    )
                }
            }
            line.items[index] = item
        }
        line.cross = max(line.cross, max(line.baseline + firstDescent, lastAscent + line.lastBaselineFromEnd))
    }

    fileprivate func distributeFlexLines(
        _ lines: inout [FlexLine],
        box: Box,
        isColumn: Bool,
        wraps: Bool,
        usedCross: Double,
        gap: Double,
        reverse: Bool
    ) {
        guard !lines.isEmpty else { return }
        // The line of a container that cannot wrap has the entire inner cross
        // size. `align-content` distributes the lines of one that can, even if
        // there is only one, while `align-items` places items within a line.
        if !wraps {
            lines[0].cross = usedCross
            lines[0].crossStart = 0
            return
        }
        var free = usedCross - trackTotal(lines.map(\.cross), gap: gap)
        // `normal` computes to stretch for a flex container. The cascade keeps
        // that initial value explicit, so recognize both spellings here.
        let rawAlignment = box["align-content"]
        let alignment = BoxAlignment(rawAlignment)
        if free > 0, alignment.position.isEmpty || alignment.kind == .normal || alignment.kind == .stretch {
            let extra = free / Double(lines.count)
            for index in lines.indices { lines[index].cross += extra }
            free = 0
        }
        let isRightToLeftColumn = isColumn && box.directionKind.isRTL
        let runsReversed = reverse != isRightToLeftColumn
        let distribution = flexDistribution(
            rawAlignment,
            free: free,
            count: lines.count,
            gap: gap,
            isReversed: runsReversed,
            isRightToLeft: isRightToLeftColumn
        )
        var cursor = distribution.start
        for index in runsReversed ? Array(lines.indices.reversed()) : Array(lines.indices) {
            lines[index].crossStart = cursor
            cursor += lines[index].cross + distribution.gap
        }
    }

    /// Distributes lines or items from the left or the top. A reversed axis starts at the other side,
    /// except for the values that name a side of the container. In a right-to-left row, `start`
    /// and `end` and their `self-` forms name the right and the left side.
    private func flexDistribution(
        _ rawAlignment: String,
        free: Double,
        count: Int,
        gap: Double,
        isReversed: Bool,
        isRightToLeft: Bool = false
    ) -> (start: Double, gap: Double) {
        let (start, spacing) = Self.distributeContent(
            rawAlignment,
            free: free,
            count: count,
            baseGap: gap
        )
        let alignment = BoxAlignment(rawAlignment)
        if isRightToLeft {
            if free < 0,
                alignment.isSafe || alignment.kind == .spaceAround
                    || alignment.kind == .spaceEvenly
            {
                return (free, spacing)
            }
            switch alignment.kind {
            case .start, .end, .selfStart, .selfEnd:
                return (free - start, spacing)
            case .left, .right:
                return (start, spacing)
            default:
                break
            }
        }
        guard isReversed, !alignment.ignoresReversal(free: free) else {
            return (start, spacing)
        }
        return (free - start - Double(count - 1) * (spacing - gap), spacing)
    }

    fileprivate func positionFlexItems(
        _ line: inout FlexLine,
        box: Box,
        isColumn: Bool,
        reverse: Bool,
        availableMain: Double,
        containerWidth: Double,
        containerHeight: Double?,
        lineCrossStart: Double,
        lineCrossSize: Double,
        gap: Double
    ) {
        guard !line.items.isEmpty else { return }
        let containerRTL = box.directionKind.isRTL
        let isCrossReversed = box.flexWrapKind.isReversed
        let crossRunsReversed = isColumn ? (isCrossReversed != containerRTL) : isCrossReversed
        let autoMargins = line.items.reduce(0) {
            $0 + ($1.mainStartAutoMargin ? 1 : 0) + ($1.mainEndAutoMargin ? 1 : 0)
        }
        let occupied = line.occupiedMain(gap: gap)
        let remaining = availableMain - occupied
        if autoMargins > 0, remaining > 0 {
            let share = remaining / Double(autoMargins)
            for index in line.items.indices {
                if line.items[index].mainStartAutoMargin { line.items[index].mainStartMargin = share }
                if line.items[index].mainEndAutoMargin { line.items[index].mainEndMargin = share }
            }
        }
        // Flexbox §5.1. A row's main axis follows the inline direction, so a right-to-left row
        // starts at the right edge and `row-reverse` starts at the left one. Positions run from
        // the left, which makes the axis physically reversed when exactly one of them applies.
        let isRightToLeftRow = !isColumn && containerRTL
        let runsRightToLeft = reverse != isRightToLeftRow
        let distribution = flexDistribution(
            box["justify-content"],
            free: availableMain - line.occupiedMain(gap: gap),
            count: line.items.count,
            gap: gap,
            isReversed: runsRightToLeft,
            isRightToLeft: isRightToLeftRow
        )
        var cursor = distribution.start
        let sequence = runsRightToLeft ? Array(line.items.indices.reversed()) : Array(line.items.indices)
        for index in sequence {
            var item = line.items[index]
            cursor += item.mainStartMargin
            let alignment = BoxAlignment(item.alignment)
            if !item.crossStartAutoMargin, !item.crossEndAutoMargin,
                item.baseline == nil,
                alignment.kind == .stretch,
                item.box.isAutomatic(isColumn ? "width" : "height")
            {
                // Flexbox §9.4: the item's own limits still apply when it stretches.
                let limits =
                    isColumn
                    ? item.box.widthLimits(in: containerWidth) : item.box.heightLimits(in: containerHeight)
                let stretched = max(0, lineCrossSize - item.crossStartMargin - item.crossEndMargin)
                let forced = max(limits.lowerBound, min(stretched, limits.upperBound))
                if isColumn {
                    if forced != item.cross {
                        // The container also resolves percentage padding and margins.
                        layout(
                            item.box,
                            width: containerWidth,
                            forcedWidth: forced,
                            forcedHeight: item.target,
                            forcedHeightIsDefinite: item.mainIsDefinite
                        )
                        item.cross = Double(item.box.frame.width)
                    }
                } else if item.box.reuseLayoutIfPossible(atHeight: forced) {
                    item.cross = Double(item.box.frame.height)
                } else {
                    layout(
                        item.box,
                        width: item.target,
                        height: forced,
                        forcedWidth: item.target,
                        forcedHeight: forced
                    )
                    item.cross = Double(item.box.frame.height)
                }
            }

            let free = lineCrossSize - item.cross - item.crossStartMargin - item.crossEndMargin
            let crossBase = lineCrossStart + item.crossStartMargin
            var crossOffset = crossBase
            if item.crossStartAutoMargin || item.crossEndAutoMargin {
                if free > 0 {
                    let autoCount = (item.crossStartAutoMargin ? 1 : 0) + (item.crossEndAutoMargin ? 1 : 0)
                    let share = free / Double(autoCount)
                    if item.crossStartAutoMargin { crossOffset += share }
                } else if crossRunsReversed {
                    crossOffset += free
                }
            } else if let baseline = item.baseline {
                if item.isLastBaseline {
                    crossOffset = lineCrossStart + lineCrossSize - line.lastBaselineFromEnd - baseline
                } else {
                    crossOffset = lineCrossStart + line.baseline - baseline
                }
            } else if isColumn {
                crossOffset += horizontalCrossOffset(
                    alignment,
                    free: free,
                    containerRTL: containerRTL,
                    itemRTL: item.box.directionKind.isRTL,
                    crossRunsReversed: crossRunsReversed
                )
            } else {
                let crossSpace = alignment.isSafe ? max(0, free) : free
                if [.end, .flexEnd, .selfEnd, .lastBaseline].contains(alignment.kind) {
                    crossOffset += crossSpace
                } else if alignment.kind == .center {
                    crossOffset += crossSpace / 2
                }
                // Flexbox §8.3. The cross axis of a container with `wrap-reverse` starts at the other side.
                if isCrossReversed, !alignment.ignoresReversal(free: free) {
                    crossOffset = crossBase + free - (crossOffset - crossBase)
                }
            }

            let mainOrigin = cursor
            if isColumn {
                item.box.frame.origin = CGPoint(x: crossOffset, y: mainOrigin)
            } else {
                item.box.frame.origin = CGPoint(x: mainOrigin, y: crossOffset)
            }
            line.items[index] = item
            cursor += item.target + item.mainEndMargin + distribution.gap
        }
    }

    private func horizontalCrossOffset(
        _ alignment: BoxAlignment,
        free: Double,
        containerRTL: Bool,
        itemRTL: Bool,
        crossRunsReversed: Bool
    ) -> Double {
        if alignment.isSafe, free < 0 {
            return containerRTL ? free : 0
        }
        switch alignment.kind {
        case .flexStart, .normal, .stretch, .baseline, .firstBaseline:
            return crossRunsReversed ? free : 0
        case .flexEnd, .lastBaseline:
            return crossRunsReversed ? 0 : free
        case .start:
            return containerRTL ? free : 0
        case .end:
            return containerRTL ? 0 : free
        case .selfStart:
            return itemRTL ? free : 0
        case .selfEnd:
            return itemRTL ? 0 : free
        case .left:
            return 0
        case .right:
            return free
        case .center:
            return free / 2
        default:
            return crossRunsReversed ? free : 0
        }
    }

    fileprivate func exportedFirstBaseline(from lines: [FlexLine], in box: Box, isColumn: Bool) -> Double? {
        guard let line = lines.first, let startmost = line.items.first else { return nil }
        let contentBaseline: Double
        if !isColumn, line.items.contains(where: { $0.baseline != nil && !$0.isLastBaseline }) {
            contentBaseline = line.crossStart + line.baseline
        } else {
            let itemBaseline = startmost.box.firstBaseline ?? startmost.box.frame.height
            contentBaseline = startmost.box.frame.minY + itemBaseline
        }
        return box.border.top + box.padding.top + contentBaseline
    }

    fileprivate func exportedLastBaseline(from lines: [FlexLine], in box: Box, isColumn: Bool) -> Double? {
        guard let line = lines.last, let endmost = line.items.last else { return nil }
        let contentBaseline: Double
        if !isColumn, line.items.contains(where: { $0.isLastBaseline && $0.baseline != nil }) {
            contentBaseline = line.crossStart + line.cross - line.lastBaselineFromEnd
        } else {
            let itemBaseline = endmost.box.lastBaseline ?? endmost.box.frame.height
            contentBaseline = endmost.box.frame.minY + itemBaseline
        }
        return box.border.top + box.padding.top + contentBaseline
    }

}
