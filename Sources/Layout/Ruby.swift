import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics

/// A single styled text run belonging to either a ruby base or annotation.
struct RubyRun {
    let box: Box
    let annotation: Box?
    let text: String
    let width: Double
}

/// A run positioned relative to the left edge of its slot inside an atomic ruby box.
struct RubyPositionedRun {
    let box: Box
    let text: String
    let xOffset: Double
    let extraLetterSpacing: Double
}

/// A horizontal slot of runs positioned within an atomic ruby layout box.
struct RubySlot {
    let runs: [RubyRun]
    let runsWidth: Double
    let xOffset: Double
    let slotWidth: Double
    let align: RubyAlign
}

/// One vertical annotation track placed either `.over` or `.under` the base line.
struct RubyAnnotationTrack {
    let side: RubyPosition
    let slots: [RubySlot]
    let height: Double
    /// Distance from the top edge of the pair box to this track's text baseline.
    let baseline: Double
}

/// Pre-measured layout for one atomic ruby unit (a single base+annotations pair, or a
/// multi-base segment bound together by a spanning `<rtc>` annotation).
struct RubyPairLayout {
    let box: Box
    let ruby: Box
    let baseSlots: [RubySlot]
    let overTracks: [RubyAnnotationTrack]
    let underTracks: [RubyAnnotationTrack]
    let width: Double
    let height: Double
    /// Distance from the top edge of the pair box to the base text baseline.
    let baseline: Double

    /// Space required above the base line box before allowing overlap with leading.
    let extraAscent: Double
    let extraDescent: Double

    /// All annotation tracks (over tracks top-to-bottom, then under tracks top-to-bottom).
    var annotationTracks: [RubyAnnotationTrack] { overTracks + underTracks }
}

private enum RubyChildRole {
    case rb
    case rbc
    case rt
    case rtc
    case rp
    case text
    case other

    init(_ box: Box) {
        if box.displayKind == .rubyText {
            self = .rt
            return
        }
        switch box.node.tag {
        case "rb": self = .rb
        case "rbc": self = .rbc
        case "rtc": self = .rtc
        case "rp": self = .rp
        case "#text": self = .text
        default: self = .other
        }
    }
}

enum RubyLayout {
    private struct RawBase {
        let boxes: [Box]
        let element: Box?
    }

    private struct RawAnnotation {
        let boxes: [Box]
        let element: Box?
    }

    private enum RawLevelKind {
        case parallel([RawAnnotation])
        case spanning([Box])
    }

    private struct RawLevel {
        let kind: RawLevelKind
        let container: Box?
    }

    private struct RawSegment {
        let bases: [RawBase]
        let levels: [RawLevel]
    }

    /// Decomposes a `<ruby>` box into atomic `RubyPairLayout` units per CSS Ruby 1 §2.2 & §4.1.
    ///
    /// Supports:
    /// - Simple `<ruby>漢<rt>かん</rt></ruby>` and multi-pair `<ruby>AB<rt>ab</rt>CD<rt>cd</rt></ruby>`
    /// - Explicit `<rb>` bases paired 1:1 with parallel `<rt>` entries (bare or inside `<rtc>`)
    /// - Multiple `<rtc>` annotation levels with simultaneous `over` and `under` tracks
    /// - Text-only spanning `<rtc>` annotations spanning all bases in the segment
    /// - `<rp>` fallback suppression and empty `<rt>`/`<rtc>` collapse (no wasted track height)
    static func buildPairs(for ruby: Box, width availableWidth: Double, engine: Engine) -> [RubyPairLayout] {
        let segments = segmentChildren(of: ruby)
        var result: [RubyPairLayout] = []
        for segment in segments {
            result.append(
                contentsOf: layoutSegment(segment, ruby: ruby, width: availableWidth, engine: engine)
            )
        }
        return result
    }

    // MARK: - CSS Ruby 1 §2.2 Segmentation

