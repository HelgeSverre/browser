import CSS
import CoreText
import Foundation
import Graphics

/// The lines that one box draws along the text inside it (CSS Text Decoration 4 §2). Every line
/// keeps the color, thickness and position of that box while it crosses its descendants.
struct TextDecoration {
    private enum Style: String { case solid, double, dotted, dashed, wavy }
    enum SkipInk: String { case auto, none, all }

    /// A shaped text run drawn beneath or over this decoration, in layout coordinates.
    struct Run {
        let text: String
        let font: CTFont
        let origin: CGPoint
        let spacing: TextSpacing
    }

    /// Offsets and sizes are device pixels, below the baseline of `reference`.
    private struct Stroke {
        /// The top edge of the solid line, before rounding.
        let top: Double
        /// The distance from this line to the second line or the middle of the wave.
        let spread: Double
        let isAboveText: Bool
    }

    let origin: Box
    /// The box whose font and baseline place the lines.
    let reference: Box
    let skipInk: SkipInk
    private let color: Color
    private let style: Style
    private let thickness: Double
    private let strokes: [Stroke]
    private let scale: Double

    /// Whether the lines repeat a pattern, which continues from one text to the next.
    var isPatterned: Bool { style != .solid && style != .double }

    /// `root` is the block that holds the line. It places the lines of a box around it.
    init?(origin: Box, isInline: Bool, root: Box, scale: Double) {
        let reference = isInline ? origin : root
        self.init(
            style: origin.style,
            origin: origin,
            reference: reference,
            font: reference.font,
            referenceFontSize: reference.fontSize,
            originFontSize: origin.fontSize,
            fontMetrics: reference.fontMetrics,
            ink: origin.textFill,
            lengths: origin.lengths,
            scale: scale
        )
    }

    init?(
        style computed: ComputedStyle,
        origin: Box,
        reference: Box,
        font: CTFont,
        referenceFontSize: Double,
        originFontSize: Double,
        fontMetrics metrics: FontMetrics,
        ink: Color,
        lengths: CSSLength,
        scale: Double
    ) {
        guard let rawLines = computed["text-decoration-line"], !rawLines.isEmpty, rawLines != "none" else {
            return nil
        }
        let lines = splitWhitespace(rawLines)
        guard lines.contains(where: { $0 != "none" && $0 != "blink" }) else { return nil }
        let color = parseColor(computed["text-decoration-color"] ?? "", currentColor: ink) ?? ink
        self.origin = origin
        self.reference = reference
        self.color = color
        self.scale = scale
        style = Style(rawValue: computed["text-decoration-style"] ?? "") ?? .solid
        skipInk = SkipInk(rawValue: (computed["text-decoration-skip-ink"] ?? "").lowercased()) ?? .auto

        func resolveLength(_ key: String) -> Double? {
            guard let raw = computed[key], !raw.isEmpty else { return nil }
            return lengths.resolve(raw, basis: originFontSize)?.layoutUnit()
        }

        // Lengths round to device pixels. The automatic thickness is a tenth of an em.
        let requested = computed["text-decoration-thickness"] ?? ""
        if requested == "from-font", CTFontGetUnderlineThickness(font) > 0 {
            thickness = max(1, (CTFontGetUnderlineThickness(font) * scale).rounded())
        } else if !requested.isEmpty,
            let length = lengths.resolve(requested, basis: originFontSize)?.layoutUnit(), length >= 0
        {
            thickness = max(1, (length * scale).rounded())
        } else {
            thickness = max(1, referenceFontSize * scale / 10)
        }

        var strokes: [Stroke] = []
        if lines.contains("underline") {
            let offset = resolveLength("text-underline-offset").map { $0 * scale }
            let top =
                switch (computed["text-underline-position"] ?? "").lowercased() {
                case "from-font": -CTFontGetUnderlinePosition(font) * scale + (offset ?? 0)
                case "under": metrics.descent * scale + (offset ?? 0)
                default: offset ?? max(1, ceil(thickness / 2))
                }
            strokes.append(Stroke(top: top, spread: thickness + 1, isAboveText: false))
        }
        if lines.contains("overline") {
            let top = -metrics.ascent * scale - floor(thickness)
            strokes.append(Stroke(top: top, spread: -thickness - 1, isAboveText: false))
        }
        if lines.contains("line-through") {
            let top = -metrics.ascent * scale / 3 - thickness / 2
            // The wave stays on the line. A second line goes below the first.
            strokes.append(Stroke(top: top, spread: style == .wavy ? 0 : thickness + 1, isAboveText: true))
        }
        self.strokes = strokes
    }

