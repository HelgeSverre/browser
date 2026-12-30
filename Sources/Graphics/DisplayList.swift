import CoreGraphics
@preconcurrency import CoreText
import simd

/// Snap pixel edges and baselines in backing coordinates. Half-pixel ties
/// resolve toward increasing coordinates on both sides of the origin.
extension CGFloat {
    package func snapped(to scale: Double) -> CGFloat { floor(self * scale + 0.5) / scale }
}

/// Straight alpha sRGB components, in the range 0...1.
public typealias Color = SIMD4<Float>

extension Color {
    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(Swift.max(0, Swift.min(1, x))),
            green: CGFloat(Swift.max(0, Swift.min(1, y))),
            blue: CGFloat(Swift.max(0, Swift.min(1, z))),
            alpha: CGFloat(Swift.max(0, Swift.min(1, w)))
        )
    }
}

public struct DisplayList: Sendable {
    public var size: CGSize
    public var commands: [DrawCommand]

    public init(size: CGSize, commands: [DrawCommand] = []) {
        self.size = size
        self.commands = commands
    }

    package struct Sample: Sendable {
        package let list: DisplayList
        package let needsFrame: Bool
        package let wake: ContinuousClock.Instant?
        /// In paint order. Only comparable across samples of the same retained list.
        package let opacities: [Double]
        /// In paint order, `nil` when currently invisible or clipped out.
        /// Only comparable across samples of the same retained list.
        package let transforms: [Transform3D?]
        /// Retain the last visible sample so image identity stays meaningful across display ticks.
        package let videoFrames: [CGImage]
    }

    /// What a list shows, in the terms of W3C Paint Timing.
    package struct PaintedContent {
        package fileprivate(set) var isEmpty = true
        /// Visible text and images. Fills and gradients are paint, but not content.
        package fileprivate(set) var contentCount = 0
    }

    package var paintedContent: PaintedContent {
        var result = PaintedContent()
        func visit(_ commands: some Sequence<DrawCommand>) {
            for command in commands {
                switch command {
                case .fill(let rect, let color, _), .stroke(let rect, let color, _, _):
                    if color.w > 0, !rect.isEmpty { result.isEmpty = false }
                case .shadow, .gradient:
                    result.isEmpty = false
                case .text(let text, _, let color, _, _):
                    guard color.w > 0, text.contains(where: { !$0.isWhitespace }) else { continue }
                    result.isEmpty = false
                    result.contentCount += 1
                case .strokedText(let text, _, let color, _, _, let stroke):
                    guard color.w > 0 || (stroke.width > 0 && stroke.color.w > 0),
                        text.contains(where: { !$0.isWhitespace })
                    else { continue }
                    result.isEmpty = false
                    result.contentCount += 1
                case .image(_, let rect, _), .tile(_, let rect, _, _):
                    guard !rect.isEmpty else { continue }
                    result.isEmpty = false
                    result.contentCount += 1
                case .clip, .clipOut, .restore:
                    continue
                case .group(_, let effects, let children):
                    // An animated opacity can rise later without another paint.
                    guard effects.opacity > 0 || effects.opacityEffect != nil else { continue }
                    if let mask = effects.mask {
                        let hasCommands =
                            !mask.commands.isEmpty
                            || (mask.layers?.contains { !$0.commands.isEmpty } ?? false)
                        guard hasCommands else { continue }
                        // A background clipped to text shows the text.
                        visit(
                            mask.commands.filter {
                                if case .text = $0 { return true }
                                return false
                            }
                        )
                    }
                    visit(children)
                }
            }
        }
        // The white canvas under every page is not paint of the document.
        if case .fill(let rect, let color, _)? = commands.first, color == Color(repeating: 1),
            rect == CGRect(origin: .zero, size: size)
        {
            visit(commands.dropFirst())
        } else {
            visit(commands)
        }
        return result
    }

    private struct Clips {
        let viewport: CGRect
        var stack: [CGRect] = []

        var visible: CGRect { stack.last ?? viewport }

        mutating func apply(_ command: DrawCommand) {
            switch command {
            case .clip(let rect, _): stack.append(visible.intersection(rect))
            case .clipOut: stack.append(visible)
            case .restore: _ = stack.popLast()
            default: break
            }
        }
    }

    /// Only visible stacking contexts need a scheduled repaint on expiry.
    /// Clipped groups are checked on the next scroll or style change.
    package var nextAnimationRelease: ContinuousClock.Instant? {
        var deadline: ContinuousClock.Instant?
        func visit(_ commands: [DrawCommand], in viewport: CGRect) {
            var clips = Clips(viewport: viewport)
            for command in commands {
                guard case .group(let bounds, let effects, let children) = command else {
                    clips.apply(command)
                    continue
                }
                guard effects.opacity > 0 || effects.opacityEffect != nil else { continue }
                let visible = clips.visible.intersection(bounds)
                let active =
                    !visible.isEmpty
                    || (!clips.visible.isEmpty
                        && (effects.transformEffect != nil || effects.hasDescendantTransformEffect))
                guard active else { continue }
                if let end = effects.opacityRelease { deadline = min(deadline ?? end, end) }
                if let end = effects.transformRelease { deadline = min(deadline ?? end, end) }
                var childViewport: CGRect
                if effects.transformEffect != nil {
                    childViewport = clips.visible.isEmpty ? .null : .infinite
                } else {
                    let target = !visible.isEmpty ? visible : clips.visible
                    var mapped = effects.transform.preimage(of: target)
                    if effects.preserves3D, mapped.isNull, !clips.visible.isEmpty {
                        mapped = .infinite
                    }
                    childViewport = mapped
                }
                childViewport = effects.covered(childViewport)
                visit(children, in: childViewport)
            }
        }
        visit(commands, in: CGRect(origin: .zero, size: size))
        return deadline
    }

    package var nextOpacityRelease: ContinuousClock.Instant? { nextAnimationRelease }