    private static func segmentChildren(of ruby: Box) -> [RawSegment] {
        var segments: [RawSegment] = []
        var currentBases: [RawBase] = []
        var currentLevels: [RawLevel] = []
        var pendingImplicitBase: [Box] = []
        var pendingImplicitRTs: [RawAnnotation] = []

        func hasAnnotations() -> Bool {
            !currentLevels.isEmpty || !pendingImplicitRTs.isEmpty
        }

        func flushImplicitBase() {
            guard !pendingImplicitBase.isEmpty else { return }
            if hasMeaningfulText(pendingImplicitBase) {
                currentBases.append(RawBase(boxes: pendingImplicitBase, element: nil))
            }
            pendingImplicitBase.removeAll(keepingCapacity: true)
        }

        func flushImplicitRTs() {
            guard !pendingImplicitRTs.isEmpty else { return }
            currentLevels.append(RawLevel(kind: .parallel(pendingImplicitRTs), container: nil))
            pendingImplicitRTs.removeAll(keepingCapacity: true)
        }

        func flushSegment() {
            flushImplicitBase()
            flushImplicitRTs()
            if !currentBases.isEmpty || !currentLevels.isEmpty {
                segments.append(RawSegment(bases: currentBases, levels: currentLevels))
                currentBases.removeAll(keepingCapacity: true)
                currentLevels.removeAll(keepingCapacity: true)
            }
        }

        func parseRTC(_ rtc: Box) -> RawLevel {
            var hasExplicitRT = false
            for child in rtc.children {
                guard !child.displayKind.isNone else { continue }
                if RubyChildRole(child) == .rt {
                    hasExplicitRT = true
                    break
                }
            }
            if !hasExplicitRT {
                let boxes = collectTextBoxes(from: rtc)
                return RawLevel(kind: .spanning(boxes), container: rtc)
            }
            var entries: [RawAnnotation] = []
            var pendingAnon: [Box] = []
            func flushAnon() {
                guard !pendingAnon.isEmpty else { return }
                if hasMeaningfulText(pendingAnon) {
                    entries.append(RawAnnotation(boxes: pendingAnon, element: rtc))
                }
                pendingAnon.removeAll(keepingCapacity: true)
            }
            for child in rtc.children {
                guard !child.displayKind.isNone else { continue }
                switch RubyChildRole(child) {
                case .rp:
                    continue
                case .rt:
                    flushAnon()
                    entries.append(RawAnnotation(boxes: collectTextBoxes(from: child), element: child))
                default:
                    let textBoxes = collectTextBoxes(from: child)
                    if hasMeaningfulText(textBoxes) || !pendingAnon.isEmpty {
                        pendingAnon.append(contentsOf: textBoxes)
                    }
                }
            }
            flushAnon()
            return RawLevel(kind: .parallel(entries), container: rtc)
        }

        func walkChildren(of container: Box) {
            for child in container.children {
                guard !child.displayKind.isNone else { continue }
                switch RubyChildRole(child) {
                case .rp:
                    continue
                case .rb:
                    if hasAnnotations() { flushSegment() }
                    flushImplicitBase()
                    currentBases.append(RawBase(boxes: collectTextBoxes(from: child), element: child))
                case .rbc:
                    if hasAnnotations() { flushSegment() }
                    flushImplicitBase()
                    for rbChild in child.children {
                        guard !rbChild.displayKind.isNone else { continue }
                        switch RubyChildRole(rbChild) {
                        case .rp:
                            continue
                        case .rb:
                            currentBases.append(
                                RawBase(boxes: collectTextBoxes(from: rbChild), element: rbChild)
                            )
                        default:
                            let textBoxes = collectTextBoxes(from: rbChild)
                            if hasMeaningfulText(textBoxes) {
                                currentBases.append(RawBase(boxes: textBoxes, element: rbChild))
                            }
                        }
                    }
                case .rt:
                    flushImplicitBase()
                    pendingImplicitRTs.append(
                        RawAnnotation(boxes: collectTextBoxes(from: child), element: child)
                    )
                case .rtc:
                    flushImplicitBase()
                    flushImplicitRTs()
                    currentLevels.append(parseRTC(child))
                case .text:
                    if isCollapsibleWhitespaceOnly(child) {
                        // Ignore inter-element whitespace between structured ruby children
                        // (`</rb> <rb>`, `</rb> <rtc>`, `</rt> <rt>`, `</rtc> <rtc>`).
                        if hasAnnotations() || (!currentBases.isEmpty && pendingImplicitBase.isEmpty) {
                            continue
                        }
                    } else if hasAnnotations() {
                        flushSegment()
                    }
                    pendingImplicitBase.append(child)
                case .other:
                    if containsRubyStructure(child) {
                        walkChildren(of: child)
                    } else {
                        let textBoxes = collectTextBoxes(from: child)
                        if hasAnnotations() {
                            guard hasMeaningfulText(textBoxes) else { continue }
                            flushSegment()
                        } else if !currentBases.isEmpty && pendingImplicitBase.isEmpty {
                            guard hasMeaningfulText(textBoxes) else { continue }
                        }
                        pendingImplicitBase.append(contentsOf: textBoxes)
                    }
                }
            }
        }

        walkChildren(of: ruby)
        flushSegment()
        return segments
    }

