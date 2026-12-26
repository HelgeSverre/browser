import CSS
import DOM
import Foundation
import JavaScript

/// The rendered text of a document as one string, with a mapping between UTF-16 offsets in that
/// string and DOM boundary points. `Selection.modify()` moves the focus through this string.
///
/// Text of elements that are not rendered or not visible is left out. Block boundaries and `<br>`
/// elements contribute one line feed that belongs to no node. Newlines of collapsible text count
/// as spaces, so every text node keeps its own length.
struct SelectionTextModel {
    private struct Segment {
        let node: Node
        let start: Int
        let length: Int
    }

    private(set) var text: NSString = ""
    private var segments: [Segment] = []

    init(root: Node, computedStyle: (Node) -> ComputedStyle) {
        enum Work {
            case visit(Node)
            case leaveBlock
        }
        var units: [UInt16] = []
        var pendingBreak = false
        // A text node of collapsible white space, kept only if inline content follows it.
        var pendingBlank: Node?
        var work = root.children.reversed().map(Work.visit)
        /// Whether an element with this `display` starts and ends a line. The outer display type
        /// of `inline-block` and the other `inline-*` keywords, and of two-value forms that begin
        /// with `inline`, is inline.
        func isBlockLevel(_ display: String) -> Bool {
            let outer = display.split(separator: " ").first.map(String.init) ?? display
            switch outer {
            case "inline", "contents", "ruby", "ruby-text", "table-cell", "table-column",
                "table-column-group":
                return false
            default: return !outer.hasPrefix("inline-")
            }
        }
        while let item = work.popLast() {
            switch item {
            case .leaveBlock:
                pendingBreak = true
                pendingBlank = nil
            case .visit(let node):
                if node.isText {
                    let parent = node.parent.map(computedStyle)
                    guard (parent?["visibility"] ?? "visible") == "visible" else { continue }
                    var data = Array(node.domData.text.utf16)
                    guard !data.isEmpty else { continue }
                    let collapsible = !(parent?["white-space"] ?? "normal").contains("pre")
                    if collapsible {
                        for index in data.indices where data[index] == 0x0A || data[index] == 0x0D {
                            data[index] = 0x20
                        }
                        if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0C }) {
                            pendingBlank = node
                            continue
                        }
                    }
                    if pendingBreak, let last = units.last, last != 0x0A { units.append(0x0A) }
                    pendingBreak = false
                    if let blank = pendingBlank, !units.isEmpty, units.last != 0x0A {
                        let space = blank.domData.utf16Count
                        segments.append(Segment(node: blank, start: units.count, length: space))
                        units.append(contentsOf: repeatElement(0x20, count: space))
                    }
                    pendingBlank = nil
                    segments.append(Segment(node: node, start: units.count, length: data.count))
                    units.append(contentsOf: data)
                    continue
                }
                guard node.isElement else { continue }
                let style = computedStyle(node)
                let display = style["display"] ?? "inline"
                guard display != "none" else { continue }
                if node.tag == "br" {
                    units.append(0x0A)
                    pendingBreak = false
                    pendingBlank = nil
                    continue
                }
                let block = isBlockLevel(display)
                if block, !units.isEmpty {
                    pendingBreak = true
                    pendingBlank = nil
                }
                if block { work.append(.leaveBlock) }
                work.append(contentsOf: node.children.reversed().map(Work.visit))
            }
        }
        text = String(decoding: units, as: UTF16.self) as NSString
    }

    var isEmpty: Bool { segments.isEmpty }

    /// The offset in `text` of a boundary point, which may lie in any node of the tree.
    func offset(of point: DOMRange.BoundaryPoint) -> Int {
        if point.node.isText, let segment = segments.first(where: { $0.node === point.node }) {
            return segment.start + min(max(0, point.offset), segment.length)
        }
        for segment in segments
        where DOMRange.comparePoints(point, DOMRange.BoundaryPoint(node: segment.node, offset: 0)) <= 0 {
            return segment.start
        }
        return text.length
    }

    /// The boundary point for an offset in `text`. An offset between two text nodes maps to the
    /// start of the later one; an offset at a line break maps to the end of the earlier one.
    func point(at offset: Int) -> DOMRange.BoundaryPoint? {
        guard let segment = segments.last(where: { $0.start <= offset }) ?? segments.first else {
            return nil
        }
        return DOMRange.BoundaryPoint(
            node: segment.node,
            offset: min(max(0, offset - segment.start), segment.length)
        )
    }

    /// Where the caret goes when moving from `offset` by `granularity`.
    func destination(
        from offset: Int,
        granularity: SelectionGranularity,
        backward: Bool
    ) -> Int {
        let length = text.length
        let position = min(max(0, offset), length)
        switch granularity {
        case .character:
            return TextGranularity.character.destination(
                from: position,
                in: text as String,
                backward: backward
            )
        case .word:
            return TextGranularity.word.destination(from: position, in: text as String, backward: backward)
        case .paragraph:
            return TextGranularity.paragraph.destination(
                from: position,
                in: text as String,
                backward: backward
            )
        case .sentence:
            let sentences = sentenceRanges()
            if backward { return sentences.last { $0.lowerBound < position }?.lowerBound ?? 0 }
            return sentences.first { $0.upperBound > position }?.upperBound ?? length
        case .line:
            return lineDestination(from: position, backward: backward)
        case .lineBoundary:
            let line = lineRange(containing: position)
            return backward ? line.lowerBound : line.upperBound
        case .sentenceBoundary:
            let sentences = sentenceRanges()
            if backward { return sentences.last { $0.lowerBound <= position }?.lowerBound ?? 0 }
            return sentences.first { $0.upperBound >= position }?.upperBound ?? length
        case .paragraphBoundary:
            var start = 0
            var contentsEnd = 0
            text.getParagraphStart(
                &start,
                end: nil,
                contentsEnd: &contentsEnd,
                for: NSRange(location: position, length: 0)
            )
            return backward ? start : contentsEnd
        case .documentBoundary:
            return backward ? 0 : length
        }
    }

    /// The sentences of the text without their trailing white space.
    private func sentenceRanges() -> [Range<Int>] {
        var result: [Range<Int>] = []
        text.enumerateSubstrings(
            in: NSRange(location: 0, length: text.length),
            options: .bySentences
        ) { _, range, _, _ in
            var end = NSMaxRange(range)
            while end > range.location,
                let scalar = Unicode.Scalar(text.character(at: end - 1)),
                CharacterSet.whitespacesAndNewlines.contains(scalar)
            {
                end -= 1
            }
            if end > range.location { result.append(range.location..<end) }
        }
        return result
    }

    /// The line feed separated line that contains `offset`, without its line feed.
    private func lineRange(containing offset: Int) -> Range<Int> {
        let lineFeed = CharacterSet(charactersIn: "\n")
        let before = text.rangeOfCharacter(
            from: lineFeed,
            options: .backwards,
            range: NSRange(location: 0, length: offset)
        )
        let after = text.rangeOfCharacter(
            from: lineFeed,
            options: [],
            range: NSRange(location: offset, length: text.length - offset)
        )
        let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
        let end = after.location == NSNotFound ? text.length : after.location
        return start..<end
    }

    /// Moves to the same column of the next or previous line. Without line wrapping information,
    /// lines are the runs of text between line breaks and block boundaries. On the first or last
    /// line the caret goes to the start or the end of the text.
    private func lineDestination(from offset: Int, backward: Bool) -> Int {
        let line = lineRange(containing: offset)
        let column = offset - line.lowerBound
        let target: Range<Int>
        if backward {
            guard line.lowerBound > 0 else { return 0 }
            target = lineRange(containing: line.lowerBound - 1)
        } else {
            guard line.upperBound < text.length else { return text.length }
            target = lineRange(containing: line.upperBound + 1)
        }
        let candidate = min(target.lowerBound + column, target.upperBound)
        guard candidate < target.upperBound else { return candidate }
        return text.rangeOfComposedCharacterSequence(at: candidate).location
    }
}

