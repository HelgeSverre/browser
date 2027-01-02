import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics
import Platform

extension PaintPass {
    func paint(_ layer: InlineLayer, in target: BoxPaintTarget, textVisible: Bool) {
        if !target.skipHits {
            for (rect, node) in layer.fragments { recordHit(of: node, fragment: rect, in: target) }
            if textVisible {
                for source in layer.text { recordHit(of: source, in: target) }
            }
        }
        for command in layer.commands where !layer.canCull || isNear(command, viewport: target.viewport) {
            appendLine(command, in: target.viewport)
        }
    }

    /// Appends a command of a line in page coordinates. An inline stacking context gets its part.
    func appendLine(_ command: DrawCommand, in viewport: CGRect) {
        guard case .group(_, var effects, let children) = command, let layer = effects.inlineLayer else {
            if !command.isClearText { result.displayList.commands.append(command) }
            return
        }
        effects.inlineLayer = nil
        if order?.inlineContexts.contains(layer) == true {
            let shift = engine.sticky?.inlineOffsets[layer]?.own ?? .zero
            inlineLayers[layer, default: InlineLayer()].commands +=
                shift == .zero ? children : children.map { $0.offset(shift) }
            // A filter can move text into the viewport.
            inlineLayers[layer]?.canCull = effects.isTrivial
            return
        }
        let start = result.displayList.commands.count
        for child in children { appendLine(child, in: viewport) }
        if !effects.isTrivial { result.displayList.commands.isolate(effects, from: start) }
    }

    /// Whether a command of a line can show in the viewport.
    func isNear(_ command: DrawCommand, at origin: CGPoint = .zero, viewport: CGRect) -> Bool {
        let text: String
        let font: CTFont
        let point: CGPoint
        let strokePad: Double
        switch command {
        case .text(let value, let textFont, _, let textOrigin, _):
            text = value
            font = textFont
            point = textOrigin
            strokePad = 0
        case .strokedText(let value, let textFont, _, let textOrigin, _, let stroke):
            text = value
            font = textFont
            point = textOrigin
            strokePad = stroke.width * 0.5
        default:
            return true
        }
        if text == " " { return false }
        if viewport.isInfinite { return true }
        let outset = CTFontGetSize(font) * 2 + strokePad
        let y = point.y + origin.y
        return y >= -outset && y <= viewport.height + outset
            && point.x + origin.x <= viewport.width + outset
    }

    func recordHit(of node: Node, fragment: CGRect, in target: BoxPaintTarget) {
        interactions.recordHit(
            node,
            bounds: fragment,
            clippingTo: target.contentClip,
            cursor: target.cursor,
            pointerEvents: target.pointerEvents
        )
    }

    func recordHit(of text: TextSource, at origin: CGPoint = .zero, in target: BoxPaintTarget) {
        guard let owner = text.owner else { return }
        // Run bounds use fractional glyph metrics for selection. Hit testing
        // follows the same snapped font edges as the inline fragment.
        var bounds = text.bounds
        if let metrics = text.styleSource?.fontMetrics {
            bounds.origin.y = text.origin.y - metrics.ascent
            bounds.size.height = metrics.ascent + metrics.descent
        }
        interactions.recordHit(
            owner,
            bounds: bounds.offsetBy(dx: origin.x, dy: origin.y),
            clippingTo: target.contentClip,
            cursor: text.cursor,
            pointerEvents: text.pointerEvents,
            selectableText: text.selectable
        )
    }

    func recordVisibleShapes(_ target: BoxPaintTarget) {
        guard target.rect.intersects(target.contentClip.bounds) else { return }
        for shape in engine.visibleShapes(in: target.box) {
            var place = CGAffineTransform(translationX: target.origin.x, y: target.origin.y)
            guard let path = shape.path.copy(using: &place) else { continue }
            interactions.recordHit(
                shape.node,
                bounds: path.boundingBoxOfPath,
                clippingTo: target.contentClip.intersecting(path),
                cursor: target.cursor,
                pointerEvents: target.pointerEvents
            )
        }
    }

