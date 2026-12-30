import CSS
import CoreText
import DOM
import Foundation
import Graphics

/// Native spelling marks share the glyph ranges and clipping of custom
/// highlights, but have no author-visible name or registry entry.
package struct HighlightLayer: Sendable {
    enum Kind: Sendable {
        case custom(String)
        case spelling
    }
    let kind: Kind
    package let priority: Int32
    package let ranges: [TextSelection]

    package init(name: String, priority: Int32 = 0, ranges: [TextSelection]) {
        kind = .custom(name)
        self.priority = priority
        self.ranges = ranges
    }

    package init(spellingErrors: [TextSelection]) {
        kind = .spelling
        priority = 0
        ranges = spellingErrors
    }
}

/// Selection and custom highlight fragments are keyed to their original draw
/// commands, including those inside isolated inline groups. Colors are resolved
/// once per origin.
final class SelectionPaint {
    struct CustomLayer {
        let kind: HighlightLayer.Kind
        let rectsByContainer: [ObjectIdentifier: [Int: [CGRect]]]
    }

    private struct Style {
        let originating: ComputedStyle
        let highlight: SelectionStyle
        var customHighlights: [String: SelectionStyle] = [:]
    }

    private struct ForegroundLayer {
        let rects: [CGRect]
        let color: Color
    }

    private let rectsByContainer: [ObjectIdentifier: [Int: [CGRect]]]
    private let customLayers: [CustomLayer]
    private let highlightedContainers: Set<ObjectIdentifier>
    let selectedNodeIDs: Set<ObjectIdentifier>
    private let palette: SelectionPalette
    private let engine: Engine
    private var styles: [ObjectIdentifier: Style] = [:]

    init(
        _ fragments: [TextSelectionFragment],
        customHighlights: [CustomLayer] = [],
        selectedNodes: Set<ObjectIdentifier> = [],
        palette: SelectionPalette,
        engine: Engine
    ) {
        var rects: [ObjectIdentifier: [Int: [CGRect]]] = [:]
        var allSelectedNodes = selectedNodes
        for fragment in fragments {
            rects[fragment.container, default: [:]][fragment.runIndex, default: []].append(fragment.rect)
            allSelectedNodes.insert(fragment.node)
            allSelectedNodes.insert(fragment.sourceNode)
            allSelectedNodes.insert(fragment.container)
        }
        rectsByContainer = rects
        customLayers = customHighlights
        var containers = Set(rects.keys)
        for layer in customHighlights {
            containers.formUnion(layer.rectsByContainer.keys)
            allSelectedNodes.formUnion(layer.rectsByContainer.keys)
        }
        highlightedContainers = containers
        selectedNodeIDs = allSelectedNodes
        self.palette = palette
        self.engine = engine
    }