    private static func containsRubyStructure(_ box: Box) -> Bool {
        var stack = box.children
        while let current = stack.popLast() {
            guard !current.displayKind.isNone else { continue }
            switch RubyChildRole(current) {
            case .rb, .rbc, .rt, .rtc:
                return true
            case .rp, .text:
                continue
            case .other:
                stack.append(contentsOf: current.children)
            }
        }
        return false
    }

    private static func collectTextBoxes(from root: Box) -> [Box] {
        var result: [Box] = []
        var stack: [Box] = [root]
        while let current = stack.popLast() {
            guard !current.displayKind.isNone else { continue }
            let tag = RubyChildRole(current)
            guard tag != .rp else { continue }
            if tag == .text {
                result.append(current)
                continue
            }
            for child in current.children.reversed() {
                stack.append(child)
            }
        }
        return result
    }

    private static func isCollapsibleWhitespaceOnly(_ box: Box) -> Bool {
        guard RubyChildRole(box) == .text else { return false }
        let mode = box.whiteSpaceCollapseKind
        guard mode == .collapse || mode == .preserveBreaks else { return false }
        return box.node.data.allSatisfy(isASCIIWhitespace)
    }

    private static func hasMeaningfulText(_ boxes: [Box]) -> Bool {
        boxes.contains { !isCollapsibleWhitespaceOnly($0) && !$0.node.data.isEmpty }
    }

    // MARK: - CSS Ruby 1 §4.1 Level Side Assignment & Layout

    private static func resolveLevelSides(
        for levels: [RawLevel],
        ruby: Box,
        engine: Engine
    ) -> [RubyPosition] {
        var sides: [RubyPosition] = []
        sides.reserveCapacity(levels.count)
        let rubyDefault = ruby.rubyPositionKind
        for (index, level) in levels.enumerated() {
            if let container = level.container {
                let ownStyle = engine.sheet.style(for: container.node, inheriting: [:])
                if ownStyle["ruby-position"] != nil {
                    sides.append(container.rubyPositionKind)
                } else if index == 0 {
                    sides.append(container.rubyPositionKind)
                } else {
                    // CSS Ruby 1 §4.1: an unspecified subsequent `<rtc>` alternates opposite the previous level.
                    let previous = sides[index - 1]
                    sides.append(previous == .over ? .under : .over)
                }
            } else {
                // Bare `<rt>` annotation level (no explicit `<rtc>`): honor explicit position on single `<rt>`
                // if declared, otherwise inherit from `<ruby>` or alternate when following another level.
                var explicit: RubyPosition?
                if case .parallel(let items) = level.kind, items.count == 1, let rt = items[0].element {
                    let ownStyle = engine.sheet.style(for: rt.node, inheriting: [:])
                    if ownStyle["ruby-position"] != nil {
                        explicit = rt.rubyPositionKind
                    }
                }
                if let explicit {
                    sides.append(explicit)
                } else if index == 0 {
                    sides.append(rubyDefault)
                } else {
                    let previous = sides[index - 1]
                    sides.append(previous == .over ? .under : .over)
                }
            }
        }
        return sides
    }

    private struct MeasuredLevel {
        enum Kind {
            case parallel([(runs: [RubyRun], width: Double, align: RubyAlign)])
            case spanning(runs: [RubyRun], width: Double, align: RubyAlign)
        }
        let side: RubyPosition
        let kind: Kind
    }

