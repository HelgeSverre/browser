import CSS
import CoreGraphics
import Graphics

extension Box {
    /// CSS Masking 1 §7. A list whose layers are all `none` masks nothing.
    var hasImageMask: Bool {
        let value = self["mask-image"]
        guard !value.isEmpty, value != "none" else { return false }
        return splitTopLevel(value, separator: ",").contains { $0.lowercased() != "none" }
    }

    /// The mask layers, topmost first. An image function that cannot be painted leaves the box unmasked.
    fileprivate var maskLayers: [String]? {
        guard hasImageMask else { return nil }
        let layers = splitTopLevel(self["mask-image"], separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let isPainted = layers.allSatisfy { layer in
            layer.caseInsensitiveCompare("none") == .orderedSame
                || GradientFunctionKind(layer: layer) != nil
                || CSSImageSet.isImageSetFunction(layer)
                || CSSImageFunction.parse(layer) != nil
                || CSSCrossFade.parse(layer) != nil
                || !cssImageResourceURLs(in: layer).isEmpty
                || maskFragmentReference(in: layer) != nil
        }
        return isPainted ? layers : nil
    }
}

private func maskFragmentReference(in layer: String) -> String? {
    let trimmed = layer.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 5, trimmed.prefix(4).lowercased() == "url(", trimmed.last == ")" else {
        return nil
    }
    var body = trimmed.dropFirst(4).dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
    if let first = body.first, first == "\"" || first == "'", body.last == first, body.count >= 2 {
        body = String(body.dropFirst().dropLast())
    }
    return body.hasPrefix("#") && body.count > 1 ? body : nil
}

private func maskComposite(in value: String) -> MaskComposite {
    switch value.lowercased() {
    case "subtract": return .subtract
    case "intersect": return .intersect
    case "exclude": return .exclude
    default: return .add
    }
}

extension Engine {
    /// Adds the mask layers of the box to the effects of its group. Returns nil if the mask hides the
    /// entire group.
    func masked(
        _ effects: GroupEffects,
        for box: Box,
        rect: CGRect,
        space: PaintSpace,
        recording: ScrollSnapshot.Recording?
    ) -> GroupEffects? {
        guard let layers = box.maskLayers else { return effects }
        let clips = BackgroundValues(box["mask-clip"], initial: "border-box")
        let origins = BackgroundValues(box["mask-origin"], initial: "border-box")
        let sizes = BackgroundValues(box["mask-size"], initial: "auto")
        let positionsX = BackgroundValues(box["-webkit-mask-position-x"], initial: "0%")
        let positionsY = BackgroundValues(box["-webkit-mask-position-y"], initial: "0%")
        let repeats = BackgroundValues(box["mask-repeat"], initial: "repeat")
        let composites = BackgroundValues(box["mask-composite"], initial: "add")
        let modes = BackgroundValues(box["mask-mode"], initial: "match-source")
        let areas = box.maskAreas(in: rect)
        guard !areas.isEmpty else { return effects }

        let usesNonAdditiveComposite =
            layers.count > 1
            && layers.indices.dropFirst().contains { maskComposite(in: composites[$0 - 1]) != .add }

        var layerEntries: [GroupMask.Layer] = []
        for index in layers.indices.reversed() {
            let layer = layers[index]
            let composite = maskComposite(in: composites[index])
            let mode = MaskMode(modes[index])
            let isSVGMask = maskFragmentReference(in: layer) != nil
            // SVGRenderer.rasterizeMask already converts SVG <mask> bitmaps to luminance
            // alpha when needed, so do not apply luminance conversion a second time.
            let isLuminance = !isSVGMask && mode == .luminance

            var fragments: [(command: DrawCommand, bounds: CGRect, clip: CGRect)] = []
            for area in areas {
                let clip = space.snapped(box.backgroundBox(clips[index], in: area.whole))
                    .intersection(space.snapped(area.fragment))
                let origin = space.snapped(box.backgroundBox(origins[index], in: area.whole))
                if let ref = maskFragmentReference(in: layer) {
                    guard let maskElement = svgFragmentElement(ref, tag: "mask", from: box.node) else {
                        continue
                    }
                    let usesAlphaMode: Bool? =
                        mode == .alpha ? true : (mode == .luminance ? false : nil)
                    guard
                        let raster = SVGRenderer.rasterizeMask(
                            maskElement,
                            box: box,
                            area: origin,
                            clip: clip,
                            engine: self,
                            scale: scale,
                            usesAlphaMode: usesAlphaMode
                        )
                    else { continue }
                    fragments.append((.image(raster.bitmap, raster.rect), raster.rect, clip))
                    continue
                }
                let crossFade = CSSCrossFade.parse(layer)
                let imageFunction = crossFade == nil ? CSSImageFunction.parse(layer) : nil
                let imageFunctionResult: (image: DecodedImage?, color: Color?) =
                    imageFunction.map { resolveCSSImageFunction($0, box: box, images: images) }
                    ?? (image: nil, color: nil)
                if imageFunction != nil && imageFunctionResult.image == nil
                    && imageFunctionResult.color == nil
                {
                    continue
                }
                let resolved =
                    crossFade == nil && imageFunction == nil
                    ? resolveImageLayer(layer, box: box, images: images, scale: scale)
                    : nil
                if case .empty? = resolved { continue }
                let source: DecodedImage? =
                    imageFunctionResult.image
                    ?? (resolved.flatMap { if case .image(let image) = $0 { image } else { nil } })
                let solidColor: Color? = imageFunctionResult.color
                let gradientLayer: String =
                    if case .gradient(let gradient)? = resolved { gradient } else { layer.lowercased() }
                // A layer without an image, such as one that failed to load, is transparent black.
                guard
                    let geometry = BackgroundGeometry(
                        box: box,
                        area: origin,
                        visible: clip,
                        intrinsic: source?.tileSize(in: origin.size),
                        scale: scale,
                        size: sizes[index],
                        positionX: positionsX[index],
                        positionY: positionsY[index],
                        repeatValue: repeats[index]
                    )
                else { continue }
                let command: DrawCommand
                if let source {
                    if let recording, source.rasterize != nil {
                        if effects.transformEffect != nil {
                            recording.supported = false
                        } else if recording.shouldDeferImage(
                            in: effects.transform.projectedBounds(of: clip) ?? clip
                        ) {
                            // The mask clips the entire group, including overflowing children.
                            return nil
                        }
                    }
                    let image = source.bitmap(for: geometry.pattern.size, scale: scale)
                    command =
                        repeats[index] == "no-repeat"
                        ? .image(image, geometry.bounds, sampling: box.imageSampling)
                        : .tile(
                            image,
                            geometry.bounds,
                            pattern: geometry.pattern,
                            sampling: box.imageSampling
                        )
                } else if let fillColor = solidColor {
                    guard fillColor.w > 0 else { continue }
                    command = .fill(geometry.bounds, fillColor, radii: .zero)
                } else if let fade = crossFade {
                    let built = crossFadeCommands(
                        fade,
                        box: box,
                        geometry: geometry,
                        repeatValue: repeats[index],
                        images: images,
                        scale: scale
                    )
                    guard !built.isEmpty else { continue }
                    command = .group(
                        bounds: geometry.bounds,
                        effects: GroupEffects(opacity: 1),
                        commands: built
                    )
                } else if let gradient = Gradient(gradientLayer, box: box, geometry: geometry) {
                    command = .gradient(gradient, geometry.bounds)
                } else if layer.caseInsensitiveCompare("none") == .orderedSame
                    || !cssImageResourceURLs(in: layer).isEmpty
                {
                    continue
                } else {
                    // A gradient with unsupported syntax must not hide the box.
                    return effects
                }
                fragments.append((command, geometry.bounds, clip))
            }

            if fragments.isEmpty {
                if usesNonAdditiveComposite {
                    layerEntries.append(
                        GroupMask.Layer(
                            commands: [],
                            bounds: .null,
                            clip: .null,
                            isLuminance: false,
                            composite: composite
                        )
                    )
                }
                continue
            }

            if fragments.count == 1 {
                let single = fragments[0]
                layerEntries.append(
                    GroupMask.Layer(
                        commands: [single.command],
                        bounds: single.bounds,
                        clip: single.clip,
                        isLuminance: isLuminance,
                        composite: composite
                    )
                )
            } else {
                var commands: [DrawCommand] = []
                var bounds = CGRect.null
                for fragment in fragments {
                    commands.append(fragment.command, bounds: fragment.bounds, clippedTo: fragment.clip)
                    bounds = bounds.union(fragment.bounds.intersection(fragment.clip))
                }
                layerEntries.append(
                    GroupMask.Layer(
                        commands: commands,
                        bounds: bounds,
                        clip: bounds,
                        isLuminance: isLuminance,
                        composite: composite
                    )
                )
            }
        }

        let hasAnyNonEmpty = layerEntries.contains { !$0.commands.isEmpty }
        guard hasAnyNonEmpty else { return nil }
        var effects = effects
        let needsPerLayerCompositing =
            layerEntries.contains(where: \.isLuminance)
            || layerEntries.dropFirst().contains { $0.composite != .add }
        if !needsPerLayerCompositing {
            if layerEntries.count == 1, let single = layerEntries.first {
                effects.mask = GroupMask(commands: single.commands, bounds: single.bounds, clip: single.clip)
                return effects
            }
            // CSS Masking 1 §7.9. Additive alpha layers share one command list.
            var commands: [DrawCommand] = []
            var bounds = CGRect.null
            for entry in layerEntries {
                for command in entry.commands {
                    commands.append(command, bounds: entry.bounds, clippedTo: entry.clip)
                }
                bounds = bounds.union(entry.bounds.intersection(entry.clip))
            }
            guard !bounds.isEmpty else { return nil }
            effects.mask = GroupMask(commands: commands, bounds: bounds, clip: bounds)
            return effects
        }

        var bounds = CGRect.null
        for entry in layerEntries where !entry.commands.isEmpty {
            bounds = bounds.union(entry.bounds.intersection(entry.clip))
        }
        guard !bounds.isEmpty else { return nil }
        effects.mask = GroupMask(commands: [], bounds: bounds, clip: bounds, layers: layerEntries)
        return effects
    }
}
