import CoreText
import DOM
import Foundation
import Graphics

extension Engine {
    func flexTextWidth(_ box: Box) -> Double {
        let string = textTransform(box.node.data, style: box["text-transform"])
        if whitespaceMode(of: box).collapses {
            return textWidth(string.split(whereSeparator: { " \t\r\n\u{c}".contains($0) }).joined(separator: " "), box: box)
        }
        return textWidth(string, box: box)
    }

    /// Measures shaped text in CSS pixels.  Tracking is encoded in the
    /// attributed string so glyph shaping and the display command agree.
    func textWidth(_ text: String, box: Box) -> Double {
        guard !text.isEmpty else { return 0 }
        let attributed = attributedText(text, font: box.font, spacing: box.spacing)
        let line = CTLineCreateWithAttributedString(attributed)
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    /// Lay out an inline formatting context. `y` is the first line's block
    /// coordinate within the containing box's content area.
    @discardableResult
    func inline(_ children: [Box], in container: Box, y: Double, width: Double) -> Double {
        var output = InlineLineAccumulator(engine: self, container: container, y: y, width: max(0, width))
        var collapsingSpace = true

        func addText(_ text: String, from box: Box) {
            let mode = whitespaceMode(of: box)
            let transformed = textTransform(text, style: box["text-transform"])
            let pieces = inlinePieces(transformed, mode: mode)

            for piece in pieces {
                switch piece {
                case .break:
                    output.flush(.forced)
                    collapsingSpace = true
                case .space:
                    if mode.collapses && collapsingSpace { continue }
                    output.add(.text(" ", box: box, breakBefore: true))
                    collapsingSpace = mode.collapses
                case let .word(value):
                    output.add(.text(value, box: box, breakBefore: output.items.last?.isAtomic == true))
                    collapsingSpace = false
                }
            }
        }

        func visit(_ item: Box) {
            if item.node.tag == "#text" {
                addText(item.node.data, from: item)
                return
            }
            if item.node.tag == "br" {
                output.flush(.forced)
                collapsingSpace = true
                return
            }
            if isAtomicInline(item) {
                output.add(.atomic(item))
                collapsingSpace = false
                return
            }
            for child in item.children where child.display != "none" {
                visit(child)
            }
        }

        for child in children where child.display != "none" {
            visit(child)
        }
        output.flush(.end)
        return output.cursor - y
    }

    private func isAtomicInline(_ box: Box) -> Bool {
        let display = box.display
        return box.isReplaced || display == "inline-block" || display == "inline-flex" || display == "inline-grid"
    }

    fileprivate func whitespaceMode(of box: Box) -> InlineWhitespace {
        InlineWhitespace(
            collapse: box["white-space-collapse"],
            wrapMode: box["text-wrap-mode"]
        )
    }

    private func textTransform(_ text: String, style: String) -> String {
        switch style.lowercased() {
        case "uppercase": return text.uppercased()
        case "lowercase": return text.lowercased()
        case "capitalize":
            return text.split(whereSeparator: \.isWhitespace).map { word in
                word.prefix(1).uppercased() + word.dropFirst()
            }.joined(separator: " ")
        default: return text
        }
    }

    private func inlinePieces(_ input: String, mode: InlineWhitespace) -> [InlinePiece] {
        var result: [InlinePiece] = []
        var word = ""
        var space = ""

        func finishWord() {
            if !word.isEmpty { result.append(.word(word)); word = "" }
        }
        func finishSpace() {
            if !space.isEmpty {
                if mode.collapses { result.append(.space) }
                else { result.append(.word(space)) }
                space = ""
            }
        }
        for character in input {
            if character == "\r" { continue }
            if character == "\n" {
                finishWord(); finishSpace()
                if mode.preservesNewlines { result.append(.break) }
                else if mode.collapses { result.append(.space) }
                else { result.append(.word("\n")) }
            } else if character == " " || character == "\t" || character == "\u{000C}" {
                finishWord()
                if mode.collapses { space = " " }
                else { space.append(character == "\t" ? "\t" : character) }
            } else {
                finishSpace(); word.append(character)
            }
        }
        finishWord(); finishSpace()
        return result
    }
}

private struct InlineWhitespace {
    let collapse: String
    let wrapMode: String