    /// Freeze all groups at one instant, including groups in embedded lists.
    /// Copy only arrays along paths to an effect. The retained list stays live.
    package func sampled(at time: ContinuousClock.Instant) -> Sample {
        var needsFrame = false
        var wake: ContinuousClock.Instant?
        var opacities: [Double] = []
        var transforms: [Transform3D?] = []
        var videoFrames: [CGImage] = []
        func sample(_ commands: inout [DrawCommand], in viewport: CGRect, in3DContext: Bool) -> SampledChange
        {
            var result = SampledChange()
            var clips = Clips(viewport: viewport)
            for index in commands.indices {
                switch commands[index] {
                case .image(let poster, let rect, .video(let source)):
                    guard rect.intersects(clips.visible) else { continue }
                    let sample = source(time)
                    let image = sample.image ?? poster
                    videoFrames.append(image)
                    needsFrame = needsFrame || sample.playing
                    commands[index] = .image(image, rect, sampling: .linear)
                    result.changed = true
                case .group(var bounds, var effects, var children):
                    let hadOpacityEffect = effects.opacityEffect != nil
                    let opacityFrame = effects.opacityEffect?(time)
                    if let opacityFrame {
                        effects.opacity = min(1, max(0, opacityFrame.opacity))
                        effects.opacityEffect = nil
                        effects.opacityRelease = nil
                    }

                    let hadTransformEffect = effects.transformEffect != nil
                    let transformFrame = effects.transformEffect?(time)
                    if let transformFrame {
                        effects.transform = transformFrame.transform
                        effects.transformEffect = nil
                        effects.transformRelease = nil
                    }

                    let childViewport: CGRect
                    if effects.opacity > 0, !clips.visible.isEmpty {
                        var mapped = effects.transform.preimage(of: clips.visible)
                        if effects.preserves3D, mapped.isNull {
                            mapped = .infinite
                        }
                        childViewport = effects.covered(mapped)
                    } else {
                        childViewport = .null
                    }

                    let childResult = sample(
                        &children,
                        in: childViewport,
                        in3DContext: effects.preserves3D
                    )

                    let boundsNeedUpdate = hadTransformEffect || childResult.boundsChanged
                    if boundsNeedUpdate {
                        let local: CGRect
                        if childResult.boundsChanged {
                            var computed = effects.paintBounds(of: children) ?? .null
                            computed = effects.filterOutputBounds(for: computed)
                            local = effects.covered(computed)
                        } else {
                            local = effects.localBounds ?? bounds
                        }
                        if !in3DContext {
                            if effects.preserves3D {
                                let planes = Plane3D.collect(from: children, effects: effects)
                                let projected = Plane3D.projectedBounds(of: planes) ?? clips.visible
                                bounds = projected.intersection(clips.visible)
                            } else if local.isNull || local.isEmpty {
                                bounds = .null
                            } else {
                                let projected = effects.transform.projectedBounds(of: local) ?? clips.visible
                                bounds = projected.intersection(clips.visible)
                            }
                        } else {
                            bounds = local
                        }
                        effects.localBounds = nil
                    }

                    let area = clips.visible.intersection(bounds)

                    if let opacityFrame, !area.isEmpty {
                        opacities.append(effects.opacity)
                        needsFrame = needsFrame || opacityFrame.needsFrame
                        if let deadline = opacityFrame.wake {
                            wake = min(wake ?? deadline, deadline)
                        }
                    }

                    if let transformFrame {
                        let canBeVisible =
                            !clips.visible.isEmpty && (effects.opacity > 0 || opacityFrame != nil)
                        if canBeVisible {
                            needsFrame = needsFrame || transformFrame.needsFrame
                            if let deadline = transformFrame.wake {
                                wake = min(wake ?? deadline, deadline)
                            }
                        }
                        let recordTransform =
                            in3DContext
                            ? canBeVisible
                            : (effects.opacity > 0 && !area.isEmpty)
                        transforms.append(recordTransform ? effects.transform : nil)
                    }

                    if childResult.changed || hadOpacityEffect || hadTransformEffect {
                        effects.hasDescendantTransformEffect = false
                        commands[index] = .group(bounds: bounds, effects: effects, commands: children)
                        result.changed = true
                        if boundsNeedUpdate { result.boundsChanged = true }
                    }
                default:
                    clips.apply(commands[index])
                }
            }
            return result
        }
        var list = self
        _ = sample(&list.commands, in: CGRect(origin: .zero, size: size), in3DContext: false)
        return Sample(
            list: list,
            needsFrame: needsFrame,
            wake: wake,
            opacities: opacities,
            transforms: transforms,
            videoFrames: videoFrames
        )
    }

    /// Paint a child coordinate space without letting it escape its viewport
    /// or the caller's visible content area.
    public mutating func append(_ child: DisplayList, at origin: CGPoint, clippedTo clip: CGRect) {
        guard !child.commands.isEmpty, child.size.width > 0, child.size.height > 0 else { return }
        let viewport = CGRect(origin: origin, size: child.size)
        let visible = viewport.intersection(clip)
        guard !visible.isEmpty, !visible.isNull else { return }
        commands.append(.clip(visible, radii: .zero))
        for command in child.commands { commands.append(command.offset(origin)) }
        commands.append(.restore)
    }
}

/// What sampling one command list changed.
private struct SampledChange {
    var changed = false
    var boundsChanged = false
}

package struct OpacityFrame: Sendable {
    package let opacity: Double
    package let needsFrame: Bool
    package let wake: ContinuousClock.Instant?

    package init(opacity: Double, needsFrame: Bool, wake: ContinuousClock.Instant? = nil) {
        self.opacity = opacity
        self.needsFrame = needsFrame
        self.wake = wake
    }
}

package typealias OpacityEffect = @Sendable (ContinuousClock.Instant) -> OpacityFrame

package struct TransformFrame: Sendable {
    package let transform: Transform3D
    package let needsFrame: Bool
    package let wake: ContinuousClock.Instant?

    package init(transform: Transform3D, needsFrame: Bool, wake: ContinuousClock.Instant? = nil) {
        self.transform = transform
        self.needsFrame = needsFrame
        self.wake = wake
    }
}

package typealias TransformEffect = @Sendable (ContinuousClock.Instant) -> TransformFrame