    private static func layoutSegment(
        _ segment: RawSegment,
        ruby: Box,
        width availableWidth: Double,
        engine: Engine
    ) -> [RubyPairLayout] {
        let rubyAlign = ruby.rubyAlignKind
        let sides = resolveLevelSides(for: segment.levels, ruby: ruby, engine: engine)

        let measuredBases: [(runs: [RubyRun], width: Double, align: RubyAlign)] = segment.bases.map { base in
            let runs = measureRuns(base.boxes, width: availableWidth, engine: engine)
            let w = runs.reduce(0.0) { $0 + $1.width }
            return (runs, w, base.element?.rubyAlignKind ?? rubyAlign)
        }

        var measuredLevels: [MeasuredLevel] = []
        measuredLevels.reserveCapacity(segment.levels.count)
        var maxParallelCount = 0
        var hasSpanning = false

        for (index, level) in segment.levels.enumerated() {
            let side = sides[index]
            switch level.kind {
            case .parallel(let annotations):
                maxParallelCount = max(maxParallelCount, annotations.count)
                let measured = annotations.map { ann -> (runs: [RubyRun], width: Double, align: RubyAlign) in
                    let runs = measureRuns(
                        ann.boxes,
                        annotation: ann.element,
                        width: availableWidth,
                        engine: engine
                    )
                    let w = runs.reduce(0.0) { $0 + $1.width }
                    let align = ann.element?.rubyAlignKind ?? level.container?.rubyAlignKind ?? rubyAlign
                    return (runs, w, align)
                }
                measuredLevels.append(MeasuredLevel(side: side, kind: .parallel(measured)))
            case .spanning(let boxes):
                let runs = measureRuns(boxes, width: availableWidth, engine: engine)
                let w = runs.reduce(0.0) { $0 + $1.width }
                let align = level.container?.rubyAlignKind ?? rubyAlign
                if !runs.isEmpty {
                    hasSpanning = true
                    measuredLevels.append(
                        MeasuredLevel(side: side, kind: .spanning(runs: runs, width: w, align: align))
                    )
                }
            }
        }

        let colCount = max(measuredBases.count, maxParallelCount)
        if !hasSpanning {
            // Without spanning `<rtc>` annotations, emit one atomic `RubyPairLayout` per paired column
            // so inline line-breaking can wrap cleanly between ruby base-annotation pairs.
            var pairs: [RubyPairLayout] = []
            pairs.reserveCapacity(colCount)
            for col in 0..<colCount {
                let baseEntry =
                    col < measuredBases.count
                    ? measuredBases[col]
                    : (runs: [RubyRun](), width: 0.0, align: rubyAlign)
                var colLevels: [(side: RubyPosition, runs: [RubyRun], width: Double, align: RubyAlign)] = []
                for level in measuredLevels {
                    guard case .parallel(let items) = level.kind, col < items.count else { continue }
                    let item = items[col]
                    if !item.runs.isEmpty {
                        colLevels.append((level.side, item.runs, item.width, item.align))
                    }
                }
                let hasBase = baseEntry.runs.contains { !$0.text.isEmpty }
                guard hasBase || !colLevels.isEmpty else { continue }

                let maxAnnWidth = colLevels.reduce(0.0) { max($0, $1.width) }
                let pairWidth = max(baseEntry.width, maxAnnWidth)
                let baseSlots: [RubySlot] =
                    hasBase
                    ? [
                        RubySlot(
                            runs: baseEntry.runs,
                            runsWidth: baseEntry.width,
                            xOffset: 0,
                            slotWidth: pairWidth,
                            align: baseEntry.align
                        )
                    ]
                    : []
                let trackInputs = colLevels.map { level in
                    TrackInput(
                        side: level.side,
                        slots: [
                            RubySlot(
                                runs: level.runs,
                                runsWidth: level.width,
                                xOffset: 0,
                                slotWidth: pairWidth,
                                align: level.align
                            )
                        ]
                    )
                }
                pairs.append(
                    assembleLayout(
                        ruby: ruby,
                        width: pairWidth,
                        baseSlots: baseSlots,
                        trackInputs: trackInputs,
                        engine: engine
                    )
                )
            }
            return pairs
        }

        // Segment contains at least one spanning `<rtc>`: lay out all columns together in a single
        // atomic `RubyPairLayout` so spanning annotations align across the full combined base width.
        var colWidths = [Double](repeating: 0, count: colCount)
        for col in 0..<colCount {
            var w = col < measuredBases.count ? measuredBases[col].width : 0
            for level in measuredLevels {
                if case .parallel(let items) = level.kind, col < items.count {
                    w = max(w, items[col].width)
                }
            }
            colWidths[col] = w
        }
        let columnsSum = colWidths.reduce(0, +)
        var maxSpanWidth = 0.0
        for level in measuredLevels {
            if case .spanning(_, let w, _) = level.kind {
                maxSpanWidth = max(maxSpanWidth, w)
            }
        }
        let totalWidth = max(columnsSum, maxSpanWidth)

        // Distribute any excess width from a wider spanning `<rtc>` across the base columns.
        var colOffsets = [Double](repeating: 0, count: colCount)
        var colSlotWidths = colWidths
        if colCount > 0 {
            let extra = max(0, totalWidth - columnsSum)
            switch rubyAlign {
            case .start:
                var x = 0.0
                for col in 0..<colCount {
                    colOffsets[col] = x
                    x += colWidths[col]
                }
            case .center:
                var x = extra / 2
                for col in 0..<colCount {
                    colOffsets[col] = x
                    x += colWidths[col]
                }
            case .spaceBetween:
                if colCount == 1 {
                    colOffsets[0] = 0
                    colSlotWidths[0] = totalWidth
                } else {
                    let gap = extra / Double(colCount - 1)
                    var x = 0.0
                    for col in 0..<colCount {
                        colOffsets[col] = x
                        x += colWidths[col] + gap
                    }
                }
            case .spaceAround:
                let share = extra / Double(colCount)
                var x = 0.0
                for col in 0..<colCount {
                    let slotW = colWidths[col] + share
                    colOffsets[col] = x
                    colSlotWidths[col] = slotW
                    x += slotW
                }
            }
        }

        var baseSlots: [RubySlot] = []
        for col in 0..<colCount where col < measuredBases.count {
            let base = measuredBases[col]
            guard base.runs.contains(where: { !$0.text.isEmpty }) else { continue }
            baseSlots.append(
                RubySlot(
                    runs: base.runs,
                    runsWidth: base.width,
                    xOffset: colOffsets[col],
                    slotWidth: colSlotWidths[col],
                    align: base.align
                )
            )
        }

        var trackInputs: [TrackInput] = []
        for level in measuredLevels {
            switch level.kind {
            case .parallel(let items):
                var slots: [RubySlot] = []
                for col in 0..<min(colCount, items.count) {
                    let item = items[col]
                    guard item.runs.contains(where: { !$0.text.isEmpty }) else { continue }
                    slots.append(
                        RubySlot(
                            runs: item.runs,
                            runsWidth: item.width,
                            xOffset: colOffsets[col],
                            slotWidth: colSlotWidths[col],
                            align: item.align
                        )
                    )
                }
                if !slots.isEmpty {
                    trackInputs.append(TrackInput(side: level.side, slots: slots))
                }
            case .spanning(let runs, let width, let align):
                guard runs.contains(where: { !$0.text.isEmpty }) else { continue }
                trackInputs.append(
                    TrackInput(
                        side: level.side,
                        slots: [
                            RubySlot(
                                runs: runs,
                                runsWidth: width,
                                xOffset: 0,
                                slotWidth: totalWidth,
                                align: align
                            )
                        ]
                    )
                )
            }
        }

        guard !baseSlots.isEmpty || !trackInputs.isEmpty else { return [] }
        return [
            assembleLayout(
                ruby: ruby,
                width: totalWidth,
                baseSlots: baseSlots,
                trackInputs: trackInputs,
                engine: engine
            )
        ]
    }

