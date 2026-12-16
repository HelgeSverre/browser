import CoreText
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
    let separator: Separator
}

final class RenderedText {
    private struct Run {
        let text: String
        let font: CTFont
        let spacing: TextSpacing
        let origin: CGPoint
        let clip: CGRect
        let fixed: Bool
        let separator: TextSource.Separator

        var line: CTLine {
            CTLineCreateWithAttributedString(attributedText(text, font: font, spacing: spacing))
        }

        func rect(for range: NSRange, in line: CTLine) -> CGRect {
            let start = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(range), nil)
            let ascent = CTFontGetAscent(font)
            return CGRect(
                x: origin.x + min(start, end),
                y: origin.y - ascent,
                width: abs(end - start),
                height: ascent + CTFontGetDescent(font)
            ).intersection(clip)
        }
    }

    private let text: NSString
    private let runs: [(range: NSRange, run: Run)]
    private var lastQuery = ""
    private var matches: [TextMatch] = []

    init(root: Box, frames: [ObjectIdentifier: CGRect], viewport: CGSize) {
        // Blocks own the draw commands for all their inline descendants. Index them by source
        // so a block between two runs appears between them even if paint order differs.
        var sources: [ObjectIdentifier: [Run]] = [:]
        let string = NSMutableString()
        var ordered: [(NSRange, Run)] = []
        func visit(_ box: Box, clip: CGRect, fixed: Bool) {
            let id = ObjectIdentifier(box.node)
            guard !box.isGenerated, let frame = frames[id],
                !["hidden", "collapse"].contains(box["visibility"]),
                box.groupEffects?.opacity != 0
            else { return }
            let fixed = fixed || box["position"] == "fixed"
            var clip = box["position"] == "fixed" ? CGRect(origin: .zero, size: viewport) : clip
            if box.clipsContents { clip = clip.intersection(frame.inset(by: box.border)) }
            let content = box.contentBox(in: frame)
            if !box.textSources.isEmpty {
                var iterator = box.textSources.makeIterator()
                func collect(_ commands: [DrawCommand]) {
                    for command in commands {
                        switch command {
                        case .group(_, _, let children): collect(children)
                        case .text(let value, let font, _, let point, let spacing):
                            guard let source = iterator.next() else { return }
                            sources[source.node, default: []].append(
                                Run(
                                    text: value,
                                    font: font,
                                    spacing: spacing,
                                    origin: CGPoint(x: content.minX + point.x, y: content.minY + point.y),
                                    clip: clip,
                                    fixed: fixed,
                                    separator: source.separator
                                )
                            )
                        default: break
                        }
                    }
                }
                collect(box.lines)
            }
            if let fragments = sources.removeValue(forKey: id) {
                for run in fragments {
                    if string.length > 0 {
                        switch run.separator {
                        case .block: string.append("\n")
                        case .space: string.append(" ")
                        case .none: break
                        }
                    }
                    let range = NSRange(location: string.length, length: run.text.utf16.count)
                    string.append(run.text)
                    ordered.append((range, run))
                }
            }
            for child in box.children { visit(child, clip: clip, fixed: fixed) }
        }
        visit(root, clip: .infinite, fixed: false)
        text = string
        runs = ordered
    }

    func matches(for query: String) -> [TextMatch] {
        if query == lastQuery { return matches }
        lastQuery = query
        matches = []
        // Multiple hits in one long word share one shaping pass.
        var shaped: (span: NSRange, line: CTLine)?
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
                let line: CTLine
                if let shaped, shaped.span == span {
                    line = shaped.line
                } else {
                    line = run.line
                    shaped = (span, line)
                }
                let rect = run.rect(for: part, in: line)
                if !rect.isEmpty { rects.append(rect) }
            }
            if !rects.isEmpty {
                matches.append(TextMatch(range: range, rects: rects, isFixed: runs[cursor].run.fixed))
            }
        }
        return matches
    }
}