/// A resolved SVG `<filter>` primitive graph evaluated on a premultiplied sRGB surface.
package struct SVGFilterGraph: Equatable, Sendable {
    /// Filter Effects 1 §12 (`color-interpolation-filters`).
    package enum ColorSpace: Equatable, Sendable {
        case sRGB
        case linearRGB
    }

    package enum Units: Equatable, Sendable {
        case objectBoundingBox
        case userSpaceOnUse
    }

    package enum CompositeOperator: Equatable, Sendable {
        case over
        case `in`
        case out
        case atop
        case xor
        case lighter
        case arithmetic(k1: Float, k2: Float, k3: Float, k4: Float)
    }

    package enum Input: Equatable, Sendable {
        case previous
        case sourceGraphic
        case sourceAlpha
        case fillPaint
        case strokePaint
        case named(String)
    }

    /// Which paint server of the filtered element (`FillPaint` / `StrokePaint`)
    /// a filter primitive asks its host to rasterize (Filter Effects 1 §9.1).
    package enum PaintSource: Equatable, Sendable {
        case fill
        case stroke
    }

    /// Optional primitive subregion coordinates (`x`/`y`/`width`/`height`) in `primitiveUnits`.
    /// Omitted components default to the filter effects region (Filter Effects 1 §9.2).
    package struct Subregion: Equatable, Sendable {
        package var x: Double?
        package var y: Double?
        package var width: Double?
        package var height: Double?

        package init(
            x: Double? = nil,
            y: Double? = nil,
            width: Double? = nil,
            height: Double? = nil
        ) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    package enum MorphologyOperator: Equatable, Sendable {
        case erode
        case dilate
    }

    package enum EdgeMode: Equatable, Sendable {
        case duplicate
        case wrap
        case none
    }

    package enum TransferFunction: Equatable, Sendable {
        case identity
        case table([Float])
        case discrete([Float])
        case linear(slope: Float, intercept: Float)
        case gamma(amplitude: Float, exponent: Float, offset: Float)
    }

    package enum TurbulenceType: Equatable, Sendable {
        case fractalNoise
        case turbulence
    }

    package enum ColorChannel: Equatable, Sendable {
        case r
        case g
        case b
        case a
    }

    package enum LightSource: Equatable, Sendable {
        /// Distant light source with angles in degrees (Filter Effects 1 §15.15).
        case distant(azimuth: Double, elevation: Double)
        /// Point light source in `primitiveUnits` (Filter Effects 1 §15.19).
        case point(x: Double, y: Double, z: Double)
        /// Spot light source in `primitiveUnits`, with cone angle in degrees (Filter Effects 1 §15.20).
        case spot(
            x: Double,
            y: Double,
            z: Double,
            pointsAtX: Double,
            pointsAtY: Double,
            pointsAtZ: Double,
            specularExponent: Double,
            limitingConeAngle: Double?
        )
    }

    /// What `<feImage>` asks its host to rasterize (Filter Effects 1 §9.16).
    package struct ImageRequest: Equatable, Sendable {
        /// The `href`: `#id` for an element, otherwise an image resource.
        package var source: String
        package var preserveAspectRatio: String?
        /// The primitive subregion in surface pixels, with omitted sides taken from the filter region.
        package var subregion: CGRect
        /// Whether the subregion states its own `x` / `y`.
        package var hasX: Bool
        package var hasY: Bool
    }

    package enum Primitive: Equatable, Sendable {
        case gaussianBlur(
            input: Input,
            stdDeviationX: Double,
            stdDeviationY: Double,
            edgeMode: EdgeMode = .none,
            subregion: Subregion?,
            result: String?
        )
        /// 20 row-major coefficients (4x5 matrix) operating on unpremultiplied RGBA.
        case colorMatrix(input: Input, matrix: [Float], subregion: Subregion?, result: String?)
        case offset(input: Input, dx: Double, dy: Double, subregion: Subregion?, result: String?)
        case dropShadow(
            input: Input,
            dx: Double,
            dy: Double,
            stdDeviationX: Double,
            stdDeviationY: Double,
            floodColor: Color,
            subregion: Subregion?,
            result: String?
        )
        case flood(color: Color, subregion: Subregion?, result: String?)
        case blend(input1: Input, input2: Input, mode: BlendMode, subregion: Subregion?, result: String?)
        case composite(
            input1: Input,
            input2: Input,
            op: CompositeOperator,
            subregion: Subregion?,
            result: String?
        )
        case merge(inputs: [Input], subregion: Subregion?, result: String?)
        case morphology(
            input: Input,
            op: MorphologyOperator,
            radiusX: Double,
            radiusY: Double,
            subregion: Subregion?,
            result: String?
        )
        case tile(input: Input, subregion: Subregion?, result: String?)
        /// An element or image the host rasterizes into the primitive subregion.
        case image(source: String, preserveAspectRatio: String?, subregion: Subregion?, result: String?)
        case convolveMatrix(
            input: Input,
            orderX: Int,
            orderY: Int,
            kernel: [Float],
            divisor: Float?,
            bias: Float,
            targetX: Int?,
            targetY: Int?,
            edgeMode: EdgeMode,
            kernelUnitLengthX: Double? = nil,
            kernelUnitLengthY: Double? = nil,
            preserveAlpha: Bool,
            subregion: Subregion?,
            result: String?
        )
        case componentTransfer(
            input: Input,
            red: TransferFunction,
            green: TransferFunction,
            blue: TransferFunction,
            alpha: TransferFunction,
            subregion: Subregion?,
            result: String?
        )
        case turbulence(
            type: TurbulenceType,
            baseFrequencyX: Double,
            baseFrequencyY: Double,
            numOctaves: Int,
            seed: Float,
            stitchTiles: Bool,
            subregion: Subregion?,
            result: String?
        )
        case displacementMap(
            input1: Input,
            input2: Input,
            scale: Double,
            xChannelSelector: ColorChannel,
            yChannelSelector: ColorChannel,
            subregion: Subregion?,
            result: String?
        )
        case diffuseLighting(
            input: Input,
            surfaceScale: Double,
            diffuseConstant: Double,
            lightingColor: Color,
            light: LightSource?,
            kernelUnitLengthX: Double? = nil,
            kernelUnitLengthY: Double? = nil,
            subregion: Subregion?,
            result: String?
        )
        case specularLighting(
            input: Input,
            surfaceScale: Double,
            specularConstant: Double,
            specularExponent: Double,
            lightingColor: Color,
            light: LightSource?,
            kernelUnitLengthX: Double? = nil,
            kernelUnitLengthY: Double? = nil,
            subregion: Subregion?,
            result: String?
        )
    }

    /// One primitive step paired with its resolved `color-interpolation-filters` working space.
    package struct Step: Equatable, Sendable {
        package var primitive: Primitive
        package var colorSpace: ColorSpace

        package init(_ primitive: Primitive, colorSpace: ColorSpace = .linearRGB) {
            self.primitive = primitive
            self.colorSpace = colorSpace
        }
    }

    /// A pre-decoded `<feImage>` bitmap attached when resolving HTML `filter` / `backdrop-filter`.
    package struct ResolvedImage: Equatable, Sendable {
        package let bitmap: CGImage
        package let naturalSize: CGSize

        package init(bitmap: CGImage, naturalSize: CGSize? = nil) {
            self.bitmap = bitmap
            self.naturalSize = naturalSize ?? CGSize(width: bitmap.width, height: bitmap.height)
        }

        package static func == (lhs: ResolvedImage, rhs: ResolvedImage) -> Bool {
            lhs.bitmap === rhs.bitmap && lhs.naturalSize == rhs.naturalSize
        }
    }

    package var regionUnits: Units
    package var primitiveUnits: Units
    /// Normalized fractions for `objectBoundingBox`, or CSS/user coordinates for `userSpaceOnUse`.
    package var region: CGRect
    /// Ordered primitives inside `<filter>`. An empty list produces transparent output (Filter Effects 1 §6).
    package var steps: [Step]
    /// Pre-resolved `<feImage>` bitmaps keyed by raw `href`, used when no SVG host callback is supplied.
    package var resolvedImages: [String: ResolvedImage]
    /// Pre-resolved premultiplied sRGB `FillPaint` color for HTML elements without an SVG paint callback.
    package var fillPaint: Color?
    /// Pre-resolved premultiplied sRGB `StrokePaint` color for HTML elements without an SVG paint callback.
    package var strokePaint: Color?

    package init(
        regionUnits: Units,
        primitiveUnits: Units,
        region: CGRect,
        steps: [Step],
        resolvedImages: [String: ResolvedImage] = [:],
        fillPaint: Color? = nil,
        strokePaint: Color? = nil
    ) {
        self.regionUnits = regionUnits
        self.primitiveUnits = primitiveUnits
        self.region = region
        self.steps = steps
        self.resolvedImages = resolvedImages
        self.fillPaint = fillPaint
        self.strokePaint = strokePaint
    }

    /// Resolves the filter effects region in device/surface pixels.
    package func resolvedRegion(for referenceBox: CGRect, userOrigin: CGPoint, scale: Double) -> CGRect {
        Self.resolveRect(
            region,
            units: regionUnits,
            referenceBox: referenceBox,
            userOrigin: userOrigin,
            scale: scale
        )
    }

    package static func resolveRect(
        _ rect: CGRect,
        units: Units,
        referenceBox: CGRect,
        userOrigin: CGPoint,
        scale: Double
    ) -> CGRect {
        switch units {
        case .objectBoundingBox:
            return CGRect(
                x: referenceBox.minX + rect.minX * referenceBox.width,
                y: referenceBox.minY + rect.minY * referenceBox.height,
                width: rect.width * referenceBox.width,
                height: rect.height * referenceBox.height
            )
        case .userSpaceOnUse:
            return CGRect(
                x: userOrigin.x + rect.minX * scale,
                y: userOrigin.y + rect.minY * scale,
                width: rect.width * scale,
                height: rect.height * scale
            )
        }
    }

    /// True when the graph can emit opaque/visible pixels from an empty transparent input.
    package var generatesPixelsWithoutInput: Bool {
        let hasFill = (fillPaint?.w ?? 0) > 0
        let hasStroke = (strokePaint?.w ?? 0) > 0
        func inputProvidesPixels(_ input: Input) -> Bool {
            (input == .fillPaint && hasFill) || (input == .strokePaint && hasStroke)
        }
        return steps.contains { step in
            switch step.primitive {
            case .flood(let color, _, _):
                return color.w > 0
            case .turbulence(let type, let fx, let fy, let octaves, _, _, _, _):
                return fx >= 0 && fy >= 0 && (octaves > 0 || type == .fractalNoise)
            case .componentTransfer(let input, _, _, _, let alphaFn, _, _):
                if inputProvidesPixels(input) { return true }
                switch alphaFn {
                case .identity:
                    return false
                case .linear(_, let intercept):
                    return intercept > 0
                case .gamma(let amplitude, let exponent, let offset):
                    return offset > 0 || (exponent < 0 && amplitude > 0)
                        || (exponent == 0 && amplitude + offset > 0)
                case .table(let values), .discrete(let values):
                    return (values.first ?? 0) > 0
                }
            case .image:
                return true
            case .diffuseLighting(_, _, _, _, let light, _, _, _, _):
                return light != nil
            case .specularLighting(_, _, let k, _, _, let light, _, _, _, _):
                return light != nil && k > 0
            case .gaussianBlur(let input, _, _, _, _, _),
                .colorMatrix(let input, _, _, _),
                .offset(let input, _, _, _, _),
                .dropShadow(let input, _, _, _, _, _, _, _),
                .morphology(let input, _, _, _, _, _),
                .tile(let input, _, _),
                .convolveMatrix(let input, _, _, _, _, _, _, _, _, _, _, _, _, _):
                return inputProvidesPixels(input)
            case .blend(let input1, let input2, _, _, _),
                .composite(let input1, let input2, _, _, _),
                .displacementMap(let input1, let input2, _, _, _, _, _):
                return inputProvidesPixels(input1) || inputProvidesPixels(input2)
            case .merge(let inputs, _, _):
                return inputs.contains(where: inputProvidesPixels)
            }
        }
    }

    /// Conservative input padding in device pixels needed by blurs, shadows, and offsets in this graph.
    package func expandedInputBounds(for output: CGRect, referenceBox: CGRect, scale: Double) -> CGRect {
        guard scale.isFinite, scale > 0, !output.isNull, !output.isEmpty else { return output }
        let unitX = primitiveUnits == .objectBoundingBox ? max(0, referenceBox.width) : scale
        let unitY = primitiveUnits == .objectBoundingBox ? max(0, referenceBox.height) : scale
        let limit: Double = 1e7
        var padX = 0.0
        var padY = 0.0
        for step in steps {
            switch step.primitive {
            case .gaussianBlur(_, let sx, let sy, _, _, _):
                padX += ceil(3 * min(max(0, sx), limit) * min(unitX, limit))
                padY += ceil(3 * min(max(0, sy), limit) * min(unitY, limit))
            case .offset(_, let dx, let dy, _, _):
                padX += ceil(min(abs(dx), limit) * min(unitX, limit)) + 1
                padY += ceil(min(abs(dy), limit) * min(unitY, limit)) + 1
            case .dropShadow(_, let dx, let dy, let sx, let sy, _, _, _):
                padX +=
                    ceil(
                        min(abs(dx), limit) * min(unitX, limit) + 3 * min(max(0, sx), limit)
                            * min(unitX, limit)
                    ) + 1
                padY +=
                    ceil(
                        min(abs(dy), limit) * min(unitY, limit) + 3 * min(max(0, sy), limit)
                            * min(unitY, limit)
                    ) + 1
            case .morphology(_, _, let rx, let ry, _, _):
                padX += ceil(min(max(0, rx), limit) * min(unitX, limit))
                padY += ceil(min(max(0, ry), limit) * min(unitY, limit))
            case .convolveMatrix(_, let orderX, let orderY, _, _, _, _, _, _, let kulX, let kulY, _, _, _):
                let stepX = kulX.map { min(max(0, $0), limit) * min(unitX, limit) } ?? 1
                let stepY = kulY.map { min(max(0, $0), limit) * min(unitY, limit) } ?? 1
                padX += ceil(Double(min(max(0, orderX), 256)) * stepX) + 1
                padY += ceil(Double(min(max(0, orderY), 256)) * stepY) + 1
            case .displacementMap(_, _, let scaleFactor, _, _, _, _):
                if scaleFactor.isFinite {
                    let half = 0.5 * min(abs(scaleFactor), limit)
                    padX += ceil(half * min(unitX, limit)) + 1
                    padY += ceil(half * min(unitY, limit)) + 1
                }
            case .diffuseLighting(_, _, _, _, _, let kulX, let kulY, _, _),
                .specularLighting(_, _, _, _, _, _, let kulX, let kulY, _, _):
                let stepX = kulX.map { min(max(0, $0), limit) * min(unitX, limit) } ?? 1
                let stepY = kulY.map { min(max(0, $0), limit) * min(unitY, limit) } ?? 1
                padX += ceil(stepX) + 1
                padY += ceil(stepY) + 1
            case .colorMatrix, .flood, .blend, .composite, .merge, .tile, .image, .componentTransfer,
                .turbulence:
                break
            }
        }
        padX = min(padX, limit)
        padY = min(padY, limit)
        let expanded = output.insetBy(dx: -padX, dy: -padY)
        return expanded.minX.isFinite && expanded.minY.isFinite
            && expanded.width.isFinite && expanded.height.isFinite ? expanded : output
    }
}

/// One filter operation on an isolated group's premultiplied sRGB surface,
/// evaluated in declaration order.
package enum FilterOperation: Equatable, Sendable {
    case colorMatrix(simd_float4x4)
    /// Gaussian blur with standard deviation in CSS pixels (`>= 0`).
    case blur(Double)
    /// Drop shadow with offset and Gaussian standard deviation in CSS pixels,
    /// and unpremultiplied sRGB color.
    case dropShadow(offset: CGSize, blur: Double, color: Color)
    /// Replaces the surface with the shadows cast by its alpha, the first
    /// shadow on top, as a CSS `text-shadow` list paints them. Unlike
    /// consecutive drop shadows, no shadow casts another.
    case shadows([CastShadow])
    /// Referenced SVG `<filter>` primitive graph.
    case svgFilter(SVGFilterGraph)

    /// The shadows this operation casts beneath its input.
    package var castShadows: [CastShadow] {
        switch self {
        case .dropShadow(let offset, let blur, let color):
            return [CastShadow(offset: offset, blur: blur, color: color)]
        case .shadows(let shadows):
            return shadows
        case .colorMatrix, .blur, .svgFilter:
            return []
        }
    }

    package var isSVGFilter: Bool {
        if case .svgFilter = self { return true }
        return false
    }
}

/// One shadow with an offset and Gaussian standard deviation in CSS pixels,
/// and an unpremultiplied sRGB color.
package struct CastShadow: Equatable, Sendable {
    package var offset: CGSize
    package var blur: Double
    package var color: Color

    package init(offset: CGSize, blur: Double, color: Color) {
        self.offset = offset
        self.blur = blur
        self.color = color
    }
}

/// Apply each filter operation in order on the isolated surface, then composite at the group opacity.
public struct GroupEffects: Sendable {
    public fileprivate(set) var opacity: Double
    package var opacityEffect: OpacityEffect?
    package var opacityRelease: ContinuousClock.Instant?
    package var filters: [FilterOperation]
    package var mask: GroupMask?
    package var clipShape: ClipShape?
    package var blendMode = BlendMode.normal
    /// Filters the pixels behind the group. Its commands paint over the result.
    package var backdrop: BackdropFilter?
    /// The group is a Backdrop Root for a reason that its other effects do not show, such as `will-change`.
    package var limitsBackdrop = false
    /// Whether the group or a descendant filters pixels behind the group. Set when the group is built.
    package var readsBackdrop = false
    /// Maps the group's page coordinates into its parent's.
    package var transform = Transform3D.identity
    package var transformEffect: TransformEffect?
    package var transformRelease: ContinuousClock.Instant?
    /// True when any descendant `.group` carries a live `transformEffect`.
    /// Propagated bottom-up in O(1) per direct child when groups are built.
    package var hasDescendantTransformEffect = false
    /// Untransformed ink bounds in the group's local CSS coordinates, used to
    /// recompute projected bounds when `transformEffect` is sampled.
    package var localBounds: CGRect?
    /// CSS Transforms 2 §5: the children join this group's 3D rendering
    /// context as separate planes instead of flattening into it.
    package var preserves3D = false
    /// The group paints nothing while its back faces the viewer.
    package var hidesBackface = false
    /// The element of the inline stacking context that the commands belong to. Only the lines of a
    /// block have such groups.
    package var inlineLayer: ObjectIdentifier?

    package var needsRasterization: Bool {
        mask != nil || clipShape != nil || !transform.isIdentity || transformEffect != nil || preserves3D
            || hidesBackface
    }

    /// The part of a local rectangle that the mask and the clipping shape can show.
    package func covered(_ rect: CGRect) -> CGRect {
        var result = rect
        if let mask { result = result.intersection(mask.bounds).intersection(mask.clip) }
        if let clipShape { result = result.intersection(clipShape.path.boundingBoxOfPath) }
        return result
    }

    /// The bounds of the commands and of the filtered backdrop.
    package func paintBounds(of commands: [DrawCommand]) -> CGRect? {
        let content = DrawCommand.paintBounds(of: commands)
        guard let area = backdrop?.area else { return content }
        return content.map { $0.union(area) } ?? area
    }

    /// The group paints only shadows cast by its commands, never the commands.
    package var paintsOnlyShadows: Bool {
        guard case .shadows = filters.last else { return false }
        return true
    }

    /// When the group paints only unblurred shadows with no transform, mask, or
    /// group opacity, and each shadow can paint directly without an isolated
    /// surface (opaque or cast by a single command), returns those shadows in
    /// paint order (back-to-front).
    package func directShadows(for commands: [DrawCommand]) -> [CastShadow]? {
        guard opacity >= 1, !needsRasterization, blendMode == .normal,
            filters.count == 1, case .shadows(let shadows) = filters[0],
            !shadows.isEmpty,
            commands.allSatisfy({
                switch $0 {
                case .text, .fill: return true
                default: return false
                }
            }),
            shadows.allSatisfy({ shadow in
                shadow.blur == 0 && (shadow.color.w >= 1 || commands.count == 1)
            })
        else { return nil }
        return shadows.reversed()
    }

    package var hasSpatialFilters: Bool {
        filters.contains { operation in
            switch operation {
            case .blur(let radius): return radius > 0
            case .dropShadow: return true
            case .shadows(let shadows): return !shadows.isEmpty
            case .svgFilter: return true
            case .colorMatrix: return false
            }
        }
    }

    package var hasSVGFilter: Bool {
        filters.contains(where: \.isSVGFilter)
    }

    package var generatesPixelsWithoutInput: Bool {
        filters.contains { operation in
            if case .svgFilter(let graph) = operation {
                return graph.generatesPixelsWithoutInput
            }
            return false
        }
    }

    /// Returns the ordered color matrices when no spatial filter is present,
    /// preserving the single-pass color filter fast path.
    package var colorMatrices: [simd_float4x4]? {
        guard !hasSpatialFilters else { return nil }
        return filters.compactMap { operation in
            if case .colorMatrix(let matrix) = operation { return matrix }
            return nil
        }
    }

    /// Finite ceiling for spatial filter padding and offsets so extreme lengths
    /// (e.g. `blur(1e20px)` or `drop-shadow(1e308px 0px black)`) never overflow
    /// rect arithmetic into `Infinity` or `NaN`.
    private static let maxFilterExtent: Double = 1e7

    private static func isFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty
            && rect.minX.isFinite && rect.minY.isFinite
            && rect.width.isFinite && rect.height.isFinite
            && rect.maxX.isFinite && rect.maxY.isFinite
    }

    private static func clampedMargin(_ radius: Double, scale: Double) -> Double {
        guard radius > 0, !radius.isNaN, scale.isFinite, scale > 0 else { return 0 }
        let scaled = min(radius, maxFilterExtent) * scale
        return ceil(3 * min(scaled, maxFilterExtent))
    }

    private static func clampedOffset(_ delta: Double, scale: Double) -> Double? {
        guard delta.isFinite, scale.isFinite, scale > 0 else { return nil }
        let clamped = min(max(delta, -maxFilterExtent), maxFilterExtent) * scale
        return min(max(clamped, -maxFilterExtent), maxFilterExtent)
    }

    private static func forwardBounds(
        for bounds: CGRect,
        through filter: FilterOperation,
        scale: Double
    ) -> CGRect {
        guard isFiniteRect(bounds) else { return bounds }
        switch filter {
        case .colorMatrix:
            return bounds
        case .blur(let radius) where radius > 0:
            let margin = clampedMargin(radius, scale: scale)
            guard margin > 0 else { return bounds }
            let expanded = bounds.insetBy(dx: -margin, dy: -margin)
            return isFiniteRect(expanded) ? expanded : bounds
        case .blur:
            return bounds
        case .dropShadow, .shadows:
            var combined = bounds
            for shadow in filter.castShadows {
                guard shadow.color.w > 0,
                    let dx = clampedOffset(shadow.offset.width, scale: scale),
                    let dy = clampedOffset(shadow.offset.height, scale: scale)
                else { continue }
                let margin = clampedMargin(shadow.blur, scale: scale)
                let cast =
                    bounds
                    .offsetBy(dx: dx, dy: dy)
                    .insetBy(dx: -margin, dy: -margin)
                guard isFiniteRect(cast) else { continue }
                let union = combined.union(cast)
                if isFiniteRect(union) { combined = union }
            }
            return combined
        case .svgFilter(let graph):
            guard !graph.steps.isEmpty else { return bounds }
            let region = graph.resolvedRegion(for: bounds, userOrigin: bounds.origin, scale: scale)
            guard isFiniteRect(region) else { return bounds }
            let union = bounds.union(region)
            return isFiniteRect(union) ? union : bounds
        }
    }

    private static func backwardBounds(
        for output: CGRect,
        through filter: FilterOperation,
        referenceBox: CGRect,
        scale: Double
    ) -> CGRect {
        guard isFiniteRect(output) else { return output }
        switch filter {
        case .colorMatrix:
            return output
        case .blur(let radius) where radius > 0:
            let margin = clampedMargin(radius, scale: scale)
            guard margin > 0 else { return output }
            let expanded = output.insetBy(dx: -margin, dy: -margin)
            return isFiniteRect(expanded) ? expanded : output
        case .blur:
            return output
        case .dropShadow, .shadows:
            var combined = output
            for shadow in filter.castShadows {
                guard shadow.color.w > 0,
                    let dx = clampedOffset(shadow.offset.width, scale: scale),
                    let dy = clampedOffset(shadow.offset.height, scale: scale)
                else { continue }
                let margin = clampedMargin(shadow.blur, scale: scale)
                let extraX: Double = dx.rounded() == dx ? 0 : 1
                let extraY: Double = dy.rounded() == dy ? 0 : 1
                let shadowNeeded =
                    output
                    .offsetBy(dx: -dx, dy: -dy)
                    .insetBy(dx: -(margin + extraX), dy: -(margin + extraY))
                guard isFiniteRect(shadowNeeded) else { continue }
                let union = combined.union(shadowNeeded)
                if isFiniteRect(union) { combined = union }
            }
            return combined
        case .svgFilter(let graph):
            let expanded = graph.expandedInputBounds(for: output, referenceBox: referenceBox, scale: scale)
            return isFiniteRect(expanded) ? expanded : output
        }
    }

    private static func clampInterval(
        min rMin: Double,
        max rMax: Double,
        anchorMin aMin: Double,
        anchorMax aMax: Double,
        limit: Double
    ) -> (min: Double, max: Double) {
        let low = floor(rMin)
        let high = ceil(rMax)
        guard high - low > limit else { return (low, high) }
        let anchorLow = floor(aMin)
        let anchorHigh = ceil(aMax)
        let anchorSpan = anchorHigh - anchorLow
        guard anchorSpan < limit else { return (anchorLow, anchorLow + floor(limit)) }
        let budget = floor(limit - anchorSpan)
        let leftNeed = max(0, anchorLow - low)
        let rightNeed = max(0, high - anchorHigh)
        let half = floor(budget / 2)
        var left = min(leftNeed, half)
        let right = min(rightNeed, budget - left)
        if right < budget - left {
            left = min(leftNeed, budget - right)
        }
        return (anchorLow - left, anchorHigh + right)
    }

    private static func clamped(_ rect: CGRect, around anchor: CGRect, maximumDimension: Double) -> CGRect {
        let x = clampInterval(
            min: rect.minX,
            max: rect.maxX,
            anchorMin: anchor.minX,
            anchorMax: anchor.maxX,
            limit: maximumDimension
        )
        let y = clampInterval(
            min: rect.minY,
            max: rect.maxY,
            anchorMin: anchor.minY,
            anchorMax: anchor.maxY,
            limit: maximumDimension
        )
        return CGRect(x: x.min, y: y.min, width: x.max - x.min, height: y.max - y.min)
    }

    /// Expands local CSS ink bounds forward through spatial filters so blur
    /// halos and offset drop-shadows are never clipped by the group's surface.
    package func filterOutputBounds(for bounds: CGRect) -> CGRect {
        guard hasSpatialFilters, Self.isFiniteRect(bounds) else { return bounds }
        var current = bounds
        for filter in filters {
            current = Self.forwardBounds(for: current, through: filter, scale: 1)
        }
        return current
    }

    /// Expands a device-pixel output rectangle backward through spatial filters
    /// so every source pixel contributing to `output` is rasterized into the
    /// filter input surface. When `contentBounds` (in device pixels) is given,
    /// intermediate stages are intersected with the reachable content area so
    /// large blurs or offscreen shadows do not allocate empty padding. When
    /// `maximumDimension` is given, the result is clamped around `output` so
    /// neither side exceeds that limit.
    package func requiredInputBounds(
        for output: CGRect,
        contentBounds: CGRect? = nil,
        scale: Double,
        maximumDimension: Double? = nil
    ) -> CGRect {
        guard hasSpatialFilters, scale.isFinite, scale > 0, Self.isFiniteRect(output) else {
            return output
        }
        var required: CGRect
        if let contentBounds, Self.isFiniteRect(contentBounds) {
            var forward: [CGRect] = []
            forward.reserveCapacity(filters.count + 1)
            forward.append(contentBounds)
            for filter in filters {
                forward.append(Self.forwardBounds(for: forward.last!, through: filter, scale: scale))
            }

            var backward = output
            required = output
            for index in filters.indices.reversed() {
                let stageOutput = forward[index + 1].intersection(backward)
                if Self.isFiniteRect(stageOutput) {
                    required = required.union(stageOutput)
                }
                for shadow in filters[index].castShadows where shadow.color.w > 0 && shadow.blur > 0 {
                    guard let dx = Self.clampedOffset(shadow.offset.width, scale: scale),
                        let dy = Self.clampedOffset(shadow.offset.height, scale: scale)
                    else { continue }
                    let margin = Self.clampedMargin(shadow.blur, scale: scale)
                    let extraX = dx.rounded() == dx ? 0.0 : 1.0
                    let extraY = dy.rounded() == dy ? 0.0 : 1.0
                    let blurredInput = forward[index].insetBy(dx: -margin, dy: -margin)
                    let shiftedNeeded = backward.offsetBy(dx: -dx, dy: -dy).insetBy(dx: -extraX, dy: -extraY)
                    let intermediate = blurredInput.intersection(shiftedNeeded)
                    if Self.isFiniteRect(intermediate) {
                        required = required.union(intermediate)
                    }
                }
                backward = Self.backwardBounds(
                    for: backward,
                    through: filters[index],
                    referenceBox: contentBounds,
                    scale: scale
                )
            }
            let stageInput = forward[0].intersection(backward)
            if Self.isFiniteRect(stageInput) {
                required = required.union(stageInput)
            }
        } else {
            required = output
            for filter in filters.reversed() {
                required = Self.backwardBounds(
                    for: required,
                    through: filter,
                    referenceBox: output,
                    scale: scale
                )
            }
        }

        if let maximumDimension, maximumDimension.isFinite, maximumDimension >= 1 {
            required = Self.clamped(required, around: output, maximumDimension: maximumDimension)
        }
        return Self.isFiniteRect(required) ? required : output
    }

    package func offset(_ point: CGPoint, snappingFillYTo scale: Double? = nil) -> Self {
        guard needsRasterization || localBounds != nil || backdrop != nil else { return self }
        var moved = self
        if let mask {
            moved.mask?.bounds = mask.bounds.offsetBy(dx: point.x, dy: point.y)
            moved.mask?.clip = mask.clip.offsetBy(dx: point.x, dy: point.y)
            moved.mask?.commands = mask.commands.map { $0.offset(point, snappingFillYTo: scale) }
            moved.mask?.layers = mask.layers?.map { layer in
                var shifted = layer
                shifted.bounds = layer.bounds.offsetBy(dx: point.x, dy: point.y)
                shifted.clip = layer.clip.offsetBy(dx: point.x, dy: point.y)
                shifted.commands = layer.commands.map { $0.offset(point, snappingFillYTo: scale) }
                return shifted
            }
        }
        moved.clipShape = clipShape?.offset(point)
        moved.backdrop?.area = (backdrop?.area ?? .null).offsetBy(dx: point.x, dy: point.y)
        if let localBounds {
            moved.localBounds = localBounds.offsetBy(dx: point.x, dy: point.y)
        }
        let forward = Transform3D.translation(point.x, point.y)
        let backward = Transform3D.translation(-point.x, -point.y)
        if !transform.isIdentity {
            moved.transform = forward.concatenating(transform).concatenating(backward)
        }
        if let transformEffect {
            moved.transformEffect = { time in
                let frame = transformEffect(time)
                let shifted =
                    frame.transform.isIdentity
                    ? Transform3D.identity
                    : forward.concatenating(frame.transform).concatenating(backward)
                return TransformFrame(transform: shifted, needsFrame: frame.needsFrame, wake: frame.wake)
            }
        }
        return moved
    }

    public init(opacity: Double) {
        self.init(opacity: opacity, filters: [])
    }

    package init(opacity: Double, filters: [FilterOperation], opacityEffect: OpacityEffect? = nil) {
        self.opacity = min(1, max(0, opacity))
        self.opacityEffect = opacityEffect
        self.filters = filters
    }
}