    private struct TrackInput {
        let side: RubyPosition
        let slots: [RubySlot]
    }

    // CSS Ruby line spacing places annotations against the base text, inside any
    // spare line leading. Use the font's typographic proportions to find
    // the em box and trim only whole device pixels from the text metrics.
    struct EmBox {
        let above: Double
        let below: Double

        init(_ box: Box) {
            let metrics = box.fontMetrics
            var ascent = metrics.ascent
            var descent = metrics.descent
            // OpenType OS/2 sTypoAscender and sTypoDescender are signed font units.
            if let data = CTFontCopyTable(box.font, CTFontTableTag(kCTFontTableOS2), []) as Data?,
                data.count >= 72
            {
                func units(_ index: Int) -> Double {
                    Double(Int16(bitPattern: UInt16(data[index]) << 8 | UInt16(data[index + 1])))
                }
                let top = units(68)
                let bottom = -units(70)
                if top > 0, bottom >= 0 {
                    ascent = top
                    descent = bottom
                }
            }
            let unit = ascent + descent > 0 ? box.fontSize / (ascent + descent) : 0
            above = min(metrics.ascent, ceil(ascent * unit * box.scale) / box.scale)
            below = min(metrics.descent, ceil(descent * unit * box.scale) / box.scale)
        }
    }

