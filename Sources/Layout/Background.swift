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
                    .oriented(ignoringEXIF: box["image-orientation"] == "none")
            else { return .empty }
            return .image(raw.scaledByResolution(selected.resolution))
        }
    }
    if let url = cssResourceURLs(in: trimmed).first?.value {
        guard
            let raw = images[url]?
                .oriented(ignoringEXIF: box["image-orientation"] == "none")
        else { return .empty }
        return .image(raw)
    }
    return nil
}

extension Box {
    var backgroundColor: Color? {
        let value = self["background-color"]
        return parseColor(value, currentColor: color)
    }

    var hasBackground: Bool {
        (backgroundColor?.w ?? 0) > 0 || hasBackgroundImage
    }

    var hasBackgroundImage: Bool {
        let value = self["background-image"]
        return !value.isEmpty && value.lowercased() != "none"
    }

    func backgroundBox(_ value: String, in rect: CGRect, slice: InlineSlice = .whole) -> CGRect {
        switch value {
        case "border-box": rect
        case "content-box": rect.inset(by: slice.edges(border)).inset(by: slice.edges(padding))
        default: rect.inset(by: slice.edges(border))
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
                case .text:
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
            let local = child.positionedFrame(at: origin, parentSize: frame.size)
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

        func clip(_ index: Int) -> (CGRect, CornerRadii) {
            if root != nil { return (canvas, .zero) }
            if let tableCell { return (space.snapped(tableCell), .zero) }
            var clip = clips[index] == "text" ? "border-box" : clips[index]
            if insideBorders, clip == "border-box" { clip = "padding-box" }
            let bounds = box.backgroundBox(clip, in: rect, slice: slice)
            return (space.snapped(bounds), radii.inset(from: rect, to: bounds))
        }
        func clipsToText(_ index: Int) -> Bool { textMask != nil && clips[index] == "text" }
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
        defer { maskTextLayers(in: &commands) }
        // Color uses the bottom layer's clip even when its image is none.
        let backgroundStart = commands.count
        let bottom = max(0, layers.count - 1)
        if let color, color.w > 0 {
            begin(bottom, in: &commands)
            let (area, corner) = clip(bottom)
            if !area.isEmpty { commands.append(.fill(area, color, radii: corner)) }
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
            let area = attachments[index] == "fixed" ? canvas : space.snapped(positioningBox)
            let resolved = resolveImageLayer(layer, box: box, images: images, scale: scale)
            if case .empty? = resolved { continue }
            let source: DecodedImage? =
                if case .image(let image)? = resolved { image } else { nil }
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
            if let source {
                let bitmap = source.bitmap(for: geometry.pattern.size, scale: scale)
                command =
                    repeats[index] == "no-repeat"
                    ? .image(bitmap, geometry.bounds)
                    : .tile(bitmap, geometry.bounds, pattern: geometry.pattern)
            } else if let gradient = Gradient(gradientLayer, box: box, geometry: geometry) {
                // Painting a hidden fill applies fractional edge coverage twice.
                // An opaque gradient must cover the same clip without gaps.
                if commands.count > backgroundStart, clipsToText(index) == clipsToText(bottom),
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
            commands.append(command, bounds: geometry.bounds, clippedTo: bounds, radii: corner)
        }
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
        var parts = splitTopLevel(String(layer[layer.index(after: open)...].dropLast()), separator: ",")
        var origin = SIMD2<Double>(size.width / 2, size.height / 2)
        var direction: SIMD2<Double>?
        let extent: Double
        var aspectRatio = 1.0
        var isDegenerateRadial = false
        if layer.contains("radial-gradient(") {
            var header: [String] = []
            if let first = parts.first {
                let words = splitWhitespace(first)
                if let start = words.first,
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
            if let at = header.firstIndex(of: "at") {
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
        } else if layer.contains("linear-gradient(") {
            var axis = SIMD2<Double>(0, 1)
            if let head = parts.first, let degrees = cssAngle(head) {
                let angle = degrees * .pi / 180
                axis = SIMD2(sin(angle), -cos(angle))
                parts.removeFirst()
            } else if let head = parts.first, head.hasPrefix("to ") {
                let x: Double = head.contains("right") ? 1 : head.contains("left") ? -1 : 0
                let y: Double = head.contains("bottom") ? 1 : head.contains("top") ? -1 : 0
                guard x != 0 || y != 0 else { return nil }
                axis = simd_normalize(SIMD2(x * size.height, y * size.width))
                parts.removeFirst()
            }
            extent = abs(axis.x * size.width) + abs(axis.y * size.height)
            origin -= axis * (extent / 2)
            direction = axis
        } else {
            return nil
        }

        typealias RawStop = (offset: Double?, color: SIMD4<Float>, missing: UInt8)
        var raw: [RawStop] = []
        var hints: [Int: Double] = [:]
        for part in parts {
            let tokens = splitWhitespace(part)
            guard let name = tokens.first else { return nil }
            if let parsed = parseColorStop(name, currentColor: box.color) {
                let positions = tokens.dropFirst().compactMap { box.lengths.resolve($0, basis: extent) }
                if positions.isEmpty {
                    raw.append((nil, parsed.color, parsed.missing))
                } else {
                    for position in positions { raw.append((position, parsed.color, parsed.missing)) }
                }
            } else if tokens.count == 1, !raw.isEmpty, hints[raw.count - 1] == nil,
                let hint = box.lengths.resolve(name, basis: extent)
            {
                hints[raw.count - 1] = hint
            } else {
                return nil
            }
        }
        guard !raw.isEmpty, hints[raw.count - 1] == nil else { return nil }

        let pattern = size == geometry.bounds.size ? nil : geometry.pattern
        let isRepeating = layer.hasPrefix("repeating-")

        // Single-stop gradient fills solidly with that stop's color (CSS Images 4 §3.4.3).
        if raw.count == 1 {
            let solid = raw[0].color.premultiplied
            self.init(
                origin: origin,
                direction: direction,
                repeating: false,
                stops: [(0, solid), (max(1, extent), solid)],
                aspectRatio: 1,
                pattern: pattern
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

        var stops: [(Double, Color)] = []
        for i in 0..<(resolved.count - 1) {
            let (c0, c1) = Self.carriedEndpoints(resolved[i], resolved[i + 1])
            Self.appendSegment(
                from: resolved[i].offset,
                c0,
                to: resolved[i + 1].offset,
                c1,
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
            pattern: pattern
        )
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

    /// Appends a segment between two adjacent stops, expanding CSS Images 4 §4.2.3 midpoint hints
    /// evenly in color space (`t = u^(log(h) / log(0.5))`) so both CPU and GPU shaders match.
    private static func appendSegment(
        from p0: Double,
        _ c0: Color,
        to p1: Double,
        _ c1: Color,
        hint: Double?,
        into stops: inout [(Double, Color)]
    ) {
        func append(_ offset: Double, _ color: Color) {
            if let last = stops.last, last.0 == offset, last.1 == color { return }
            stops.append((offset, color))
        }
        append(p0, c0)
        let span = p1 - p0
        if let hint, span > 0, c0 != c1 {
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
            if abs(h - 0.5) >= 1e-6 {
                let samples = 32
                let exponent = log(h) / log(0.5)
                for step in 1..<samples {
                    let u = Double(step) / Double(samples)
                    let t = pow(u, exponent)
                    let color = c0 + (c1 - c0) * Float(u)
                    append(p0 + span * t, color)
                }
            }
        }
        append(p1, c1)
    }
}
