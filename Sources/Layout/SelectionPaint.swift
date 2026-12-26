import CSS
import CoreText
import DOM
import Foundation
import Graphics

/// Selection fragments are keyed to their original draw commands, including
/// those inside isolated inline groups. Colors are resolved once per origin.
final class SelectionPaint {
    private struct Style {
        let originating: ComputedStyle
        let highlight: SelectionStyle
    }

    private let rectsByContainer: [ObjectIdentifier: [Int: [CGRect]]]
    private let palette: SelectionPalette
    private let engine: Engine
    private var styles: [ObjectIdentifier: Style] = [:]

    init(_ fragments: [TextSelectionFragment], palette: SelectionPalette, engine: Engine) {
        var rects: [ObjectIdentifier: [Int: [CGRect]]] = [:]
        for fragment in fragments {
            rects[fragment.container, default: [:]][fragment.runIndex, default: []].append(fragment.rect)
        }
        rectsByContainer = rects
        self.palette = palette
        self.engine = engine
    }

    private func style(for node: Node) -> Style {
        let id = ObjectIdentifier(node)
        if let style = styles[id] { return style }
        let parent = node.parent.map(style(for:))
        let ordinary = engine.originatingStyle(for: node, inheriting: parent?.originating ?? [:])
        let highlight =
            node.tag.hasPrefix("#")
            ? parent?.highlight ?? SelectionStyle()
            : engine.sheet.selectionStyle(
                for: node,
                originatingStyle: ordinary,
                inheriting: parent?.highlight ?? SelectionStyle()
            )
        let style = Style(originating: ordinary, highlight: highlight)
        styles[id] = style
        return style
    }

    func containsText(in box: Box) -> Bool {
        rectsByContainer[ObjectIdentifier(box.node)] != nil
    }

    func lines(
        in box: Box,
        origin: CGPoint,
        scale: Double,
        shouldPaint: (DrawCommand) -> Bool
    ) -> [DrawCommand]? {
        guard let selected = rectsByContainer[ObjectIdentifier(box.node)] else { return nil }
        var runIndex = 0

        func paint(_ commands: [DrawCommand], grouped: Bool = false)
            -> (commands: [DrawCommand], backgroundBounds: CGRect)
        {
            var painted: [DrawCommand] = []
            var bounds = CGRect.null
            // The position in `painted` of each command.
            var starts: [Int] = []
            for command in commands {
                starts.append(painted.count)
                switch command {
                case .group(_, let effects, _) where effects.paintsOnlyShadows:
                    // Text shadows repeat runs that are counted where they paint.
                    painted.append(command.offset(origin))
                case .group(let groupBounds, let effects, let children):
                    let content = paint(children, grouped: true)
                    bounds = bounds.union(content.backgroundBounds)
                    let translated = groupBounds.offsetBy(dx: origin.x, dy: origin.y)
                    painted.append(
                        .group(
                            bounds: translated.union(content.backgroundBounds),
                            effects: effects.offset(origin, snappingFillYTo: scale),
                            commands: content.commands
                        )
                    )
                case .text, .strokedText:
                    let text: String
                    let font: CTFont
                    let color: Color
                    let point: CGPoint
                    let spacing: TextSpacing
                    let stroke: TextStroke?
                    switch command {
                    case .text(let t, let f, let c, let p, let s):
                        (text, font, color, point, spacing, stroke) = (t, f, c, p, s, nil)
                    case .strokedText(let t, let f, let c, let p, let s, let st):
                        (text, font, color, point, spacing, stroke) = (t, f, c, p, s, st)
                    default:
                        continue
                    }
                    let index = runIndex
                    runIndex += 1
                    let drawText = grouped || shouldPaint(command)
                    guard let fragments = selected[index], box.textSources.indices.contains(index) else {
                        if drawText { painted.append(command.offset(origin)) }
                        continue
                    }

                    let source = box.textSources[index]
                    let custom = source.owner.flatMap { style(for: $0).highlight.colors(currentColor: color) }
                    let background = custom?.background ?? palette.background
                    let foreground: Color? = if let custom { custom.foreground } else { palette.foreground }
                    let rects = fragments.map { $0.snapped(to: scale) }.filter { !$0.isEmpty }
                    if background.w > 0 {
                        // Place the highlight above the backgrounds of inline boxes,
                        // and below the glyphs and their underlines.
                        let first = max(0, starts.count - 1 - source.underlay)
                        painted.insert(
                            contentsOf: rects.map { .fill($0, background, radius: 0) },
                            at: starts[first]
                        )
                        for index in first..<starts.count { starts[index] += rects.count }
                        bounds = rects.reduce(bounds) { $0.union($1) }
                    }
                    guard drawText else { continue }
                    guard let foreground, foreground != color, !rects.isEmpty else {
                        painted.append(command.offset(origin))
                        continue
                    }

                    // Clip the existing run on each side of the highlight. Both
                    // draws have the original origin, string, font and spacing.
                    let original = command.offset(origin)
                    let selectedCommand: DrawCommand =
                        if let stroke {
                            .strokedText(
                                text,
                                font,
                                foreground,
                                origin: point,
                                spacing: spacing,
                                stroke: stroke
                            )
                        } else {
                            .text(text, font, foreground, origin: point, spacing: spacing)
                        }
                    let selectedText = selectedCommand.offset(origin)
                    let runBounds = source.bounds.offsetBy(dx: origin.x, dy: origin.y).snapped(to: scale)
                    if rects.count == 1, rects[0].contains(runBounds) {
                        if foreground.w > 0 { painted.append(selectedText) }
                    } else {
                        for rect in rects { painted.append(.clipOut(rect, radii: .zero)) }
                        painted.append(original)
                        for _ in rects { painted.append(.restore) }
                        if foreground.w > 0 {
                            for rect in rects {
                                painted.append(.clip(rect, radii: .zero))
                                painted.append(selectedText)
                                painted.append(.restore)
                            }
                        }
                    }
                default:
                    painted.append(command.offset(origin, snappingFillYTo: scale))
                }
            }
            return (painted, bounds)
        }

        return paint(box.lines).commands
    }
}
