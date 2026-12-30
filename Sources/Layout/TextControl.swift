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

extension Node {
    var showsTextPlaceholder: Bool {
        isTextEntryControl && self["placeholder"]?.isEmpty == false && editingValue.text.isEmpty
    }
}

extension Box {
    func placeholderStyle(in sheet: StyleSheet, inheriting parent: ComputedStyle) -> ComputedStyle {
        sheet.style(
            for: sheet.match(node, pseudoElement: "placeholder"),
            inheriting: parent,
            containers: childContainers,
            rootFontSize: rootFontSize
        )
    }

    var usesTextControl: Bool { node.isTextEntryControl }
    var usesContentFieldSizing: Bool { self["field-sizing"].lowercased() == "content" }

    /// Font selection must see the same string as shaping, including password masking.
    var textControlContent: (text: String, placeholder: Bool, offsets: [Int]) {
        let value = node.editingValue.text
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

    /// Intrinsic content width when `field-sizing: content` is active.
    func textControlContentWidth() -> Double {
        TextControlGeometry.contentWidth(of: self)
    }

    /// Intrinsic content height when `field-sizing: content` is active at content width `width`.
    func textControlContentHeight(width: Double) -> Double {
        TextControlGeometry.contentHeight(of: self, width: width)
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

/// Resolved styling for a text control's `::placeholder` pseudo-element.
/// Outer control geometry and real input values never consult this type.
struct TextControlPlaceholderStyle {
    let style: ComputedStyle
    let color: Color
    let opacity: Double
    let backgroundColor: Color?
    let fontSize: Double
    let fontCascade: FontCascade
    let fontMetrics: FontMetrics
    let lineHeight: Double
    let spacing: TextSpacing
    let textTransform: TextTransform
    let textShadows: [CastShadow]?
    let textDecoration: TextDecoration?

    init(
        box: Box,
        sheet: StyleSheet,
        viewport: CGSize,
        fonts: FontBook,
        scale: Double,
        timeline: DocumentTimeline? = nil
    ) {
        let base = box.placeholderStyle(in: sheet, inheriting: box.style)
        let resolved =
            timeline?.computedStyle(
                for: box.node,
                pseudo: "placeholder",
                base: base,
                sheet: sheet,
                inheriting: box.style,
                containers: box.childContainers
            ) ?? base
        let color =
            resolved["color"].flatMap { parseColor($0, currentColor: box.color) } ?? Color(0, 0, 0, 1)
        let opacity = normalizedComponent(resolved["opacity"] ?? "") ?? 1
        let background = resolved["background-color"].flatMap {
            parseColor($0, currentColor: color)
        }.flatMap { $0.w > 0 ? $0 : nil }

        let parentLengths = CSSLength(
            fontSize: box.fontSize,
            viewport: viewport,
            rootFontSize: box.rootFontSize,
            containerWidth: box.ancestorContainerWidth,
            containerHeight: box.ancestorContainerHeight
        )
        let fontSize = max(
            parentLengths.resolve(resolved["font-size"] ?? "", basis: box.fontSize) ?? box.fontSize,
            0
        )
        let fontCascade = fonts.cascade(for: FontRequest(style: resolved, size: fontSize))
        let fontMetrics = fontCascade.metrics(scale: scale)
        let lengths = CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: box.rootFontSize,
            zeroAdvance: fontCascade.zeroAdvance,
            containerWidth: box.ancestorContainerWidth,
            containerHeight: box.ancestorContainerHeight
        )
        let specifiedLineHeight: Double? =
            switch lengths.evaluate(resolved["line-height"] ?? "", basis: fontSize) {
            case .number(let factor) where factor >= 0 && (factor * fontSize).isFinite:
                (factor * fontSize.layoutUnit(.toNearestOrAwayFromZero)).layoutUnit(scale: scale)
            case .length(let pixels) where pixels >= 0:
                pixels.layoutUnit(.toNearestOrAwayFromZero, scale: scale)
            default:
                nil
            }
        let baseLineHeight = specifiedLineHeight ?? fontMetrics.normalHeight
        let lineHeight =
            box.node.tag == "textarea" ? baseLineHeight : max(baseLineHeight, fontMetrics.normalHeight)
        let letter = resolved["letter-spacing"].flatMap { lengths.resolve($0, basis: fontSize) } ?? 0
        let word = resolved["word-spacing"].flatMap { lengths.resolve($0, basis: fontSize) } ?? 0

        style = resolved
        self.color = color
        self.opacity = opacity
        backgroundColor = background
        self.fontSize = fontSize
        self.fontCascade = fontCascade
        self.fontMetrics = fontMetrics
        self.lineHeight = lineHeight
        spacing = TextSpacing(letter: letter, word: word)
        textTransform = TextTransform(resolved.textTransformKind, of: box.node)
        textShadows = Layout.textShadows(in: resolved, color: color, lengths: lengths)
        textDecoration = TextDecoration(
            style: resolved,
            origin: box,
            reference: box,
            font: fontCascade.primary,
            referenceFontSize: fontSize,
            originFontSize: fontSize,
            fontMetrics: fontMetrics,
            ink: color,
            lengths: lengths,
            scale: scale
        )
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

    private static let caretWidth = 1.0
    private let lines: [Line]
    private let height: Double
    private let baseline: Double
    private let offsets: [Int]
    private let placeholderText: String?
    private let contentSize: CGSize
    private let fitsContentWidth: Bool
    private let wraps: Bool
    private let multiline: Bool
    let showsPlaceholder: Bool
    let overflowExtent: CGSize

    init(_ box: Box, size: CGSize) {
        let node = box.node
        height = box.textControlLineHeight
        baseline = box.fontMetrics.baseline(lineHeight: height)
        multiline = node.tag == "textarea"
        contentSize = size
        let content = box.textControlContent
        let display = content.text
        offsets = content.offsets
        showsPlaceholder = content.placeholder
        if showsPlaceholder, let hint = node["placeholder"], !hint.isEmpty {
            placeholderText =
                multiline
                ? hint
                : hint.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        } else {
            placeholderText = nil
        }
        wraps = multiline && node["wrap"]?.asciiLowercased != "off" && box.textWrapModeKind != .nowrap
        let firstTop = multiline ? 0 : (size.height - height) / 2
        let usePlaintext = multiline && !showsPlaceholder && Self.usesAutoDirection(for: box)
        let direction = Self.resolvedDirection(
            for: box,
            rawText: Self.directionSourceText(for: box),
            fallback: box.directionKind
        )
        lines = Self.makeLines(
            display,
            cascade: box.fontCascade,
            spacing: box.spacing,
            lineHeight: height,
            direction: direction,
            alignment: box.textAlignKind,
            textIndent: TextIndent(box, basis: size.width),
            width: size.width,
            firstTop: firstTop,
            wraps: wraps,
            plaintext: usePlaintext
        )
        let width = lines.lazy.map { $0.indent + $0.advance }.max() ?? 0
        fitsContentWidth = box.usesContentFieldSizing && width <= size.width
        overflowExtent =
            showsPlaceholder
            ? .zero
            : CGSize(
                width: fitsContentWidth ? 0 : max(0, width + Self.caretWidth - size.width),
                height: multiline ? max(0, Double(lines.count) * height - size.height) : 0
            )
    }

    static func contentWidth(of box: Box) -> Double {
        let display = box.textControlContent.text
        guard !display.isEmpty else { return caretWidth }
        let usePlaintext = box.node.tag == "textarea" && usesAutoDirection(for: box)
        let direction = resolvedDirection(
            for: box,
            rawText: directionSourceText(for: box),
            fallback: box.directionKind
        )
        let lines = makeLines(
            display,
            cascade: box.fontCascade,
            spacing: box.spacing,
            lineHeight: box.textControlLineHeight,
            direction: direction,
            alignment: .start,
            textIndent: nil,
            width: 0,
            firstTop: 0,
            wraps: false,
            plaintext: usePlaintext
        )
        let widest = lines.lazy.map(\.advance).max() ?? 0
        return max(caretWidth, widest)
    }

    static func contentHeight(of box: Box, width: Double) -> Double {
        let lineH = box.textControlLineHeight
        guard box.node.tag == "textarea" else { return lineH }
        let display = box.textControlContent.text
        let wraps = box.node["wrap"]?.asciiLowercased != "off" && box.textWrapModeKind != .nowrap
        let usePlaintext = usesAutoDirection(for: box)
        let direction = resolvedDirection(
            for: box,
            rawText: directionSourceText(for: box),
            fallback: box.directionKind
        )
        let lines = makeLines(
            display,
            cascade: box.fontCascade,
            spacing: box.spacing,
            lineHeight: lineH,
            direction: direction,
            alignment: .start,
            textIndent: TextIndent(box, basis: width),
            width: max(0, width),
            firstTop: 0,
            wraps: wraps,
            plaintext: usePlaintext
        )
        return lineH * Double(max(1, lines.count))
    }

    /// Returns true when the element has `dir="auto"` without an explicit author
    /// inline `direction: ltr | rtl` override (HTML §10.3.2).
    private static func usesAutoDirection(for box: Box) -> Bool {
        let node = box.node
        guard node["dir"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto" else {
            return false
        }
        return !hasExplicitInlineDirection(node)
    }

    /// Uses the unmasked live control value so password fields resolve direction
    /// from the real input rather than replacement bullets, falling back to
    /// `placeholder` when the value is empty.
    private static func directionSourceText(for box: Box) -> String {
        let value = box.node.editingValue.text
        if !value.isEmpty { return value }
        return box.node["placeholder"] ?? ""
    }

    /// Resolves effective directionality for a text control under `dir="auto"`
    /// using the first strong bidi character (UAX #9 P2/P3). `input[type=tel]`
    /// stays `ltr` per HTML §10.3.2.
    private static func resolvedDirection(
        for box: Box,
        rawText: String,
        fallback: TextDirection
    ) -> TextDirection {
        guard usesAutoDirection(for: box) else { return fallback }
        if box.node.tag == "input",
            box.node["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tel"
        {
            return .ltr
        }
        return firstStrongDirection(in: rawText) ?? .ltr
    }

    private static func firstStrongDirection(in text: String) -> TextDirection? {
        var isolateDepth = 0
        for scalar in text.unicodeScalars {
            switch Bidi.bidiClass(of: scalar) {
            case .lri, .rli, .fsi:
                isolateDepth += 1
            case .pdi:
                if isolateDepth > 0 { isolateDepth -= 1 }
            case .l where isolateDepth == 0:
                return .ltr
            case .r where isolateDepth == 0, .al where isolateDepth == 0:
                return .rtl
            default:
                continue
            }
        }
        return nil
    }

    private static func hasExplicitInlineDirection(_ node: Node) -> Bool {
        guard let style = node["style"], !style.isEmpty else { return false }
        for declaration in style.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let name = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard name == "direction" else { continue }
            let rawValue = declaration[declaration.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let value =
                rawValue.hasSuffix("!important")
                ? rawValue.dropLast(10).trimmingCharacters(in: .whitespacesAndNewlines)
                : rawValue
            if value == "ltr" || value == "rtl" { return true }
        }
        return false
    }

    private static func makeLines(
        _ text: String,
        cascade: FontCascade,
        spacing: TextSpacing,
        lineHeight: Double,
        direction: TextDirection,
        alignment: TextAlign,
        textIndent: TextIndent?,
        width: Double,
        firstTop: Double,
        wraps: Bool,
        plaintext: Bool = false
    ) -> [Line] {
        var lines: [Line] = []
        var offset = 0
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (paragraphIndex, paragraph) in (paragraphs.isEmpty ? [""] : paragraphs).enumerated() {
            let string = String(paragraph)
            let contents = string as NSString
            let rtl = plaintext ? (firstStrongDirection(in: string) == .rtl) : direction.isRTL
            let attributed = NSMutableAttributedString(string: "")
            cascade.forEachRun(in: string) { text, font in
                attributed.append(
                    attributedText(text, font: font, spacing: spacing, keepsLength: true)
                )
            }
            // Resolve paragraph direction once, before wrapping.
            var writingDirection: CTWritingDirection = rtl ? .rightToLeft : .leftToRight
            let paragraphStyle = withUnsafePointer(to: &writingDirection) { value in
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
                    case .center: rtl ? free / 2 : lineIndent + free / 2
                    case .right: rtl ? free : lineIndent + free
                    case .left: rtl ? 0 : lineIndent
                    case .end: rtl ? 0 : lineIndent + free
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
                        top: firstTop + Double(lines.count) * lineHeight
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

    /// Keep the final caret inside a content-sized field without adding to the
    /// measured advance. Constrained inputs can still scroll to reveal the caret.
    private func caretX(in line: Line, at offset: Int) -> Double {
        let x = line.x(for: offset)
        return fitsContentWidth ? min(x, max(0, contentSize.width - Self.caretWidth)) : x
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
                x: origin.x + caretX(in: destination, at: target),
                y: origin.y + destination.top,
                width: Self.caretWidth,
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
                stops.append(.init(offset: sourceOffset(offset), x: caretX(in: line, at: offset)))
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
        clipBounds: CGRect,
        origin: CGPoint,
        placeholder: TextControlPlaceholderStyle?,
        palette: SelectionPalette,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard !bounds.isEmpty, !clipBounds.isEmpty else { return }
        let focused = box.node.userActionState.contains(.focus) && !box.node.isDisabledFormControl
        let selection = focused ? box.node.textSelection?.range : nil
        let clippedBounds = clipBounds.snapped(to: scale)
        commands.append(.clip(clippedBounds, radii: .zero))
        if showsPlaceholder, let placeholder {
            paintPlaceholder(
                placeholder,
                box: box,
                focused: focused,
                bounds: bounds,
                origin: origin,
                scale: scale,
                commands: &commands
            )
            if let selection, selection.isEmpty {
                let caret = caret(from: selection.lowerBound, origin: origin).rect.snapped(to: scale)
                commands.append(.fill(caret, box.resolvedColor("caret-color") ?? box.color, radii: .zero))
            }
            commands.append(.restore)
            return
        }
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
            !focused && box.textOverflowKind == .ellipsis
            && (box.node.tag == "input" || box.overflow.clipsX)
        let ellipsisWidth =
            clipsForEllipsis ? Self.ellipsisWidth(font: box.font, spacing: box.spacing) : 0
        for line in lines {
            let top = origin.y + line.top
            guard top < bounds.maxY, top + height > bounds.minY else { continue }
            let baselineOrigin = CGPoint(x: origin.x, y: top + baseline)
            let color = box.textInk
            if clipsForEllipsis, line.left + line.advance > bounds.width + 0.001 {
                Self.paintElidedLine(
                    line,
                    top: top,
                    height: height,
                    baselineOrigin: baselineOrigin,
                    font: box.font,
                    color: color,
                    spacing: box.spacing,
                    ellipsisWidth: ellipsisWidth,
                    bounds: bounds,
                    origin: origin,
                    scale: scale,
                    commands: &commands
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

    private static func ellipsisWidth(font: CTFont, spacing: TextSpacing) -> Double {
        let ellipsisLine = CTLineCreateWithAttributedString(
            attributedText("…", font: font, spacing: spacing)
        )
        return CTLineGetTypographicBounds(ellipsisLine, nil, nil, nil)
    }

    private static func paintElidedLine(
        _ line: Line,
        top: Double,
        height: Double,
        baselineOrigin: CGPoint,
        font: CTFont,
        color: Color,
        spacing: TextSpacing,
        ellipsisWidth: Double,
        bounds: CGRect,
        origin: CGPoint,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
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
                contentsOf: line.commands(at: baselineOrigin, color: color, spacing: spacing)
            )
            commands.append(.restore)
        }
        commands.append(
            .text(
                "…",
                font,
                color,
                origin: CGPoint(x: origin.x + line.left + fitWidth, y: baselineOrigin.y),
                spacing: spacing
            )
        )
    }

    private func paintPlaceholder(
        _ placeholder: TextControlPlaceholderStyle,
        box: Box,
        focused: Bool,
        bounds: CGRect,
        origin: CGPoint,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        let placeholderStart = commands.count
        let usesOpacityGroup =
            placeholder.opacity < 1
            && (placeholder.backgroundColor != nil || placeholder.textDecoration != nil
                || placeholder.textShadows != nil)
        var textColor = placeholder.color
        if !usesOpacityGroup, placeholder.opacity < 1 {
            textColor.w *= Float(placeholder.opacity)
        }
        if let background = placeholder.backgroundColor {
            commands.append(.fill(bounds.snapped(to: scale), background, radii: .zero))
        }
        let textStart = commands.count
        let rawText = placeholderText ?? ""
        let transformed = placeholder.textTransform.apply(to: rawText)
        let placeholderLineHeight = placeholder.lineHeight
        let placeholderBaseline = placeholder.fontMetrics.baseline(lineHeight: placeholderLineHeight)
        let firstTop = multiline ? 0 : (contentSize.height - placeholderLineHeight) / 2
        let placeholderDirection = Self.resolvedDirection(
            for: box,
            rawText: rawText,
            fallback: placeholder.style.directionKind
        )
        let placeholderLines = Self.makeLines(
            transformed,
            cascade: placeholder.fontCascade,
            spacing: placeholder.spacing,
            lineHeight: placeholderLineHeight,
            direction: placeholderDirection,
            alignment: placeholder.style.textAlignKind,
            textIndent: TextIndent(box, basis: contentSize.width),
            width: contentSize.width,
            firstTop: firstTop,
            wraps: wraps
        )
        let clipsForEllipsis =
            !focused && box.textOverflowKind == .ellipsis
            && (box.node.tag == "input" || box.overflow.clipsX)
        let ellipsisWidth =
            clipsForEllipsis
            ? Self.ellipsisWidth(font: placeholder.fontCascade.primary, spacing: placeholder.spacing) : 0
        for line in placeholderLines {
            let top = origin.y + line.top
            guard top < bounds.maxY, top + placeholderLineHeight > bounds.minY else { continue }
            let baselineY = top + placeholderBaseline
            let baselineOrigin = CGPoint(x: origin.x, y: baselineY)
            if clipsForEllipsis, line.left + line.advance > bounds.width + 0.001 {
                Self.paintElidedLine(
                    line,
                    top: top,
                    height: placeholderLineHeight,
                    baselineOrigin: baselineOrigin,
                    font: placeholder.fontCascade.primary,
                    color: textColor,
                    spacing: placeholder.spacing,
                    ellipsisWidth: ellipsisWidth,
                    bounds: bounds,
                    origin: origin,
                    scale: scale,
                    commands: &commands
                )
                continue
            }
            let lineLeft = origin.x + line.left
            let lineRight = lineLeft + line.advance
            if let decoration = placeholder.textDecoration {
                commands.append(
                    contentsOf: decoration.commands(
                        aboveText: false,
                        from: lineLeft,
                        to: lineRight,
                        baseline: baselineY,
                        span: (lineLeft, lineRight)
                    ).commands
                )
            }
            commands.append(
                contentsOf: line.commands(at: baselineOrigin, color: textColor, spacing: placeholder.spacing)
            )
            if let decoration = placeholder.textDecoration {
                commands.append(
                    contentsOf: decoration.commands(
                        aboveText: true,
                        from: lineLeft,
                        to: lineRight,
                        baseline: baselineY,
                        span: (lineLeft, lineRight)
                    ).commands
                )
            }
        }
        if let shadows = placeholder.textShadows {
            var group = commands[textStart...].map(\.opaqueSilhouette)
            group.isolate(GroupEffects(opacity: 1, filters: [.shadows(shadows)]), from: 0)
            commands.insert(contentsOf: group, at: textStart)
        }
        if usesOpacityGroup {
            commands.isolate(GroupEffects(opacity: placeholder.opacity), from: placeholderStart)
        }
    }
}