/// The granularities of `Selection.modify()`.
enum SelectionGranularity: String {
    case character, word, sentence, line, paragraph
    case lineBoundary = "lineboundary"
    case sentenceBoundary = "sentenceboundary"
    case paragraphBoundary = "paragraphboundary"
    case documentBoundary = "documentboundary"
}

extension DocumentSelection {
    /// Moves or extends the focus of the selection. Values that are not recognized leave the
    /// selection unchanged. Text is laid out left to right, so `left` and `right` act as
    /// `backward` and `forward`.
    func modify(alter: String, direction: String, granularity: String) {
        let alter = alter.asciiLowercased
        let direction = direction.asciiLowercased
        guard alter == "move" || alter == "extend",
            ["forward", "backward", "left", "right"].contains(direction),
            let granularity = SelectionGranularity(rawValue: granularity.asciiLowercased),
            let bridge, let range, let focusNode, let anchorNode,
            focusNode.root(composed: false) === bridge.document,
            anchorNode.root(composed: false) === bridge.document
        else { return }
        let backward = direction == "backward" || direction == "left"
        let model = SelectionTextModel(
            root: bridge.document,
            computedStyle: { bridge.computedStyle($0, nil) }
        )
        guard !model.isEmpty else { return }

        let extending = alter == "extend"
        let focus = DOMRange.BoundaryPoint(node: focusNode, offset: focusOffset)
        let origin: Int
        if !extending, !range.collapsed {
            // A range collapses to the edge in the direction of movement; larger steps
            // continue from that edge.
            let edge = DOMRange.BoundaryPoint(
                node: backward ? range.startContainer : range.endContainer,
                offset: backward ? range.startOffset : range.endOffset
            )
            origin = model.offset(of: edge)
            if granularity == .character {
                collapse(to: edge)
                return
            }
        } else {
            origin = model.offset(of: focus)
        }
        let target = model.destination(from: origin, granularity: granularity, backward: backward)
        guard let point = model.point(at: target) else { return }
        if extending {
            extendFocus(to: point, anchor: DOMRange.BoundaryPoint(node: anchorNode, offset: anchorOffset))
        } else {
            collapse(to: point)
        }
    }

    private func collapse(to point: DOMRange.BoundaryPoint) {
        guard let bridge else { return }
        let fresh = DOMRange(document: bridge.document)
        do {
            try fresh.setStart(point.node, point.offset)
            try fresh.setEnd(point.node, point.offset)
        } catch { return }
        replace(with: fresh, direction: .none)
    }

    private func extendFocus(to focus: DOMRange.BoundaryPoint, anchor: DOMRange.BoundaryPoint) {
        guard let bridge else { return }
        let fresh = DOMRange(document: bridge.document)
        let order = DOMRange.comparePoints(anchor, focus)
        let (start, end) = order <= 0 ? (anchor, focus) : (focus, anchor)
        do {
            try fresh.setStart(start.node, start.offset)
            try fresh.setEnd(end.node, end.offset)
        } catch { return }
        replace(with: fresh, direction: order == 0 ? .none : order < 0 ? .forward : .backward)
    }
}
