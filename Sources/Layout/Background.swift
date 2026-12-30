import CSS
import Foundation
import Graphics
import simd

extension Color {
    /// Gradient stops carry premultiplied sRGB, unlike solid CSS fills.
    var premultiplied: Color { self * SIMD4(w, w, w, 1) }
}

extension DecodedImage {
    /// CSS Images §4.3. Auto sizing uses contain when a vector supplies only an aspect ratio,
    /// and the whole area without one.
    func tileSize(in area: CGSize) -> CGSize {
        if hasIntrinsicDimensions { return naturalSize }
        return hasNaturalRatio ? naturalSize.fittedImageSize(in: area, fit: "contain") : area
    }

    /// Scales intrinsic natural dimensions for `image-set()` candidates with resolution != `1dppx`.
    func scaledByResolution(_ dppx: Double) -> Self {
        guard dppx != 1, dppx > 0, hasIntrinsicDimensions else { return self }
        var copy = self
        copy.naturalSize = CGSize(width: naturalSize.width / dppx, height: naturalSize.height / dppx)
        return copy
    }
}

enum GradientFunctionKind: String, CaseIterable {
    case linearGradient = "linear-gradient"
    case repeatingLinearGradient = "repeating-linear-gradient"
    case radialGradient = "radial-gradient"
    case repeatingRadialGradient = "repeating-radial-gradient"
    case conicGradient = "conic-gradient"
    case repeatingConicGradient = "repeating-conic-gradient"
    case webkitLinearGradient = "-webkit-linear-gradient"
    case webkitRepeatingLinearGradient = "-webkit-repeating-linear-gradient"
    case webkitRadialGradient = "-webkit-radial-gradient"
    case webkitRepeatingRadialGradient = "-webkit-repeating-radial-gradient"
    case webkitGradient = "-webkit-gradient"

    init?(layer: String) {
        let trimmed = layer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "("), trimmed.last == ")" else { return nil }
        let name = trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let match = Self.allCases.first(where: {
                name.caseInsensitiveCompare($0.rawValue) == .orderedSame
            })
        else { return nil }
        self = match
    }
}

/// Resolves a CSS Images 4 `image(...)` function against loaded images and fallback colors.
func resolveCSSImageFunction(
    _ imageFunction: CSSImageFunction,
    box: Box,
    images: [String: DecodedImage]
) -> (image: DecodedImage?, color: Color?) {
    for source in imageFunction.sources {
        switch source {
        case .url(let url):
            if let raw = images[url]?.oriented(ignoringEXIF: box.imageOrientationKind == .none) {
                return (raw, nil)
            }
        case .color(let token):
            if let color = parseColor(token, currentColor: box.color) {
                return (nil, color)
            }
        }
    }
    return (nil, nil)
}

enum ResolvedImageLayer {
    case image(DecodedImage)
    case gradient(String)
    case empty
}

func resolveImageLayer(
    _ layer: String,
    box: Box,
    images: [String: DecodedImage],
    scale: Double
) -> ResolvedImageLayer? {
    let trimmed = layer.trimmingCharacters(in: .whitespacesAndNewlines)
    if let candidates = CSSImageSet.parse(trimmed) {
        guard let selected = CSSImageSet.select(from: candidates, scale: scale) else { return .empty }
        switch selected.source {
        case .gradient(let gradient):
            return .gradient(gradient.lowercased())
        case .url(let url):
            guard
                let raw = images[url]?
                    .oriented(ignoringEXIF: box.imageOrientationKind == .none)
            else { return .empty }
            return .image(raw.scaledByResolution(selected.resolution))
        }
    }
    if let url = cssResourceURLs(in: trimmed).first?.value {
        guard
            let raw = images[url]?
                .oriented(ignoringEXIF: box.imageOrientationKind == .none)
        else { return .empty }
        return .image(raw)
    }
    return nil
}

extension Box {
    var backgroundColor: Color? {
        style.resolvedBackgroundColor(currentColor: color)
    }

    var hasBackground: Bool {
        (backgroundColor?.w ?? 0) > 0 || hasBackgroundImage
    }

    var hasBackgroundImage: Bool {
        let value = self["background-image"]
        return !value.isEmpty && value.lowercased() != "none"
    }

    func backgroundBox(_ value: String, in rect: CGRect, slice: InlineSlice = .whole) -> CGRect {
        switch BackgroundBox(value, default: .paddingBox) {
        case .borderBox, .borderArea: rect
        case .contentBox: rect.inset(by: slice.edges(border)).inset(by: slice.edges(padding))
        case .paddingBox, .text: rect.inset(by: slice.edges(border))
        }
    }
}

