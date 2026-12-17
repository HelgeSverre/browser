import CSS
import CoreText
import DOM
import Foundation
import Graphics

/// Caret geometry in client CSS pixels, with an unscrolled horizontal goal
/// in the control's text coordinates for subsequent vertical moves.
package struct TextControlCaret: Sendable {
    package let offset: Int
    package let preferredX: Double
    package let rect: CGRect
}

extension Node {
    var isTextEntryControl: Bool {
        guard namespace == .html else { return false }
        if tag == "textarea" { return true }
        guard tag == "input" else { return false }
        switch inputType {
        case "text", "search", "tel", "url", "email", "password": return true
        default: return false
        }
    }
}

extension Box {
    var usesTextControl: Bool { node.isTextEntryControl }

    var textControlLineHeight: Double {
        node.tag == "textarea" ? lineHeight : max(lineHeight, fontMetrics.normalHeight)
    }

    var textControlHeight: Double {
        min(
            33_554_431,
            textControlLineHeight * Double(node.tag == "textarea" ? fieldCount("rows", default: 2) : 1)
        )
    }

    var textControlBaseline: Double? {
        guard usesTextControl, node.tag == "input" else { return nil }
        let height = max(0, frame.height - extras.height)
        return border.top + padding.top + (height - textControlLineHeight) / 2
            + fontMetrics.baseline(lineHeight: textControlLineHeight)
    }

    var textControlWidth: Double {
        let multiline = node.tag == "textarea"
        let count = fieldCount(multiline ? "cols" : "size", default: 20)
        let average = zeroAdvance.rounded()
        let widest =
            multiline
            ? average
            : max(
                average,
                CTFontGetAdvancesForGlyphs(
                    font,
                    .horizontal,
                    [CTFontGetGlyphWithName(font, "W" as CFString)],
                    nil,
                    1
                )
            )
        return min(33_554_431, (Double(count - 1) * average + widest).rounded())
    }

    private func fieldCount(_ attribute: String, default fallback: Int) -> Int {
        let raw = node[attribute]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let digits = (raw.first == "+" ? raw.dropFirst() : raw[...]).prefix { $0.isASCII && $0.isNumber }
        guard let count = Int(digits), count > 0 else { return fallback }
        return min(count, Int(Int32.max))
    }
}

/// The private editing surface shares its shaped lines between paint and
/// hit testing. It never adds runs to the page's rendered-text index.
struct TextControlGeometry {
    private struct Line {
        let paragraph: NSString
        let shaped: CTLine
        let paragraphOffset: Int
        let localRange: Range<Int>
        let left: Double
        let top: Double

        var range: Range<Int> {
            (paragraphOffset + localRange.lowerBound)..<(paragraphOffset + localRange.upperBound)
        }

        func x(for offset: Int) -> Double {
            guard !localRange.isEmpty else { return left }
            return left + CTLineGetOffsetForStringIndex(shaped, offset - paragraphOffset, nil)
        }

        func offset(at x: Double) -> Int {
            guard !localRange.isEmpty else { return range.lowerBound }
            let index = CTLineGetStringIndexForPosition(shaped, CGPoint(x: x - left, y: 0))
            let clamped = min(max(index, localRange.lowerBound), localRange.upperBound)
            if clamped == localRange.upperBound { return paragraphOffset + clamped }
            let cluster = paragraph.rangeOfComposedCharacterSequence(at: clamped)
            let start = paragraphOffset + max(localRange.lowerBound, cluster.location)
            let end = paragraphOffset + min(localRange.upperBound, NSMaxRange(cluster))
            return abs(self.x(for: start) - x) <= abs(self.x(for: end) - x) ? start : end
        }

        func selectedIntervals(_ selection: Range<Int>) -> [ClosedRange<Double>] {
            guard range.overlaps(selection) else { return [] }
            var intervals: [ClosedRange<Double>] = []
            var previous: (x: Double, index: Int)?
            CTLineEnumerateCaretOffsets(shaped) { offset, index, _, _ in
                let x = left + offset
                defer { previous = (x, paragraphOffset + index) }
                guard let previous, previous.x < x else { return }
                let current = paragraphOffset + index
                let covered = min(previous.index, current)...max(previous.index, current)
                guard covered.overlaps(selection) else { return }
                if let last = intervals.last, last.upperBound == previous.x {
                    intervals[intervals.count - 1] = last.lowerBound...x
                } else {
                    intervals.append(previous.x...x)
                }
            }
            return intervals
        }