/// Filters for the pixels behind a rounded rectangle in the group's local CSS coordinates. The blur
/// mirrors the pixels at the edges of the area.
package struct BackdropFilter: Sendable {
    package var area: CGRect
    package let radii: CornerRadii
    package let filters: [FilterOperation]

    package init(area: CGRect, radii: CornerRadii, filters: [FilterOperation]) {
        self.area = area
        self.radii = radii.fitted(to: area.size)
        self.filters = filters
    }
}

/// Compositing operator between mask layers (CSS Masking 1 §7.10).
package enum MaskComposite: Sendable, Equatable {
    case add
    case subtract
    case intersect
    case exclude
}

/// Alpha coverage painted by commands in the group's local CSS coordinates.
package struct GroupMask: Sendable {
    package struct Layer: Sendable {
        package var commands: [DrawCommand]
        package var bounds: CGRect
        package var clip: CGRect
        package var isLuminance: Bool
        package var composite: MaskComposite

        package init(
            commands: [DrawCommand],
            bounds: CGRect,
            clip: CGRect,
            isLuminance: Bool = false,
            composite: MaskComposite = .add
        ) {
            self.commands = commands
            self.bounds = bounds
            self.clip = clip
            self.isLuminance = isLuminance
            self.composite = composite
        }

        package var clippedCommands: [DrawCommand] {
            clip.isNull || clip.isEmpty || commands.isEmpty
                ? []
                : [.clip(clip, radii: .zero)] + commands + [.restore]
        }
    }

    package var commands: [DrawCommand]
    package var bounds: CGRect
    package var clip: CGRect
    /// The inline fragment whose text supplies the commands once its lines are complete.
    package var fragment: Int?
    /// Per-layer mask entries in bottom-to-top compositing order. When non-nil,
    /// rendering rasterizes each layer separately, applies luminance conversion
    /// when requested, and composites them using each layer's operator.
    package var layers: [Layer]?

    package init(
        commands: [DrawCommand],
        bounds: CGRect,
        clip: CGRect,
        fragment: Int? = nil,
        layers: [Layer]? = nil
    ) {
        self.commands = commands
        self.bounds = bounds
        self.clip = clip
        self.fragment = fragment
        self.layers = layers
    }

    package var clippedCommands: [DrawCommand] { [.clip(clip, radii: .zero)] + commands + [.restore] }
}

