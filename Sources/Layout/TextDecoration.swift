import CSS
import CoreText
import Foundation
import Graphics

/// The lines that one box draws along the text inside it (CSS Text Decoration 4 §2). Every line
/// keeps the color, thickness and position of that box while it crosses its descendants.
struct TextDecoration {
    private enum Style: String { case solid, double, dotted, dashed, wavy }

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
        let lines = splitWhitespace(computed["text-decoration-line"] ?? "")
        let color = parseColor(computed["text-decoration-color"] ?? "", currentColor: ink) ?? ink
        guard lines.contains(where: { $0 != "none" && $0 != "blink" }) else { return nil }
        self.origin = origin
        self.reference = reference
        self.color = color
        self.scale = scale
        style = Style(rawValue: computed["text-decoration-style"] ?? "") ?? .solid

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
    func commands(
        aboveText: Bool,
        from x: Double,
        to end: Double,
        baseline: Double,
        span: (start: Double, end: Double)
    ) -> [DrawCommand] {
        guard end > x else { return [] }
        var result: [DrawCommand] = []
        func fill(_ x: Double, _ top: Double, _ width: Double, _ height: Double, radius: Double = 0) {
            guard width > 0 else { return }
            let rect = CGRect(x: x, y: baseline + top / scale, width: width, height: height / scale)
            result.append(.fill(rect, color, radius: radius / scale))
        }
        for stroke in strokes where stroke.isAboveText == aboveText {
            switch style {
            case .solid, .double:
                fill(x, stroke.top.roundedHalfUp, end - x, floor(thickness))
                if style == .double {
                    fill(x, (stroke.top + stroke.spread).roundedHalfUp, end - x, floor(thickness))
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
                forEachUnit(of: (dash + gap) / scale, from: x, to: end, start: span.start) { start in
                    let length = min(dash / scale, span.end - start)
                    fill(start, top, length, width, radius: isRound ? width / 2 : 0)
                }
            case .wavy:
                var ink = color
                ink.w = 1
                guard let wave = Wave.image(thickness: thickness, color: ink) else { continue }
                let period = Double(wave.width) / scale
                let start = (span.start * scale).rounded() / scale
                var units: ClosedRange<Double>?
                forEachUnit(of: period, from: x, to: end, start: start) {
                    units = (units?.lowerBound ?? $0)...$0
                }
                guard let units else { continue }
                let middle = (stroke.top + stroke.spread).roundedHalfUp
                let rect = CGRect(
                    x: units.lowerBound,
                    y: baseline + (middle - Double(wave.height / 2)) / scale,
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
    typealias Strokes = (decoration: TextDecoration, commands: [DrawCommand])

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
                continued.append((stroke.decoration, Array(commands[start..<start + last.count])))
                start += last.count
            }
            commands.removeLast(above.reduce(0) { $0 + $1.count })
        }
        above = []

        var first = commands.count
        var painted: [DrawCommand] = []
        var positions: [(origin: Box, positions: Range<Int>)] = []
        for (decoration, added) in strokes where !added.isEmpty {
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
        for (decoration, added) in strokes where !added.isEmpty {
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
        display != "inline" && (display.hasPrefix("inline") || display.hasPrefix("-webkit-inline"))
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
        let float = style["float"] ?? "none"
        guard !outOfFlow, float.isEmpty || float == "none" else { return nil }
        guard isAtomicInline(display) else { return parent }
        var container = parent
        while let box = container, box.display == "contents" { container = box.decorationParent }
        return container?.blockifiesChildren == true ? parent : nil
    }

    /// The boxes that decorate this text, outermost first.
    var decoratingBoxes: [Box] {
        var result: [Box] = []
        var current: Box? = self
        while let box = current {
            // A box without a principal box of its own draws nothing.
            if box.node.tag != "#text", box.display != "contents",
                let line = box.style["text-decoration-line"], line != "none"
            {
                result.append(box)
            }
            current = box.decorationParent
        }
        return result.reversed()
    }
}