        func commands(at origin: CGPoint, color: Color, spacing: TextSpacing) -> [DrawCommand] {
            var commands: [DrawCommand] = []
            for raw in CTLineGetGlyphRuns(shaped) as NSArray {
                let run = raw as! CTRun
                guard CTRunGetGlyphCount(run) > 0 else { continue }
                let range = CTRunGetStringRange(run)
                let text = paragraph.substring(with: NSRange(location: range.location, length: range.length))
                let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                var position = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                commands.append(
                    .text(
                        text,
                        font,
                        color,
                        origin: CGPoint(x: origin.x + left + position.x, y: origin.y - position.y),
                        spacing: spacing
                    )
                )
            }
            return commands
        }
    }

    private let lines: [Line]
    private let height: Double
    private let baseline: Double
    private let bounds: CGRect
    private let origin: CGPoint
    private let offsets: [Int]
    let showsPlaceholder: Bool
    private let focused: Bool
    private let selection: Range<Int>?

    init(_ box: Box, bounds: CGRect) {
        let node = box.node
        self.bounds = bounds
        height = box.textControlLineHeight
        baseline = box.fontMetrics.baseline(lineHeight: height)
        let multiline = node.tag == "textarea"
        let value = node.controlValue
        focused = node.userActionState.contains(.focus) && !node.isDisabledFormControl

        // Preserve DOM UTF-16 offsets without ever sending plaintext passwords
        // to the shaper or the display list.
        var offsets: [Int] = []
        var display = value
        if node.tag == "input", node.inputType == "password" {
            offsets = [0]
            for cluster in value { offsets.append(offsets[offsets.count - 1] + cluster.utf16.count) }
            display = String(repeating: "•", count: offsets.count - 1)
        }
        self.offsets = offsets

        let hint = node["placeholder"] ?? ""
        showsPlaceholder = value.isEmpty && !hint.isEmpty
        if showsPlaceholder {
            display =
                multiline
                ? hint
                : hint.replacingOccurrences(of: "\r", with: "")
                    .replacingOccurrences(of: "\n", with: "")
        }
        let wraps = multiline && node["wrap"]?.asciiLowercased != "off" && box["text-wrap-mode"] != "nowrap"
        let firstTop = multiline ? 0 : (bounds.height - height) / 2
        lines = Self.makeLines(display, box: box, width: bounds.width, firstTop: firstTop, wraps: wraps)
        selection = node.textSelection?.range

        var offset = CGPoint.zero
        if focused, !showsPlaceholder, let active = node.textSelection, height > 0 {
            let index = Self.displayOffset(
                active.direction == .backward ? active.range.lowerBound : active.range.upperBound,
                offsets: offsets
            )
            let line = lines[Self.lineIndex(at: index, in: lines)]
            offset.x = max(0, line.x(for: index) + 1 - bounds.width)
            if multiline { offset.y = max(0, line.top + height - bounds.height) }
        }
        origin = CGPoint(x: bounds.minX - offset.x, y: bounds.minY - offset.y)
    }