/// Only the compositor samples the media clock. No DOM or script state crosses threads.
public typealias VideoFrameProvider = @Sendable (ContinuousClock.Instant) -> (image: CGImage?, playing: Bool)

/// Sampling for a raster image as it is painted into its destination rectangle.
public enum BitmapSampling: Sendable {
    case auto
    /// Automatic sampling of a fractional rectangle in source pixel coordinates.
    case cropped(CGRect)
    case crispEdges
    case pixelated
    case video(VideoFrameProvider)
    /// A transient frame can scale directly on the GPU instead of building CPU mip levels.
    case linear
}

/// Stroke parameters for HTML text rendered with `-webkit-text-stroke` and `paint-order`.
public struct TextStroke: Hashable, Sendable {
    public let width: Double
    public let color: Color
    /// When `true` (`paint-order: stroke fill`), the stroke is painted beneath the fill.
    public let strokeFirst: Bool

    public init(width: Double, color: Color, strokeFirst: Bool = false) {
        self.width = width
        self.color = color
        self.strokeFirst = strokeFirst
    }
}

/// CSS pixels from the top left. Text origins specify the baseline.
/// CTFont is immutable and safe to share across queues. The SDK does not
/// declare it Sendable. Text layout objects are local to the renderer.
public enum DrawCommand: Sendable {
    case fill(CGRect, Color, radii: CornerRadii)
    case stroke(CGRect, Color, width: Double, radii: CornerRadii)
    case shadow(BoxShadow)
    case text(String, CTFont, Color, origin: CGPoint, spacing: TextSpacing)
    case strokedText(String, CTFont, Color, origin: CGPoint, spacing: TextSpacing, stroke: TextStroke)
    case image(CGImage, CGRect, sampling: BitmapSampling = .auto)
    case tile(CGImage, CGRect, pattern: TilePattern, sampling: BitmapSampling = .auto)
    case gradient(Gradient, CGRect)
    case clip(CGRect, radii: CornerRadii)
    case clipOut(CGRect, radii: CornerRadii)
    case restore
    /// Paint children into an isolated surface, then composite that surface once.
    /// Bounds are in CSS pixels and conservatively include every child’s ink.
    case group(bounds: CGRect, effects: GroupEffects, commands: [DrawCommand])
}

