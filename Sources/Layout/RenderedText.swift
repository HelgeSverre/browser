import CoreText
import DOM
import Foundation
import Graphics

/// A UTF-16 range in rendered document text and its fragments in CSS pixels.
/// Fixed descendants use viewport coordinates. Other fragments use document coordinates.
public struct TextMatch: Sendable {
    public let range: NSRange
    public let rects: [CGRect]
    public let isFixed: Bool
}

/// A source for each shaped run, before the painter drops spaces and offscreen lines.
struct TextSource {
    enum Separator { case none, space, block }
    let node: ObjectIdentifier
    let owner: Node?
    private(set) var command: DrawCommand
    private(set) var bounds: CGRect
    let separator: Separator
    let selectable: Bool
    let isVisible: Bool
    /// A hyphen drawn at a line break is not part of the document's text.
    var isHyphen = false
    /// The number of draw commands between the text and the start of its decorations below it.
    var underlay = 0
    // A hover change can re-cascade the box without reshaping this run.
    // Text laid out in its own box must not retain itself through its sources.
    weak var styleSource: Box?
    var cursor: String { styleSource?["cursor"] ?? "" }
    var pointerEvents: String { styleSource?["pointer-events"] ?? "" }
    var pointerEventsKind: PointerEvents { styleSource?.pointerEventsKind ?? .auto }

    mutating func offset(_ point: CGPoint) {
        command = command.offset(point)
        bounds = bounds.offsetBy(dx: point.x, dy: point.y)
    }
}

final class RenderedText {
    private final class Run {
        let source: TextSource
        let container: ObjectIdentifier
        let index: Int
        let text: String
        let length: Int
        let font: CTFont
        let spacing: TextSpacing
        let origin: CGPoint
        let bounds: CGRect
        let clip: CGRect
        let scrollingClip: CGRect?
        let fixed: Bool

