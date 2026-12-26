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
        guard tokens[0] != "none" else {
            self = tokens.count == 1 ? .none : .none
            return
        }
        let axis: ScrollSnapAxis
        switch tokens[0] {
        case "x": axis = .x
        case "y": axis = .y
        case "block": axis = .block
        case "inline": axis = .inline
        case "both": axis = .both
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
        case .x, .both: true
        case .inline: !vertical
        case .block: vertical
        case .y, .none: false
        }
    }

    package func snapsY(writingMode: String = "") -> Bool {
        let vertical = Self.isVerticalWritingMode(writingMode)
        return switch axis {
        case .y, .both: true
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

/// A resolved snap stop offset along a single scroll axis.
struct ScrollSnapTarget: Equatable {
    let offset: Double
    let always: Bool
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
        guard snapType.isActive, portSize.width > 0 || portSize.height > 0 else { return ([], []) }
        let snapsX = snapType.snapsX(writingMode: writingMode)
        let snapsY = snapType.snapsY(writingMode: writingMode)
        guard snapsX || snapsY else { return ([], []) }

        let mode = WritingMode(writingMode)
        let rtl = container.directionKind.isRTL
        let xReversed = mode.isVertical ? mode.isBlockRightToLeft : rtl
        let yReversed = mode.isVertical && (rtl != mode.isSidewaysLR)
        let portRect = CGRect(origin: .zero, size: portSize).inset(by: scrollPadding)
        var xTargets: [ScrollSnapTarget] = []
        var yTargets: [ScrollSnapTarget] = []

        func visit(_ box: Box, frame: CGRect, isRootContainer: Bool) {
            if !isRootContainer {
                if box.isGenerated || box.displayKind.isNone { return }
                let align = box.scrollSnapAlign
                let alignX = align.horizontal(writingMode: writingMode)
                let alignY = align.vertical(writingMode: writingMode)
                if (snapsX && alignX != .none) || (snapsY && alignY != .none) {
                    let area = frame.outset(by: box.scrollMargin)
                    let always = box.scrollSnapStop == .always
                    if snapsX,
                        let target = axisOffset(
                            area: area,
                            port: portRect,
                            alignment: alignX,
                            isX: true,
                            isReversed: xReversed,
                            scrollOrigin: Double(scrollOrigin.x)
                        )
                    {
                        xTargets.append(ScrollSnapTarget(offset: target, always: always))
                    }
                    if snapsY,
                        let target = axisOffset(
                            area: area,
                            port: portRect,
                            alignment: alignY,
                            isX: false,
                            isReversed: yReversed,
                            scrollOrigin: Double(scrollOrigin.y)
                        )
                    {
                        yTargets.append(ScrollSnapTarget(offset: target, always: always))
                    }
                }
                // CSS Scroll Snap 1 §6.1: snap areas do not propagate past nested scroll containers.
                if box.isScrollContainer { return }
            }
            let content = box.formattingContent(in: frame)
            for child in box.children {
                let childFrame = child.positionedFrame(at: content.origin, parentSize: frame.size)
                visit(child, frame: childFrame, isRootContainer: false)
            }
        }

        let origin = isViewport ? containerFrame.origin : paddingBoxOrigin
        visit(container, frame: CGRect(origin: origin, size: containerFrame.size), isRootContainer: true)
        return (xTargets, yTargets)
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

        // Clamp every snap position to the reachable scroll range and deduplicate,
        // preserving `always` if any coincident target specifies it.
        let sorted = rawTargets.map {
            ScrollSnapTarget(offset: clamp($0.offset), always: $0.always)
        }
        .sorted { $0.offset < $1.offset }
        var targets: [ScrollSnapTarget] = []
        for candidate in sorted {
            if let last = targets.last, abs(candidate.offset - last.offset) <= 1e-4 {
                if candidate.always && !last.always {
                    targets[targets.count - 1] = ScrollSnapTarget(offset: last.offset, always: true)
                }
            } else {
                targets.append(candidate)
            }
        }
        guard !targets.isEmpty else { return clampedProposed }

        // CSS Scroll Snap 1 §6.2: `scroll-snap-stop: always` prevents scrolling past
        // a mandatory stop positioned strictly between `from` and `proposed`.
        let delta = clampedProposed - clampedFrom
        if delta > 1e-4 {
            if let stop = targets.first(where: {
                $0.always && $0.offset > clampedFrom + 1e-4 && $0.offset <= clampedProposed + 1e-4
            }) {
                return stop.offset
            }
        } else if delta < -1e-4 {
            if let stop = targets.last(where: {
                $0.always && $0.offset < clampedFrom - 1e-4 && $0.offset >= clampedProposed - 1e-4
            }) {
                return stop.offset
            }
        }

        // Choose nearest valid snap position (tie-break deterministically toward scroll origin).
        let ordered = limit < 0 ? Array(targets.reversed()) : targets
        var nearest = ordered[0]
        var bestDistance = abs(nearest.offset - clampedProposed)
        for target in ordered.dropFirst() {
            let distance = abs(target.offset - clampedProposed)
            if distance < bestDistance - 1e-6 {
                nearest = target
                bestDistance = distance
            }
        }

        switch strictness {
        case .mandatory:
            return nearest.offset
        case .proximity:
            let threshold = max(0, portSize.isFinite ? portSize * proximityFraction : 0)
            return bestDistance <= threshold ? nearest.offset : clampedProposed
        }
    }
}
