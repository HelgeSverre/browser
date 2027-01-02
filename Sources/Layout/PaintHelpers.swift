import CSS
import CoreGraphics
import Foundation
import Graphics

extension DecodedImage {
    /// Map only the object's content clip to source pixels. Ancestor and viewport
    /// clips must not change which source samples contribute to the visible pixels.
    func cropped(in destination: CGRect, visible: CGRect, scale: Double) -> DrawCommand? {
        guard !visible.isEmpty, destination.intersects(visible),
            destination.width * scale * 2 <= CGFloat(bitmap.width),
            destination.height * scale * 2 <= CGFloat(bitmap.height)
        else { return nil }
        func region(in image: CGImage) -> CGRect {
            CGRect(
                x: (visible.minX - destination.minX) * CGFloat(image.width) / destination.width,
                y: (visible.minY - destination.minY) * CGFloat(image.height) / destination.height,
                width: visible.width * CGFloat(image.width) / destination.width,
                height: visible.height * CGFloat(image.height) / destination.height
            )
        }
        let source = region(in: bitmap)
        // An aligned crop already contains complete mip blocks. Otherwise
        // start the filter at the finer level's own enclosing pixel edges.
        if let cropSource {
            let detail = region(in: cropSource)
            let blocks = source.integral.applying(CGAffineTransform(scaleX: 2, y: 2))
            if detail.integral != blocks {
                return .image(cropSource, visible, sampling: .cropped(detail))
            }
        }
        return .image(bitmap, visible, sampling: .cropped(source))
    }
}

extension Box {
    /// CSS Images §4. Position the concrete object in the content box before
    /// snapping either edge. A cover crop can leave negative space on one axis.
    func objectRect(_ natural: CGSize, in content: CGRect) -> CGRect {
        let size = natural.fittedImageSize(in: content.size, fit: self["object-fit"])
        let value = self["object-position"]
        if value.isEmpty, size == content.size { return content }
        let remaining = CGSize(width: content.width - size.width, height: content.height - size.height)
        let offset = position(splitWhitespace(value), in: remaining)
        return CGRect(origin: content.origin, size: size).offsetBy(dx: offset.x, dy: offset.y)
    }

    /// CSS Images 4 §4.6. Resolves `object-view-box` into the natural image's coordinate space.
    /// Returns `nil` for `none` or invalid values; returns `.zero` when the resolved box is empty.
    func objectViewBox(for natural: CGSize) -> CGRect? {
        guard natural.width > 0, natural.height > 0,
            let raw = style["object-view-box"],
            let inset = CSSClipPath.objectViewBox(raw)
        else { return nil }
        guard let top = length(inset.edges[0], natural.height),
            let right = length(inset.edges[1], natural.width),
            let bottom = length(inset.edges[2], natural.height),
            let left = length(inset.edges[3], natural.width),
            top.isFinite, right.isFinite, bottom.isFinite, left.isFinite
        else { return nil }
        let width = natural.width - left - right
        let height = natural.height - top - bottom
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return .zero }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    func contentBox(in rect: CGRect) -> CGRect {
        rect.inset(by: border).inset(by: padding)
    }
}

extension Box {
    var hasBoxShadow: Bool {
        let value = self["box-shadow"]
        return !value.isEmpty && value != "none"
    }

    func shadows(in rect: CGRect, radii: CornerRadii, border: Edges? = nil) -> [BoxShadow] {
        let value = self["box-shadow"]
        guard !value.isEmpty, value != "none" else { return [] }
        let activeBorder = border ?? self.border
        let lengthContext = lengths
        if let cachedBoxShadows,
            cachedBoxShadows.generation == styleGeneration,
            cachedBoxShadows.value == value,
            cachedBoxShadows.color == color,
            cachedBoxShadows.rect == rect,
            cachedBoxShadows.radii == radii,
            cachedBoxShadows.border == activeBorder,
            cachedBoxShadows.lengths == lengthContext
        {
            return cachedBoxShadows.shadows
        }
        let shadows: [BoxShadow] = splitTopLevel(value, separator: ",").reversed().compactMap { entry in
            let tokens = splitWhitespace(entry)
            let inset = tokens.contains("inset")
            var sizes: [Double] = []
            for token in tokens {
                guard let size = length(token, rect.width) else { continue }
                sizes.append(sizes.count == 2 ? nonNegative(size, from: token) : size)
            }
            guard (2...4).contains(sizes.count), sizes.count == 2 || sizes[2] >= 0 else { return nil }
            let ink = tokens.compactMap { parseColor($0, currentColor: color) }.first ?? color
            let box = inset ? rect.inset(by: activeBorder) : rect
            return BoxShadow(
                box,
                color: ink,
                radii: radii.inset(from: rect, to: box),
                blur: sizes.count > 2 ? sizes[2] : 0,
                offset: CGSize(width: sizes[0], height: sizes[1]),
                spread: sizes.count > 3 ? sizes[3] : 0,
                inset: inset
            )
        }
        cachedBoxShadows = BoxShadowCache(
            generation: styleGeneration,
            value: value,
            color: color,
            rect: rect,
            radii: radii,
            border: activeBorder,
            lengths: lengthContext,
            shadows: shadows
        )
        return shadows
    }
}