    /// The part of the lines from `x` to `end` on either side of the glyphs. A pattern
    /// starts at `span.start` and fits `span`, the whole extent of the decorated text.
    /// Returns `skipped: true` when `text-decoration-skip-ink` interrupted this segment.
    func commands(
        aboveText: Bool,
        from x: Double,
        to end: Double,
        baseline: Double,
        span: (start: Double, end: Double),
        runs: [Run] = []
    ) -> (commands: [DrawCommand], skipped: Bool) {
        guard end > x else { return ([], false) }
        // CSS Text Decoration 4 §2.5: line-through is never skipped.
        if !aboveText, skipInk == .all, !runs.isEmpty {
            return ([], true)
        }
        var result: [DrawCommand] = []
        var skipped = false
        func fill(_ x: Double, _ top: Double, _ width: Double, _ height: Double, radius: Double = 0) {
            guard width > 0 else { return }
            let rect = CGRect(x: x, y: baseline + top / scale, width: width, height: height / scale)
            result.append(.fill(rect, color, radius: radius / scale))
        }
        func segments(forTop top: Double, height: Double) -> [ClosedRange<Double>] {
            guard !aboveText, skipInk == .auto, !runs.isEmpty else { return [x...end] }
            let bandTop = baseline + top / scale
            let bandBottom = bandTop + height / scale
            let padX = max(1.0, thickness) / scale
            let gaps = Self.glyphGaps(in: runs, band: bandTop...bandBottom, padX: padX, clip: x...end)
            guard !gaps.isEmpty else { return [x...end] }
            skipped = true
            return Self.subtract(gaps, from: x...end)
        }
        for stroke in strokes where stroke.isAboveText == aboveText {
            switch style {
            case .solid, .double:
                let height = floor(thickness)
                let firstTop = stroke.top.roundedHalfUp
                for seg in segments(forTop: firstTop, height: height) {
                    fill(seg.lowerBound, firstTop, seg.upperBound - seg.lowerBound, height)
                }
                if style == .double {
                    let secondTop = (stroke.top + stroke.spread).roundedHalfUp
                    for seg in segments(forTop: secondTop, height: height) {
                        fill(seg.lowerBound, secondTop, seg.upperBound - seg.lowerBound, height)
                    }
                }
            case .dotted, .dashed:
                let width = thickness.rounded()
                let top = floor(stroke.top + thickness / 2) - floor(width / 2)
                let dash = style == .dotted ? width : width * (width >= 3 ? 2 : 3)
                var gap = style == .dotted || width >= 3 ? width : width * 2
                // Small dots are square and keep an exact rhythm.
                let isRound = style == .dotted && width > 3
                if style == .dashed || isRound {
                    gap = Self.fittingGap(length: (span.end - span.start) * scale, dash: dash, gap: gap)
                }
                for seg in segments(forTop: top, height: width) {
                    forEachUnit(
                        of: (dash + gap) / scale,
                        from: seg.lowerBound,
                        to: seg.upperBound,
                        start: span.start
                    ) { start in
                        let length = min(dash / scale, span.end - start)
                        fill(start, top, length, width, radius: isRound ? width / 2 : 0)
                    }
                }
            case .wavy:
                var ink = color
                ink.w = 1
                guard let wave = Wave.image(thickness: thickness, color: ink) else { continue }
                let period = Double(wave.width) / scale
                let start = (span.start * scale).rounded() / scale
                let middle = (stroke.top + stroke.spread).roundedHalfUp
                let waveTop = middle - Double(wave.height / 2)
                for seg in segments(forTop: waveTop, height: Double(wave.height)) {
                    var units: ClosedRange<Double>?
                    forEachUnit(of: period, from: seg.lowerBound, to: seg.upperBound, start: start) {
                        units = (units?.lowerBound ?? $0)...$0
                    }
                    guard let units else { continue }
                    let rect = CGRect(
                        x: units.lowerBound,
                        y: baseline + waveTop / scale,
                        width: min(units.upperBound + period, span.end) - units.lowerBound,
                        height: Double(wave.height) / scale
                    )
                    guard rect.width > 0 else { continue }
                    let size = CGSize(width: period, height: rect.height)
                    let first = result.count
                    result.append(.tile(wave, rect, pattern: TilePattern(size: size)))
                    if color.w < 1 {
                        result.isolate(GroupEffects(opacity: Double(color.w)), from: first)
                    }
                }
            }
        }
        return (result, skipped)
    }