    func paintTextControl(_ field: TextControlGeometry, in target: BoxPaintTarget) {
        let box = target.box
        let origin = target.origin
        if box.node.userActionState.contains(.focus) {
            interactions.textLines = field.inputLines
            interactions.textOrigin = origin
        }
        guard target.bounds.intersects(target.viewport) else { return }
        let placeholder =
            field.showsPlaceholder
            ? TextControlPlaceholderStyle(
                box: box,
                sheet: engine.sheet,
                viewport: engine.viewport,
                fonts: engine.fonts,
                scale: scale,
                timeline: engine.timeline
            )
            : nil
        let highlight = engine.sheet.selectionStyle(for: box.node, originatingStyle: box.style)
            .colors(currentColor: box.color)
        let palette =
            highlight.map {
                SelectionPalette(foreground: $0.foreground ?? box.color, background: $0.background)
            } ?? controlSelectionPalette
        let bounds = target.space.map(target.content)
        // An input's editor is inset horizontally by its content box, but its
        // line box is vertically centred in the inner border box. In
        // particular, a border-box height can be smaller than its line height
        // after vertical padding is removed. Keep text, selection and the
        // caret inside the inner border while preserving the inline inset.
        let clipBounds: CGRect
        if box.node.tag == "input" {
            let innerBorder = target.space.map(target.bounds.inset(by: box.border))
            clipBounds = CGRect(
                x: bounds.minX,
                y: innerBorder.minY,
                width: bounds.width,
                height: innerBorder.height
            )
        } else {
            clipBounds = bounds
        }
        field.paint(
            box: box,
            bounds: bounds,
            clipBounds: clipBounds,
            origin: origin,
            placeholder: placeholder,
            palette: palette,
            scale: scale,
            commands: &result.displayList.commands
        )
    }

    func paintReplacedContent(_ target: BoxPaintTarget) {
        let box = target.box
        let content = target.content
        let space = target.space
        let contentClip = target.contentClip
        paintImage(target)
        if box.node.tag == "video" || box.hasAudioControls,
            let state = engine.videoControlsProvider?(box.node)
        {
            result.displayList.commands.append(
                contentsOf: videoControlsCommands(
                    content: space.snapped(content),
                    state: state,
                    scale: scale,
                    ink: box.color
                )
            )
        }
        if let control = box.select, target.rect.intersects(target.viewport),
            let indicator = control.indicatorCommand(
                in: target.bounds.inset(by: box.border),
                color: box.color,
                scale: scale
            )
        {
            result.displayList.commands.append(indicator)
        }
        if box.embedsDocument, !box.isGenerated,
            space.map(content).intersects(contentClip.bounds),
            let child = embeddedContentProvider?(
                ObjectIdentifier(box.node),
                content.size,
                scale,
                engine.scrollbarStyle
            )
        {
            result.displayList.append(child, at: target.origin, clippedTo: contentClip.bounds)
            readsBackdrop = readsBackdrop || child.commands.contains(where: \.readsBackdrop)
            result.embeddedDisplayLists.append(child)
            if !target.skipHits {
                interactions.recordHit(
                    box.node,
                    bounds: space.map(content),
                    clippingTo: contentClip,
                    cursor: target.cursor,
                    pointerEvents: target.pointerEvents,
                    containsEmbeddedContent: true
                )
            }
        }
    }