    private static func assembleLayout(
        ruby: Box,
        width totalWidth: Double,
        baseSlots: [RubySlot],
        trackInputs: [TrackInput],
        engine: Engine
    ) -> RubyPairLayout {
        let allBaseRuns = baseSlots.flatMap(\.runs)
        let hasBase = allBaseRuns.contains { !$0.text.isEmpty }
        let baseHeight = hasBase ? allBaseRuns.reduce(0.0) { max($0, $1.box.lineHeight) } : ruby.lineHeight
        let baseLocalBaseline =
            hasBase
            ? allBaseRuns.reduce(0.0) { max($0, $1.box.fontMetrics.baseline(lineHeight: baseHeight)) }
            : ruby.fontMetrics.baseline(lineHeight: baseHeight)

        func bounds(_ runs: [RubyRun]) -> (above: Double, below: Double) {
            var above = 0.0
            var below = 0.0
            for run in runs where !run.text.isEmpty {
                let em = EmBox(run.box)
                above = max(above, em.above)
                below = max(below, em.below)
            }
            return (above, below)
        }

        let base: (above: Double, below: Double)
        if hasBase {
            base = bounds(allBaseRuns)
        } else {
            let em = EmBox(ruby)
            base = (em.above, em.below)
        }
        // Tracks stack outward from the base in source order. An over
        // track can extend above the line without moving its baseline.
        var upper = baseLocalBaseline - base.above
        var lower = baseLocalBaseline + base.below
        var overTracks: [RubyAnnotationTrack] = []
        var underTracks: [RubyAnnotationTrack] = []
        for input in trackInputs {
            let (ascent, descent) = bounds(input.slots.flatMap(\.runs))
            let height = ascent + descent
            let track = RubyAnnotationTrack(
                side: input.side,
                slots: input.slots,
                height: height,
                baseline: input.side == .over ? upper - descent : lower + ascent
            )
            if input.side == .over {
                overTracks.append(track)
                upper -= height
            } else {
                underTracks.append(track)
                lower += height
            }
        }
        overTracks.reverse()
        let totalHeight = underTracks.isEmpty ? baseHeight : max(baseHeight, lower)
        let pairBox = Box(node: ruby.node, style: [:], parent: nil, engine: engine)
        let verticalAlign = ruby["vertical-align"]
        if !verticalAlign.isEmpty { pairBox.style["vertical-align"] = verticalAlign }
        pairBox.frame.size = CGSize(width: totalWidth, height: totalHeight)

        return RubyPairLayout(
            box: pairBox,
            ruby: ruby,
            baseSlots: baseSlots,
            overTracks: overTracks,
            underTracks: underTracks,
            width: totalWidth,
            height: totalHeight,
            baseline: baseLocalBaseline,
            extraAscent: overTracks.isEmpty ? 0 : max(0, -upper),
            extraDescent: totalHeight - baseHeight
        )
    }

    // MARK: - Horizontal Alignment & Run Measurement