    /// Computes merged horizontal intervals where glyph outlines cross `band` in layout coordinates.
    private static func glyphGaps(
        in runs: [Run],
        band: ClosedRange<Double>,
        padX: Double,
        clip: ClosedRange<Double>
    ) -> [ClosedRange<Double>] {
        var intervals: [ClosedRange<Double>] = []
        for run in runs where !run.text.isEmpty {
            let line = CTLineCreateWithAttributedString(
                attributedText(run.text, font: run.font, spacing: run.spacing)
            )
            let ctRuns = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            for ctRun in ctRuns {
                let count = CTRunGetGlyphCount(ctRun)
                guard count > 0 else { continue }
                let attributes = CTRunGetAttributes(ctRun) as NSDictionary
                let font = (attributes[kCTFontAttributeName] as! CTFont?) ?? run.font
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                var bounds = [CGRect](repeating: .zero, count: count)
                CTRunGetGlyphs(ctRun, CFRange(), &glyphs)
                CTRunGetPositions(ctRun, CFRange(), &positions)
                CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &bounds, count)
                for index in 0..<count {
                    // CoreText Y is up from the baseline; layout Y is down.
                    let glyphBaselineY = run.origin.y - positions[index].y
                    let localMinY = glyphBaselineY - band.upperBound
                    let localMaxY = glyphBaselineY - band.lowerBound
                    let rect = bounds[index]
                    guard !rect.isNull, rect.maxY >= localMinY, rect.minY <= localMaxY,
                        let path = CTFontCreatePathForGlyph(font, glyphs[index], nil)
                    else { continue }
                    let hit = horizontalOverlap(of: path, in: localMinY...localMaxY)
                    for span in hit {
                        let lo = max(
                            clip.lowerBound,
                            run.origin.x + positions[index].x + span.lowerBound - padX
                        )
                        let hi = min(
                            clip.upperBound,
                            run.origin.x + positions[index].x + span.upperBound + padX
                        )
                        if hi > lo { intervals.append(lo...hi) }
                    }
                }
            }
        }
        return merge(intervals)
    }

    /// Returns horizontal intervals where a glyph path's outline or interior crosses `yRange` (Y-up).
    private static func horizontalOverlap(
        of path: CGPath,
        in yRange: ClosedRange<Double>
    ) -> [ClosedRange<Double>] {
        var intervals: [ClosedRange<Double>] = []
        var crossings: [Double] = []
        let midY = (yRange.lowerBound + yRange.upperBound) / 2
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero

        func recordSegment(_ a: CGPoint, _ b: CGPoint) {
            let loY = min(a.y, b.y)
            let hiY = max(a.y, b.y)
            guard hiY >= yRange.lowerBound, loY <= yRange.upperBound else { return }
            if a.y == b.y {
                let loX = min(a.x, b.x)
                let hiX = max(a.x, b.x)
                intervals.append(loX...hiX)
                return
            }
            let dy = b.y - a.y
            let t0 = max(0.0, min(1.0, (yRange.lowerBound - a.y) / dy))
            let t1 = max(0.0, min(1.0, (yRange.upperBound - a.y) / dy))
            let x0 = a.x + (b.x - a.x) * t0
            let x1 = a.x + (b.x - a.x) * t1
            intervals.append(min(x0, x1)...max(x0, x1))
            if (a.y <= midY && b.y > midY) || (b.y <= midY && a.y > midY) {
                let t = (midY - a.y) / dy
                crossings.append(a.x + (b.x - a.x) * t)
            }
        }

        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let points = element.points
            switch element.type {
            case .moveToPoint:
                current = points[0]
                subpathStart = current
            case .addLineToPoint:
                recordSegment(current, points[0])
                current = points[0]
            case .addQuadCurveToPoint:
                let p0 = current
                let p1 = points[0]
                let p2 = points[1]
                var prev = p0
                for step in 1...8 {
                    let t = Double(step) / 8.0
                    let u = 1.0 - t
                    let next = CGPoint(
                        x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
                        y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y
                    )
                    recordSegment(prev, next)
                    prev = next
                }
                current = p2
            case .addCurveToPoint:
                let p0 = current
                let p1 = points[0]
                let p2 = points[1]
                let p3 = points[2]
                var prev = p0
                for step in 1...8 {
                    let t = Double(step) / 8.0
                    let u = 1.0 - t
                    let next = CGPoint(
                        x: u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
                        y: u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y
                    )
                    recordSegment(prev, next)
                    prev = next
                }
                current = p3
            case .closeSubpath:
                if current != subpathStart { recordSegment(current, subpathStart) }
                current = subpathStart
            @unknown default:
                break
            }
        }
        crossings.sort()
        for pair in stride(from: 0, to: crossings.count - 1, by: 2) {
            intervals.append(crossings[pair]...crossings[pair + 1])
        }
        return merge(intervals)
    }

    private static func merge(_ intervals: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        guard intervals.count > 1 else { return intervals }
        let sorted = intervals.sorted { $0.lowerBound < $1.lowerBound }
        var result = [sorted[0]]
        for next in sorted.dropFirst() {
            let last = result[result.count - 1]
            if next.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, next.upperBound)
            } else {
                result.append(next)
            }
        }
        return result
    }

    private static func subtract(
        _ gaps: [ClosedRange<Double>],
        from range: ClosedRange<Double>
    ) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        var cursor = range.lowerBound
        for gap in gaps {
            if gap.lowerBound > cursor {
                result.append(cursor...min(gap.lowerBound, range.upperBound))
            }
            cursor = max(cursor, gap.upperBound)
            if cursor >= range.upperBound { break }
        }
        if cursor < range.upperBound { result.append(cursor...range.upperBound) }
        return result
    }

    /// Each repetition belongs to the text in which it starts, so none is divided.
    private func forEachUnit(
        of period: Double,
        from x: Double,
        to end: Double,
        start: Double,
        _ body: (Double) -> Void
    ) {
        guard period.isFinite else {
            if x <= start { body(start) }
            return
        }
        let tolerance = 1e-6
        var index = max(0, ceil((x - start) / period - tolerance))
        while start + index * period < end - tolerance * period {
            body(start + index * period)
            index += 1
        }
    }

    /// Adjust the gap so that the line starts and ends with a whole dash, as Chrome does.
    private static func fittingGap(length: Double, dash: Double, gap: Double) -> Double {
        let count = floor((length + gap) / (dash + gap))
        let wide = count > 1 ? (length - count * dash) / (count - 1) : .infinity
        let narrow = count > 0 ? (length - (count + 1) * dash) / count : .infinity
        return narrow <= 0 || abs(wide - gap) < abs(narrow - gap) ? wide : narrow
    }

    /// One period of a wavy line, in device pixels.
    private enum Wave {
        nonisolated(unsafe) private static let images = NSCache<NSString, CGImage>()

        static func image(thickness: Double, color: Color) -> CGImage? {
            let key = "\(thickness) \(color)" as NSString
            if let image = images.object(forKey: key) { return image }
            // The proportions match Chrome's. Whole periods tile without a seam.
            let period = 1 + 2 * (2 * thickness + 0.5).rounded()
            let reach = 0.5 + (3 * thickness + 0.5).rounded()
            let half = ceil(reach * 0.3 + thickness / 2) + 1
            let height = 2 * half + 1
            guard period.isFinite, height.isFinite, let width = Int(exactly: period),
                let rows = Int(exactly: height), let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: nil,
                    width: width,
                    height: rows,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return nil }
            context.translateBy(x: 0, y: height / 2)
            context.scaleBy(x: 1, y: -1)
            context.move(to: CGPoint(x: -period, y: 0))
            for start in [-period, 0, period] {
                context.addCurve(
                    to: CGPoint(x: start + period, y: 0),
                    control1: CGPoint(x: start + period / 2, y: reach),
                    control2: CGPoint(x: start + period / 2, y: -reach)
                )
            }
            context.setLineWidth(thickness)
            context.setStrokeColor(color.cgColor)
            context.strokePath()
            guard let image = context.makeImage() else { return nil }
            images.setObject(image, forKey: key)
            return image
        }
    }
}