extension Box {
    /// The glyphs and decorations of this box and its in-flow and floated
    /// descendants with opaque ink. `origin` places the box's scrolled
    /// content, and `scale` snaps decorations as they paint.
    func textSilhouettes(at origin: CGPoint, scale: Double? = nil) -> [DrawCommand] {
        var result: [DrawCommand] = []
        // Each run has a source, except in boxes that lay out their own rows.
        var run = 0
        func collect(_ commands: [DrawCommand]) {
            for command in commands {
                switch command {
                case .text, .strokedText:
                    let isVisible = textSources.indices.contains(run) ? textSources[run].isVisible : !isHidden
                    run += 1
                    if isVisible { result.append(command.opaqueSilhouette.offset(origin)) }
                case .group(_, let effects, let children) where !effects.paintsOnlyShadows: collect(children)
                default: break
                }
            }
        }
        collect(lines)
        result += textStrokes.map { $0.offset(origin, snappingFillYTo: scale) }
        for child in children where !child.outOfFlow && !child.isTopLayer {
            let local = child.positionedFrame(at: origin, containingBlockSize: contentBox(in: frame).size)
            result += child.textSilhouettes(at: child.scrolledContent(in: local).origin, scale: scale)
        }
        return result
    }
}

extension Engine {
    func paintBackground(
        _ box: Box,
        rect: CGRect,
        in space: PaintSpace,
        radii: CornerRadii,
        root: Box? = nil,
        tableCell: CGRect? = nil,
        insideBorders: Bool = false,
        slice: InlineSlice = .whole,
        positioningRect: CGRect? = nil,
        recording: ScrollSnapshot.Recording? = nil,
        unclipped: Bool = false,
        fixedArea: CGRect? = nil,
        textMask: ((CGRect) -> GroupMask)? = nil,
        commands: inout [DrawCommand]
    ) {
        let color = box.backgroundColor
        let image = box["background-image"]
        let hasImages = !image.isEmpty && image != "none"
        guard hasImages || (color?.w ?? 0) > 0 else { return }
        let canvas = recording?.canvas ?? CGRect(origin: .zero, size: viewport)
        let layers = hasImages ? splitTopLevel(image, separator: ",") : ["none"]
        let clips = BackgroundValues(box["background-clip"], initial: "border-box")
        let blendModes = BackgroundValues(box["background-blend-mode"], initial: "normal")
        let mayBlend =
            hasImages
            && layers.indices.contains {
                layers[$0] != "none" && (BlendMode(name: blendModes[$0]) ?? .normal) != .normal
            }

        func clip(_ index: Int) -> (CGRect, CornerRadii) {
            if root != nil { return (canvas, .zero) }
            if let tableCell { return (space.snapped(tableCell), .zero) }
            let rawClip = BackgroundBox(clips[index], default: .borderBox)
            let clipKind = rawClip == .text ? .borderBox : rawClip
            let clip =
                insideBorders && clipKind == .borderBox
                ? "padding-box" : clipKind == .borderBox ? "border-box" : clips[index]
            let bounds = box.backgroundBox(clip, in: rect, slice: slice)
            return (space.snapped(bounds), radii.inset(from: rect, to: bounds))
        }
        func clipsToBorder(_ index: Int) -> Bool {
            root == nil && BackgroundBox(clips[index]) == .borderArea
        }

        // The border occupies the area between the two rounded boxes. Keep the
        // hole local to one layer so lower layers can show through it.
        func paintLayer(
            _ index: Int,
            bounds: CGRect,
            corner: CornerRadii,
            commands: inout [DrawCommand],
            draw: (inout [DrawCommand], CornerRadii) -> Void
        ) {
            guard clipsToBorder(index) else {
                draw(&commands, corner)
                return
            }
            let padding = rect.inset(by: slice.edges(box.border))
            let inner = space.snapped(padding)
            guard inner != space.snapped(rect) else { return }
            commands.append(.clip(bounds, radii: corner))
            if !inner.isEmpty {
                commands.append(.clipOut(inner, radii: radii.inset(from: rect, to: padding)))
            }
            draw(&commands, .zero)
            if !inner.isEmpty { commands.append(.restore) }
            commands.append(.restore)
        }

        func clipsToText(_ index: Int) -> Bool {
            textMask != nil && BackgroundBox(clips[index], default: .borderBox) == .text
        }
        // CSS Backgrounds 4 §2.4. Consecutive layers clipped to the text share one mask.
        var textLayersStart: Int?
        func maskTextLayers(in commands: inout [DrawCommand]) {
            guard let start = textLayersStart else { return }
            textLayersStart = nil
            guard let textMask, start < commands.count else { return }
            var effects = GroupEffects(opacity: 1)
            effects.mask = textMask(space.snapped(rect))
            commands.isolate(effects, from: start)
        }
        func begin(_ index: Int, in commands: inout [DrawCommand]) {
            if clipsToText(index) {
                textLayersStart = textLayersStart ?? commands.count
            } else {
                maskTextLayers(in: &commands)
            }
        }
        // Color uses the bottom layer's clip even when its image is none.
        let backgroundStart = commands.count
        var hasBlendedLayer = false
        defer {
            maskTextLayers(in: &commands)
            // CSS Compositing 1 §3.1: background layers blend with each other and
            // background-color inside an isolated group, never with content behind.
            if hasBlendedLayer {
                commands.isolate(GroupEffects(opacity: 1), from: backgroundStart)
            }
        }
        let bottom = max(0, layers.count - 1)
        if let color, color.w > 0 {
            begin(bottom, in: &commands)
            let (area, corner) = clip(bottom)
            if !area.isEmpty {
                paintLayer(bottom, bounds: area, corner: corner, commands: &commands) { commands, radii in
                    commands.append(.fill(area, color, radii: radii))
                }
            }
        }
        guard hasImages else { return }

        let origins = BackgroundValues(box["background-origin"], initial: "padding-box")
        let sizes = BackgroundValues(box["background-size"], initial: "auto")
        let positionsX = BackgroundValues(box["background-position-x"], initial: "0%")
        let positionsY = BackgroundValues(box["background-position-y"], initial: "0%")
        let repeats = BackgroundValues(box["background-repeat"], initial: "repeat")
        let attachments = BackgroundValues(box["background-attachment"], initial: "scroll")
        for index in layers.indices.reversed() {
            let layer = layers[index]
            guard layer != "none" else { continue }
            let (bounds, corner) = clip(index)
            let positioningBox =
                if let positioningRect {
                    (root ?? box).backgroundBox(origins[index], in: positioningRect, slice: .whole)
                } else {
                    (root ?? box).backgroundBox(origins[index], in: rect, slice: slice)
                }
            let area: CGRect
            switch BackgroundAttachment(attachments[index]) {
            case .fixed:
                area = fixedArea ?? canvas
            case .local:
                let scrolled = positioningBox.offsetBy(dx: -box.contentScroll.x, dy: -box.contentScroll.y)
                area = space.snapped(scrolled)
            case .scroll:
                area = space.snapped(positioningBox)
            }
            let trimmedLayer = layer.trimmingCharacters(in: .whitespacesAndNewlines)
            let crossFade = CSSCrossFade.parse(trimmedLayer)
            let imageFunction = crossFade == nil ? CSSImageFunction.parse(trimmedLayer) : nil
            let imageFunctionResult: (image: DecodedImage?, color: Color?) =
                imageFunction.map { resolveCSSImageFunction($0, box: box, images: images) }
                ?? (image: nil, color: nil)
            if imageFunction != nil && imageFunctionResult.image == nil && imageFunctionResult.color == nil {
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
            if let recording, source?.rasterize != nil,
                recording.shouldDeferImage(in: bounds)
            {
                continue
            }
            guard
                let geometry = BackgroundGeometry(
                    box: box,
                    area: area,
                    visible: unclipped ? bounds : bounds.intersection(canvas),
                    intrinsic: source?.tileSize(in: area.size),
                    scale: scale,
                    size: sizes[index],
                    positionX: positionsX[index],
                    positionY: positionsY[index],
                    repeatValue: repeats[index]
                )
            else { continue }

            let command: DrawCommand
            var layerCommands: [DrawCommand]?
            if let source {
                let bitmap = source.bitmap(for: geometry.pattern.size, scale: scale)
                let sampling = box.imageSampling
                command =
                    repeats[index] == "no-repeat"
                    ? .image(bitmap, geometry.bounds, sampling: sampling)
                    : .tile(bitmap, geometry.bounds, pattern: geometry.pattern, sampling: sampling)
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
                command = .fill(.zero, Color(0, 0, 0, 0), radii: .zero)
                layerCommands = built
            } else if let gradient = Gradient(gradientLayer, box: box, geometry: geometry) {
                // Painting a hidden fill applies fractional edge coverage twice.
                // An opaque gradient must cover the same clip without gaps, and
                // blended backgrounds keep background-color to blend against.
                if !mayBlend, !clipsToBorder(index), commands.count > backgroundStart,
                    clipsToText(index) == clipsToText(bottom),
                    case .fill(let fill, _, let radii) = commands[backgroundStart],
                    fill == bounds, radii == corner, geometry.bounds.contains(fill),
                    geometry.pattern.step == geometry.pattern.size,
                    gradient.stops.allSatisfy({ $0.color.w == 1 })
                {
                    commands.remove(at: backgroundStart)
                }
                command = .gradient(gradient, geometry.bounds)
            } else {
                continue
            }
            begin(index, in: &commands)
            let layerStart = commands.count
            paintLayer(index, bounds: bounds, corner: corner, commands: &commands) { commands, corner in
                if let layerCommands {
                    var group = layerCommands
                    group.isolate(GroupEffects(opacity: 1), from: 0)
                    if geometry.bounds != bounds || corner != .zero {
                        var effects = GroupEffects(opacity: 1)
                        effects.clipShape = ClipShape(path: corner.path(in: bounds), evenOdd: false)
                        group.isolate(effects, from: 0)
                    }
                    commands.append(contentsOf: group)
                } else {
                    commands.append(command, bounds: geometry.bounds, clippedTo: bounds, radii: corner)
                }
            }
            guard commands.count > layerStart else { continue }
            let mode = BlendMode(name: blendModes[index]) ?? .normal
            if mode != .normal {
                hasBlendedLayer = true
                var effects = GroupEffects(opacity: 1)
                effects.blendMode = mode
                commands.isolate(effects, from: layerStart)
            }
        }
    }

    /// CSS Images 4 §2.4: composites weighted layers using premultiplied additive
    /// blending (`plus-lighter`) inside an isolated transparent group.
    func crossFadeCommands(
        _ fade: CSSCrossFade,
        box: Box,
        geometry: BackgroundGeometry,
        repeatValue: String,
        images: [String: DecodedImage],
        scale: Double
    ) -> [DrawCommand] {
        let weights = fade.normalizedWeights()
        var output: [DrawCommand] = []
        for (item, weight) in zip(fade.items, weights) where weight > 0 {
            var itemCommands: [DrawCommand] = []
            if item.isColor {
                guard let color = parseColor(item.value, currentColor: box.color), color.w > 0 else {
                    continue
                }
                itemCommands.append(.fill(geometry.bounds, color, radii: .zero))
            } else if let nested = CSSCrossFade.parse(item.value) {
                itemCommands = crossFadeCommands(
                    nested,
                    box: box,
                    geometry: geometry,
                    repeatValue: repeatValue,
                    images: images,
                    scale: scale
                )
            } else if let imageFunction = CSSImageFunction.parse(item.value) {
                for candidate in imageFunction.sources {
                    switch candidate {
                    case .url(let url):
                        if let image = images[url]?.oriented(
                            ignoringEXIF: box.imageOrientationKind == .none
                        ) {
                            let bitmap = image.bitmap(for: geometry.pattern.size, scale: scale)
                            let sampling = box.imageSampling
                            itemCommands.append(
                                repeatValue == "no-repeat"
                                    ? .image(bitmap, geometry.bounds, sampling: sampling)
                                    : .tile(
                                        bitmap,
                                        geometry.bounds,
                                        pattern: geometry.pattern,
                                        sampling: sampling
                                    )
                            )
                        }
                    case .color(let token):
                        if let color = parseColor(token, currentColor: box.color), color.w > 0 {
                            itemCommands.append(.fill(geometry.bounds, color, radii: .zero))
                        }
                    }
                    if !itemCommands.isEmpty { break }
                }
            } else {
                let resolved = resolveImageLayer(item.value, box: box, images: images, scale: scale)
                switch resolved {
                case .image(let image)?:
                    let bitmap = image.bitmap(for: geometry.pattern.size, scale: scale)
                    let sampling = box.imageSampling
                    itemCommands.append(
                        repeatValue == "no-repeat"
                            ? .image(bitmap, geometry.bounds, sampling: sampling)
                            : .tile(bitmap, geometry.bounds, pattern: geometry.pattern, sampling: sampling)
                    )
                case .gradient(let gradientText)?:
                    if let gradient = Gradient(gradientText, box: box, geometry: geometry) {
                        itemCommands.append(.gradient(gradient, geometry.bounds))
                    }
                case .empty?, nil:
                    if let gradient = Gradient(item.value.lowercased(), box: box, geometry: geometry) {
                        itemCommands.append(.gradient(gradient, geometry.bounds))
                    }
                }
            }
            guard !itemCommands.isEmpty else { continue }
            var effects = GroupEffects(opacity: min(1, weight))
            effects.blendMode = .plusLighter
            itemCommands.isolate(effects, from: 0)
            output.append(contentsOf: itemCommands)
        }
        return output
    }
}

/// Shorter background property lists repeat to match the image list.
struct BackgroundValues {
    let values: [String]