    init(collapse: String, wrapMode: String) {
        self.collapse = collapse.isEmpty ? "collapse" : collapse.lowercased()
        self.wrapMode = wrapMode.lowercased()
    }

    var collapses: Bool { collapse == "collapse" || collapse == "preserve-breaks" }
    var preservesNewlines: Bool {
        collapse == "preserve" || collapse == "preserve-breaks" || collapse == "break-spaces"
    }
    var wraps: Bool { wrapMode != "nowrap" }
}

private enum InlinePiece {
    case word(String)
    case space
    case `break`
}

private enum InlineItem {
    case text(String, box: Box, breakBefore: Bool)
    case atomic(Box)

    var box: Box {
        switch self {
        case let .text(_, box, _), let .atomic(box): return box
        }
    }

    var isAtomic: Bool {
        if case .atomic = self { return true }
        return false
    }

    var canBreakBefore: Bool {
        switch self {
        case let .text(_, _, allowed): return allowed
        case .atomic: return true
        }
    }
}

private struct InlineLine {
    var items: [InlineItem]
    var width: Double
}

private struct InlineLineAccumulator {
    let engine: Engine
    let container: Box
    var cursor: Double
    let width: Double
    let prefersEvenEnding: Bool
    var items: [InlineItem] = []
    private var pending: InlineLine?
    /// The measured advance of `items`. Keeping this incrementally avoids
    /// rescanning and reshaping every preceding run when adding a word.
    var used = 0.0

    init(engine: Engine, container: Box, y: Double, width: Double) {
        self.engine = engine
        self.container = container
        self.cursor = y
        self.width = width
        prefersEvenEnding = ["pretty", "avoid-short-last-line"].contains(container["text-wrap-style"].lowercased())
            && engine.whitespaceMode(of: container).wraps
    }

    mutating func add(_ item: InlineItem) {
        if case let .atomic(box) = item, box.frame.size == .zero {
            // Atomic inline boxes establish their own formatting context. Text
            // nodes never reach this path, which prevents recursive text layout.
            engine.layout(box, width: width)
        }
        let itemWidth = measure(item)
        let doesWrap = engine.whitespaceMode(of: item.box).wraps
        if doesWrap, items.isEmpty, itemWidth > width, width > 0, canBreakLongWords(item.box),
           case let .text(text, box, _) = item {
            let fragments = breakText(text, box: box, width: width)
            for (index, fragment) in fragments.enumerated() {
                let part = InlineItem.text(fragment, box: box, breakBefore: false)
                append(part, width: measure(part))
                if index + 1 < fragments.count {
                    flush(.soft)
                }
            }
            return
        }
        if doesWrap, !items.isEmpty, used + itemWidth > width {
            if case .text(" ", _, _) = item {
                // A collapsed space at the beginning of a wrapped line is
                // discarded by CSS whitespace processing.
                flush(.soft)
                return
            }
            if item.canBreakBefore {
                discardTrailingCollapsedSpace()
                flush(.soft)
            } else if let boundary = items.lastIndex(where: \.canBreakBefore), boundary > 0 {
                let boundaryItem = items[boundary]
                let trailing: [InlineItem]
                if case .text(" ", _, _) = boundaryItem {
                    trailing = Array(items[(boundary + 1)...])
                } else {
                    trailing = Array(items[boundary...])
                }
                items.removeSubrange(boundary...)
                used = items.reduce(0) { $0 + measure($1) }
                flush(.soft)
                items = trailing
                used = trailing.reduce(0) { $0 + measure($1) }
            } else if canBreakLongWords(item.box) {
                flush(.soft)
            }
        }
        append(item, width: itemWidth)
    }

    enum LineBreak { case soft, forced, end }

    mutating func flush(_ reason: LineBreak) {
        // Keep at most one completed line available for the final break decision.
        if var previous = pending {
            pending = nil
            if reason != .soft { improveEnding(after: &previous) }
            swap(&items, &previous.items)
            swap(&used, &previous.width)
            paintCurrentLine()
            items = previous.items
            used = previous.width
        }
        if reason == .soft && prefersEvenEnding {
            pending = InlineLine(items: items, width: used)
            items = []
            used = 0
        } else if reason == .forced || !items.isEmpty {
            paintCurrentLine()
        }
    }

