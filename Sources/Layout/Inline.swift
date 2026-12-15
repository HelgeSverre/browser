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
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): box.font,
            NSAttributedString.Key(kCTKernAttributeName as String): box.spacing,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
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
                    output.flush(force: true)
                    collapsingSpace = true
                case .space:
                    if mode.collapses && collapsingSpace { continue }
                    output.add(.text(" ", box: box, breakBefore: true))
                    collapsingSpace = mode.collapses
                case let .word(value):
                    output.add(.text(value, box: box, breakBefore: false))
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
                output.flush(force: true)
                collapsingSpace = true
                return
            }
            if isAtomicInline(item) {
                output.add(.atomic(item, breakBefore: true))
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
        output.flush(force: !output.items.isEmpty)
        return output.cursor - y
    }

    private func isAtomicInline(_ box: Box) -> Bool {
        let display = box.display
        return box.isReplaced || display == "inline-block" || display == "inline-flex" || display == "inline-grid"
    }

    private func whitespaceMode(of box: Box) -> InlineWhitespace {
        switch box["white-space"].lowercased() {
        case "pre": return .pre
        case "pre-wrap", "break-spaces": return .preWrap
        case "pre-line": return .preLine
        case "nowrap": return .noWrap
        default: return .normal
        }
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

private enum InlineWhitespace {
    case normal, noWrap, pre, preWrap, preLine

    var collapses: Bool { self == .normal || self == .noWrap || self == .preLine }
    var preservesNewlines: Bool { self == .pre || self == .preWrap || self == .preLine }
    var wraps: Bool { self == .normal || self == .preWrap || self == .preLine }
}

private enum InlinePiece {
    case word(String)
    case space
    case `break`
}

private enum InlineItem {
    case text(String, box: Box, breakBefore: Bool)
    case atomic(Box, breakBefore: Bool)

    var box: Box {
        switch self {
        case let .text(_, box, _), let .atomic(box, _): return box
        }
    }

    var canBreakBefore: Bool {
        switch self {
        case let .text(_, _, allowed), let .atomic(_, allowed): return allowed
        }
    }
}

private struct InlineLineAccumulator {
    let engine: Engine
    let container: Box
    var cursor: Double
    let width: Double
    var items: [InlineItem] = []
    /// The measured advance of `items`. Keeping this incrementally avoids
    /// rescanning and reshaping every preceding run when adding a word.
    var used = 0.0

    init(engine: Engine, container: Box, y: Double, width: Double) {
        self.engine = engine
        self.container = container
        self.cursor = y
        self.width = width
    }

    mutating func add(_ item: InlineItem) {
        if case let .atomic(box, _) = item, box.frame.size == .zero {
            // Atomic inline boxes establish their own formatting context. Text
            // nodes never reach this path, which prevents recursive text layout.
            engine.layout(box, width: width)
        }
        let itemWidth = measure(item)
        let doesWrap = whitespace(of: item.box).wraps
        if doesWrap, items.isEmpty, itemWidth > width, width > 0, canBreakLongWords(item.box),
           case let .text(text, box, _) = item {
            let fragments = breakText(text, box: box, width: width)
            for (index, fragment) in fragments.enumerated() {
                let part = InlineItem.text(fragment, box: box, breakBefore: false)
                append(part, width: measure(part))
                if index + 1 < fragments.count {
                    flush(force: true)
                }
            }
            return
        }
        if doesWrap, !items.isEmpty, used + itemWidth > width {
            if case .text(" ", _, _) = item {
                // A collapsed space at the beginning of a wrapped line is
                // discarded by CSS whitespace processing.
                flush(force: true)
                return
            }
            if let boundary = items.lastIndex(where: \.canBreakBefore), boundary > 0 {
                let boundaryItem = items[boundary]
                let trailing: [InlineItem]
                if case .text(" ", _, _) = boundaryItem {
                    trailing = Array(items[(boundary + 1)...])
                } else {
                    trailing = Array(items[boundary...])
                }
                items.removeSubrange(boundary...)
                used = items.reduce(0) { $0 + measure($1) }
                flush(force: true)
                items = trailing
                used = trailing.reduce(0) { $0 + measure($1) }
            } else if canBreakLongWords(item.box) {
                flush(force: true)
            }
        }
        append(item, width: itemWidth)
    }

    mutating func flush(force: Bool) {
        guard force else { return }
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
            case let .atomic(box, _):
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
        let ascent = CTFontGetAscent(container.font)
        let descent = CTFontGetDescent(container.font)
        let leading = (container.lineHeight - ascent - descent) / 2
        let strut = InlineLineMetrics(above:ascent+leading,below:descent+leading)
        return items.reduce(into: strut) { metrics, item in
            let box = item.box
            switch item {
            case .text:
                let ascent = Double(CTFontGetAscent(box.font))
                let descent = Double(CTFontGetDescent(box.font))
                // CSS distributes leading equally above and below the em box.
                let halfLeading = (box.lineHeight - ascent - descent) / 2
                metrics.above = max(metrics.above, ascent + halfLeading)
                metrics.below = max(metrics.below, descent + halfLeading)
            case .atomic:
                let height = atomicHeight(box) + box.margin.vertical
                switch box["vertical-align"].lowercased() {
                case "middle":
                    let xHeight = Double(CTFontGetXHeight(container.font))
                    metrics.above = max(metrics.above, height / 2 + xHeight / 2)
                    metrics.below = max(metrics.below, height / 2 - xHeight / 2)
                case "text-top":
                    metrics.above = max(metrics.above, Double(CTFontGetAscent(container.font)))
                    metrics.below = max(metrics.below, height - Double(CTFontGetAscent(container.font)))
                case "text-bottom":
                    metrics.above = max(metrics.above, height - Double(CTFontGetDescent(container.font)))
                    metrics.below = max(metrics.below, Double(CTFontGetDescent(container.font)))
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
            guard !string.isEmpty else { return 0 }
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): box.font,
                NSAttributedString.Key(kCTKernAttributeName as String): box.spacing,
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        case let .atomic(box, _):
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

    private func whitespace(of box: Box) -> InlineWhitespace {
        switch box["white-space"].lowercased() {
        case "pre": return .pre
        case "pre-wrap", "break-spaces": return .preWrap
        case "pre-line": return .preLine
        case "nowrap": return .noWrap
        default: return .normal
        }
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
            return cursor + metrics.baseline - Double(CTFontGetAscent(container.font))
        case "text-bottom":
            return cursor + metrics.baseline + Double(CTFontGetDescent(container.font)) - outerHeight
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
        let offset = box.length(box["vertical-align"],box.lineHeight) ?? 0
        if box.display == "inline-block", box["overflow"].isEmpty {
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

    private func breakText(_ text: String, box: Box, width: Double) -> [String] {
        guard !text.isEmpty else { return [] }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): box.font,
            NSAttributedString.Key(kCTKernAttributeName as String): box.spacing,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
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
    var baseline: Double { above }
    var height: Double { max(0, above + below) }
}