    init(_ text: String, initial: String) {
        let values = splitTopLevel(text.lowercased(), separator: ",")
        self.values = values.isEmpty ? [initial] : values
    }

    subscript(index: Int) -> String { values[index % values.count] }
}

extension Gradient {
    init?(_ layer: String, box: Box, geometry: BackgroundGeometry) {
        let size = geometry.pattern.size
        guard let open = layer.firstIndex(of: "("), layer.last == ")", size.width > 0, size.height > 0 else {
            return nil
        }
        let name = layer[..<open].lowercased()
        var parts = splitTopLevel(String(layer[layer.index(after: open)...].dropLast()), separator: ",")
        let pattern = size == geometry.bounds.size ? nil : geometry.pattern
        if name == "-webkit-gradient" {
            guard
                let legacy = Self.initWebKitGradient(parts, box: box, size: size, pattern: pattern)
            else { return nil }
            self = legacy
            return
        }
        var origin = SIMD2<Double>(size.width / 2, size.height / 2)
        var direction: SIMD2<Double>?
        let extent: Double
        var aspectRatio = 1.0
        var isDegenerateRadial = false
        var conicStartAngle: Double?
        var explicitSpace: ColorMixSpace?
        switch name {
        case "conic-gradient", "repeating-conic-gradient":
            var startAngle = 0.0
            if let first = parts.first {
                let parsed = ConicGradientHeader.parse(first)
                guard parsed.valid else { return nil }
                if let header = parsed.header {
                    startAngle = header.startAngle
                    explicitSpace = header.colorSpace
                    if let position = header.position {
                        guard let point = position.resolve(in: size, lengths: box.lengths) else {
                            return nil
                        }
                        origin = SIMD2(point.x, point.y)
                    }
                    parts.removeFirst()
                }
            }
            conicStartAngle = startAngle
            extent = 1.0
        case "radial-gradient", "repeating-radial-gradient",
            "-webkit-radial-gradient", "-webkit-repeating-radial-gradient":
            let isLegacy = name.hasPrefix("-webkit-")
            var header: [String] = []
            if isLegacy {
                if let first = parts.first {
                    let words = splitWhitespace(first)
                    if let start = words.first, parseColorStop(start, currentColor: box.color) == nil,
                        words.allSatisfy({
                            ["left", "right", "top", "bottom", "center"].contains($0)
                                || box.length($0, size.width) != nil
                        })
                    {
                        let point = box.position(words, in: size)
                        origin = SIMD2(point.x, point.y)
                        parts.removeFirst()
                    }
                }
                if let next = parts.first {
                    let words = splitWhitespace(next)
                    if let start = words.first, parseColorStop(start, currentColor: box.color) == nil,
                        words.allSatisfy({
                            [
                                "circle", "ellipse", "contain", "cover",
                                "closest-side", "closest-corner", "farthest-side", "farthest-corner",
                            ].contains($0) || box.length($0, size.width) != nil
                        })
                    {
                        header = words.map {
                            switch $0 {
                            case "contain": "closest-side"
                            case "cover": "farthest-corner"
                            default: $0
                            }
                        }
                        parts.removeFirst()
                    }
                }
            } else if let first = parts.first {
                let words = splitWhitespace(first)
                let extracted = ColorMixSpace.extractFromGradientHeader(words)
                guard extracted.valid else { return nil }
                if let space = extracted.space {
                    explicitSpace = space
                    header = extracted.remaining
                    parts.removeFirst()
                } else if let start = words.first,
                    [
                        "circle", "ellipse", "at", "closest-side", "closest-corner", "farthest-side",
                        "farthest-corner",
                    ].contains(start)
                        || box.length(start, size.width) != nil
                {
                    header = words
                    parts.removeFirst()
                }
            }
            if !isLegacy, let at = header.firstIndex(of: "at") {
                let point = box.position(Array(header[(at + 1)...]), in: size)
                origin = SIMD2(point.x, point.y)
                header.removeSubrange(at...)
            }
            let near = header.contains { $0.hasPrefix("closest-") }
            let side = header.contains { $0.hasSuffix("-side") }
            let x =
                near
                ? min(abs(origin.x), abs(size.width - origin.x))
                : max(abs(origin.x), abs(size.width - origin.x))
            let y =
                near
                ? min(abs(origin.y), abs(size.height - origin.y))
                : max(abs(origin.y), abs(size.height - origin.y))
            let lengths = header.filter {
                $0 != "circle" && $0 != "ellipse" && !$0.hasSuffix("-side") && !$0.hasSuffix("-corner")
            }
            if lengths.count == 2, let rx = box.lengths.resolve(lengths[0], basis: size.width),
                let ry = box.lengths.resolve(lengths[1], basis: size.height)
            {
                guard rx >= 0, ry >= 0 else { return nil }
                if rx == 0 || ry == 0 {
                    isDegenerateRadial = true
                    extent = max(rx, ry)
                } else {
                    extent = rx
                    aspectRatio = rx / ry
                }
            } else if lengths.count == 1, let radius = box.lengths.resolve(lengths[0], basis: size.width) {
                guard radius >= 0 else { return nil }
                isDegenerateRadial = radius == 0
                extent = radius
            } else if header.contains("circle") {
                extent = side ? (near ? min(x, y) : max(x, y)) : hypot(x, y)
                isDegenerateRadial = extent == 0
            } else {
                // At a corner both normalized coordinates are 1 / sqrt(2).
                extent = side ? x : x * sqrt(2)
                aspectRatio = x > 0 && y > 0 ? x / y : 1
                isDegenerateRadial = x == 0 || y == 0
            }
        case "linear-gradient", "repeating-linear-gradient",
            "-webkit-linear-gradient", "-webkit-repeating-linear-gradient":
            let isLegacy = name.hasPrefix("-webkit-")
            var axis = SIMD2<Double>(0, 1)
            if isLegacy {
                if let head = parts.first, let degrees = cssAngle(head) {
                    // Legacy `-webkit-linear-gradient`: 0deg = East/right, counterclockwise.
                    let angle = degrees * .pi / 180
                    axis = SIMD2(cos(angle), -sin(angle))
                    parts.removeFirst()
                } else if let head = parts.first {
                    let words = splitWhitespace(head)
                    if !words.isEmpty,
                        words.allSatisfy({ ["left", "right", "top", "bottom"].contains($0) })
                    {
                        // Legacy side keywords name the starting edge/corner.
                        let x: Double = words.contains("left") ? 1 : words.contains("right") ? -1 : 0
                        let y: Double = words.contains("top") ? 1 : words.contains("bottom") ? -1 : 0
                        guard x != 0 || y != 0 else { return nil }
                        axis = simd_normalize(SIMD2(x * size.height, y * size.width))
                        parts.removeFirst()
                    }
                }
            } else if let first = parts.first {
                let words = splitWhitespace(first)
                let extracted = ColorMixSpace.extractFromGradientHeader(words)
                guard extracted.valid else { return nil }
                if let space = extracted.space {
                    explicitSpace = space
                    let rest = extracted.remaining
                    if rest.isEmpty {
                        parts.removeFirst()
                    } else if rest.count == 1, let degrees = cssAngle(rest[0]) {
                        let angle = degrees * .pi / 180
                        axis = SIMD2(sin(angle), -cos(angle))
                        parts.removeFirst()
                    } else if rest.first == "to" {
                        let dir = rest.joined(separator: " ")
                        let x: Double = dir.contains("right") ? 1 : dir.contains("left") ? -1 : 0
                        let y: Double = dir.contains("bottom") ? 1 : dir.contains("top") ? -1 : 0
                        guard x != 0 || y != 0 else { return nil }
                        axis = simd_normalize(SIMD2(x * size.height, y * size.width))
                        parts.removeFirst()
                    } else {
                        return nil
                    }
                } else if words.count == 1, let degrees = cssAngle(words[0]) {
                    let angle = degrees * .pi / 180
                    axis = SIMD2(sin(angle), -cos(angle))
                    parts.removeFirst()
                } else if words.first == "to" {
                    let dir = words.joined(separator: " ")
                    let x: Double = dir.contains("right") ? 1 : dir.contains("left") ? -1 : 0
                    let y: Double = dir.contains("bottom") ? 1 : dir.contains("top") ? -1 : 0
                    guard x != 0 || y != 0 else { return nil }
                    axis = simd_normalize(SIMD2(x * size.height, y * size.width))
                    parts.removeFirst()
                }
            }
            extent = abs(axis.x * size.width) + abs(axis.y * size.height)
            origin -= axis * (extent / 2)
            direction = axis
        default:
            return nil
        }

        typealias RawStop = (offset: Double?, color: SIMD4<Float>, missing: UInt8, isLegacy: Bool)
        let isConic = conicStartAngle != nil
        func resolveStopOffset(_ token: String) -> Double? {
            isConic ? conicStopOffset(token) : box.lengths.resolve(token, basis: extent)
        }
        var raw: [RawStop] = []
        var hints: [Int: Double] = [:]
        for part in parts {
            let tokens = splitWhitespace(part)
            guard let name = tokens.first else { return nil }
            if let parsed = parseColorStop(name, currentColor: box.color) {
                let isLegacy = usesLegacyColorSyntax(name)
                let positions = tokens.dropFirst().compactMap(resolveStopOffset)
                if positions.isEmpty {
                    raw.append((nil, parsed.color, parsed.missing, isLegacy))
                } else {
                    for position in positions {
                        raw.append((position, parsed.color, parsed.missing, isLegacy))
                    }
                }
            } else if tokens.count == 1, !raw.isEmpty, hints[raw.count - 1] == nil,
                let hint = resolveStopOffset(name)
            {
                hints[raw.count - 1] = hint
            } else {
                return nil
            }
        }
        guard !raw.isEmpty, hints[raw.count - 1] == nil else { return nil }

        // CSS Images 4 §4.1: default to `in oklab` when any stop uses non-legacy syntax.
        let interpolationSpace: ColorMixSpace
        if let explicitSpace {
            interpolationSpace = explicitSpace
        } else if raw.contains(where: { !$0.isLegacy }) {
            interpolationSpace = .oklab
        } else {
            interpolationSpace = .srgb
        }

        let isRepeating = name.hasPrefix("repeating-") || name.hasPrefix("-webkit-repeating-")

        // Single-stop gradient fills solidly with that stop's color (CSS Images 4 §3.4.3).
        if raw.count == 1 {
            let solid = raw[0].color.premultiplied
            self.init(
                origin: origin,
                direction: direction,
                repeating: false,
                stops: [(0, solid), (max(1, extent), solid)],
                aspectRatio: 1,
                pattern: pattern,
                conicStartAngle: conicStartAngle
            )
            return
        }

        // Distribute unpositioned color stops between adjacent positioned stops.
        let firstOffset = raw[0].offset ?? 0
        var resolved: [(offset: Double, color: SIMD4<Float>, missing: UInt8)] = [
            (firstOffset, raw[0].color, raw[0].missing)
        ]
        var lastOffset = firstOffset
        for i in 1..<raw.count {
            guard let next = raw[i].offset ?? (i == raw.count - 1 ? extent : nil) else { continue }
            let end = max(lastOffset, next)
            let start = resolved.count
            for j in start...i {
                let fraction = Double(j + 1 - start) / Double(i + 1 - start)
                resolved.append((lastOffset + (end - lastOffset) * fraction, raw[j].color, raw[j].missing))
            }
            lastOffset = end
        }

        // CSS Images 4 §3.2.2: degenerate zero-radius radial gradients render a solid color.
        if isDegenerateRadial {
            let solid: Color
            if isRepeating, let first = resolved.first, let last = resolved.last, last.offset > first.offset {
                var weighted = SIMD4<Double>.zero
                let total = last.offset - first.offset
                for i in 0..<(resolved.count - 1) {
                    let (a, b) = Self.carriedEndpoints(resolved[i], resolved[i + 1])
                    let weight = resolved[i + 1].offset - resolved[i].offset
                    weighted += SIMD4<Double>(a + b) * (weight * 0.5)
                }
                solid = Color(weighted / total)
            } else {
                solid = resolved[resolved.count - 1].color.premultiplied
            }
            self.init(
                origin: origin,
                direction: direction,
                repeating: false,
                stops: [(0, solid), (1, solid)],
                aspectRatio: 1,
                pattern: pattern
            )
            return
        }

        // CSS Images 4 §3.5.1: degenerate zero-period repeating conic gradient renders its average color.
        if isConic, isRepeating, let first = resolved.first, let last = resolved.last,
            last.offset <= first.offset
        {
            let solid =
                interpolationSpace == .srgb
                ? {
                    let (a, b) = Self.carriedEndpoints(first, last)
                    return (a + b) * 0.5
                }()
                : interpolationSpace.interpolateGradientStop(
                    first.color,
                    missingFirst: first.missing,
                    last.color,
                    missingSecond: last.missing,
                    t: 0.5
                )
            self.init(
                origin: origin,
                direction: nil,
                repeating: false,
                stops: [(0, solid), (1, solid)],
                aspectRatio: 1,
                pattern: pattern,
                conicStartAngle: conicStartAngle
            )
            return
        }

        var stops: [(Double, Color)] = []
        for i in 0..<(resolved.count - 1) {
            Self.appendSegment(
                from: resolved[i],
                to: resolved[i + 1],
                space: interpolationSpace,
                hint: hints[i],
                into: &stops
            )
        }
        if stops.count == 1, let only = stops.first { stops.append(only) }
        self.init(
            origin: origin,
            direction: direction,
            repeating: isRepeating,
            stops: stops,
            aspectRatio: aspectRatio,
            pattern: pattern,
            conicStartAngle: conicStartAngle
        )
    }