/// The solid lines of the last text. The next text makes them longer, because separate fills would
/// leave a lighter column where their antialiased edges meet.
struct SolidDecorations {
    typealias Strokes = (decoration: TextDecoration, commands: [DrawCommand], skipped: Bool)

    /// The positions of the lines below the last text among the commands.
    private var below: [(origin: Box, positions: Range<Int>)] = []
    /// The number of commands through the last text for each box. They end the list.
    private var above: [(origin: Box, count: Int)] = []
    /// The lines that continue after the text being painted.
    private var continued: [Strokes] = []
    private var end = 0.0
    private var commandCount = 0
    private var groupCount = 0

    /// Paint the lines below the text from `x` to `end`. Returns the position of
    /// the first one, and all of them at their present length.
    mutating func paintBelow(
        _ strokes: [Strokes],
        from x: Double,
        to end: Double,
        groups: Int,
        in commands: inout [DrawCommand]
    ) -> (first: Int, painted: [DrawCommand]) {
        // Anything painted after the last text, or room before this one, ends the lines.
        if x != self.end || commands.count != commandCount || groups != groupCount {
            self = SolidDecorations()
        }
        // Lines through the text stay above all of it. Keep the order of nested boxes.
        continued = []
        if above.allSatisfy({ last in strokes.contains { $0.decoration.origin === last.origin } }) {
            var start = commands.count - above.reduce(0) { $0 + $1.count }
            for stroke in strokes {
                guard let last = above.first(where: { $0.origin === stroke.decoration.origin }) else {
                    continue
                }
                continued.append((stroke.decoration, Array(commands[start..<start + last.count]), false))
                start += last.count
            }
            commands.removeLast(above.reduce(0) { $0 + $1.count })
        }
        above = []

        var first = commands.count
        var painted: [DrawCommand] = []
        var positions: [(origin: Box, positions: Range<Int>)] = []
        for (decoration, added, skipped) in strokes where !added.isEmpty || skipped {
            if skipped {
                commands += added
                if !added.isEmpty { painted += added }
                continue
            }
            if let last = below.first(where: { $0.origin === decoration.origin }) {
                for index in last.positions { commands[index] = commands[index].lengthened(to: end) }
                first = min(first, last.positions.lowerBound)
                positions.append(last)
            } else {
                commands += added
                positions.append((decoration.origin, commands.count - added.count..<commands.count))
            }
            painted += commands[positions[positions.count - 1].positions]
            if decoration.isPatterned { positions.removeLast() }
        }
        below = positions
        self.end = end
        groupCount = groups
        return (first, painted)
    }

