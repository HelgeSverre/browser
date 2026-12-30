import CSS
import CoreGraphics
import DOM
import Foundation

/// CSS Scroll Snap 1 §5.1 axis value for `scroll-snap-type`.
package enum ScrollSnapAxis: Equatable, Sendable {
    case none
    case x
    case y
    case block
    case inline
    case both
    case pair
}

/// CSS Scroll Snap 1 §5.1 strictness value for `scroll-snap-type`.
package enum ScrollSnapStrictness: Equatable, Sendable {
    case proximity
    case mandatory
}

/// Parsed CSS `scroll-snap-type` property.
package struct ScrollSnapType: Equatable, Sendable {
    package static let none = ScrollSnapType(axis: .none, strictness: .proximity)

    package let axis: ScrollSnapAxis
    package let strictness: ScrollSnapStrictness

    package init(axis: ScrollSnapAxis, strictness: ScrollSnapStrictness) {
        self.axis = axis
        self.strictness = strictness
    }

    package init(_ raw: String) {
        let tokens = splitWhitespace(raw.lowercased())
        guard !tokens.isEmpty, tokens.count <= 2 else {
            self = .none
            return
        }
        let axis: ScrollSnapAxis
        switch tokens[0] {
        case "x": axis = .x
        case "y": axis = .y
        case "block": axis = .block
        case "inline": axis = .inline
        case "both": axis = .both
        case "pair": axis = .pair
        default:
            self = .none
            return
        }
        let strictness: ScrollSnapStrictness
        if tokens.count == 2 {
            switch tokens[1] {
            case "mandatory": strictness = .mandatory
            case "proximity": strictness = .proximity
            default:
                self = .none
                return
            }
        } else {
            // CSS Scroll Snap 1 §5.1: omitted strictness defaults to `proximity`.
            strictness = .proximity
        }
        self.axis = axis
        self.strictness = strictness
    }

    package var isActive: Bool { axis != .none }

    package func snapsX(writingMode: String = "") -> Bool {
        let vertical = Self.isVerticalWritingMode(writingMode)
        return switch axis {
        case .x, .both, .pair: true
        case .inline: !vertical
        case .block: vertical
        case .y, .none: false
        }
    }

    package func snapsY(writingMode: String = "") -> Bool {
        let vertical = Self.isVerticalWritingMode(writingMode)
        return switch axis {
        case .y, .both, .pair: true
        case .block: !vertical
        case .inline: vertical
        case .x, .none: false
        }
    }

    fileprivate static func isVerticalWritingMode(_ value: String) -> Bool {
        WritingMode(value).isVertical
    }
}

/// CSS Scroll Snap 1 §6.1 alignment keyword for `scroll-snap-align`.
package enum ScrollSnapAlignment: Equatable, Sendable {
    case none
    case start
    case end
    case center

    init?(keyword: String) {
        switch keyword {
        case "none": self = .none
        case "start": self = .start
        case "end": self = .end
        case "center": self = .center
        default: return nil
        }
    }
}

/// Parsed CSS `scroll-snap-align` property (`<block> <inline>?`).
package struct ScrollSnapAlign: Equatable, Sendable {
    package static let none = ScrollSnapAlign(block: .none, inline: .none)

    package let block: ScrollSnapAlignment
    package let inline: ScrollSnapAlignment

    package init(block: ScrollSnapAlignment, inline: ScrollSnapAlignment) {
        self.block = block
        self.inline = inline
    }

    package init(_ raw: String) {
        let tokens = splitWhitespace(raw.lowercased())
        guard (1...2).contains(tokens.count),
            let first = ScrollSnapAlignment(keyword: tokens[0])
        else {
            self = .none
            return
        }
        let second = tokens.count == 2 ? ScrollSnapAlignment(keyword: tokens[1]) : first
        guard let second else {
            self = .none
            return
        }
        self.block = first
        self.inline = second
    }

    package func horizontal(writingMode: String = "") -> ScrollSnapAlignment {
        ScrollSnapType.isVerticalWritingMode(writingMode) ? block : inline
    }

    package func vertical(writingMode: String = "") -> ScrollSnapAlignment {
        ScrollSnapType.isVerticalWritingMode(writingMode) ? inline : block
    }
}