    /// Parses legacy `-webkit-gradient(linear|radial, p1, p2 [, r1, r2]?, from()/to()/color-stop())`.
    private static func initWebKitGradient(
        _ parts: [String],
        box: Box,
        size: CGSize,
        pattern: TilePattern?
    ) -> Gradient? {
        guard let kind = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        func coordinate(_ token: String, axisSize: Double, isVertical: Bool) -> Double? {
            switch token {
            case "left" where !isVertical: return 0
            case "right" where !isVertical: return axisSize
            case "top" where isVertical: return 0
            case "bottom" where isVertical: return axisSize
            case "center": return axisSize / 2
            default:
                if let value = Double(token), value.isFinite { return value }
                return box.lengths.resolve(token, basis: axisSize)
            }
        }
        func point(_ text: String) -> SIMD2<Double>? {
            let tokens = splitWhitespace(text)
            guard tokens.count == 2,
                let x = coordinate(tokens[0], axisSize: size.width, isVertical: false),
                let y = coordinate(tokens[1], axisSize: size.height, isVertical: true)
            else { return nil }
            return SIMD2(x, y)
        }
        func radius(_ text: String) -> Double? {
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Double(token), value.isFinite, value >= 0 { return value }
            guard let resolved = box.lengths.resolve(token, basis: 0), resolved >= 0 else { return nil }
            return resolved
        }
        func parseStops(_ slice: ArraySlice<String>) -> [(offset: Double, color: Color)]? {
            var parsed: [(offset: Double, index: Int, color: Color)] = []
            for (index, raw) in slice.enumerated() {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let open = text.firstIndex(of: "("), text.last == ")" else { return nil }
                let fn = text[..<open].lowercased()
                let body = String(text[text.index(after: open)..<text.index(before: text.endIndex)])
                switch fn {
                case "from":
                    guard let stop = parseColorStop(body, currentColor: box.color) else { return nil }
                    parsed.append((0, index, stop.color.premultiplied))
                case "to":
                    guard let stop = parseColorStop(body, currentColor: box.color) else { return nil }
                    parsed.append((1, index, stop.color.premultiplied))
                case "color-stop":
                    let args = splitTopLevel(body, separator: ",")
                    guard args.count == 2 else { return nil }
                    let offsetText = args[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    let fraction: Double
                    if offsetText.hasSuffix("%"), let pct = Double(offsetText.dropLast()), pct.isFinite {
                        fraction = pct / 100
                    } else if let value = Double(offsetText), value.isFinite {
                        fraction = value
                    } else {
                        return nil
                    }
                    guard let stop = parseColorStop(args[1], currentColor: box.color) else { return nil }
                    parsed.append((min(1, max(0, fraction)), index, stop.color.premultiplied))
                default:
                    return nil
                }
            }
            guard !parsed.isEmpty else { return nil }
            parsed.sort { $0.offset != $1.offset ? $0.offset < $1.offset : $0.index < $1.index }
            return parsed.map { ($0.offset, $0.color) }
        }

        switch kind {
        case "linear":
            guard parts.count >= 4,
                let p1 = point(parts[1]),
                let p2 = point(parts[2]),
                let rawStops = parseStops(parts[3...])
            else { return nil }
            let delta = p2 - p1
            let length = simd_length(delta)
            if rawStops.count == 1 || length == 0 {
                let solid = rawStops.last!.color
                return Gradient(
                    origin: p1,
                    direction: SIMD2(0, 1),
                    repeating: false,
                    stops: [(0, solid), (1, solid)],
                    aspectRatio: 1,
                    pattern: pattern
                )
            }
            let stops = rawStops.map { ($0.offset * length, $0.color) }
            return Gradient(
                origin: p1,
                direction: delta / length,
                repeating: false,
                stops: stops,
                aspectRatio: 1,
                pattern: pattern
            )
        case "radial":
            guard parts.count >= 6,
                point(parts[1]) != nil,
                let r1 = radius(parts[2]),
                let c2 = point(parts[3]),
                let r2 = radius(parts[4]),
                let rawStops = parseStops(parts[5...])
            else { return nil }
            if rawStops.count == 1 || (r1 == 0 && r2 == 0) {
                let solid = rawStops.last!.color
                return Gradient(
                    origin: c2,
                    direction: nil,
                    repeating: false,
                    stops: [(0, solid), (1, solid)],
                    aspectRatio: 1,
                    pattern: pattern
                )
            }
            var stops = rawStops.map { (r1 + $0.offset * (r2 - r1), $0.color) }
            if r1 > r2 { stops.reverse() }
            return Gradient(
                origin: c2,
                direction: nil,
                repeating: false,
                stops: stops,
                aspectRatio: 1,
                pattern: pattern
            )
        default:
            return nil
        }
    }

    /// Carries forward missing (`none`) channels from the neighbor stop before premultiplying
    /// (CSS Color 4 §12.2).
    private static func carriedEndpoints(
        _ a: (offset: Double, color: SIMD4<Float>, missing: UInt8),
        _ b: (offset: Double, color: SIMD4<Float>, missing: UInt8)
    ) -> (Color, Color) {
        var cA = a.color
        var cB = b.color
        if a.missing != 0 || b.missing != 0 {
            for channel in 0..<4 {
                let bit: UInt8 = 1 << channel
                let aMissing = (a.missing & bit) != 0
                let bMissing = (b.missing & bit) != 0
                if aMissing && !bMissing { cA[channel] = cB[channel] }
                if bMissing && !aMissing { cB[channel] = cA[channel] }
            }
        }
        return (cA.premultiplied, cB.premultiplied)
    }

    /// Appends a segment between two adjacent stops, tessellating non-sRGB color interpolation
    /// spaces and CSS Images 4 §4.2.3 midpoint hints (`t = u^(log(h) / log(0.5))`) into sRGB
    /// stops so both Software and Metal renderers match with zero shader changes.
    private static func appendSegment(
        from a: (offset: Double, color: SIMD4<Float>, missing: UInt8),
        to b: (offset: Double, color: SIMD4<Float>, missing: UInt8),
        space: ColorMixSpace,
        hint: Double?,
        into stops: inout [(Double, Color)]
    ) {
        func append(_ offset: Double, _ color: Color) {
            if let last = stops.last, last.0 == offset, last.1 == color { return }
            stops.append((offset, color))
        }
        let p0 = a.offset
        let p1 = b.offset
        let span = p1 - p0
        let (c0, c1): (Color, Color)
        if space == .srgb {
            (c0, c1) = carriedEndpoints(a, b)
        } else {
            c0 = space.interpolateGradientStop(
                a.color,
                missingFirst: a.missing,
                b.color,
                missingSecond: b.missing,
                t: 0
            )
            c1 = space.interpolateGradientStop(
                a.color,
                missingFirst: a.missing,
                b.color,
                missingSecond: b.missing,
                t: 1
            )
        }
        append(p0, c0)
        let isUniform = space.hueChannel == nil && c0 == c1
        guard span > 0, !isUniform else {
            append(p1, c1)
            return
        }

        let exponent: Double?
        if let hint {
            let h = (hint - p0) / span
            if h <= 1e-6 {
                append(p0, c1)
                append(p1, c1)
                return
            }
            if h >= 1 - 1e-6 {
                append(p1, c0)
                append(p1, c1)
                return
            }
            exponent = abs(h - 0.5) >= 1e-6 ? log(h) / log(0.5) : nil
        } else {
            exponent = nil
        }

        if space == .srgb && exponent == nil {
            append(p1, c1)
            return
        }
        let samples = space.hueChannel != nil ? 48 : 32
        for step in 1..<samples {
            let u = Double(step) / Double(samples)
            let t = exponent.map { pow(u, $0) } ?? u
            let color =
                space == .srgb
                ? c0 + (c1 - c0) * Float(u)
                : space.interpolateGradientStop(
                    a.color,
                    missingFirst: a.missing,
                    b.color,
                    missingSecond: b.missing,
                    t: u
                )
            append(p0 + span * t, color)
        }
        append(p1, c1)
    }
}
