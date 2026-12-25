import CSS
import CoreText
import DOM
import Foundation
import Graphics

/// Caret geometry in client CSS pixels, with an unscrolled horizontal goal
/// in the control's text coordinates for subsequent vertical moves.
package struct TextControlCaret: Sendable {
    package let offset: Int
    package let lineRange: Range<Int>
    package let preferredX: Double
    package let rect: CGRect
}

extension Box {
    var usesTextControl: Bool { node.isTextEntryControl }

    /// Font selection must see the same string as shaping, including password masking.
    var textControlContent: (text: String, placeholder: Bool, offsets: [Int]) {
        let value = node.controlValue
        if value.isEmpty, let hint = node["placeholder"], !hint.isEmpty {
            let display =
                node.tag == "textarea"
                ? hint
                : hint.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let transformed = transformControlText(display)
            return (
                transformed.text, true,
                node.isPasswordField && transformed.offsets.isEmpty ? [0] : transformed.offsets
            )
        }
        guard node.isPasswordField else {
            let transformed = transformControlText(value)
            return (transformed.text, false, transformed.offsets)
        }
        var offsets = [0]
        for cluster in value { offsets.append(offsets[offsets.count - 1] + cluster.utf16.count) }
        return (String(repeating: "•", count: offsets.count - 1), false, offsets)
    }

    private func transformControlText(_ raw: String) -> (text: String, offsets: [Int]) {
        let transform = textTransform
        let mapped = transform.apply(to: raw)
        guard mapped != raw else { return (raw, []) }
        guard mapped.utf16.count != raw.utf16.count else { return (mapped, []) }
        var text = ""
        var offsets = [0]
        var sourcePos = 0
        var insideWord = false
        for cluster in raw {
            let piece = String(cluster)
            let pieceLength = piece.utf16.count
            let converted = transform.apply(to: piece, continuesWord: insideWord)
            text += converted
            let convertedLength = converted.utf16.count
            if convertedLength > 1 {
                for _ in 1..<convertedLength { offsets.append(sourcePos) }
            }
            sourcePos += pieceLength
            if convertedLength > 0 { offsets.append(sourcePos) }
            insideWord = TextTransform.endsInsideWord(piece, after: insideWord)
        }
        return (text, offsets)
    }

    var textControlLineHeight: Double {
        node.tag == "textarea" ? lineHeight : max(lineHeight, fontMetrics.normalHeight)
    }