    /// Positions `runs` inside a ruby slot of `totalWidth` according to CSS Ruby 1 §4.2.
    static func positionedRuns(
        _ runs: [RubyRun],
        totalWidth: Double,
        runsWidth: Double,
        align: RubyAlign,
        engine: Engine
    ) -> [RubyPositionedRun] {
        guard !runs.isEmpty else { return [] }
        let extra = totalWidth - runsWidth
        guard extra.isFinite, extra > 0 else {
            return sequentialRuns(runs, startOffset: 0)
        }
        switch align {
        case .start:
            return sequentialRuns(runs, startOffset: 0)
        case .center:
            return sequentialRuns(runs, startOffset: extra / 2)
        case .spaceBetween, .spaceAround:
            let count = runs.reduce(0) { $0 + $1.text.count }
            guard count > 0 else { return [] }
            if count == 1 {
                return sequentialRuns(runs, startOffset: align == .spaceAround ? extra / 2 : 0)
            }
            var clusters: [(box: Box, text: String, width: Double)] = []
            clusters.reserveCapacity(count)
            for run in runs {
                for ch in run.text {
                    let text = String(ch)
                    let width = engine.textWidth(text, box: run.box, spacing: run.box.spacing)
                    clusters.append((run.box, text, width))
                }
            }
            let clusterTotal = clusters.reduce(0.0) { $0 + $1.width }
            let free = max(0, totalWidth - clusterTotal)
            guard free.isFinite, free > 0 else {
                return sequentialRuns(runs, startOffset: 0)
            }
            let step: Double
            let leading: Double
            if align == .spaceBetween {
                step = free / Double(count - 1)
                leading = 0
            } else {
                step = free / Double(count)
                leading = step / 2
            }
            // Keep a single styled run intact via tracking so display-list runs stay unsplit.
            if runs.count == 1 {
                return [
                    RubyPositionedRun(
                        box: runs[0].box,
                        text: runs[0].text,
                        xOffset: leading,
                        extraLetterSpacing: step
                    )
                ]
            }
            var positioned: [RubyPositionedRun] = []
            positioned.reserveCapacity(clusters.count)
            var cursor = leading
            for cluster in clusters {
                positioned.append(
                    RubyPositionedRun(
                        box: cluster.box,
                        text: cluster.text,
                        xOffset: cursor,
                        extraLetterSpacing: 0
                    )
                )
                cursor += cluster.width + step
            }
            return positioned
        }
    }

    private static func sequentialRuns(_ runs: [RubyRun], startOffset: Double) -> [RubyPositionedRun] {
        var positioned: [RubyPositionedRun] = []
        positioned.reserveCapacity(runs.count)
        var cursor = startOffset
        for run in runs where !run.text.isEmpty {
            positioned.append(
                RubyPositionedRun(box: run.box, text: run.text, xOffset: cursor, extraLetterSpacing: 0)
            )
            cursor += run.width
        }
        return positioned
    }

    private static func measureRuns(
        _ boxes: [Box],
        annotation: Box? = nil,
        width availableWidth: Double,
        engine: Engine
    ) -> [RubyRun] {
        var prepared: [(box: Box, text: String, collapses: Bool)] = []
        prepared.reserveCapacity(boxes.count)
        for box in boxes {
            engine.prepare(box, width: availableWidth)
            let mode = box.whiteSpaceCollapseKind
            let collapses = mode == .collapse || mode == .preserveBreaks
            let raw = collapses ? collapseASCIIWhitespace(box.node.data) : box.node.data
            let transformed = box.textTransform.apply(to: raw, continuesWord: false)
            prepared.append((box, transformed, collapses))
        }

        // Trim leading collapsible whitespace on the first run and trailing on the last run.
        while let first = prepared.first, first.collapses {
            let trimmed = String(first.text.drop { isASCIIWhitespace($0) })
            if trimmed.isEmpty {
                prepared.removeFirst()
            } else {
                prepared[0].text = trimmed
                break
            }
        }
        while let last = prepared.last, last.collapses {
            var text = last.text
            while let ch = text.last, isASCIIWhitespace(ch) { text.removeLast() }
            if text.isEmpty {
                prepared.removeLast()
            } else {
                prepared[prepared.count - 1].text = text
                break
            }
        }

        var runs: [RubyRun] = []
        runs.reserveCapacity(prepared.count)
        for entry in prepared where !entry.text.isEmpty {
            let runWidth = engine.textWidth(entry.text, box: entry.box, spacing: entry.box.spacing)
            runs.append(RubyRun(box: entry.box, annotation: annotation, text: entry.text, width: runWidth))
        }
        return runs
    }

    private static func isASCIIWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{000C}"
    }

    private static func collapseASCIIWhitespace(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var sawSpace = false
        for ch in input {
            if isASCIIWhitespace(ch) {
                if !sawSpace {
                    out.append(" ")
                    sawSpace = true
                }
            } else {
                out.append(ch)
                sawSpace = false
            }
        }
        return out
    }
}