extension DrawCommand {
    public static func fill(_ rect: CGRect, _ color: Color, radius: Double) -> Self {
        .fill(rect, color, radii: CornerRadii(radius).fitted(to: rect.size))
    }

    public static func stroke(_ rect: CGRect, _ color: Color, width: Double, radius: Double) -> Self {
        .stroke(rect, color, width: width, radii: CornerRadii(radius).fitted(to: rect.size))
    }

    public static func clip(_ rect: CGRect, radius: Double) -> Self {
        .clip(rect, radii: CornerRadii(radius).fitted(to: rect.size))
    }

    /// Use the same conservative baseline test for retained and newly painted
    /// lines. Computing exact ink bounds here would shape all offscreen text.
    package func intersectsVertically(_ area: CGRect) -> Bool {
        if case .text(_, let font, _, let point, _) = self {
            let outset = CTFontGetSize(font) * 2
            return point.y >= area.minY - outset && point.y <= area.maxY + outset
        }
        if case .strokedText(_, let font, _, let point, _, let stroke) = self {
            let outset = CTFontGetSize(font) * 2 + stroke.width
            return point.y >= area.minY - outset && point.y <= area.maxY + outset
        }
        if case .group(_, let effects, _) = self,
            effects.transformEffect != nil || effects.hasDescendantTransformEffect
        {
            return true
        }
        // Keep every clip and restore, even when all its children are culled.
        guard let bounds = paintBounds else { return true }
        return bounds.minY <= area.maxY && bounds.maxY >= area.minY
    }