extension Engine {
    func groupEffects(
        for box: Box,
        rect: CGRect,
        space: PaintSpace,
        parentPerspective: Transform3D?,
        clipPath: BoxClip?,
        isolates: Bool,
        backdrop: BackdropFilter?,
        recording: ScrollSnapshot.Recording?
    ) -> GroupEffects? {
        let base = box.groupEffects(engine: self)
        let preserves3D = box.preserves3D
        let hidesBackface = box.hidesBackface
        let pageBounds = space.map(rect)
        let liveTransform = box.resolvedTransformEffect(
            in: pageBounds,
            parentPerspective: parentPerspective
        )
        let transform =
            liveTransform == nil
            ? box.resolvedTransform(in: pageBounds, parentPerspective: parentPerspective) : .identity
        guard
            base != nil || box.hasImageMask || !transform.isIdentity || liveTransform != nil || preserves3D
                || hidesBackface || isolates || clipPath?.path != nil || backdrop != nil
        else {
            return nil
        }
        var effects = base ?? GroupEffects(opacity: 1)
        if let backdrop {
            let enrichedFilters = backdrop.filters.map { operation -> FilterOperation in
                guard case .svgFilter(var graph) = operation else { return operation }
                box.populateHTMLFilterPayloads(&graph, engine: self, size: backdrop.area.size)
                return .svgFilter(graph)
            }
            effects.backdrop = BackdropFilter(
                area: backdrop.area,
                radii: backdrop.radii,
                filters: enrichedFilters
            )
        } else {
            effects.backdrop = nil
        }
        // The shape also clips the backdrop.
        if backdrop != nil || clipPath?.path != nil { effects.clipShape = clipPath?.shape }
        effects.transform = transform
        effects.transformEffect = liveTransform?.sample
        effects.transformRelease = liveTransform?.release
        effects.preserves3D = preserves3D
        effects.hidesBackface = hidesBackface
        // A transparent mask hides the group.
        return masked(effects, for: box, rect: rect, space: space, recording: recording)
            ?? GroupEffects(opacity: 0)
    }
}

extension Box {
    var groupEffects: GroupEffects? {
        groupEffects(engine: nil)
    }

    func groupEffects(engine: Engine?) -> GroupEffects? {
        let opacity = style.opacityValue
        let operations = operations(ofFilter: "filter", engine: engine) ?? []
        let blendMode = blendMode
        guard opacity < 1 || !operations.isEmpty || opacityEffect != nil || blendMode != .normal else {
            return nil
        }
        var effects = GroupEffects(
            opacity: opacity,
            filters: operations,
            opacityEffect: opacityEffect?.sample
        )
        effects.opacityRelease = opacityEffect?.release
        effects.blendMode = blendMode
        return effects
    }
}

extension Box {
    /// CSS Masking 1 and Filter Effects 1 §5. The canvas background belongs to the root element, whose
    /// effects apply to it too. A transform leaves it in place.
    var isCanvasGroup: Bool {
        !hasTransformEffect && !isHidden && (groupEffects != nil || hasImageMask || hasClipPath)
    }
}

extension GroupEffects {
    var isAlwaysTransparent: Bool { opacity == 0 && opacityEffect == nil }
}