    private mutating func improveEnding(after previous: inout InlineLine) {
        // CSS Text leaves the choice of breaks to the user agent. Move a word
        // only if both resulting lines occupy at least a third of the measure.
        let minimum = width / 3
        guard items.count == 1, used < minimum, case let .text(_, box, _) = items[0],
              engine.whitespaceMode(of: box).collapses, previous.items.count >= 3,
              previous.items.allSatisfy({ $0.box === box }),
              case .text(" ", _, _) = previous.items[previous.items.count - 2],
              let word = previous.items.last, case .text = word else { return }
        let space = previous.items[previous.items.count - 2]
        let wordWidth = measure(word)
        let advance = measure(space) + wordWidth
        guard previous.width - advance >= minimum, used + advance <= width else { return }
        previous.items.removeLast(2)
        previous.width -= advance
        items.insert(contentsOf: [word, space], at: 0)
        used += advance
    }

    private mutating func paintCurrentLine() {
        let metrics = lineMetrics
        var x = alignedX(for: used)
        for item in items {
            let box = item.box
            switch item {
            case let .text(string, _, _):
                let baseline = cursor + metrics.baseline
                container.lines.append(.text(string, box.font, box.color, origin: CGPoint(x: x, y: baseline), spacing: box.spacing))
                let itemWidth = measure(item)
                appendTextDecorations(
                    for: box,
                    x: x,
                    baseline: baseline,
                    width: itemWidth
                )
                if let target = interactionTarget(for: box.node) {
                    container.interactionFragments.append((CGRect(x: x, y: cursor, width: itemWidth, height: metrics.height), target))
                }
                x += itemWidth
            case let .atomic(box):
                let itemWidth = measure(item)
                let itemHeight = atomicHeight(box)
                let outerHeight = itemHeight + box.margin.vertical
                let outerTop = atomicOuterTop(box, metrics: metrics, outerHeight: outerHeight)
                box.frame.origin = CGPoint(x: x + box.margin.left, y: outerTop + box.margin.top)
                box.frame.size = CGSize(width: max(0, itemWidth - box.margin.horizontal), height: itemHeight)
                if let target = interactionTarget(for: box.node) {
                    container.interactionFragments.append((box.frame, target))
                }
                x += itemWidth
            }
        }
        cursor += metrics.height
        items.removeAll(keepingCapacity: true)
        used = 0
    }

    private var lineMetrics: InlineLineMetrics {
        items.reduce(into: InlineLineMetrics(container)) { metrics, item in
            let box = item.box
            switch item {
            case .text:
                let line = InlineLineMetrics(box)
                metrics.above = max(metrics.above, line.above)
                metrics.below = max(metrics.below, line.below)
            case .atomic:
                let height = atomicHeight(box) + box.margin.vertical
                switch box["vertical-align"].lowercased() {
                case "middle":
                    let xHeight = Double(CTFontGetXHeight(container.font))
                    metrics.above = max(metrics.above, height / 2 + xHeight / 2)
                    metrics.below = max(metrics.below, height / 2 - xHeight / 2)
                case "text-top":
                    metrics.above = max(metrics.above, container.fontMetrics.ascent)
                    metrics.below = max(metrics.below, height - container.fontMetrics.ascent)
                case "text-bottom":
                    metrics.above = max(metrics.above, height - container.fontMetrics.descent)
                    metrics.below = max(metrics.below, container.fontMetrics.descent)
                case "top", "bottom":
                    // Their final placement uses the line edge. Their natural
                    // extent still participates in line-height calculation.
                    metrics.above = max(metrics.above, height - metrics.below)
                default:
                    let baseline = inlineBaseline(box)
                    metrics.above = max(metrics.above, baseline)
                    metrics.below = max(metrics.below, height - baseline)
                }
            }
        }
    }

    private func measure(_ item: InlineItem) -> Double {
        switch item {
        case let .text(string, box, _):
            return engine.textWidth(string, box: box)
        case let .atomic(box):
            let content: Double
            if box.frame.width > 0 { content = box.frame.width }
            else if let explicit = box.value("width", width) { content = explicit }
            else { content = box.image.map { Double($0.width) } ?? box.fontSize }
            return content + box.margin.horizontal
        }
    }