/// Parsed CSS `scroll-snap-stop` property.
package enum ScrollSnapStop: Equatable, Sendable {
    case normal
    case always

    package init(_ raw: String) {
        self =
            raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "always" ? .always : .normal
    }
}

/// A resolved snap stop offset (or covering range for snap areas larger than the snapport)
/// along a single scroll axis.
struct ScrollSnapTarget: Equatable {
    let offset: Double
    let minOffset: Double
    let maxOffset: Double
    let always: Bool

    var isCovering: Bool { maxOffset > minOffset + 1e-4 }

    init(offset: Double, always: Bool) {
        self.offset = offset
        self.minOffset = offset
        self.maxOffset = offset
        self.always = always
    }

    init(offset: Double, minOffset: Double, maxOffset: Double, always: Bool) {
        self.offset = offset
        self.minOffset = min(minOffset, maxOffset)
        self.maxOffset = max(minOffset, maxOffset)
        self.always = always
    }

    func clamped(lower: Double, upper: Double) -> ScrollSnapTarget {
        func clamp(_ value: Double) -> Double {
            let finite = value.isFinite ? value : 0
            return min(upper, max(lower, finite))
        }
        return ScrollSnapTarget(
            offset: clamp(offset),
            minOffset: clamp(minOffset),
            maxOffset: clamp(maxOffset),
            always: always
        )
    }

    func nearest(to value: Double) -> Double {
        min(maxOffset, max(minOffset, value))
    }

    func snapPoint(for proposed: Double, from: Double) -> Double {
        guard isCovering else { return offset }
        // Any offset inside the covering range is itself a valid snap position.
        if proposed >= minOffset - 1e-4 && proposed <= maxOffset + 1e-4 {
            return proposed
        }
        // When scrolling out from inside the covering range, snap to the nearest covering boundary
        // rather than jumping back to the opposite alignment edge.
        if from >= minOffset - 1e-4 && from <= maxOffset + 1e-4 {
            return nearest(to: proposed)
        }
        // When approaching from outside the covering range, use the element's declared alignment.
        return offset
    }

    func distance(to value: Double) -> Double {
        abs(nearest(to: value) - value)
    }

    func intersected(withVisible span: ClosedRange<Double>, hasPositiveSpan: Bool) -> ScrollSnapTarget? {
        let eps = hasPositiveSpan ? 1e-4 : -1e-4
        let lo = max(minOffset, span.lowerBound + eps)
        let hi = min(maxOffset, span.upperBound - eps)
        guard lo <= hi else { return nil }
        return ScrollSnapTarget(
            offset: min(hi, max(lo, offset)),
            minOffset: lo,
            maxOffset: hi,
            always: always
        )
    }
}

/// A 2D snap candidate with optional X/Y axis targets and orthogonal snapport visibility ranges.
struct ScrollSnapCandidate: Equatable {
    let x: ScrollSnapTarget?
    let y: ScrollSnapTarget?
    /// Scroll-X offsets where the snap area intersects the snapport horizontally.
    let visibleX: ClosedRange<Double>
    /// Scroll-Y offsets where the snap area intersects the snapport vertically.
    let visibleY: ClosedRange<Double>
    let hasPositiveWidth: Bool
    let hasPositiveHeight: Bool
    let always: Bool

    func isVisibleX(at offset: Double) -> Bool {
        if hasPositiveWidth {
            return offset > visibleX.lowerBound + 1e-4 && offset < visibleX.upperBound - 1e-4
        }
        return offset >= visibleX.lowerBound - 1e-4 && offset <= visibleX.upperBound + 1e-4
    }