    var textControlHeight: Double {
        textControlLineHeight * Double(node.tag == "textarea" ? fieldCount("rows", default: 2) : 1)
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
        return (Double(count - 1) * average + widest).rounded()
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
final class TextControlGeometry {
    private struct Line {
        let paragraph: NSString
        /// The paragraph as shaped, with synthetic capitals at the offsets of their letters.
        let glyphText: NSString
        let shaped: CTLine
        let paragraphOffset: Int
        let localRange: Range<Int>
        let advance: Double
        let indent: Double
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
                let text = glyphText.substring(with: NSRange(location: range.location, length: range.length))
                let font = drawingFont(of: run)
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
    private let offsets: [Int]
    let showsPlaceholder: Bool
    let overflowExtent: CGSize

    init(_ box: Box, size: CGSize) {
        let node = box.node
        height = box.textControlLineHeight
        baseline = box.fontMetrics.baseline(lineHeight: height)
        let multiline = node.tag == "textarea"
        let content = box.textControlContent
        let display = content.text
        offsets = content.offsets
        showsPlaceholder = content.placeholder
        let wraps = multiline && node["wrap"]?.asciiLowercased != "off" && box["text-wrap-mode"] != "nowrap"
        let firstTop = multiline ? 0 : (size.height - height) / 2
        lines = Self.makeLines(display, box: box, width: size.width, firstTop: firstTop, wraps: wraps)
        // Leave room for the insertion caret after the final glyph.
        let width = lines.lazy.map { $0.indent + $0.advance }.max() ?? 0
        overflowExtent =
            showsPlaceholder
            ? .zero
            : CGSize(
                width: max(0, width + 1 - size.width),
                height: multiline ? max(0, Double(lines.count) * height - size.height) : 0
            )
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
        let textIndent = TextIndent(box, basis: width)
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (paragraphIndex, paragraph) in (paragraphs.isEmpty ? [""] : paragraphs).enumerated() {
            let string = String(paragraph)
            let contents = string as NSString
            let attributed = NSMutableAttributedString(string: "")
            box.fontCascade.forEachRun(in: string) { text, font in
                attributed.append(
                    attributedText(text, font: font, spacing: box.spacing, keepsLength: true)
                )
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
                let lineStart: TextIndent.LineStart =
                    start > 0 ? .soft : (paragraphIndex == 0 ? .first : .forced)
                let lineIndent = textIndent?.advance(at: lineStart) ?? 0
                let availableWidth = max(0, width - lineIndent)
                var length = contents.length - start
                if wraps, length > 0 {
                    let suggested = CTTypesetterSuggestLineBreak(typesetter, start, availableWidth)
                    length =
                        suggested > 0
                        ? min(length, suggested) : contents.rangeOfComposedCharacterSequence(at: start).length
                }
                let end = start + length
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length))
                let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
                let free = max(0, width - advance - lineIndent)
                let left: Double =
                    switch alignment {
                    case "center": rtl ? free / 2 : lineIndent + free / 2
                    case "right": rtl ? free : lineIndent + free
                    case "left": rtl ? 0 : lineIndent
                    case "end": rtl ? 0 : lineIndent + free
                    default: rtl ? free : lineIndent
                    }
                lines.append(
                    Line(
                        paragraph: contents,
                        glyphText: attributed.string as NSString,
                        shaped: line,
                        paragraphOffset: offset,
                        localRange: start..<end,
                        advance: advance,
                        indent: lineIndent,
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

    func position(at point: CGPoint, origin: CGPoint) -> Int {
        guard !showsPlaceholder, height > 0 else { return 0 }
        let row = min(Double(lines.count - 1), max(0, floor((point.y - origin.y - lines[0].top) / height)))
        return sourceOffset(lines[Int(row)].offset(at: point.x - origin.x))
    }

    func caret(from offset: Int, movingByLines delta: Int = 0, preferredX: Double? = nil, origin: CGPoint)
        -> TextControlCaret
    {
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
            lineRange: showsPlaceholder
                ? 0..<0
                : sourceOffset(destination.range.lowerBound)..<sourceOffset(destination.range.upperBound),
            preferredX: goal,
            rect: CGRect(
                x: origin.x + destination.x(for: target),
                y: origin.y + destination.top,
                width: 1,
                height: height
            )
        )
    }

    /// Project only the focused field's insertion points. Shaped Core Text lines
    /// and the control itself stay on the document executor.
    private(set) lazy var inputLines: [FocusTarget.TextInput.Line] = {
        let displayed = showsPlaceholder ? lines.prefix(1) : lines[...]
        return displayed.map { line in
            var stops: [FocusTarget.TextInput.Stop] = []
            var index = line.localRange.lowerBound
            while true {
                let offset = line.paragraphOffset + index
                stops.append(.init(offset: sourceOffset(offset), x: line.x(for: offset)))
                if showsPlaceholder || index >= line.localRange.upperBound { break }
                index = min(
                    NSMaxRange(line.paragraph.rangeOfComposedCharacterSequence(at: index)),
                    line.localRange.upperBound
                )
            }
            return .init(top: line.top, height: height, stops: stops)
        }
    }()

    func paint(
        box: Box,
        bounds: CGRect,
        origin: CGPoint,
        placeholderColor: Color,
        palette: SelectionPalette,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard !bounds.isEmpty else { return }
        let focused = box.node.userActionState.contains(.focus) && !box.node.isDisabledFormControl
        let selection = focused ? box.node.textSelection?.range : nil
        func displayRange(_ range: Range<Int>?) -> Range<Int>? {
            showsPlaceholder
                ? nil
                : range.map {
                    Self.displayOffset(
                        $0.lowerBound,
                        offsets: offsets
                    )..<Self.displayOffset($0.upperBound, offsets: offsets)
                }
        }
        let selected = displayRange(selection)
        let marked = displayRange(focused ? box.node.markedTextRange : nil)
        let clipsForEllipsis =
            !focused && box["text-overflow"].asciiLowercased == "ellipsis"
            && (box.node.tag == "input" || box.overflow.clipsX)
        var ellipsisWidth: Double = 0
        if clipsForEllipsis {
            let ellipsisLine = CTLineCreateWithAttributedString(
                attributedText("…", font: box.font, spacing: box.spacing)
            )
            ellipsisWidth = CTLineGetTypographicBounds(ellipsisLine, nil, nil, nil)
        }
        commands.append(.clip(bounds.snapped(to: scale), radii: .zero))
        for line in lines {
            let top = origin.y + line.top
            guard top < bounds.maxY, top + height > bounds.minY else { continue }
            let baselineOrigin = CGPoint(x: origin.x, y: top + baseline)
            let color = showsPlaceholder ? placeholderColor : box.textInk
            if clipsForEllipsis, line.left + line.advance > bounds.width + 0.001 {
                let available = max(0, bounds.width - line.left)
                let keep = max(0, available - ellipsisWidth)
                var fitEnd = line.localRange.lowerBound
                var fitWidth = 0.0
                var cursor = line.localRange.lowerBound
                while cursor < line.localRange.upperBound {
                    let cluster = line.paragraph.rangeOfComposedCharacterSequence(at: cursor)
                    let next = min(NSMaxRange(cluster), line.localRange.upperBound)
                    let nextX = CTLineGetOffsetForStringIndex(line.shaped, next, nil)
                    if nextX > keep + 0.001 { break }
                    fitEnd = next
                    fitWidth = nextX
                    cursor = next
                }
                if fitEnd > line.localRange.lowerBound, fitWidth > 0 {
                    let prefixClip = CGRect(
                        x: bounds.minX,
                        y: top,
                        width: max(0, line.left + fitWidth),
                        height: height
                    ).snapped(to: scale)
                    commands.append(.clip(prefixClip, radii: .zero))
                    commands.append(
                        contentsOf: line.commands(at: baselineOrigin, color: color, spacing: box.spacing)
                    )
                    commands.append(.restore)
                }
                commands.append(
                    .text(
                        "…",
                        box.font,
                        color,
                        origin: CGPoint(x: origin.x + line.left + fitWidth, y: baselineOrigin.y),
                        spacing: box.spacing
                    )
                )
                continue
            }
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
            if let marked {
                for interval in line.selectedIntervals(marked) {
                    let rule = CGRect(
                        x: origin.x + interval.lowerBound,
                        y: top + height - 1,
                        width: interval.upperBound - interval.lowerBound,
                        height: 1
                    )
                    commands.append(.fill(rule.snapped(to: scale), color, radii: .zero))
                }
            }
        }
        if let selection, selection.isEmpty {
            let caret = caret(from: selection.lowerBound, origin: origin).rect.snapped(to: scale)
            commands.append(.fill(caret, box.resolvedColor("caret-color") ?? box.color, radii: .zero))
        }
        commands.append(.restore)
    }
}