    func paintImage(_ target: BoxPaintTarget) {
        let box = target.box
        let rect = target.rect
        let content = target.content
        let space = target.space
        guard rect.intersects(target.viewport) else { return }
        // A canvas can change without any style or geometry updates. Sample
        // it here so even the first draw on a retained box reaches the frame.
        let image =
            box.canvasSize == nil ? box.image : engine.canvasProvider?(box.node).bitmap.map(DecodedImage.init)
        guard image != nil || box.generatedGradient != nil || box.node.tag == "svg" else { return }
        if let recording,
            box.image?.rasterize != nil
                || (box.node.tag == "svg" && box.image?.naturalSize != content.size),
            recording.shouldDeferImage(in: rect)
        {
            return
        }
        if box.node.tag == "svg" {
            // A scale change rebuilds the box. During reflow distinct
            // CSS viewport sizes can share the same bitmap dimensions.
            if box.image?.naturalSize != content.size {
                engine.rasterizeSVG(box, size: content.size, scale: scale)
            }
            if let bitmap = box.image?.bitmap {
                // Draw one bitmap pixel per backing pixel. Clip excess
                // allocation instead of resampling to the snapped edges.
                let clip = space.snapped(content)
                let size = CGSize(
                    width: Double(bitmap.width) / scale,
                    height: Double(bitmap.height) / scale
                )
                let originOffset = SVGRenderer.overflowOrigin(for: box)
                let overflow = SVGRenderer.overflowVisibility(of: box.node, style: box.style)
                let destination = CGRect(
                    x: clip.minX + originOffset.x,
                    y: clip.minY + originOffset.y,
                    width: size.width,
                    height: size.height
                )
                let drawClip: CGRect
                if overflow.x && overflow.y {
                    drawClip = destination
                } else if overflow.x {
                    drawClip = CGRect(
                        x: destination.minX,
                        y: clip.minY,
                        width: destination.width,
                        height: clip.height
                    )
                } else if overflow.y {
                    drawClip = CGRect(
                        x: clip.minX,
                        y: destination.minY,
                        width: clip.width,
                        height: destination.height
                    )
                } else {
                    drawClip = clip
                }
                result.displayList.commands.append(
                    .image(bitmap, destination),
                    bounds: destination,
                    clippedTo: drawClip
                )
            }
        } else if let generatedImage = box.generatedGradient {
            let clip = space.snapped(content)
            guard !clip.isEmpty,
                let geometry = BackgroundGeometry(
                    box: box,
                    area: clip,
                    visible: clip,
                    intrinsic: nil,
                    scale: scale,
                    size: "100% 100%",
                    positionX: "0%",
                    positionY: "0%",
                    repeatValue: "no-repeat"
                )
            else { return }
            if let crossFade = CSSCrossFade.parse(generatedImage) {
                var built = engine.crossFadeCommands(
                    crossFade,
                    box: box,
                    geometry: geometry,
                    repeatValue: "no-repeat",
                    images: engine.images,
                    scale: scale
                )
                guard !built.isEmpty else { return }
                built.isolate(GroupEffects(opacity: 1), from: 0)
                result.displayList.commands.append(contentsOf: built)
            } else if let imageFunction = CSSImageFunction.parse(generatedImage) {
                let resolved = resolveCSSImageFunction(imageFunction, box: box, images: engine.images)
                if let decoded = resolved.image {
                    result.displayList.commands.append(
                        .image(
                            decoded.bitmap(for: geometry.bounds.size, scale: scale),
                            geometry.bounds,
                            sampling: box.imageSampling
                        ),
                        bounds: geometry.bounds,
                        clippedTo: clip
                    )
                } else if let fillColor = resolved.color, fillColor.w > 0 {
                    result.displayList.commands.append(
                        .fill(geometry.bounds, fillColor, radii: .zero),
                        bounds: geometry.bounds,
                        clippedTo: clip
                    )
                }
            } else if let gradient = Gradient(generatedImage.asciiLowercased, box: box, geometry: geometry) {
                result.displayList.commands.append(
                    .gradient(gradient, geometry.bounds),
                    bounds: geometry.bounds,
                    clippedTo: clip
                )
            }
        } else if let image {
            let viewBox = box.objectViewBox(for: image.naturalSize)
            if let viewBox, viewBox.isEmpty { return }
            let fitted = box.objectRect(viewBox?.size ?? image.naturalSize, in: content)
            let destinationRect: CGRect
            let clipRect: CGRect
            if let viewBox {
                let scaleX = fitted.width / viewBox.width
                let scaleY = fitted.height / viewBox.height
                guard scaleX.isFinite, scaleY.isFinite else { return }
                destinationRect = CGRect(
                    x: fitted.minX - viewBox.minX * scaleX,
                    y: fitted.minY - viewBox.minY * scaleY,
                    width: image.naturalSize.width * scaleX,
                    height: image.naturalSize.height * scaleY
                )
                clipRect = fitted.intersection(content)
            } else {
                destinationRect = fitted
                clipRect = content
            }
            let destination = space.snapped(destinationRect)
            let clip = space.snapped(clipRect)
            guard !clip.isEmpty else { return }
            let sampling: BitmapSampling
            if let videoFrame = image.videoFrame {
                sampling = .video(videoFrame)
            } else {
                sampling = box.imageSampling
            }
            // Resolve the crop from the fitted image's CSS pixel edges.
            // Keep the visible area on the same backing grid as its box.
            if image.rasterize == nil, image.videoFrame == nil, case .auto = sampling,
                !clip.contains(destination),
                let command = image.cropped(
                    in: space.map(destinationRect.snapped(to: 1)),
                    visible: destination.intersection(clip),
                    scale: scale
                )
            {
                result.displayList.commands.append(command)
            } else {
                result.displayList.commands.append(
                    .image(
                        image.bitmap(for: destination.size, scale: scale),
                        destination,
                        sampling: sampling
                    ),
                    bounds: destination,
                    clippedTo: clip
                )
            }
        }
    }