extension Array where Element == DrawCommand {
    /// Text on a transparent scrolling layer blends with its siblings before
    /// the page. Keep the clip outside the layer and bound it to the port,
    /// regardless of the size of its contents.
    mutating func isolateScrollingText(from start: Int, in bounds: CGRect) {
        guard
            self[start...].contains(where: {
                if case .text = $0 { return true }
                return false
            }),
            // An overflow clip does not limit the backdrop of a blended element.
            !self[start...].contains(where: \.isBlended)
        else { return }
        let contents = Array(self[start...])
        removeSubrange(start...)
        var effects = GroupEffects(opacity: 1)
        effects.hasDescendantTransformEffect = DrawCommand.hasTransformEffect(in: contents)
        append(.group(bounds: bounds, effects: effects, commands: contents))
    }

    mutating func isolate(
        _ effects: GroupEffects,
        from start: Int,
        clippedTo clip: CGRect = .infinite,
        in3DContext: Bool = false,
        recording: ScrollSnapshot.Recording? = nil,
        referenceBounds: CGRect? = nil
    ) {
        let generatesPixels = effects.generatesPixelsWithoutInput
        guard start < count || effects.backdrop != nil || generatesPixels else { return }
        guard !effects.isAlwaysTransparent else {
            removeSubrange(start...)
            return
        }
        let contents = Array(self[start...])
        removeSubrange(start...)
        var effects = effects
        let hasDescendantTransform = DrawCommand.hasTransformEffect(in: contents)
        effects.hasDescendantTransformEffect = hasDescendantTransform
        effects.readsBackdrop = effects.readsBackdrop(under: contents)
        let hasLiveTransform = effects.transformEffect != nil || hasDescendantTransform
        guard
            var bounds = effects.paintBounds(of: contents)
                ?? (generatesPixels ? referenceBounds : nil)
        else {
            if hasLiveTransform {
                append(.group(bounds: .null, effects: effects, commands: contents))
            }
            return
        }
        bounds = effects.filterOutputBounds(for: bounds)
        bounds = effects.covered(bounds)
        guard !bounds.isNull, !bounds.isEmpty else {
            if hasDescendantTransform, effects.mask != nil || effects.clipShape != nil,
                !effects.covered(.infinite).isEmpty
            {
                append(.group(bounds: .null, effects: effects, commands: contents))
            }
            return
        }
        if effects.transformEffect != nil {
            effects.localBounds = bounds
        }
        if !in3DContext {
            let transformed: CGRect
            if effects.preserves3D {
                let planes = Plane3D.collect(from: contents, effects: effects)
                transformed = Plane3D.projectedBounds(of: planes) ?? clip
            } else {
                transformed = effects.transform.projectedBounds(of: bounds) ?? clip
            }
            if !effects.transform.isIdentity { recording?.recordRotation(from: bounds, to: transformed) }
            bounds = transformed.intersection(clip)
            if bounds.isNull || bounds.isEmpty {
                guard hasLiveTransform else { return }
                bounds = .null
            }
        }
        append(.group(bounds: bounds, effects: effects, commands: contents))
    }

    /// A second clip along the same fractional boundary would square its coverage.
    mutating func append(
        _ command: DrawCommand,
        bounds: CGRect,
        clippedTo clip: CGRect,
        radii: CornerRadii = .zero
    ) {
        guard clip.intersects(bounds) else { return }
        if radii == .zero, clip.contains(bounds) {
            append(command)
        } else {
            append(.clip(clip, radii: radii))
            append(command)
            append(.restore)
        }
    }
}

extension CGRect {
    func inset(by edges: Edges) -> CGRect {
        CGRect(
            x: minX + edges.left,
            y: minY + edges.top,
            width: max(0, width - edges.horizontal),
            height: max(0, height - edges.vertical)
        )
    }

    func snapped(to scale: Double) -> CGRect {
        let x = minX.snapped(to: scale)
        let y = minY.snapped(to: scale)
        return CGRect(x: x, y: y, width: maxX.snapped(to: scale) - x, height: maxY.snapped(to: scale) - y)
    }
}

extension GroupEffects {
    var currentTransform: Transform3D { transformEffect?(.now).transform ?? transform }
}

extension Visibility {
    var rawKeyword: String {
        switch self {
        case .visible: "visible"
        case .hidden: "hidden"
        case .collapse: "collapse"
        }
    }
}

extension Box {
    var imageSampling: BitmapSampling {
        switch imageRenderingKind {
        case .pixelated: .pixelated
        case .crispEdges: .crispEdges
        case .auto, .smooth, .highQuality: .auto
        }
    }
}