    /// Whether a group filters the pixels that are already on the target.
    package static func hasBackdropFilter(in commands: [DrawCommand]) -> Bool {
        commands.contains { command in
            guard case .group(_, let effects, let children) = command else { return false }
            return effects.backdrop != nil || hasBackdropFilter(in: children)
        }
    }

    package static func hasTransformEffect(in commands: [DrawCommand]) -> Bool {
        for command in commands {
            if case .group(_, let effects, _) = command,
                effects.transformEffect != nil || effects.hasDescendantTransformEffect
            {
                return true
            }
        }
        return false
    }

    /// Conservative ink bounds used to limit transient compositing surfaces.
    private var paintBounds: CGRect? {
        switch self {
        case .fill(let rect, _, _), .stroke(let rect, _, _, _), .image(_, let rect, _),
            .tile(_, let rect, _, _), .gradient(_, let rect):
            return rect
        case .shadow(let shadow):
            if shadow.inset { return shadow.box }
            let margin = shadow.blur * 1.5
            return shadow.silhouette.insetBy(dx: -margin, dy: -margin)
        case .text(let text, let font, _, let origin, let spacing):
            let attributed = attributedText(text, font: font, spacing: spacing)
            let line = CTLineCreateWithAttributedString(attributed)
            return textBounds(line, at: origin).insetBy(dx: -1, dy: -1)
        case .strokedText(let text, let font, _, let origin, let spacing, let stroke):
            let attributed = attributedText(text, font: font, spacing: spacing)
            let line = CTLineCreateWithAttributedString(attributed)
            let pad = 1 + stroke.width * 0.5
            return textBounds(line, at: origin).insetBy(dx: -pad, dy: -pad)
        case .group(let bounds, _, _):
            return bounds
        case .clip, .clipOut, .restore:
            return nil
        }
    }