    func isVisibleY(at offset: Double) -> Bool {
        if hasPositiveHeight {
            return offset > visibleY.lowerBound + 1e-4 && offset < visibleY.upperBound - 1e-4
        }
        return offset >= visibleY.lowerBound - 1e-4 && offset <= visibleY.upperBound + 1e-4
    }
}

enum ScrollSnap {
    /// Proximity snapping threshold as a fraction of the snapport size along the axis.
    static let proximityFraction = 0.3

    static func collectTargets(
        in container: Box,
        paddingBoxOrigin: CGPoint,
        containerFrame: CGRect,
        portSize: CGSize,
        scrollPadding: Edges,
        writingMode: String,
        snapType: ScrollSnapType,
        isViewport: Bool,
        scrollOrigin: CGPoint = .zero
    ) -> (x: [ScrollSnapTarget], y: [ScrollSnapTarget]) {
        let collected = collectCandidates(
            in: container,
            paddingBoxOrigin: paddingBoxOrigin,
            containerFrame: containerFrame,
            portSize: portSize,
            scrollPadding: scrollPadding,
            writingMode: writingMode,
            snapType: snapType,
            isViewport: isViewport,
            scrollOrigin: scrollOrigin
        )
        return (collected.x, collected.y)
    }

    static func collectCandidates(
        in container: Box,
        paddingBoxOrigin: CGPoint,
        containerFrame: CGRect,
        portSize: CGSize,
        scrollPadding: Edges,
        writingMode: String,
        snapType: ScrollSnapType,
        isViewport: Bool,
        scrollOrigin: CGPoint = .zero
    ) -> (x: [ScrollSnapTarget], y: [ScrollSnapTarget], candidates: [ScrollSnapCandidate]) {
        guard snapType.isActive, portSize.width > 0 || portSize.height > 0 else { return ([], [], []) }
        let snapsX = snapType.snapsX(writingMode: writingMode)
        let snapsY = snapType.snapsY(writingMode: writingMode)
        guard snapsX || snapsY else { return ([], [], []) }

        let mode = WritingMode(writingMode)
        let rtl = container.directionKind.isRTL
        let xReversed = mode.isVertical ? mode.isBlockRightToLeft : rtl
        let yReversed = mode.isVertical && (rtl != mode.isSidewaysLR)
        let portRect = CGRect(origin: .zero, size: portSize).inset(by: scrollPadding)
        var xTargets: [ScrollSnapTarget] = []
        var yTargets: [ScrollSnapTarget] = []
        var candidates: [ScrollSnapCandidate] = []

        func visit(_ box: Box, frame: CGRect, isRootContainer: Bool) {
            if !isRootContainer {
                if box.isGenerated || box.displayKind.isNone { return }
                let align = box.scrollSnapAlign
                let alignX = align.horizontal(writingMode: writingMode)
                let alignY = align.vertical(writingMode: writingMode)
                let eligibleX = snapsX && alignX != .none
                let eligibleY = snapsY && alignY != .none
                if snapType.axis == .pair ? (eligibleX && eligibleY) : (eligibleX || eligibleY) {
                    let area = frame.outset(by: box.scrollMargin)
                    let always = box.scrollSnapStop == .always
                    let xTarget: ScrollSnapTarget? =
                        snapsX
                        ? axisTarget(
                            area: area,
                            port: portRect,
                            alignment: alignX,
                            isX: true,
                            isReversed: xReversed,
                            scrollOrigin: Double(scrollOrigin.x),
                            always: always
                        )
                        : nil
                    let yTarget: ScrollSnapTarget? =
                        snapsY
                        ? axisTarget(
                            area: area,
                            port: portRect,
                            alignment: alignY,
                            isX: false,
                            isReversed: yReversed,
                            scrollOrigin: Double(scrollOrigin.y),
                            always: always
                        )
                        : nil
                    if let xTarget { xTargets.append(xTarget) }
                    if let yTarget { yTargets.append(yTarget) }
                    if xTarget != nil || yTarget != nil {
                        let visMinX = Double(area.minX) - Double(portRect.maxX) - Double(scrollOrigin.x)
                        let visMaxX = Double(area.maxX) - Double(portRect.minX) - Double(scrollOrigin.x)
                        let visMinY = Double(area.minY) - Double(portRect.maxY) - Double(scrollOrigin.y)
                        let visMaxY = Double(area.maxY) - Double(portRect.minY) - Double(scrollOrigin.y)
                        candidates.append(
                            ScrollSnapCandidate(
                                x: xTarget,
                                y: yTarget,
                                visibleX: min(visMinX, visMaxX)...max(visMinX, visMaxX),
                                visibleY: min(visMinY, visMaxY)...max(visMinY, visMaxY),
                                hasPositiveWidth: area.width > 1e-4,
                                hasPositiveHeight: area.height > 1e-4,
                                always: always
                            )
                        )
                    }
                }
                // CSS Scroll Snap 1 §6.1: snap areas do not propagate past nested scroll containers.
                if box.isScrollContainer { return }
            }
            let content = box.formattingContent(in: frame)
            for child in box.children {
                let childFrame = child.positionedFrame(at: content.origin, containingBlockSize: content.size)
                visit(child, frame: childFrame, isRootContainer: false)
            }
        }

        let origin = isViewport ? containerFrame.origin : paddingBoxOrigin
        visit(container, frame: CGRect(origin: origin, size: containerFrame.size), isRootContainer: true)
        return (xTargets, yTargets, candidates)
    }