    /// Paint the lines through the text, and return them at their present length.
    mutating func paintAbove(_ strokes: [Strokes], in commands: inout [DrawCommand]) -> [DrawCommand] {
        var painted: [DrawCommand] = []
        for (decoration, added, _) in strokes where !added.isEmpty {
            let last = continued.first { $0.decoration.origin === decoration.origin }?.commands
            let lines = last?.map { $0.lengthened(to: end) } ?? added
            painted += lines
            above.append((decoration.origin, lines.count))
        }
        commands += painted
        if strokes.contains(where: { $0.decoration.isPatterned && !$0.commands.isEmpty }) { above = [] }
        commandCount = commands.count
        return painted
    }
}

extension DrawCommand {
    fileprivate func lengthened(to end: Double) -> DrawCommand {
        guard case .fill(var rect, let color, let radii) = self else { return self }
        rect.size.width = end - rect.minX
        return .fill(rect, color, radii: radii)
    }
}

extension Double {
    fileprivate var roundedHalfUp: Double { floor(self + 0.5) }
}

extension Box {
    private static func isAtomicInline(_ display: String) -> Bool {
        let kind = Display(display)
        return kind.isInlinePrefixed || kind == .webkitInlineBox
    }

    /// Whether the children are the items of a flex or grid container, which are block-level
    /// (CSS Display 3 §2.7). A legacy box wraps its inline children instead.
    var blockifiesChildren: Bool { (isFlex || isGrid) && !isLegacyFlexbox }