    package static func paintBounds(of commands: [DrawCommand]) -> CGRect? {
        var clips: [CGRect] = []
        var result: CGRect?
        for command in commands {
            switch command {
            case .clip(let rect, _):
                clips.append(clips.last?.intersection(rect) ?? rect)
            case .clipOut:
                clips.append(clips.last ?? .infinite)
            case .restore:
                _ = clips.popLast()
            default:
                guard let unbounded = command.paintBounds else { continue }
                let bounds = clips.last?.intersection(unbounded) ?? unbounded
                guard !bounds.isEmpty, !bounds.isNull else { continue }
                result = result.map { $0.union(bounds) } ?? bounds
            }
        }
        return result
    }

    package func offset(_ point: CGPoint, snappingFillYTo scale: Double? = nil) -> DrawCommand {
        func move(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: point.x, dy: point.y) }
        switch self {
        case .fill(let rect, let color, let radii):
            var target = move(rect)
            if let scale { target.origin.y = target.origin.y.snapped(to: scale) }
            return .fill(target, color, radii: radii)
        case .stroke(let rect, let color, let width, let radii):
            return .stroke(move(rect), color, width: width, radii: radii)
        case .clip(let rect, let radii): return .clip(move(rect), radii: radii)
        case .clipOut(let rect, let radii): return .clipOut(move(rect), radii: radii)
        case .shadow(var shadow):
            shadow.box = move(shadow.box)
            return .shadow(shadow)
        case .image(let image, let rect, let sampling): return .image(image, move(rect), sampling: sampling)
        case .tile(let image, let rect, let pattern, let sampling):
            var target = move(rect)
            if let scale { target.origin.y = target.origin.y.snapped(to: scale) }
            return .tile(image, target, pattern: pattern, sampling: sampling)
        case .gradient(let gradient, let rect): return .gradient(gradient, move(rect))
        case .text(let text, let font, let color, let origin, let spacing):
            return .text(
                text,
                font,
                color,
                origin: CGPoint(x: origin.x + point.x, y: origin.y + point.y),
                spacing: spacing
            )
        case .strokedText(let text, let font, let color, let origin, let spacing, let stroke):
            return .strokedText(
                text,
                font,
                color,
                origin: CGPoint(x: origin.x + point.x, y: origin.y + point.y),
                spacing: spacing,
                stroke: stroke
            )
        case .group(let bounds, let effects, let commands):
            return .group(
                bounds: move(bounds),
                effects: effects.offset(point, snappingFillYTo: scale),
                commands: commands.map { $0.offset(point, snappingFillYTo: scale) }
            )
        case .restore: return .restore
        }
    }

    /// Offsets and recolors a silhouette command (`.text` or `.fill`) to paint
    /// an unblurred shadow directly onto the destination surface.
    package func asShadow(_ shadow: CastShadow) -> DrawCommand {
        let delta = CGPoint(x: shadow.offset.width, y: shadow.offset.height)
        switch self {
        case .text(let text, let font, _, let origin, let spacing):
            return .text(
                text,
                font,
                shadow.color,
                origin: CGPoint(x: origin.x + delta.x, y: origin.y + delta.y),
                spacing: spacing
            )
        case .strokedText(let text, let font, let color, let origin, let spacing, let stroke):
            let fill = color.w > 0 ? shadow.color : color
            let shadowStroke = TextStroke(
                width: stroke.width,
                color: shadow.color,
                strokeFirst: stroke.strokeFirst
            )
            return .strokedText(
                text,
                font,
                fill,
                origin: CGPoint(x: origin.x + delta.x, y: origin.y + delta.y),
                spacing: spacing,
                stroke: shadowStroke
            )
        case .fill(let rect, _, let radii):
            return .fill(rect.offsetBy(dx: delta.x, dy: delta.y), shadow.color, radii: radii)
        default:
            return self.offset(delta)
        }
    }
}

/// The border box clips an outer shadow. The padding box clips an inset shadow.
/// Spread and offset only change the silhouette that casts the shadow.
public struct BoxShadow: Hashable, Sendable {
    public var box: CGRect
    public let color: Color
    public let radii: CornerRadii
    public let blur: Double
    public let offset: CGSize
    public let spread: Double
    public let inset: Bool
    package var coveredByOpaqueBackground = false

    public init(
        _ box: CGRect,
        color: Color,
        radii: CornerRadii = .zero,
        blur: Double = 0,
        offset: CGSize = .zero,
        spread: Double = 0,
        inset: Bool = false
    ) {
        self.box = box
        self.color = color
        self.radii = radii.fitted(to: box.size)
        self.blur = max(0, blur)
        self.offset = offset
        self.spread = spread
        self.inset = inset
    }

    public var silhouette: CGRect {
        let amount = inset ? -spread : spread
        return CGRect(
            x: box.minX - amount + offset.width,
            y: box.minY - amount + offset.height,
            width: max(0, box.width + 2 * amount),
            height: max(0, box.height + 2 * amount)
        )
    }

    package var silhouetteRadii: CornerRadii {
        radii.spreading(inset ? -spread : spread, from: box.size, to: silhouette.size)
    }
}

/// The painted size of one tile and the distance to the next tile on each axis.
public struct TilePattern: Sendable {
    public let size: CGSize
    public let step: CGSize

    public var isValid: Bool {
        size.width > 0 && size.height > 0 && step.width >= size.width && step.height >= size.height
            && step.width.isFinite && step.height.isFinite
    }

    public init(size: CGSize, spacing: CGSize = .zero) {
        self.size = size
        step = CGSize(width: size.width + spacing.width, height: size.height + spacing.height)
    }
}

/// Gradient coordinates are local to the paint box. Stops carry premultiplied
/// colors so interpolating through transparent black preserves the visible hue.
public struct Gradient: Sendable {
    public let origin: SIMD2<Double>
    public let direction: SIMD2<Double>?
    public let repeating: Bool
    /// Ratio of horizontal to vertical radius for elliptical gradients.
    public let aspectRatio: Double
    /// Background tiling is independent of repetition within a gradient.
    public let pattern: TilePattern?
    public let stops: [(offset: Double, color: Color)]
    /// Start angle in turns (`0` = north / 12 o'clock, clockwise) for conic gradients; `nil` otherwise.
    public let conicStartAngle: Double?

    public init?(
        origin: SIMD2<Double>,
        direction: SIMD2<Double>? = nil,
        repeating: Bool,
        stops: [(Double, Color)],
        aspectRatio: Double = 1,
        pattern: TilePattern? = nil,
        conicStartAngle: Double? = nil
    ) {
        guard pattern?.isValid != false, aspectRatio.isFinite && aspectRatio > 0,
            stops.count >= 2, origin.x.isFinite, origin.y.isFinite,
            conicStartAngle?.isFinite != false,
            conicStartAngle == nil || direction == nil,
            stops.allSatisfy({ $0.0.isFinite })
        else { return nil }
        self.origin = origin
        self.direction = direction
        self.repeating = repeating
        self.aspectRatio = aspectRatio
        self.pattern = pattern
        self.stops = stops
        self.conicStartAngle = conicStartAngle
    }
}