    func paintLines(
        _ target: BoxPaintTarget,
        port: ScrollPort?,
        textVisible: Bool,
        ellipsized: EllipsizedContent?
    ) {
        let box = target.box
        let origin = target.origin
        let viewport = target.viewport
        let clipLabel = (box.select != nil || box.node.isButtonInput) && !box.lines.isEmpty
        if clipLabel {
            result.displayList.commands.append(.clip(target.space.snapped(target.content), radius: 0))
        }
        if let fragments = box.columnFragments {
            for fragment in fragments {
                let clip = CGRect(
                    origin: CGPoint(
                        x: origin.x + fragment.destination.x,
                        y: origin.y + fragment.destination.y
                    ),
                    size: fragment.sourceRect.size
                )
                let shifted = CGPoint(
                    x: origin.x + fragment.destination.x - fragment.sourceRect.minX,
                    y: origin.y + fragment.destination.y - fragment.sourceRect.minY
                )
                result.displayList.commands.append(.clip(clip, radius: 0))
                if textVisible, !clipLabel, !target.skipHits {
                    for source in box.textSources
                    where source.isVisible && source.bounds.intersects(fragment.sourceRect) {
                        guard let owner = source.owner else { continue }
                        if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                        if let node = source.styleSource?.node, let layer = inlineLayer(of: node, in: box) {
                            var source = source
                            let shift = engine.sticky?.lineOffset(of: source.owner) ?? .zero
                            source.offset(CGPoint(x: shifted.x + shift.x, y: shifted.y + shift.y))
                            inlineLayers[layer, default: InlineLayer()].text.append(source)
                        } else {
                            recordHit(of: source, at: shifted, in: target)
                        }
                    }
                }
                for command in ellipsized?.lines ?? box.lines where !command.isClearText {
                    if let bounds = command.verticalBounds,
                        bounds.maxY < fragment.sourceRect.minY || bounds.minY > fragment.sourceRect.maxY
                    {
                        continue
                    }
                    if isNear(command, at: shifted, viewport: viewport) {
                        appendLine(command.offset(shifted, snappingFillYTo: scale), in: viewport)
                    }
                }
                for command in box.emphasisMarks {
                    if let bounds = command.verticalBounds,
                        bounds.maxY < fragment.sourceRect.minY || bounds.minY > fragment.sourceRect.maxY
                    {
                        continue
                    }
                    if isNear(command, at: shifted, viewport: viewport) {
                        appendLine(command.offset(shifted, snappingFillYTo: scale), in: viewport)
                    }
                }
                result.displayList.commands.append(.restore)
            }
            if clipLabel { result.displayList.commands.append(.restore) }
            return
        }
        if textVisible, !clipLabel, !target.skipHits {
            for source in box.textSources where source.isVisible {
                guard let owner = source.owner else { continue }
                if let port { result.scrollPorts[ObjectIdentifier(owner)] = port }
                if let node = source.styleSource?.node, let layer = inlineLayer(of: node, in: box) {
                    var source = source
                    let shift = engine.sticky?.lineOffset(of: source.owner) ?? .zero
                    source.offset(CGPoint(x: origin.x + shift.x, y: origin.y + shift.y))
                    inlineLayers[layer, default: InlineLayer()].text.append(source)
                } else {
                    recordHit(of: source, at: origin, in: target)
                }
            }
        }
        if let commands = selection?.lines(
            in: box,
            origin: origin,
            scale: scale,
            shouldPaint: { isNear($0, at: origin, viewport: viewport) }
        ) {
            for command in commands { appendLine(command, in: viewport) }
        } else {
            for command in ellipsized?.lines ?? box.lines
            where isNear(command, at: origin, viewport: viewport) && !command.isClearText {
                // Align decoration fills with the final glyph baseline, retaining fractional advances.
                appendLine(command.offset(origin, snappingFillYTo: scale), in: viewport)
            }
        }
        for command in box.emphasisMarks where isNear(command, at: origin, viewport: viewport) {
            appendLine(command.offset(origin, snappingFillYTo: scale), in: viewport)
        }
        if clipLabel { result.displayList.commands.append(.restore) }
    }
}