    /// The parent, if its decorations also cross a child of this kind. They do not cross floats,
    /// atomic inlines and boxes out of flow (CSS Text Decoration 4 §2.1).
    static func decorationParent(
        _ parent: Box?,
        display: String,
        style: ComputedStyle,
        outOfFlow: Bool
    ) -> Box? {
        guard !outOfFlow, !style.floatSideKind.isFloating else { return nil }
        guard isAtomicInline(display) else { return parent }
        var container = parent
        while let box = container, box.displayKind.isContents { container = box.decorationParent }
        return container?.blockifiesChildren == true ? parent : nil
    }

    /// The boxes that decorate this text, outermost first.
    var decoratingBoxes: [Box] {
        var result: [Box] = []
        var current: Box? = self
        while let box = current {
            // A box without a principal box of its own draws nothing.
            if box.node.tag != "#text", !box.displayKind.isContents,
                let line = box.style["text-decoration-line"], line != "none"
            {
                result.append(box)
            }
            current = box.decorationParent
        }
        return result.reversed()
    }
}

/// Emphasis marks drawn above or below each grapheme cluster of a text run
/// (CSS Text Decoration 4 §3).
struct TextEmphasis {
    private static let marks: [String: String] = [
        "filled dot": "\u{2022}",
        "open dot": "\u{25E6}",
        "filled circle": "\u{25CF}",
        "open circle": "\u{25CB}",
        "filled double-circle": "\u{25C9}",
        "open double-circle": "\u{25CE}",
        "filled triangle": "\u{25B2}",
        "open triangle": "\u{25B3}",
        "filled sesame": "\u{FE45}",
        "open sesame": "\u{FE46}",
    ]

    struct Skip: OptionSet {
        let rawValue: UInt8

        static let spaces = Skip(rawValue: 1 << 0)
        static let punctuation = Skip(rawValue: 1 << 1)
        static let symbols = Skip(rawValue: 1 << 2)
        static let narrow = Skip(rawValue: 1 << 3)
        static let `default`: Skip = [.spaces, .punctuation]

        init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        init(_ raw: String) {
            let tokens = splitWhitespace(raw.lowercased())
            guard !tokens.isEmpty else {
                self = .default
                return
            }
            if tokens == ["none"] {
                self = []
                return
            }
            var result: Skip = []
            for token in tokens {
                switch token {
                case "spaces": result.insert(.spaces)
                case "punctuation": result.insert(.punctuation)
                case "symbols": result.insert(.symbols)
                case "narrow": result.insert(.narrow)
                default:
                    self = .default
                    return
                }
            }
            self = result
        }
    }