    static func index(_ fragments: [TextSelectionFragment]) -> [ObjectIdentifier: [Int: [CGRect]]] {
        var rects: [ObjectIdentifier: [Int: [CGRect]]] = [:]
        for fragment in fragments {
            rects[fragment.container, default: [:]][fragment.runIndex, default: []].append(fragment.rect)
        }
        return rects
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

    private func customStyle(named name: String, for node: Node) -> SelectionStyle {
        let id = ObjectIdentifier(node)
        _ = style(for: node)
        if let cached = styles[id]?.customHighlights[name] { return cached }
        let parentStyle = node.parent.map { customStyle(named: name, for: $0) } ?? SelectionStyle()
        let ordinary = styles[id]?.originating ?? [:]
        let resolved =
            node.tag.hasPrefix("#")
            ? parentStyle
            : engine.sheet.highlightStyle(
                named: name,
                for: node,
                originatingStyle: ordinary,
                inheriting: parentStyle
            )
        styles[id]?.customHighlights[name] = resolved
        return resolved
    }

    func containsText(in box: Box) -> Bool {
        highlightedContainers.contains(ObjectIdentifier(box.node))
    }

    func lines(
        in box: Box,
        origin: CGPoint,
        scale: Double,
        shouldPaint: (DrawCommand) -> Bool
    ) -> [DrawCommand]? {
        let containerID = ObjectIdentifier(box.node)
        guard highlightedContainers.contains(containerID) else { return nil }
        let selected = rectsByContainer[containerID]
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
                    guard box.textSources.indices.contains(index) else {
                        if drawText { painted.append(command.offset(origin)) }
                        continue
                    }
                    let selectionFragments = selected?[index]
                    let hasCustom =
                        !customLayers.isEmpty
                        && customLayers.contains { $0.rectsByContainer[containerID]?[index] != nil }
                    guard selectionFragments != nil || hasCustom else {
                        if drawText { painted.append(command.offset(origin)) }
                        continue
                    }

                    let source = box.textSources[index]
                    var backgrounds: [(rects: [CGRect], color: Color)] = []
                    var foregroundLayers: [ForegroundLayer] = []
                    var spelling: [CGRect] = []

                    // Custom highlights paint below ::selection in (priority, registrationOrder).
                    if hasCustom {
                        for layer in customLayers {
                            guard let rawRects = layer.rectsByContainer[containerID]?[index] else {
                                continue
                            }
                            let rects = rawRects.map { $0.snapped(to: scale) }.filter { !$0.isEmpty }
                            guard case .custom(let name) = layer.kind else {
                                spelling.append(contentsOf: rects)
                                continue
                            }
                            guard !rects.isEmpty,
                                let colors = source.owner.flatMap({
                                    customStyle(named: name, for: $0).colors(currentColor: color)
                                })
                            else { continue }
                            if colors.background.w > 0 {
                                backgrounds.append((rects, colors.background))
                            }
                            if let foreground = colors.foreground {
                                foregroundLayers.append(ForegroundLayer(rects: rects, color: foreground))
                            }
                        }
                    }

                    if let fragments = selectionFragments {
                        let custom = source.owner.flatMap {
                            style(for: $0).highlight.colors(currentColor: color)
                        }
                        let background = custom?.background ?? palette.background
                        let foreground: Color? =
                            if let custom { custom.foreground } else { palette.foreground }
                        let rects = fragments.map { $0.snapped(to: scale) }.filter { !$0.isEmpty }
                        if background.w > 0, !rects.isEmpty {
                            backgrounds.append((rects, background))
                        }
                        if let foreground, !rects.isEmpty {
                            foregroundLayers.append(ForegroundLayer(rects: rects, color: foreground))
                        }
                    }

                    if !backgrounds.isEmpty {
                        // Place highlights above the backgrounds of inline boxes,
                        // and below the glyphs and their underlines.
                        let first = max(0, starts.count - 1 - source.underlay)
                        var fills: [DrawCommand] = []
                        for background in backgrounds {
                            fills.append(
                                contentsOf: background.rects.map { .fill($0, background.color, radius: 0) }
                            )
                            bounds = background.rects.reduce(bounds) { $0.union($1) }
                        }
                        painted.insert(contentsOf: fills, at: starts[first])
                        for i in first..<starts.count { starts[i] += fills.count }
                    }
                    if !spelling.isEmpty,
                        let underline = TextDecoration(
                            style: ["text-decoration-line": "underline", "text-decoration-style": "dotted"],
                            origin: box,
                            reference: box,
                            font: font,
                            referenceFontSize: CTFontGetSize(font),
                            originFontSize: box.fontSize,
                            fontMetrics: box.fontMetrics,
                            ink: Color(1, 0, 0, 1),
                            lengths: box.lengths,
                            scale: scale
                        )
                    {
                        for rect in spelling {
                            bounds = bounds.union(rect)
                            let stroke = underline.commands(
                                aboveText: false,
                                from: rect.minX,
                                to: rect.maxX,
                                baseline: point.y + origin.y,
                                span: (rect.minX, rect.maxX)
                            )
                            painted.append(contentsOf: stroke.commands)
                        }
                    }
                    guard drawText else { continue }
                    guard foregroundLayers.contains(where: { $0.color != color }) else {
                        painted.append(command.offset(origin))
                        continue
                    }

                    func coloredCommand(_ foreground: Color) -> DrawCommand {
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
                        return selectedCommand.offset(origin)
                    }

                    let original = command.offset(origin)
                    let runBounds = source.bounds.offsetBy(dx: origin.x, dy: origin.y).snapped(to: scale)
                    if foregroundLayers.count == 1, foregroundLayers[0].rects.count == 1,
                        foregroundLayers[0].rects[0].contains(runBounds)
                    {
                        let foreground = foregroundLayers[0].color
                        if foreground.w > 0 { painted.append(coloredCommand(foreground)) }
                    } else {
                        // Draw unhighlighted glyphs outside every overriding layer.
                        var clipOutCount = 0
                        for layer in foregroundLayers {
                            for rect in layer.rects {
                                painted.append(.clipOut(rect, radii: .zero))
                                clipOutCount += 1
                            }
                        }
                        painted.append(original)
                        for _ in 0..<clipOutCount { painted.append(.restore) }

                        // Draw each layer clipped out of all higher-priority layers above it.
                        for (layerIndex, layer) in foregroundLayers.enumerated() where layer.color.w > 0 {
                            var restores = 0
                            for higher in foregroundLayers[(layerIndex + 1)...] {
                                for rect in higher.rects {
                                    painted.append(.clipOut(rect, radii: .zero))
                                    restores += 1
                                }
                            }
                            let textCommand = coloredCommand(layer.color)
                            for rect in layer.rects {
                                painted.append(.clip(rect, radii: .zero))
                                painted.append(textCommand)
                                painted.append(.restore)
                            }
                            for _ in 0..<restores { painted.append(.restore) }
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