    static func axisTarget(
        area: CGRect,
        port: CGRect,
        alignment: ScrollSnapAlignment,
        isX: Bool,
        isReversed: Bool = false,
        scrollOrigin: Double = 0,
        always: Bool = false
    ) -> ScrollSnapTarget? {
        guard
            let offset = axisOffset(
                area: area,
                port: port,
                alignment: alignment,
                isX: isX,
                isReversed: isReversed,
                scrollOrigin: scrollOrigin
            )
        else { return nil }
        let areaStart = isX ? Double(area.minX) : Double(area.minY)
        let areaEnd = isX ? Double(area.maxX) : Double(area.maxY)
        let portStart = isX ? Double(port.minX) : Double(port.minY)
        let portEnd = isX ? Double(port.maxX) : Double(port.maxY)
        let areaSpan = areaEnd - areaStart
        let portSpan = portEnd - portStart
        // CSS Scroll Snap 1 §6.2: when the snap area exceeds the snapport along this axis,
        // every scroll offset where the snap area covers the snapport is a valid snap position.
        if portSpan > 1e-4, areaSpan > portSpan + 1e-4 {
            let coverMin = (areaStart - portStart) - scrollOrigin
            let coverMax = (areaEnd - portEnd) - scrollOrigin
            return ScrollSnapTarget(
                offset: offset,
                minOffset: coverMin,
                maxOffset: coverMax,
                always: always
            )
        }
        return ScrollSnapTarget(offset: offset, always: always)
    }

    static func axisOffset(
        area: CGRect,
        port: CGRect,
        alignment: ScrollSnapAlignment,
        isX: Bool,
        isReversed: Bool = false,
        scrollOrigin: Double = 0
    ) -> Double? {
        let areaStart = isX ? Double(area.minX) : Double(area.minY)
        let areaEnd = isX ? Double(area.maxX) : Double(area.maxY)
        let portStart = isX ? Double(port.minX) : Double(port.minY)
        let portEnd = isX ? Double(port.maxX) : Double(port.maxY)
        let raw: Double
        switch alignment {
        case .none: return nil
        case .start: raw = isReversed ? areaEnd - portEnd : areaStart - portStart
        case .end: raw = isReversed ? areaStart - portStart : areaEnd - portEnd
        case .center: raw = (areaStart + areaEnd) / 2 - (portStart + portEnd) / 2
        }
        return raw - scrollOrigin
    }