    let mark: String
    let isUnder: Bool
    let color: Color
    let skip: Skip
    let font: CTFont
    let width: Double

    init?(box: Box) {
        let style = box["text-emphasis-style"]
        guard !style.isEmpty, style != "none" else { return nil }
        let resolvedMark: String
        if let mapped = Self.marks[style] {
            resolvedMark = mapped
        } else if let first = cssStrings(in: style).first?.first {
            resolvedMark = String(first)
        } else {
            return nil
        }
        mark = resolvedMark
        isUnder = splitWhitespace(box["text-emphasis-position"]).contains("under")
        skip = Skip(box["text-emphasis-skip"])
        let colorValue = box["text-emphasis-color"]
        if colorValue.isEmpty || colorValue.lowercased() == "currentcolor" {
            color = box.textInk
        } else {
            color = parseColor(colorValue, currentColor: box.textFill) ?? box.textFill
        }
        font = CTFontCreateCopyWithAttributes(box.font, max(1, box.fontSize * 0.5), nil, nil)
        let line = CTLineCreateWithAttributedString(attributedText(mark, font: font, spacing: TextSpacing()))
        width = CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    func paint(
        text: String,
        font baseFont: CTFont,
        spacing: TextSpacing,
        origin: CGPoint,
        into commands: inout [DrawCommand]
    ) {
        guard !text.isEmpty else { return }
        let line = CTLineCreateWithAttributedString(
            attributedText(text, font: baseFont, spacing: spacing)
        )
        let (baseAscent, baseDescent) = lineExtent(of: baseFont)
        let (markAscent, markDescent) = lineExtent(of: font)
        let markY =
            isUnder
            ? origin.y + baseDescent + markAscent
            : origin.y - baseAscent - markDescent
        var utf16Offset = 0
        for character in text {
            let nextOffset = utf16Offset + character.utf16.count
            defer { utf16Offset = nextOffset }
            guard !character.unicodeScalars.allSatisfy({ Self.shouldSkip($0, skip: skip) }) else { continue }
            let startX = CTLineGetOffsetForStringIndex(line, utf16Offset, nil)
            let endX = CTLineGetOffsetForStringIndex(line, nextOffset, nil)
            let centerX = origin.x + (startX + endX) / 2
            commands.append(
                .text(
                    mark,
                    font,
                    color,
                    origin: CGPoint(x: centerX - width / 2, y: markY),
                    spacing: TextSpacing()
                )
            )
        }
    }

    private static func shouldSkip(_ scalar: Unicode.Scalar, skip: Skip) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .nonspacingMark, .enclosingMark:
            return true
        default:
            break
        }
        if skip.contains(.spaces), scalar.properties.isWhitespace {
            return true
        }
        if skip.contains(.punctuation), CharacterSet.punctuationCharacters.contains(scalar) {
            return true
        }
        if skip.contains(.symbols), CharacterSet.symbols.contains(scalar) {
            return true
        }
        if skip.contains(.narrow), !isWideOrFullwidth(scalar) {
            return true
        }
        return false
    }

    /// East Asian Width W/F ranges used by CSS Text Decoration 4 §3.4 `narrow` skipping.
    private static func isWideOrFullwidth(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F,
            0x2E80...0x303E,
            0x3041...0x33FF,
            0x3400...0x4DBF,
            0x4E00...0xA4CF,
            0xAC00...0xD7A3,
            0xF900...0xFAFF,
            0xFE10...0xFE6F,
            0xFF00...0xFF60,
            0xFFE0...0xFFE6,
            0x1F300...0x1FAFF,
            0x20000...0x2FFFD,
            0x30000...0x3FFFD:
            return true
        default:
            return false
        }
    }
}
