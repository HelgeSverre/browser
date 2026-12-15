import CoreGraphics
import DOM

/// CSS Flexbox Level 1 layout for a single flex formatting context.
///
/// The surrounding `Engine` owns construction of `Box` values and block
/// layout. This extension deliberately keeps flex-specific state ephemeral so
/// that a box can be laid out again after a style or viewport change.
extension Engine {
    func flex(_ box: Box, width: Double, height: Double?) -> Double {
        let direction = normalizedFlexDirection(box["flex-direction"])
        let isColumn = direction == "column" || direction == "column-reverse"
        let isReverse = direction == "row-reverse" || direction == "column-reverse"
        let availableMain = max(0, isColumn ? (height ?? 0) : width)
        let availableCross = max(0, isColumn ? width : (height ?? 0))
        let definiteCross = isColumn ? true : height != nil
        let gap = flexGap(box, mainIsVertical: isColumn, mainBasis: availableMain)

        var items = box.flow
            .filter { !$0.outOfFlow }
            .enumerated()
            .map { FlexItem(box: $0.element, sourceIndex: $0.offset) }
            .sorted {
                let left = flexNumber($0.box["order"], default: 0)
                let right = flexNumber($1.box["order"], default: 0)
                return left == right ? $0.sourceIndex < $1.sourceIndex : left < right
            }

        for index in items.indices {
            prepare(items[index].box, width: width)
            items[index].mainStartMargin = flexMargin(items[index].box, isColumn: isColumn, start: true)
            items[index].mainEndMargin = flexMargin(items[index].box, isColumn: isColumn, start: false)
            items[index].crossStartMargin = flexMargin(items[index].box, isColumn: !isColumn, start: true)
            items[index].crossEndMargin = flexMargin(items[index].box, isColumn: !isColumn, start: false)
            items[index].mainStartAutoMargin = flexAutoMargin(items[index].box, isColumn: isColumn, start: true)
            items[index].mainEndAutoMargin = flexAutoMargin(items[index].box, isColumn: isColumn, start: false)
            items[index].crossStartAutoMargin = flexAutoMargin(items[index].box, isColumn: !isColumn, start: true)
            items[index].crossEndAutoMargin = flexAutoMargin(items[index].box, isColumn: !isColumn, start: false)
            let shorthand = flexComponents(items[index].box["flex"])
            items[index].grow = max(0, flexNumber(
                items[index].box["flex-grow"], default: shorthand.grow
            ))
            items[index].shrink = max(0, flexNumber(
                items[index].box["flex-shrink"], default: shorthand.shrink
            ))
            items[index].base = flexBase(
                items[index].box,
                basis: items[index].box["flex-basis"].isEmpty ? shorthand.basis : items[index].box["flex-basis"],
                isColumn: isColumn,
                availableMain: availableMain,
                cross: availableCross
            )
            items[index].minimum = flexLimit(items[index].box, isColumn: isColumn, name: "min", basis: availableMain) ?? 0
            items[index].maximum = flexLimit(items[index].box, isColumn: isColumn, name: "max", basis: availableMain) ?? .greatestFiniteMagnitude
            items[index].hypothetical = min(items[index].maximum, max(items[index].minimum, items[index].base))
        }

        let wrap = box["flex-wrap"].lowercased()
        let shouldWrap = wrap == "wrap" || wrap == "wrap-reverse"
        var lines = makeFlexLines(items, availableMain: availableMain, gap: gap, shouldWrap: shouldWrap)
        let hasDefiniteMain = isColumn ? height != nil : true
        for lineIndex in lines.indices {
            resolveFlexibleLengths(&lines[lineIndex], availableMain: availableMain, gap: gap, definite: hasDefiniteMain)
            layoutFlexItems(&lines[lineIndex], isColumn: isColumn, containerWidth: width, containerHeight: height)
            lines[lineIndex].cross = flexLineCrossSize(lines[lineIndex], isColumn: isColumn)
        }

        let naturalCross = lines.reduce(0) { $0 + $1.cross } + Double(max(0, lines.count - 1)) * flexCrossGap(box, mainIsVertical: isColumn, crossBasis: availableCross)
        let usedCross = definiteCross ? availableCross : naturalCross
        distributeFlexLines(
            &lines,
            box: box,
            usedCross: usedCross,
            gap: flexCrossGap(box, mainIsVertical: isColumn, crossBasis: availableCross),
            reverse: wrap == "wrap-reverse"
        )

        for lineIndex in lines.indices {
            positionFlexItems(
                &lines[lineIndex],
                box: box,
                isColumn: isColumn,
                reverse: isReverse,
                availableMain: availableMain,
                lineCrossStart: lines[lineIndex].crossStart,
                lineCrossSize: lines[lineIndex].cross,
                gap: gap
            )
        }

        return isColumn ? max(0, height ?? totalFlexMain(lines, gap: gap)) : usedCross
    }
}