    static func snapAxis(
        targets rawTargets: [ScrollSnapTarget],
        from: Double,
        proposed: Double,
        maxOffset: Double,
        portSize: Double,
        strictness: ScrollSnapStrictness
    ) -> Double {
        let limit = maxOffset.isFinite ? maxOffset : 0
        let lower = min(0, limit)
        let upper = max(0, limit)
        func clamp(_ value: Double) -> Double {
            let finite = value.isFinite ? value : 0
            return min(upper, max(lower, finite))
        }
        let clampedProposed = clamp(proposed)
        let clampedFrom = clamp(from)
        guard !rawTargets.isEmpty else { return clampedProposed }

        // Clamp every snap target/range to the reachable scroll range and deduplicate identical ranges,
        // preserving `always` if any coincident target specifies it.
        let sorted = rawTargets.map { $0.clamped(lower: lower, upper: upper) }
            .sorted {
                if abs($0.minOffset - $1.minOffset) > 1e-4 { return $0.minOffset < $1.minOffset }
                if abs($0.maxOffset - $1.maxOffset) > 1e-4 { return $0.maxOffset < $1.maxOffset }
                return $0.offset < $1.offset
            }
        var targets: [ScrollSnapTarget] = []
        for candidate in sorted {
            if let last = targets.last,
                abs(candidate.minOffset - last.minOffset) <= 1e-4,
                abs(candidate.maxOffset - last.maxOffset) <= 1e-4
            {
                if candidate.always && !last.always {
                    targets[targets.count - 1] = ScrollSnapTarget(
                        offset: last.offset,
                        minOffset: last.minOffset,
                        maxOffset: last.maxOffset,
                        always: true
                    )
                }
            } else {
                targets.append(candidate)
            }
        }
        guard !targets.isEmpty else { return clampedProposed }

        // CSS Scroll Snap 1 §6.2: `scroll-snap-stop: always` prevents scrolling past
        // a mandatory stop positioned strictly between `from` and `proposed`.
        // For covering ranges, only stop when entering the range from outside so scrolling
        // within or out of the large snap area is never trapped.
        let delta = clampedProposed - clampedFrom
        if delta > 1e-4 {
            var earliestStop: Double?
            for target in targets where target.always {
                let stop = target.minOffset
                if stop > clampedFrom + 1e-4, stop <= clampedProposed + 1e-4 {
                    if let current = earliestStop {
                        earliestStop = min(current, stop)
                    } else {
                        earliestStop = stop
                    }
                }
            }
            if let earliestStop { return earliestStop }
        } else if delta < -1e-4 {
            var earliestStop: Double?
            for target in targets where target.always {
                let stop = target.maxOffset
                if stop < clampedFrom - 1e-4, stop >= clampedProposed - 1e-4 {
                    if let current = earliestStop {
                        earliestStop = max(current, stop)
                    } else {
                        earliestStop = stop
                    }
                }
            }
            if let earliestStop { return earliestStop }
        }

        // Choose nearest valid snap position (tie-break deterministically toward scroll origin).
        let ordered = limit < 0 ? Array(targets.reversed()) : targets
        var bestPoint = ordered[0].snapPoint(for: clampedProposed, from: clampedFrom)
        var bestDistance = abs(bestPoint - clampedProposed)
        for target in ordered.dropFirst() {
            let point = target.snapPoint(for: clampedProposed, from: clampedFrom)
            let distance = abs(point - clampedProposed)
            if distance < bestDistance - 1e-6 {
                bestPoint = point
                bestDistance = distance
            }
        }

        switch strictness {
        case .mandatory:
            return bestPoint
        case .proximity:
            let threshold = max(0, portSize.isFinite ? portSize * proximityFraction : 0)
            return bestDistance <= threshold ? bestPoint : clampedProposed
        }
    }