    private static func makeLines(
        _ text: String,
        box: Box,
        width: Double,
        firstTop: Double,
        wraps: Bool
    ) -> [Line] {
        var lines: [Line] = []
        var offset = 0
        let rtl = box["direction"] == "rtl"
        let alignment = box["text-align"]
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        for paragraph in paragraphs.isEmpty ? [""] : paragraphs {
            let string = String(paragraph)
            let contents = string as NSString
            let attributed = NSMutableAttributedString(string: "")
            box.fontCascade.forEachRun(in: string) { text, font in
                attributed.append(attributedText(text, font: font, spacing: box.spacing))
            }
            // Resolve paragraph direction once, before wrapping.
            var direction: CTWritingDirection = rtl ? .rightToLeft : .leftToRight
            let paragraphStyle = withUnsafePointer(to: &direction) { value in
                var setting = CTParagraphStyleSetting(
                    spec: .baseWritingDirection,
                    valueSize: MemoryLayout<CTWritingDirection>.size,
                    value: value
                )
                return CTParagraphStyleCreate(&setting, 1)
            }
            attributed.addAttribute(
                .init(kCTParagraphStyleAttributeName as String),
                value: paragraphStyle,
                range: NSRange(location: 0, length: attributed.length)
            )
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            var start = 0
            repeat {
                var length = contents.length - start
                if wraps, length > 0 {
                    let suggested = CTTypesetterSuggestLineBreak(typesetter, start, max(0, width))
                    length =
                        suggested > 0
                        ? min(length, suggested) : contents.rangeOfComposedCharacterSequence(at: start).length
                }
                let end = start + length
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length))
                let free = max(0, width - CTLineGetTypographicBounds(line, nil, nil, nil))
                let left: Double =
                    switch alignment {
                    case "center": free / 2
                    case "right": free
                    case "left": 0
                    case "end": rtl ? 0 : free
                    default: rtl ? free : 0
                    }
                lines.append(
                    Line(
                        paragraph: contents,
                        shaped: line,
                        paragraphOffset: offset,
                        localRange: start..<end,
                        left: left,
                        top: firstTop + Double(lines.count) * box.textControlLineHeight
                    )
                )
                start = end
            } while start < contents.length
            offset += contents.length + 1
        }
        return lines
    }

    private static func displayOffset(_ offset: Int, offsets: [Int]) -> Int {
        guard !offsets.isEmpty else { return offset }
        var lower = 0
        var upper = offsets.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if offsets[middle] < offset { lower = middle + 1 } else { upper = middle }
        }
        return min(lower, offsets.count - 1)
    }

    private func sourceOffset(_ display: Int) -> Int {
        offsets.isEmpty ? display : offsets[min(max(0, display), offsets.count - 1)]
    }

    private static func lineIndex(at offset: Int, in lines: [Line]) -> Int {
        lines.lastIndex { $0.range.lowerBound <= offset } ?? 0
    }

    func position(at point: CGPoint) -> Int {
        guard !showsPlaceholder, height > 0 else { return 0 }
        let row = min(Double(lines.count - 1), max(0, floor((point.y - origin.y - lines[0].top) / height)))
        return sourceOffset(lines[Int(row)].offset(at: point.x - origin.x))
    }

    func caret(from offset: Int, movingByLines delta: Int, preferredX: Double?) -> TextControlCaret {
        let display = showsPlaceholder ? 0 : Self.displayOffset(max(0, offset), offsets: offsets)
        let index = Self.lineIndex(at: display, in: lines)
        let source = lines[index]
        let goal =
            preferredX.flatMap { $0.isFinite ? $0 : nil }
            ?? source.x(for: min(display, source.range.upperBound))
        let destination = lines[index + min(max(-index, delta), lines.count - 1 - index)]
        let target =
            showsPlaceholder
            ? 0 : delta == 0 ? min(display, source.range.upperBound) : destination.offset(at: goal)
        return TextControlCaret(
            offset: sourceOffset(target),
            preferredX: goal,
            rect: CGRect(
                x: origin.x + destination.x(for: target),
                y: origin.y + destination.top,
                width: 1,
                height: height
            )
        )
    }

    func paint(
        box: Box,
        placeholderColor: Color,
        palette: SelectionPalette,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard !bounds.isEmpty else { return }
        let selection = focused && !showsPlaceholder ? selection : nil
        let selected = selection.map {
            Self.displayOffset(
                $0.lowerBound,
                offsets: offsets
            )..<Self.displayOffset($0.upperBound, offsets: offsets)
        }
        commands.append(.clip(bounds.snapped(to: scale), radii: .zero))
        for line in lines {
            let top = origin.y + line.top
            guard top < bounds.maxY, top + height > bounds.minY else { continue }
            let baselineOrigin = CGPoint(x: origin.x, y: top + baseline)
            let color = showsPlaceholder ? placeholderColor : box.color
            let highlights = selected.map(line.selectedIntervals) ?? []
            let rects = highlights.map {
                CGRect(
                    x: origin.x + $0.lowerBound,
                    y: top,
                    width: $0.upperBound - $0.lowerBound,
                    height: height
                )
                .snapped(to: scale)
            }
            for rect in rects { commands.append(.fill(rect, palette.background, radii: .zero)) }
            for rect in rects { commands.append(.clipOut(rect, radii: .zero)) }
            commands.append(contentsOf: line.commands(at: baselineOrigin, color: color, spacing: box.spacing))
            for _ in rects { commands.append(.restore) }
            if !rects.isEmpty {
                let selectedCommands = line.commands(
                    at: baselineOrigin,
                    color: palette.foreground,
                    spacing: box.spacing
                )
                for rect in rects {
                    commands.append(.clip(rect, radii: .zero))
                    commands.append(contentsOf: selectedCommands)
                    commands.append(.restore)
                }
            }
        }
        if focused, let selected = self.selection, selected.isEmpty {
            let caret = caret(from: selected.lowerBound, movingByLines: 0, preferredX: nil).rect.snapped(
                to: scale
            )
            commands.append(.fill(caret, parseColor(box["caret-color"]) ?? box.color, radii: .zero))
        }
        commands.append(.restore)
    }
}