private extension Engine {
    struct FlexItem {
        let box: Box
        let sourceIndex: Int
        var base = 0.0
        var hypothetical = 0.0
        var target = 0.0
        var minimum = 0.0
        var maximum = Double.greatestFiniteMagnitude
        var grow = 0.0
        var shrink = 1.0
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

        var outerHypothetical: Double { hypothetical + mainStartMargin + mainEndMargin }
        var outerTarget: Double { target + mainStartMargin + mainEndMargin }
    }

    struct FlexLine {
        var items: [FlexItem]
        var cross = 0.0
        var crossStart = 0.0
    }

    func normalizedFlexDirection(_ value: String) -> String {
        switch value.lowercased() {
        case "row-reverse", "column", "column-reverse": return value.lowercased()
        default: return "row"
        }
    }

    func flexNumber(_ value: String, default defaultValue: Double) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(trimmed) ?? defaultValue
    }

    func flexGap(_ box: Box, mainIsVertical: Bool, mainBasis: Double) -> Double {
        let property = mainIsVertical ? "row-gap" : "column-gap"
        return box.value(property, mainBasis) ?? box.value("gap", mainBasis) ?? 0
    }

    func flexCrossGap(_ box: Box, mainIsVertical: Bool, crossBasis: Double) -> Double {
        let property = mainIsVertical ? "column-gap" : "row-gap"
        return box.value(property, crossBasis) ?? box.value("gap", crossBasis) ?? 0
    }

    func flexMargin(_ box: Box, isColumn: Bool, start: Bool) -> Double {
        let key: String
        if isColumn { key = start ? "margin-top" : "margin-bottom" }
        else { key = start ? "margin-left" : "margin-right" }
        return box[key].lowercased() == "auto" ? 0 : (isColumn ? (start ? box.margin.top : box.margin.bottom) : (start ? box.margin.left : box.margin.right))
    }

    func flexAutoMargin(_ box: Box, isColumn: Bool, start: Bool) -> Bool {
        let key: String
        if isColumn { key = start ? "margin-top" : "margin-bottom" }
        else { key = start ? "margin-left" : "margin-right" }
        return box[key].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
    }

    func flexLimit(_ box: Box, isColumn: Bool, name: String, basis: Double) -> Double? {
        let property = "\(name)-\(isColumn ? "height" : "width")"
        let value = box[property]
        guard !value.isEmpty, value.lowercased() != "none", value.lowercased() != "auto" else { return nil }
        return box.length(value, basis)
    }

    func flexBase(_ box: Box, basis rawBasis: String, isColumn: Bool, availableMain: Double, cross: Double) -> Double {
        let basis = rawBasis.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !basis.isEmpty, basis != "auto", basis != "content" {
            if let resolved = box.length(basis, availableMain) { return max(0, resolved) }
        }
        let mainName = isColumn ? "height" : "width"
        if let explicit = box.value(mainName, availableMain) { return max(0, explicit) }
        // `intrinsic` returns the border-box width. This is a useful and stable
        // approximation for automatic bases until independent intrinsic sizing
        // becomes available for the block axis.
        if isColumn {
            layout(box, width: max(0, cross))
            return max(0, Double(box.frame.height))
        }
        if box.node.tag == "#text" { return flexTextWidth(box) }
        return max(0, intrinsic(box, width: availableMain))
    }

    /// Decomposes the common `flex` shorthand forms. The CSS cascade normally
    /// emits longhands, but retaining this small parser makes layout robust for
    /// a DOM style mutation that still carries an unexpanded shorthand.
    func flexComponents(_ shorthand: String) -> (grow: Double, shrink: Double, basis: String) {
        let tokens = shorthand.split(whereSeparator: \.isWhitespace).map(String.init)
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

    func makeFlexLines(_ items: [FlexItem], availableMain: Double, gap: Double, shouldWrap: Bool) -> [FlexLine] {
        guard shouldWrap, availableMain > 0 else { return [FlexLine(items: items)] }
        var result: [FlexLine] = []
        var current: [FlexItem] = []
        var used = 0.0
        for item in items {
            let required = item.outerHypothetical + (current.isEmpty ? 0 : gap)
            if !current.isEmpty, used + required > availableMain {
                result.append(FlexLine(items: current))
                current = [item]
                used = item.outerHypothetical
            } else {
                current.append(item)
                used += required
            }
        }
        if !current.isEmpty || result.isEmpty { result.append(FlexLine(items: current)) }
        return result
    }

    func resolveFlexibleLengths(_ line: inout FlexLine, availableMain: Double, gap: Double, definite: Bool) {
        guard !line.items.isEmpty else { return }
        let initialOuter = line.items.reduce(0) { $0 + $1.base + $1.mainStartMargin + $1.mainEndMargin } + Double(line.items.count - 1) * gap
        let useGrow = initialOuter < availableMain
        for index in line.items.indices {
            line.items[index].target = line.items[index].base
            line.items[index].frozen = (useGrow && line.items[index].grow == 0) || (!useGrow && line.items[index].shrink == 0)
        }

        while line.items.contains(where: { !$0.frozen }) {
            let used = line.items.reduce(0) { $0 + $1.target + $1.mainStartMargin + $1.mainEndMargin } + Double(line.items.count - 1) * gap
            let free = availableMain - used
            let unfrozen = line.items.indices.filter { !line.items[$0].frozen }
            guard !unfrozen.isEmpty else { break }
            let factor = useGrow
                ? unfrozen.reduce(0) { $0 + line.items[$1].grow }
                : unfrozen.reduce(0) { $0 + line.items[$1].shrink * line.items[$1].base }
            if factor <= 0 {
                for index in unfrozen { line.items[index].frozen = true }
                break
            }
            var totalViolation = 0.0
            for index in unfrozen {
                let share = useGrow
                    ? line.items[index].grow / factor
                    : (line.items[index].shrink * line.items[index].base) / factor
                let proposed = line.items[index].target + free * share
                let clamped = min(line.items[index].maximum, max(line.items[index].minimum, proposed))
                totalViolation += clamped - proposed
                line.items[index].target = clamped
            }
            if abs(totalViolation) < 0.000_001 {
                for index in unfrozen { line.items[index].frozen = true }
            } else if totalViolation > 0 {
                // A positive violation means one or more items were clamped
                // upward at their minimum.  Freeze exactly those items, then
                // redistribute the remaining space among the rest.
                for index in unfrozen where abs(line.items[index].target - line.items[index].minimum) < 0.000_001 {
                    line.items[index].frozen = true
                }
            } else {
                // Likewise, a negative violation identifies max-constrained
                // items.  Leaving them unfrozen would repeat this iteration.
                for index in unfrozen where abs(line.items[index].target - line.items[index].maximum) < 0.000_001 {
                    line.items[index].frozen = true
                }
            }
        }
        // A flex item cannot end up negative even when a malformed style input
        // gives a negative basis.
        for index in line.items.indices { line.items[index].target = max(0, line.items[index].target) }
        _ = definite
    }

    func layoutFlexItems(_ line: inout FlexLine, isColumn: Bool, containerWidth: Double, containerHeight: Double?) {
        for index in line.items.indices {
            let item = line.items[index]
            if isColumn {
                layout(item.box, width: containerWidth, height: item.target, forcedHeight: item.target)
                line.items[index].cross = Double(item.box.frame.width)
            } else {
                layout(item.box, width: item.target, height: containerHeight, forcedWidth: item.target)
                line.items[index].cross = Double(item.box.frame.height)
            }
        }
    }

    func flexLineCrossSize(_ line: FlexLine, isColumn: Bool) -> Double {
        line.items.reduce(0) { partial, item in
            max(partial, item.cross + item.crossStartMargin + item.crossEndMargin)
        }
    }

    func distributeFlexLines(_ lines: inout [FlexLine], box: Box, usedCross: Double, gap: Double, reverse: Bool) {
        guard !lines.isEmpty else { return }
        // A single flex line has the flex container's entire inner cross size.
        // `align-content` distributes a set of lines, while `align-items`
        // places items within this one line.
        if lines.count == 1 {
            lines[0].cross = usedCross
            lines[0].crossStart = 0
            return
        }
        let occupied = lines.reduce(0) { $0 + $1.cross } + Double(lines.count - 1) * gap
        let free = max(0, usedCross - occupied)
        // `normal` computes to stretch for a flex container. The cascade keeps
        // that initial value explicit, so recognize both spellings here.
        let rawAlignment = box["align-content"].lowercased()
        let alignment = rawAlignment.isEmpty || rawAlignment == "normal" ? "stretch" : rawAlignment
        var start = 0.0
        var distributedGap = gap
        if lines.count > 1 {
            switch alignment {
            case "end", "flex-end": start = free
            case "center": start = free / 2
            case "space-between": distributedGap += free / Double(lines.count - 1)
            case "space-around":
                distributedGap += free / Double(lines.count)
                start = distributedGap / 2
            case "space-evenly":
                distributedGap += free / Double(lines.count + 1)
                start = distributedGap
            case "stretch":
                let extra = free / Double(lines.count)
                for index in lines.indices { lines[index].cross += extra }
            default: break
            }
        } else if alignment == "end" || alignment == "flex-end" { start = free }
        else if alignment == "center" { start = free / 2 }

        var cursor = start
        for index in lines.indices {
            lines[index].crossStart = cursor
            cursor += lines[index].cross + distributedGap
        }
        if reverse {
            for index in lines.indices {
                lines[index].crossStart = usedCross - lines[index].crossStart - lines[index].cross
            }
        }
    }

    func positionFlexItems(
        _ line: inout FlexLine,
        box: Box,
        isColumn: Bool,
        reverse: Bool,
        availableMain: Double,
        lineCrossStart: Double,
        lineCrossSize: Double,
        gap: Double
    ) {
        guard !line.items.isEmpty else { return }
        let autoMargins = line.items.reduce(0) { $0 + ($1.mainStartAutoMargin ? 1 : 0) + ($1.mainEndAutoMargin ? 1 : 0) }
        let occupied = line.items.reduce(0) { $0 + $1.outerTarget } + Double(line.items.count - 1) * gap
        let remaining = availableMain - occupied
        if autoMargins > 0, remaining > 0 {
            let share = remaining / Double(autoMargins)
            for index in line.items.indices {
                if line.items[index].mainStartAutoMargin { line.items[index].mainStartMargin = share }
                if line.items[index].mainEndAutoMargin { line.items[index].mainEndMargin = share }
            }
        }
        let recalculated = line.items.reduce(0) { $0 + $1.outerTarget } + Double(line.items.count - 1) * gap
        let free = max(0, availableMain - recalculated)
        let distribution = flexMainDistribution(box["justify-content"], free: free, count: line.items.count, baseGap: gap)
        var cursor = distribution.start
        let sequence = reverse ? Array(line.items.indices.reversed()) : Array(line.items.indices)
        for index in sequence {
            var item = line.items[index]
            cursor += item.mainStartMargin
            let crossSpace = lineCrossSize - item.cross - item.crossStartMargin - item.crossEndMargin
            let alignment = (item.box["align-self"].isEmpty || item.box["align-self"] == "auto") ? box["align-items"] : item.box["align-self"]
            // CSS Align's initial `normal` behaves as `stretch` for ordinary
            // flex items. Stylesheet defaults may retain either spelling.
            let rawItemAlignment = alignment.lowercased()
            let normalAlignment = rawItemAlignment.isEmpty || rawItemAlignment == "normal" ? "stretch" : rawItemAlignment
            var crossOffset = lineCrossStart + item.crossStartMargin
            if item.crossStartAutoMargin || item.crossEndAutoMargin {
                let autoCount = (item.crossStartAutoMargin ? 1 : 0) + (item.crossEndAutoMargin ? 1 : 0)
                if crossSpace > 0 {
                    let share = crossSpace / Double(autoCount)
                    if item.crossStartAutoMargin { crossOffset += share }
                }
            } else if normalAlignment == "end" || normalAlignment == "flex-end" || normalAlignment == "self-end" {
                crossOffset += max(0, crossSpace)
            } else if normalAlignment == "center" {
                crossOffset += max(0, crossSpace) / 2
            } else if normalAlignment == "stretch", item.box[isColumn ? "width" : "height"].isEmpty || item.box[isColumn ? "width" : "height"] == "auto" {
                let forced = max(0, lineCrossSize - item.crossStartMargin - item.crossEndMargin)
                if isColumn {
                    // Re-layout the cross size while preserving the resolved
                    // main size. Without the forced height, an automatic
                    // block child would lose the flexed column height here.
                    layout(item.box, width: forced, height: item.target, forcedWidth: forced, forcedHeight: item.target)
                    item.cross = Double(item.box.frame.width)
                } else {
                    layout(item.box, width: item.target, height: forced, forcedWidth: item.target, forcedHeight: forced)
                    item.cross = Double(item.box.frame.height)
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

    func flexMainDistribution(_ raw: String, free: Double, count: Int, baseGap: Double) -> (start: Double, gap: Double) {
        let value = raw.isEmpty ? "start" : raw.lowercased()
        switch value {
        case "end", "flex-end": return (free, baseGap)
        case "center": return (free / 2, baseGap)
        case "space-between" where count > 1: return (0, baseGap + free / Double(count - 1))
        case "space-around":
            let extra = free / Double(count)
            return (extra / 2, baseGap + extra)
        case "space-evenly":
            let extra = free / Double(count + 1)
            return (extra, baseGap + extra)
        default: return (0, baseGap)
        }
    }

    func totalFlexMain(_ lines: [FlexLine], gap: Double) -> Double {
        lines.map { line in
            line.items.reduce(0) { $0 + $1.outerTarget } + Double(max(0, line.items.count - 1)) * gap
        }.max() ?? 0
    }
}