    /// CSS Scroll Snap 1 §4.1.1: correlated 2D snapping for `both` and `pair`,
    /// filtering candidates whose orthogonal span does not intersect the snapport at the target
    /// position and minimizing Euclidean distance from the proposed offset.
    static func snap2D(
        candidates rawCandidates: [ScrollSnapCandidate],
        from: CGPoint,
        proposed: CGPoint,
        maxOffset: CGPoint,
        portSize: CGSize,
        snapType: ScrollSnapType
    ) -> CGPoint {
        let strictness = snapType.strictness
        let limitX = maxOffset.x.isFinite ? Double(maxOffset.x) : 0
        let limitY = maxOffset.y.isFinite ? Double(maxOffset.y) : 0
        let lowerX = min(0, limitX)
        let upperX = max(0, limitX)
        let lowerY = min(0, limitY)
        let upperY = max(0, limitY)
        func clampX(_ v: Double) -> Double { min(upperX, max(lowerX, v.isFinite ? v : 0)) }
        func clampY(_ v: Double) -> Double { min(upperY, max(lowerY, v.isFinite ? v : 0)) }

        let fromX = clampX(Double(from.x))
        let fromY = clampY(Double(from.y))
        let propX = clampX(Double(proposed.x))
        let propY = clampY(Double(proposed.y))
        guard !rawCandidates.isEmpty else { return CGPoint(x: propX, y: propY) }

        let candidates = rawCandidates.map { candidate in
            ScrollSnapCandidate(
                x: candidate.x?.clamped(lower: lowerX, upper: upperX),
                y: candidate.y?.clamped(lower: lowerY, upper: upperY),
                visibleX: candidate.visibleX,
                visibleY: candidate.visibleY,
                hasPositiveWidth: candidate.hasPositiveWidth,
                hasPositiveHeight: candidate.hasPositiveHeight,
                always: candidate.always
            )
        }

        // Apply `scroll-snap-stop: always` along the scroll path, only stopping at candidates
        // whose orthogonal span intersects the snapport at the crossing point.
        let dxTotal = propX - fromX
        let dyTotal = propY - fromY
        var queryX = propX
        var queryY = propY

        if abs(dxTotal) > 1e-4 {
            var stopX: Double?
            for candidate in candidates where candidate.always {
                guard let tx = candidate.x else { continue }
                if dxTotal > 0 {
                    let edge = tx.minOffset
                    guard edge > fromX + 1e-4, edge <= propX + 1e-4 else { continue }
                    let t = (edge - fromX) / dxTotal
                    let yAtCrossing = fromY + dyTotal * t
                    guard candidate.isVisibleY(at: yAtCrossing) else { continue }
                    stopX = stopX.map { min($0, edge) } ?? edge
                } else {
                    let edge = tx.maxOffset
                    guard edge < fromX - 1e-4, edge >= propX - 1e-4 else { continue }
                    let t = (edge - fromX) / dxTotal
                    let yAtCrossing = fromY + dyTotal * t
                    guard candidate.isVisibleY(at: yAtCrossing) else { continue }
                    stopX = stopX.map { max($0, edge) } ?? edge
                }
            }
            if let stopX { queryX = stopX }
        }

        if abs(dyTotal) > 1e-4 {
            var stopY: Double?
            for candidate in candidates where candidate.always {
                guard let ty = candidate.y else { continue }
                if dyTotal > 0 {
                    let edge = ty.minOffset
                    guard edge > fromY + 1e-4, edge <= propY + 1e-4 else { continue }
                    let t = (edge - fromY) / dyTotal
                    let xAtCrossing = fromX + dxTotal * t
                    guard candidate.isVisibleX(at: xAtCrossing) else { continue }
                    stopY = stopY.map { min($0, edge) } ?? edge
                } else {
                    let edge = ty.maxOffset
                    guard edge < fromY - 1e-4, edge >= propY - 1e-4 else { continue }
                    let t = (edge - fromY) / dyTotal
                    let xAtCrossing = fromX + dxTotal * t
                    guard candidate.isVisibleX(at: xAtCrossing) else { continue }
                    stopY = stopY.map { max($0, edge) } ?? edge
                }
            }
            if let stopY { queryY = stopY }
        }

        let threshX = max(0, portSize.width.isFinite ? Double(portSize.width) * proximityFraction : 0)
        let threshY = max(0, portSize.height.isFinite ? Double(portSize.height) * proximityFraction : 0)

        func isBetter(_ point: CGPoint, dist: Double, than current: (point: CGPoint, dist: Double)?) -> Bool {
            guard let current else { return true }
            if dist < current.dist - 1e-6 { return true }
            if abs(dist - current.dist) > 1e-6 { return false }
            // Deterministic tie-break toward scroll origin (0, 0).
            let absNewX = abs(Double(point.x))
            let absCurX = abs(Double(current.point.x))
            if abs(absNewX - absCurX) > 1e-6 { return absNewX < absCurX }
            let absNewY = abs(Double(point.y))
            let absCurY = abs(Double(current.point.y))
            if abs(absNewY - absCurY) > 1e-6 { return absNewY < absCurY }
            return Double(point.x) < Double(current.point.x)
        }

        var best2D: (point: CGPoint, dist: Double)?

        // 1. Direct 2D snap candidates from elements snapping on both axes.
        for candidate in candidates {
            guard let tx = candidate.x, let ty = candidate.y else { continue }
            let px = tx.snapPoint(for: queryX, from: fromX)
            let py = ty.snapPoint(for: queryY, from: fromY)
            let dx = abs(px - queryX)
            let dy = abs(py - queryY)
            if strictness == .proximity {
                if snapType.axis == .pair {
                    // A nearby alignment can bring the rest of the same visible area
                    // into place. Use a third of the snapport as the proximity range.
                    let nearX = dx <= portSize.width / 3
                    let nearY = dy <= portSize.height / 3
                    guard
                        (nearX && nearY) || (nearX && candidate.visibleY.contains(queryY))
                            || (nearY && candidate.visibleX.contains(queryX))
                    else { continue }
                } else if dx > threshX + 1e-6 || dy > threshY + 1e-6 {
                    continue
                }
            }
            let dist = hypot(dx, dy)
            let point = CGPoint(x: px, y: py)
            if isBetter(point, dist: dist, than: best2D) {
                best2D = (point, dist)
            }
        }

        // Pair never combines axes from different elements or falls back to one axis.
        if snapType.axis == .pair { return best2D?.point ?? CGPoint(x: propX, y: propY) }

        // 2. Cross-element 2D pairs whose orthogonal spans are mutually visible at the snap point.
        // Branch-and-bound on sorted per-axis lower bounds guarantees exactness with no fixed cap.
        struct AxisEntry {
            let target: ScrollSnapTarget
            let visibleOrthogonal: ClosedRange<Double>
            let hasPositiveOrthogonal: Bool
            let baseDistance: Double
        }

        let xEntries: [AxisEntry] = candidates.compactMap { candidate in
            guard let tx = candidate.x else { return nil }
            return AxisEntry(
                target: tx,
                visibleOrthogonal: candidate.visibleY,
                hasPositiveOrthogonal: candidate.hasPositiveHeight,
                baseDistance: tx.distance(to: queryX)
            )
        }.sorted { $0.baseDistance < $1.baseDistance }

        let yEntries: [AxisEntry] = candidates.compactMap { candidate in
            guard let ty = candidate.y else { return nil }
            return AxisEntry(
                target: ty,
                visibleOrthogonal: candidate.visibleX,
                hasPositiveOrthogonal: candidate.hasPositiveWidth,
                baseDistance: ty.distance(to: queryY)
            )
        }.sorted { $0.baseDistance < $1.baseDistance }

        for cx in xEntries {
            if strictness == .proximity, cx.baseDistance > threshX + 1e-6 { break }
            if let best = best2D, cx.baseDistance > best.dist + 1e-6 { break }
            for cy in yEntries {
                if strictness == .proximity, cy.baseDistance > threshY + 1e-6 { break }
                if let best = best2D, cy.baseDistance > best.dist + 1e-6 { break }
                if let best = best2D, hypot(cx.baseDistance, cy.baseDistance) > best.dist + 1e-6 {
                    break
                }
                guard
                    let validX = cx.target.intersected(
                        withVisible: cy.visibleOrthogonal,
                        hasPositiveSpan: cy.hasPositiveOrthogonal
                    ),
                    let validY = cy.target.intersected(
                        withVisible: cx.visibleOrthogonal,
                        hasPositiveSpan: cx.hasPositiveOrthogonal
                    )
                else { continue }
                let px = validX.snapPoint(for: queryX, from: fromX)
                let py = validY.snapPoint(for: queryY, from: fromY)
                let dx = abs(px - queryX)
                let dy = abs(py - queryY)
                if strictness == .proximity, dx > threshX + 1e-6 || dy > threshY + 1e-6 { continue }
                let dist = hypot(dx, dy)
                let point = CGPoint(x: px, y: py)
                if isBetter(point, dist: dist, than: best2D) {
                    best2D = (point, dist)
                }
            }
        }

        if let best2D {
            return best2D.point
        }

        // 3. Fallback when only one axis has visible/in-proximity targets (or axes have disjoint spans).
        func bestSingleAxis(
            entries: [AxisEntry],
            query: Double,
            fromAxis: Double,
            orthogonalQuery: Double,
            threshold: Double,
            allowFallbackWhenInvisible: Bool
        ) -> Double? {
            var best: (value: Double, dist: Double)?
            for entry in entries {
                let orthogonalVisible =
                    entry.hasPositiveOrthogonal
                    ? (orthogonalQuery > entry.visibleOrthogonal.lowerBound + 1e-4
                        && orthogonalQuery < entry.visibleOrthogonal.upperBound - 1e-4)
                    : (orthogonalQuery >= entry.visibleOrthogonal.lowerBound - 1e-4
                        && orthogonalQuery <= entry.visibleOrthogonal.upperBound + 1e-4)
                guard orthogonalVisible else { continue }
                let value = entry.target.snapPoint(for: query, from: fromAxis)
                let dist = abs(value - query)
                if strictness == .proximity, dist > threshold + 1e-6 { continue }
                if let current = best {
                    if dist < current.dist - 1e-6
                        || (abs(dist - current.dist) <= 1e-6 && abs(value) < abs(current.value) - 1e-6)
                    {
                        best = (value, dist)
                    }
                } else {
                    best = (value, dist)
                }
            }
            if let best { return best.value }
            guard allowFallbackWhenInvisible, let first = entries.first else { return nil }
            let value = first.target.snapPoint(for: query, from: fromAxis)
            let dist = abs(value - query)
            if strictness == .proximity, dist > threshold + 1e-6 { return nil }
            return value
        }

        let snappedX = bestSingleAxis(
            entries: xEntries,
            query: queryX,
            fromAxis: fromX,
            orthogonalQuery: queryY,
            threshold: threshX,
            allowFallbackWhenInvisible: strictness == .mandatory
        )
        let snappedY = bestSingleAxis(
            entries: yEntries,
            query: queryY,
            fromAxis: fromY,
            orthogonalQuery: snappedX ?? queryX,
            threshold: threshY,
            allowFallbackWhenInvisible: strictness == .mandatory
        )
        return CGPoint(x: snappedX ?? queryX, y: snappedY ?? queryY)
    }
}