    private func atomicHeight(_ box: Box) -> Double {
        if box.frame.height > 0 { return box.frame.height }
        if let explicit = box.value("height", 0) { return explicit }
        return box.image.map { Double($0.height) } ?? box.lineHeight
    }

    private func canBreakLongWords(_ box: Box) -> Bool {
        let wrapping = box["overflow-wrap"].lowercased()
        return wrapping == "anywhere" || wrapping == "break-word" || box["word-break"].lowercased() == "break-all"
    }

    private func alignedX(for used: Double) -> Double {
        switch container["text-align"].lowercased() {
        case "right", "end": return max(0, width - used)
        case "center": return max(0, (width - used) / 2)
        default: return 0
        }
    }

    private func atomicOuterTop(_ box: Box, metrics: InlineLineMetrics, outerHeight: Double) -> Double {
        switch box["vertical-align"].lowercased() {
        case "middle":
            return cursor + metrics.baseline - Double(CTFontGetXHeight(container.font)) / 2 - outerHeight / 2
        case "text-top":
            return cursor + metrics.baseline - container.fontMetrics.ascent
        case "text-bottom":
            return cursor + metrics.baseline + container.fontMetrics.descent - outerHeight
        case "top":
            return cursor
        case "bottom":
            return cursor + metrics.height - outerHeight
        default:
            return cursor + metrics.baseline - inlineBaseline(box)
        }
    }

    private func inlineBaseline(_ box: Box) -> Double {
        let height = atomicHeight(box)
        let offset = box.length(box["vertical-align"], box.lineHeight) ?? 0
        if box.display == "inline-flex" || box.display == "inline-grid", let first = box.firstBaseline {
            return box.margin.top + first + offset
        }
        if box.display == "inline-block", box["overflow"].isEmpty || box["overflow"] == "visible" {
            for command in box.lines.reversed() {
                if case let .text(_,_,_,point,_) = command {
                    return box.margin.top + box.padding.top + box.border.top + point.y + offset
                }
            }
        }
        return height + box.margin.vertical + offset
    }

    private mutating func append(_ item: InlineItem, width: Double) {
        items.append(item)
        used += width
    }

    private mutating func discardTrailingCollapsedSpace() {
        guard let last = items.last, case .text(" ", let box, _) = last,
              engine.whitespaceMode(of: box).collapses else { return }
        items.removeLast()
        used -= measure(last)
    }

    private func breakText(_ text: String, box: Box, width: Double) -> [String] {
        guard !text.isEmpty else { return [] }
        let attributed = attributedText(text, font: box.font, spacing: box.spacing)
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length
        var start = 0
        var result: [String] = []
        while start < length {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, width))
            let end = min(length, start + count)
            guard let range = Range(NSRange(location: start, length: end - start), in: text) else { break }
            result.append(String(text[range]))
            start = end
        }
        return result
    }

    private func appendTextDecorations(for box: Box, x: Double, baseline: Double, width: Double) {
        let declaration = (box["text-decoration"] + " " + box["text-decoration-line"]).lowercased()
        guard !declaration.contains("none"), width > 0 else { return }
        let color = parseColor(box["text-decoration-color"]) ?? box.color
        let thickness = max(
            1 / 64,
            box.value("text-decoration-thickness", box.fontSize) ?? Double(CTFontGetUnderlineThickness(box.font))
        )
        if declaration.contains("underline") {
            let position = baseline - Double(CTFontGetUnderlinePosition(box.font))
            container.lines.append(.fill(CGRect(x: x, y: position, width: width, height: thickness), color, radius: 0))
        }
        if declaration.contains("line-through") {
            let position = baseline - Double(CTFontGetXHeight(box.font)) * 0.35
            container.lines.append(.fill(CGRect(x: x, y: position, width: width, height: thickness), color, radius: 0))
        }
    }

    private func interactionTarget(for node: DOM.Node) -> DOM.Node? {
        var current: DOM.Node? = node
        while let candidate = current {
            if candidate.canReceiveInteraction { return candidate }
            current = candidate.parent
        }
        return nil
    }
}

private struct InlineLineMetrics {
    var above: Double
    var below: Double

    init(_ box: Box) {
        above = box.fontMetrics.baseline(lineHeight: box.lineHeight)
        below = box.lineHeight - above
    }

    var baseline: Double { above }
    var height: Double { max(0, above + below) }
}