        lazy var line: CTLine = {
            CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: spacing))
        }()
        private lazy var hasMixedDirections: Bool = {
            var containsLeftToRight = false
            var containsRightToLeft = false
            for value in CTLineGetGlyphRuns(line) as NSArray {
                if CTRunGetStatus(value as! CTRun).contains(.rightToLeft) {
                    containsRightToLeft = true
                } else {
                    containsLeftToRight = true
                }
            }
            return containsLeftToRight && containsRightToLeft
        }()

        init?(
            _ source: TextSource,
            container: ObjectIdentifier,
            index: Int,
            content: CGRect,
            clip: CGRect,
            scrollingClip: CGRect?,
            fixed: Bool
        ) {
            let value: String
            let font: CTFont
            let point: CGPoint
            let spacing: TextSpacing
            switch source.command {
            case .text(let text, let textFont, _, let origin, let textSpacing),
                .strokedText(let text, let textFont, _, let origin, let textSpacing, _):
                value = text
                font = textFont
                point = origin
                spacing = textSpacing
            default:
                return nil
            }
            self.source = source
            self.container = container
            self.index = index
            text = value
            length = value.utf16.count
            self.font = font
            self.spacing = spacing
            origin = CGPoint(x: content.minX + point.x, y: content.minY + point.y)
            bounds = source.bounds.offsetBy(dx: content.minX, dy: content.minY).intersection(clip)
            self.clip = clip
            self.scrollingClip = scrollingClip
            self.fixed = fixed
        }

        /// The offset of a character edge. A synthetic capital that is longer than its letter has a run of
        /// its own, so only the end of the shaped text can differ from the end of the document text.
        func offset(ofCharacterAt index: Int) -> Double {
            let shaped = index == length ? CTLineGetStringRange(line).length : index
            return CTLineGetOffsetForStringIndex(line, shaped, nil)
        }

        func rect(for range: NSRange) -> CGRect {
            let start = offset(ofCharacterAt: range.location)
            let end = offset(ofCharacterAt: NSMaxRange(range))
            return rect(from: min(start, end), to: max(start, end), clipped: true)
        }

        private func rect(from start: Double, to end: Double, clipped: Bool) -> CGRect {
            let (ascent, descent) = lineExtent(of: font)
            let result = CGRect(
                x: origin.x + start,
                y: origin.y - ascent,
                width: end - start,
                height: ascent + descent
            )
            return clipped ? result.intersection(clip) : result
        }

        func selectionRects(for range: NSRange) -> [CGRect] {
            selectionRects(for: range, clipped: true)
        }

        /// Range geometry describes selected glyphs, including fragments
        /// outside the visible viewport and overflow clips. Painting and hit
        /// testing continue to use `selectionRects(for:)` above.
        func rangeGeometryRects(for range: NSRange) -> [CGRect] {
            selectionRects(for: range, clipped: false)
        }

        private func selectionRects(for range: NSRange, clipped: Bool) -> [CGRect] {
            if range.length == length {
                if clipped { return [bounds] }
                let start = offset(ofCharacterAt: 0)
                let end = offset(ofCharacterAt: length)
                return [rect(from: min(start, end), to: max(start, end), clipped: false)]
            }
            guard hasMixedDirections else {
                let start = offset(ofCharacterAt: range.location)
                let end = offset(ofCharacterAt: NSMaxRange(range))
                return [rect(from: min(start, end), to: max(start, end), clipped: clipped)]
            }
            // Core Text enumerates both edges of each character in visual order. A
            // logical substring can occupy multiple separated intervals on that line.
            var rects: [CGRect] = []
            var previous: (offset: Double, index: Int)?
            var selected: (start: Double, end: Double)?
            CTLineEnumerateCaretOffsets(line) { offset, index, _, _ in
                defer { previous = (offset, index) }
                guard let previous, previous.offset < offset else { return }
                let characters = min(previous.index, index)...max(previous.index, index)
                if characters.overlaps(range.location...(NSMaxRange(range) - 1)) {
                    selected = (selected?.start ?? previous.offset, offset)
                } else if let interval = selected {
                    rects.append(self.rect(from: interval.start, to: interval.end, clipped: clipped))
                    selected = nil
                }
            }
            if let selected {
                rects.append(rect(from: selected.start, to: selected.end, clipped: clipped))
            }
            return rects
        }

        func viewportRect(_ rect: CGRect, scroll: Double) -> CGRect {
            RenderedText.viewportRect(rect, scroll: scroll, fixed: fixed, scrollingClip: scrollingClip)
        }

        func rangeViewportRect(_ rect: CGRect, scroll: Double) -> CGRect {
            fixed ? rect : rect.offsetBy(dx: 0, dy: -scroll)
        }

        func offset(at x: Double) -> Int {
            let x = x - origin.x
            let index = CTLineGetStringIndexForPosition(line, CGPoint(x: x, y: 0))
            if index != kCFNotFound, CTLineGetStringRange(line).length == length { return index }
            let start = offset(ofCharacterAt: 0)
            let end = offset(ofCharacterAt: length)
            return abs(x - start) <= abs(x - end) ? 0 : length
        }
    }

    private struct AtomicGroup {
        let range: Range<Int>
        let exceptions: [Range<Int>]
    }

    private final class OpenGroup {
        var exceptions: [Range<Int>] = []
    }

    private struct BoxRegion {
        let bounds: CGRect
        let fixed: Bool
        let scrollingClip: CGRect?
        let preventsSelection: Bool
    }

    private struct ClipPaths {
        var scrolling: CGRect?
        var stationary: CGRect?

        mutating func intersect(_ rect: CGRect, fixed: Bool) {
            if fixed {
                stationary = stationary?.intersection(rect) ?? rect
            } else {
                scrolling = scrolling?.intersection(rect) ?? rect
            }
        }
    }

    private static func viewportRect(
        _ rect: CGRect,
        scroll: Double,
        fixed: Bool,
        scrollingClip: CGRect?
    ) -> CGRect {
        let mapped = fixed ? rect : rect.offsetBy(dx: 0, dy: -scroll)
        guard let scrollingClip else { return mapped }
        return mapped.intersection(scrollingClip.offsetBy(dx: 0, dy: -scroll))
    }

    private let text: NSString
    private let runs: [(range: NSRange, run: Run)]
    private let viewport: CGRect
    private let atomicGroups: [AtomicGroup]
    private let boxRegions: [BoxRegion]
    private let all: TextSelection?
    private var hitScroll: Double?
    private var visibleRuns: [(index: Int, rect: CGRect)] = []
    private var lastQuery = ""
    private var matches: [TextMatch] = []

    init(root: Box, frames: [ObjectIdentifier: CGRect], viewport: CGSize, sticky: StickyLayout?) {
        // Blocks own the draw commands for all their inline descendants. Index them by source
        // so a block between two runs appears between them even if paint order differs.
        var sources: [ObjectIdentifier: [Run]] = [:]
        let string = NSMutableString()
        var ordered: [(NSRange, Run)] = []
        var atomicGroups: [AtomicGroup] = []
        var boxRegions: [BoxRegion] = []
        let modalAncestors: Set<ObjectIdentifier>
        if let topModal = (root.node.tag == "#document" ? root.node : root.node.nodeDocument)?
            .topModalDialog
        {
            var ancestors = Set<ObjectIdentifier>()
            var current = topModal.flatTreeParent
            while let node = current {
                ancestors.insert(ObjectIdentifier(node))
                current = node.flatTreeParent
            }
            modalAncestors = ancestors
        } else {
            modalAncestors = []
        }
        func visit(
            _ box: Box,
            clip: CGRect,
            absoluteClip: CGRect,
            fixedClip: CGRect,
            fixed: Bool,
            paths inheritedPaths: ClipPaths = ClipPaths(),
            atom: OpenGroup? = nil
        ) {
            let initialRun = ordered.count
            let id = ObjectIdentifier(box.node)
            guard !box.isGenerated, let frame = frames[id],
                box.groupEffects?.isAlwaysTransparent != true,
                box.node["inert"] == nil
            else { return }
            let blocked = box.node.isBlockedByModalDialog
            if blocked && !modalAncestors.contains(id) { return }
            let fixed = fixed || box.isViewportFixed
            var clip =
                switch box.positioning {
                case .fixed: box.isViewportFixed ? CGRect(origin: .zero, size: viewport) : fixedClip
                case .absolute: absoluteClip
                default: clip
                }
            // A fixed run remains stationary while a clipping ancestor may scroll.
            var paths = inheritedPaths
            if let shape = box.clipPath(in: frame) { paths.intersect(shape.bounds, fixed: fixed) }
            if let path = fixed ? paths.stationary : paths.scrolling { clip = clip.intersection(path) }
            let scrollingClip = fixed ? paths.scrolling : nil
            if !blocked, !box.isHidden, box.node.tag != "#text", !box.pointerEventsKind.isNone {
                let bounds = frame.intersection(clip)
                if !bounds.isEmpty {
                    boxRegions.append(
                        BoxRegion(
                            bounds: bounds,
                            fixed: fixed,
                            scrollingClip: scrollingClip,
                            preventsSelection: box.usedUserSelect == .none
                        )
                    )
                }
            }
            let outerClip = clip
            if box.clipsContents { clip = clip.intersection(box.overflowClip(in: frame)) }
            let content = box.scrolledContent(in: frame)
            for (index, source) in box.textSources.enumerated()
            where source.isVisible && !source.isHyphen
                && (!blocked || source.owner?.isBlockedByModalDialog == false)
            {
                let shift = sticky?.lineOffset(of: source.owner) ?? .zero
                if let run = Run(
                    source,
                    container: id,
                    index: index,
                    content: content.offsetBy(dx: shift.x, dy: shift.y),
                    clip: clip,
                    scrollingClip: scrollingClip,
                    fixed: fixed
                ) {
                    sources[source.node, default: []].append(run)
                }
            }
            if !blocked, let fragments = sources.removeValue(forKey: id) {
                for run in fragments {
                    if string.length > 0 {
                        switch run.source.separator {
                        case .block: string.append("\n")
                        case .space: string.append(" ")
                        case .none: break
                        }
                    }
                    let range = NSRange(location: string.length, length: run.length)
                    string.append(run.text)
                    ordered.append((range, run))
                }
            }
            let group = !blocked && box.usedUserSelect == .all ? (atom ?? OpenGroup()) : nil
            // Overflow clips only the descendants whose containing block it encloses.
            let containsFixed = box.establishesFixedContainingBlock
            let nextAbsoluteClip = containsFixed || box.positioning != .static ? clip : absoluteClip
            for child in box.children {
                visit(
                    child,
                    clip: child.escapesTableClip ? outerClip : clip,
                    absoluteClip: nextAbsoluteClip,
                    fixedClip: containsFixed ? clip : fixedClip,
                    fixed: fixed,
                    paths: paths,
                    atom: group
                )
            }
            guard initialRun < ordered.count else { return }
            let range = ordered[initialRun].0.location..<string.length
            // Include exceptions anywhere below an uninterrupted chain of `all` boxes.
            if let group, atom == nil {
                atomicGroups.append(AtomicGroup(range: range, exceptions: group.exceptions))
            } else if group == nil {
                atom?.exceptions.append(range)
            }
        }
        visit(root, clip: .infinite, absoluteClip: .infinite, fixedClip: .infinite, fixed: false)
        text = string
        runs = ordered
        self.viewport = CGRect(origin: .zero, size: viewport)
        self.atomicGroups = atomicGroups
        self.boxRegions = boxRegions
        if let first = ordered.first(where: { $0.1.source.selectable }),
            let last = ordered.last(where: { $0.1.source.selectable })
        {
            all = TextSelection(anchor: first.0.location, focus: NSMaxRange(last.0))
        } else {
            all = nil
        }
    }

    func matches(for query: String) -> [TextMatch] {
        if query == lastQuery { return matches }
        lastQuery = query
        matches = []
        var cursor = 0
        var start = 0
        while start < text.length {
            let range = text.range(
                of: query,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: NSRange(location: start, length: text.length - start)
            )
            guard range.location != NSNotFound, range.length > 0 else { break }
            start = NSMaxRange(range)
            while cursor < runs.count, NSMaxRange(runs[cursor].range) <= range.location { cursor += 1 }
            var rects: [CGRect] = []
            for (span, run) in runs[cursor...] {
                if span.location >= start { break }
                var part = NSIntersectionRange(range, span)
                part.location -= span.location
                let bounds = run.rect(for: part)
                let rect = run.scrollingClip.map { bounds.intersection($0) } ?? bounds
                if !rect.isEmpty { rects.append(rect) }
            }
            if !rects.isEmpty {
                matches.append(TextMatch(range: range, rects: rects, isFixed: runs[cursor].run.fixed))
            }
        }
        return matches
    }

    func selectAll() -> TextSelection? { all }

    func preventsSelection(at point: CGPoint, scroll: Double) -> Bool {
        if let index = run(at: point, scroll: scroll) { return !runs[index].run.source.selectable }
        return boxRegions.last {
            let rect = Self.viewportRect(
                $0.bounds,
                scroll: scroll,
                fixed: $0.fixed,
                scrollingClip: $0.scrollingClip
            )
            return rect.contains(point)
        }?.preventsSelection ?? false
    }

    func selection(
        at point: CGPoint,
        scroll: Double,
        granularity: TextGranularity,
        extendingFrom anchor: Int?
    ) -> TextSelection? {
        guard let index = run(at: point, scroll: scroll, nearest: anchor != nil),
            let offset = position(in: index, at: point.x, extendingFrom: anchor)
        else { return nil }
        let (span, run) = runs[index]
        let contents = span.location..<NSMaxRange(span)
        if anchor == nil,
            let atom = atomicGroups.first(where: {
                $0.range.contains(contents.lowerBound) && !isExempt(contents, in: $0)
            })
        {
            return TextSelection(anchor: atom.range.lowerBound, focus: atom.range.upperBound)
        }
        guard granularity != .character, run.source.selectable else {
            return TextSelection(anchor: offset, focus: offset)
        }
        let range = granularity.range(containing: offset, in: text)
        var start = range.lowerBound
        var end = range.upperBound
        // An initial unit stops at user-select: none. A drag can cross the
        // excluded run, which is then skipped by painting and copying.
        if anchor == nil {
            for (span, run) in runs[..<index].reversed() {
                if NSMaxRange(span) <= start { break }
                if !run.source.selectable {
                    start = NSMaxRange(span)
                    break
                }
            }
            for (span, run) in runs[(index + 1)...] {
                if span.location >= end { break }
                if !run.source.selectable {
                    end = span.location
                    break
                }
            }
        }
        return TextSelection(anchor: start, focus: end)
    }

    func position(at point: CGPoint, scroll: Double, extendingFrom anchor: Int? = nil) -> Int? {
        guard let index = run(at: point, scroll: scroll, nearest: anchor != nil) else { return nil }
        return position(in: index, at: point.x, extendingFrom: anchor)
    }

    /// CSSOM View §5: hit-test a point in viewport CSS coordinates and return
    /// the DOM text node, UTF-16 offset within that node, and viewport caret rect.
    func caretPosition(at point: CGPoint, scroll: Double) -> (node: Node, offset: Int, rect: CGRect)? {
        guard let index = run(at: point, scroll: scroll, nearest: false) else { return nil }
        let hit = runs[index].run
        guard let node = hit.source.styleSource?.node ?? hit.source.owner else { return nil }
        let localOffset = hit.offset(at: point.x)
        var nodeOffset = localOffset
        for prior in runs[..<index] where prior.run.source.node == hit.source.node {
            nodeOffset += prior.run.length
        }
        if node.tag == "#text" {
            nodeOffset = min(nodeOffset, node.data.utf16.count)
        }
        let caretX = hit.origin.x + hit.offset(ofCharacterAt: localOffset)
        let (ascent, descent) = lineExtent(of: hit.font)
        let yOffset = hit.fixed ? 0 : -scroll
        var caretY = hit.origin.y - ascent + yOffset
        var caretHeight = ascent + descent
        if let scrollingClip = hit.scrollingClip {
            let clipY = scrollingClip.minY - scroll
            let clipMaxY = scrollingClip.maxY - scroll
            let top = max(caretY, clipY)
            let bottom = min(caretY + caretHeight, clipMaxY)
            caretY = top
            caretHeight = max(0, bottom - top)
        }
        return (node, nodeOffset, CGRect(x: caretX, y: caretY, width: 0, height: caretHeight))
    }

    /// Map a DOM boundary pair (`Range` or `StaticRange`) to rendered text offsets.
    /// Returns `nil` for collapsed, inverted, invalid, cross-tree, or unrendered ranges.
    func selection(
        startContainer: Node,
        startOffset: Int,
        endContainer: Node,
        endOffset: Int
    ) -> TextSelection? {
        let rangeRoot = startContainer.root(composed: false)
        guard rangeRoot === endContainer.root(composed: false),
            startOffset >= 0, startOffset <= startContainer.domLength,
            endOffset >= 0, endOffset <= endContainer.domLength
        else { return nil }
        let start = DOMRange.BoundaryPoint(node: startContainer, offset: startOffset)
        let end = DOMRange.BoundaryPoint(node: endContainer, offset: endOffset)
        guard DOMRange.comparePoints(start, end) < 0 else { return nil }

        if startContainer === endContainer, startContainer.tag == "#text" {
            return textNodeSelection(
                node: startContainer,
                startOffset: startOffset,
                endOffset: endOffset
            )
        }

        let startIsText = startContainer.tag == "#text"
        let endIsText = endContainer.tag == "#text"
        var consumedByNode: [ObjectIdentifier: Int] = [:]
        var anchor: Int?
        var focus: Int?

        for (span, run) in runs {
            guard let runNode = run.source.styleSource?.node ?? run.source.owner,
                runNode.root(composed: false) === rangeRoot
            else { continue }
            let runNodeID = run.source.node
            let consumed = consumedByNode[runNodeID, default: 0]
            consumedByNode[runNodeID] = consumed + run.length

            let runStart: Int?
            if runNode === startContainer, startIsText {
                let localStart = startOffset - consumed
                runStart = localStart < run.length ? span.location + max(0, localStart) : nil
            } else {
                let rel = DOMRange.comparePoints(DOMRange.BoundaryPoint(node: runNode, offset: 0), start)
                runStart = rel >= 0 ? span.location : nil
            }

            let runEnd: Int?
            if runNode === endContainer, endIsText {
                let localEnd = endOffset - consumed
                runEnd = localEnd > 0 ? span.location + min(run.length, localEnd) : nil
            } else {
                let rel = DOMRange.comparePoints(DOMRange.BoundaryPoint(node: runNode, offset: 0), end)
                runEnd = rel < 0 ? NSMaxRange(span) : nil
            }

            guard let s = runStart, let e = runEnd, s < e else { continue }
            if anchor == nil { anchor = s }
            focus = e
        }

        guard let anchor, let focus, anchor < focus else { return nil }
        return TextSelection(anchor: anchor, focus: focus)
    }

    private func textNodeSelection(
        node: Node,
        startOffset: Int,
        endOffset: Int
    ) -> TextSelection? {
        var consumed = 0
        var anchor: Int?
        var focus: Int?
        let source = node.data as NSString
        let nodeID = ObjectIdentifier(node)
        for (span, run) in runs where run.source.node == nodeID {
            // Line breaking and white-space collapsing can omit source spaces
            // between shaped runs. DOM offsets still include those UTF-16 units.
            if let first = run.text.utf16.first {
                while consumed < source.length {
                    let unit = source.character(at: consumed)
                    guard unit != first, unit == 32 || (9...10).contains(unit) || unit == 12 || unit == 13
                    else { break }
                    consumed += 1
                }
            }
            let localStart = max(0, startOffset - consumed)
            let localEnd = min(run.length, endOffset - consumed)
            if localStart < localEnd {
                let s = span.location + localStart
                let e = span.location + localEnd
                if anchor == nil { anchor = s }
                focus = e
            }
            consumed += run.length
        }
        guard let anchor, let focus, anchor < focus else { return nil }
        return TextSelection(anchor: anchor, focus: focus)
    }

    private func position(in index: Int, at x: Double, extendingFrom anchor: Int?) -> Int? {
        if runs[index].run.source.selectable { return position(in: index, at: x) }
        guard let anchor else { return nil }
        // Clamp to the corresponding edge of a non-selectable stretch.
        let before = runs[index].range.location >= anchor
        var edge = index
        if before {
            while edge > 0, !runs[edge - 1].run.source.selectable { edge -= 1 }
            return runs[edge].range.location
        }
        while edge + 1 < runs.count, !runs[edge + 1].run.source.selectable { edge += 1 }
        return NSMaxRange(runs[edge].range)
    }

    func selectedText(in selection: TextSelection) -> String {
        guard let range = selectedRange(selection) else { return "" }
        let start = starting(at: range.location)
        let intersecting = runs[start...].prefix { $0.range.location < NSMaxRange(range) }
        if intersecting.allSatisfy({ $0.run.source.selectable }) {
            return text.substring(with: range)
        }
        var result = ""
        var separator = TextSource.Separator.none
        var end: Int?
        for (span, run) in intersecting {
            if let end, span.location > end {
                if run.source.separator == .block {
                    separator = .block
                } else if separator == .none, run.source.separator == .space {
                    separator = .space
                }
            }
            end = NSMaxRange(span)
            guard run.source.selectable else { continue }
            if !result.isEmpty {
                switch separator {
                case .block: result.append("\n")
                case .space: result.append(" ")
                case .none: break
                }
            }
            result += text.substring(with: NSIntersectionRange(range, span))
            separator = .none
        }
        return result
    }

    /// All DOM/box node IDs touched by `selection`, regardless of whether they are currently onscreen.
    func selectedNodeIDs(for selection: TextSelection) -> Set<ObjectIdentifier> {
        guard let range = selectedRange(selection) else { return [] }
        var nodes = Set<ObjectIdentifier>()
        for (span, run) in runs[starting(at: range.location)...] {
            if span.location >= NSMaxRange(range) { break }
            guard run.source.selectable else { continue }
            nodes.insert(run.source.node)
            if let owner = run.source.owner { nodes.insert(ObjectIdentifier(owner)) }
            nodes.insert(run.container)
        }
        return nodes
    }

    func fragments(for selection: TextSelection, scroll: Double) -> [TextSelectionFragment] {
        guard let range = selectedRange(selection) else { return [] }
        var fragments: [TextSelectionFragment] = []
        for (span, run) in runs[starting(at: range.location)...] {
            if span.location >= NSMaxRange(range) { break }
            guard run.source.selectable,
                run.viewportRect(run.bounds, scroll: scroll).intersects(viewport)
            else { continue }
            let intersection = NSIntersectionRange(range, span)
            let local = NSRange(location: intersection.location - span.location, length: intersection.length)
            for bounds in run.selectionRects(for: local) {
                let rect = run.viewportRect(bounds, scroll: scroll).intersection(viewport)
                if rect.isEmpty { continue }
                fragments.append(
                    TextSelectionFragment(
                        rect: rect,
                        node: run.source.owner.map(ObjectIdentifier.init) ?? run.source.node,
                        sourceNode: run.source.node,
                        range: intersection,
                        container: run.container,
                        runIndex: run.index
                    )
                )
            }
        }
        return fragments
    }

    func rangeGeometryRects(for selection: TextSelection, scroll: Double) -> [CGRect] {
        guard let range = selectedRange(selection) else { return [] }
        var rects: [CGRect] = []
        for (span, run) in runs[starting(at: range.location)...] {
            if span.location >= NSMaxRange(range) { break }
            let intersection = NSIntersectionRange(range, span)
            let local = NSRange(location: intersection.location - span.location, length: intersection.length)
            for bounds in run.rangeGeometryRects(for: local) {
                let rect = run.rangeViewportRect(bounds, scroll: scroll)
                if !rect.isEmpty { rects.append(rect) }
            }
        }
        return rects
    }

    private func run(at point: CGPoint, scroll: Double, nearest: Bool = false) -> Int? {
        guard point.x.isFinite, point.y.isFinite, scroll.isFinite, nearest || viewport.contains(point) else {
            return nil
        }
        // Reuse clipped geometry throughout a drag. Hover may still change pointer-events.
        if hitScroll != scroll {
            hitScroll = scroll
            visibleRuns.removeAll(keepingCapacity: true)
            for (index, entry) in runs.enumerated() {
                let rect = entry.run.viewportRect(entry.run.bounds, scroll: scroll).intersection(viewport)
                if !rect.isEmpty { visibleRuns.append((index, rect)) }
            }
        }
        var best: (index: Int, vertical: CGFloat, horizontal: CGFloat)?
        for (index, rect) in visibleRuns where !runs[index].run.source.pointerEventsKind.isNone {
            let dy = max(rect.minY - point.y, point.y - rect.maxY, 0)
            let dx = max(rect.minX - point.x, point.x - rect.maxX, 0)
            if !nearest, dx > 0 || dy > 0 { continue }
            if let best {
                if (dy, dx) > (best.vertical, best.horizontal) { continue }
                if (dy, dx) == (best.vertical, best.horizontal), runs[best.index].run.fixed,
                    !runs[index].run.fixed
                {
                    continue
                }
            }
            best = (index, dy, dx)
        }
        return best?.index
    }

    private func position(in index: Int, at x: Double) -> Int {
        let (span, run) = runs[index]
        let offset = span.location + run.offset(at: x)
        guard offset < text.length else { return text.length }
        let cluster = text.rangeOfComposedCharacterSequence(at: offset)
        guard cluster.location != offset else { return offset }
        let left = max(cluster.location - span.location, 0)
        let right = min(NSMaxRange(cluster) - span.location, span.length)
        let localX = x - run.origin.x
        let start = run.offset(ofCharacterAt: left)
        let end = run.offset(ofCharacterAt: right)
        return abs(localX - start) <= abs(localX - end) ? cluster.location : NSMaxRange(cluster)
    }

    private func selectedRange(_ selection: TextSelection) -> NSRange? {
        let low = min(max(0, min(selection.anchor, selection.focus)), text.length)
        let high = min(max(0, max(selection.anchor, selection.focus)), text.length)
        guard low < high else { return nil }
        let start = text.rangeOfComposedCharacterSequence(at: low).location
        let end = NSMaxRange(text.rangeOfComposedCharacterSequence(at: high - 1))
        var range = start..<end
        for atom in atomicGroups where atom.range.overlaps(range) && !isExempt(range, in: atom) {
            range =
                min(range.lowerBound, atom.range.lowerBound)..<max(range.upperBound, atom.range.upperBound)
        }
        return NSRange(location: range.lowerBound, length: range.count)
    }

    private func isExempt(_ range: Range<Int>, in atom: AtomicGroup) -> Bool {
        atom.exceptions.contains { $0.lowerBound <= range.lowerBound && $0.upperBound >= range.upperBound }
    }

    private func starting(at offset: Int) -> Int {
        var lower = 0
        var upper = runs.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if NSMaxRange(runs[mid].range) <= offset {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        return lower
    }
}
