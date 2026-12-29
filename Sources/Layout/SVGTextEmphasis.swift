import CSS
import CoreGraphics
import CoreText
import Foundation
import Graphics

private enum EmphasisPosition: String {
    case over, under, right, left
}

extension SVGRenderer {
    func drawEmphasis(_ run: SVGTextContent.Run, in layout: SVGTextLayout) {
        let style = run.style
        guard let raw = style["text-emphasis-style"], let mark = TextEmphasis.resolvedMark(raw) else {
            return
        }
        let skip = TextEmphasis.Skip(style["text-emphasis-skip"] ?? "")
        let positions = splitWhitespace(style["text-emphasis-position"] ?? "").compactMap(
            EmphasisPosition.init
        )
        let ink = style["color"].flatMap(parseColor) ?? resources.currentColor
        let color = style["text-emphasis-color"].flatMap { parseColor($0, currentColor: ink) } ?? ink
        let size = fragment.fontSize(style)
        let font = Box.cascade(style: style, size: size / 2, fonts: fragment.fonts).primary
        let line = CTLineCreateWithAttributedString(
            attributedText(mark, font: font, spacing: TextSpacing(), color: color.cgColor)
        )
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        context.saveGState()
        defer { context.restoreGState() }
        let matrix = context.textMatrix
        let position = context.textPosition
        defer {
            context.textMatrix = matrix
            context.textPosition = position
        }
        context.textMatrix = .identity
        for index in run.range {
            let cell = layout.characters[index]
            guard cell.startsCluster, cell.isRendered else { continue }
            var end = index + 1
            while end < run.range.upperBound && !layout.characters[end].startsCluster { end += 1 }
            let cluster = String(decoding: layout.content.units[index..<end], as: UTF16.self)
            guard !cluster.unicodeScalars.allSatisfy({ TextEmphasis.shouldSkip($0, skip: skip) }) else {
                continue
            }

            context.saveGState()
            context.concatenate(cell.space)
            let center: CGPoint
            if cell.isVertical {
                // Remove the sideways glyph orientation, keeping the path tangent and authored rotation.
                if !cell.isUpright {
                    context.rotate(by: layout.writingMode == .sidewaysLR ? .pi / 2 : -.pi / 2)
                }
                let edge = max(size, cell.inlineWidth) / 2
                let x = positions.contains(.left) ? -edge - width / 2 : edge + width / 2
                center = CGPoint(x: x, y: cell.advance / 2 + (ascent - descent) / 2)
            } else {
                let y = positions.contains(.under) ? cell.descent + ascent : -cell.ascent - descent
                center = CGPoint(x: cell.advance / 2, y: cell.baseline + y)
            }
            context.scaleBy(x: 1, y: -1)
            context.textPosition = CGPoint(x: center.x - width / 2, y: -center.y)
            CTLineDraw(line, context)
            context.restoreGState()
        }
    }
}
