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
        let layers = splitTopLevel(self["mask-image"], separator: ",").map { layer in
            // URLs (including fragment IDs) are case-sensitive.
            !cssImageResourceURLs(in: layer).isEmpty || maskFragmentReference(in: layer) != nil
                ? layer : layer.lowercased()
        }
        let isPainted = layers.allSatisfy { layer in
            layer == "none" || layer.contains("linear-gradient(") || layer.contains("radial-gradient(")
                || CSSImageSet.isImageSetFunction(layer)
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
        let areas = box.maskAreas(in: rect)
        guard !areas.isEmpty else { return effects }

        var painted: [(command: DrawCommand, bounds: CGRect, clip: CGRect)] = []
        for (index, area) in layers.indices.reversed().flatMap({ index in areas.map { (index, $0) } }) {
            let layer = layers[index]
            let clip = space.snapped(box.backgroundBox(clips[index], in: area.whole))
                .intersection(space.snapped(area.fragment))
            let origin = space.snapped(box.backgroundBox(origins[index], in: area.whole))
            if let ref = maskFragmentReference(in: layer) {
                guard let maskElement = svgFragmentElement(ref, tag: "mask", from: box.node) else {
                    continue
                }
                let maskModes = BackgroundValues(box["mask-mode"], initial: "match-source")
                let mode = maskModes[index].lowercased()
                let usesAlphaMode: Bool? = mode == "alpha" ? true : (mode == "luminance" ? false : nil)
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
                painted.append((.image(raster.bitmap, raster.rect), raster.rect, clip))
                continue
            }
            let resolved = resolveImageLayer(layer, box: box, images: images, scale: scale)
            if case .empty? = resolved { continue }
            let source: DecodedImage? =
                if case .image(let image)? = resolved { image } else { nil }
            let gradientLayer: String =
                if case .gradient(let gradient)? = resolved { gradient } else { layer }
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
                    ? .image(image, geometry.bounds)
                    : .tile(image, geometry.bounds, pattern: geometry.pattern)
            } else if let gradient = Gradient(gradientLayer, box: box, geometry: geometry) {
                command = .gradient(gradient, geometry.bounds)
            } else if layer == "none" || !cssImageResourceURLs(in: layer).isEmpty {
                continue
            } else {
                // A gradient with unsupported syntax must not hide the box.
                return effects
            }
            painted.append((command, geometry.bounds, clip))
        }
        guard let first = painted.first else { return nil }
        var effects = effects
        if painted.count == 1 {
            effects.mask = GroupMask(commands: [first.command], bounds: first.bounds, clip: first.clip)
            return effects
        }
        // CSS Masking 1 §7.9. The layers add up, each within its own clipping area.
        var commands: [DrawCommand] = []
        var bounds = CGRect.null
        for layer in painted {
            commands.append(layer.command, bounds: layer.bounds, clippedTo: layer.clip)
            bounds = bounds.union(layer.bounds.intersection(layer.clip))
        }
        guard !bounds.isEmpty else { return nil }
        effects.mask = GroupMask(commands: commands, bounds: bounds, clip: bounds)
        return effects
    }
}
