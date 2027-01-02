import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal
import QuartzCore
import Synchronization
import os
import simd

/// Errors raised while rasterizing a display list or moving pixels through Metal.
public enum RenderingError: Error, LocalizedError, Sendable {
    case invalidScale(Double)
    case invalidCanvasSize(CGSize)
    case bitmapContextCreationFailed
    case imageCreationFailed
    case metalUnavailable
    case commandQueueCreationFailed
    case shaderCompilationFailed(String)
    case pipelineCreationFailed(String)
    case textureCreationFailed
    case bufferCreationFailed
    case commandBufferCreationFailed
    case renderPassCreationFailed
    case groupLimitExceeded(CGSize)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidScale(let scale):
            "The rendering scale must be finite and greater than zero. Got \(scale)."
        case .invalidCanvasSize(let size):
            "The canvas size must be finite and non-negative. Got \(size)."
        case .bitmapContextCreationFailed: "Unable to create an RGBA bitmap context."
        case .imageCreationFailed: "Unable to create a CGImage from the rendered pixels."
        case .metalUnavailable: "No Metal device is available on this Mac."
        case .commandQueueCreationFailed: "Unable to create a Metal command queue."
        case .shaderCompilationFailed(let message): "Metal shader compilation failed. \(message)"
        case .pipelineCreationFailed(let message): "Metal pipeline creation failed. \(message)"
        case .textureCreationFailed: "Unable to allocate a Metal texture."
        case .bufferCreationFailed: "Unable to allocate a Metal readback buffer."
        case .commandBufferCreationFailed: "Unable to create a Metal command buffer."
        case .renderPassCreationFailed: "Unable to configure a Metal render pass."
        case .groupLimitExceeded(let size):
            "The compositing group exceeds the texture dimensions. Got \(size)."
        case .commandFailed(let message): "Metal command execution failed. \(message)"
        }
    }
}

/// A deterministic CPU renderer used by unit tests and as the correctness oracle
/// for the Metal compositor. Coordinates are CSS pixels with a top-left origin.
public enum SoftwareRenderer {
    /// Renders a display list into a standard sRGB, premultiplied-RGBA image.
    public static func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
        try renderSampled(list.sampled(at: .now).list, scale: scale)
    }

    package static func renderSampled(_ list: DisplayList, scale: Double) throws -> CGImage {
        try rasterize(list, scale: scale).makeImage()
    }

    static func rasterize(_ list: DisplayList, scale: Double) throws -> Raster {
        let (width, height) = try rasterDimensions(size: list.size, scale: scale, requiresTexture: false)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        return try SoftwarePass(scale: scale).rasterize(
            list.commands,
            in: bounds,
            enforceTextureLimit: false
        )
    }

    static func bitmap(
        in bounds: CGRect,
        scale: Double,
        enforceTextureLimit: Bool = true,
        paint: (CGContext) throws -> Void
    ) throws -> Raster {
        guard bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
            bounds.width >= 1, bounds.height >= 1
        else {
            throw RenderingError.invalidCanvasSize(bounds.size)
        }
        if enforceTextureLimit {
            guard bounds.width <= RenderLimits.maximumDimension,
                bounds.height <= RenderLimits.maximumDimension
            else {
                throw RenderingError.groupLimitExceeded(bounds.size)
            }
        }
        guard let width = Int(exactly: bounds.width.rounded(.down)),
            let height = Int(exactly: bounds.height.rounded(.down)),
            DecodedImage.canRepresentRGBA(width: width, height: height)
        else {
            throw RenderingError.invalidCanvasSize(bounds.size)
        }
        var pixels = Data(count: try checkedByteCount(width: width, height: height))

        try pixels.withUnsafeMutableBytes { bytes in
            guard
                let context = CGContext(
                    data: bytes.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: RenderLimits.bitsPerComponent,
                    bytesPerRow: width * RenderLimits.bytesPerPixel,
                    space: RenderLimits.colorSpace,
                    bitmapInfo: RenderLimits.bitmapInfo.rawValue
                )
            else {
                throw RenderingError.bitmapContextCreationFailed
            }

            // Core Graphics bitmaps use a bottom-left origin. Browser geometry does not.
            context.translateBy(x: -bounds.minX, y: bounds.maxY)
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            context.configureTextRasterization()
            try paint(context)
        }

        return Raster(width: width, height: height, pixels: pixels)
    }
}

final class SoftwarePass {
    let scale: Double
    private var glyphMask = GlyphMask()
    private let images = ImageResourceCache<CGImage>()

    init(scale: Double) { self.scale = scale }

    func rasterize(
        _ commands: [DrawCommand],
        in bounds: CGRect,
        plainLayer: Bool = false,
        enforceTextureLimit: Bool = true
    ) throws -> Raster {
        try SoftwareRenderer.bitmap(
            in: bounds,
            scale: scale,
            enforceTextureLimit: enforceTextureLimit
        ) { context in
            try paint(commands, in: context, bitmapOrigin: bounds.origin, plainLayer: plainLayer)
        }
    }

    func paint(
        _ commands: [DrawCommand],
        in context: CGContext,
        bitmapOrigin: CGPoint?,
        plainLayer: Bool = false
    ) throws {
        var clips: [BitmapClip] = []
        var opaque = false
        var contextDirty = true
        var cachedClipCSS: CGRect?
        var cachedClipPixels: CGRect?
        func currentClipCSS() -> CGRect {
            if let cachedClipCSS { return cachedClipCSS }
            let box = context.boundingBoxOfClipPath
            cachedClipCSS = box
            return box
        }
        func currentClipPixels() -> CGRect {
            if let cachedClipPixels { return cachedClipPixels }
            let box = pixelRect(currentClipCSS(), scale: scale).integral
            cachedClipPixels = box
            return box
        }
        defer {
            for _ in clips { context.restoreGState() }
        }

        for command in DrawCommand.exposingBackdrops(in: commands) {
            let isolated = command.isolatedText(
                underIntegralClip: bitmapOrigin != nil && clips.allSatisfy { $0 == .integral }
                    ? currentClipCSS() : nil
            )
            switch isolated ?? command {
            case .fill(let rect, let color, let radii):
                context.saveGState()
                context.setFillColor(color.cgColor)
                context.addPath(radii.path(in: rect))
                context.fillPath()
                context.restoreGState()
                contextDirty = true
                // Source-over preserves opacity for the rest of this pass. Isolated
                // layers start their own pass and must establish it independently.
                if !opaque, bitmapOrigin != nil, clips.isEmpty, color.w == 1, radii == .zero,
                    rect.contains(currentClipCSS())
                {
                    opaque = true
                }

            case .stroke(let rect, let color, let width, let radii):
                guard width > 0 else { continue }
                context.saveGState()
                // The inner boundary of an elliptical border is another
                // ellipse with reduced axes, not a constant-distance stroke.
                context.addPath(radii.path(in: rect))
                if 2 * width < min(rect.width, rect.height) {
                    let inner = rect.insetBy(dx: width, dy: width)
                    context.addPath(radii.inset(from: rect, to: inner).path(in: inner))
                }
                context.setFillColor(color.cgColor)
                context.fillPath(using: .evenOdd)
                context.restoreGState()
                contextDirty = true

            case .shadow(let shadow):
                let clip = pixelRect(currentClipCSS(), scale: scale)
                guard let tile = try ShadowRaster(shadow, scale: scale, clip: clip) else { continue }
                // Direct bitmap access would bypass a transparency layer.
                if let bitmapOrigin, clips.allSatisfy({ $0 == .integral }),
                    tile.composite(into: context, origin: bitmapOrigin)
                {
                    contextDirty = true
                    continue
                }
                let rect = pixelRect(tile.bounds, scale: 1 / scale)
                let image = try tile.raster.makeImage()
                withFlippedRect(rect, in: context) {
                    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                }
                contextDirty = true

            case .text(let string, let font, let color, let origin, let spacing):
                let text = glyphMask.makeGlyphLine(
                    string,
                    font: font,
                    color: color,
                    origin: origin,
                    spacing: spacing,
                    scale: scale
                )
                if let bitmapOrigin, text.canUseMask,
                    glyphMask.composite(
                        text,
                        into: context,
                        origin: bitmapOrigin,
                        clips: clips,
                        clipPixels: currentClipPixels(),
                        needsFlush: &contextDirty,
                        checkOpacity: !opaque && !plainLayer && isolated == nil,
                        isolated: isolated != nil
                    )
                {
                    continue
                }
                text.draw(in: context)
                contextDirty = true

            case .strokedText(let string, let font, let color, let origin, let spacing, let stroke):
                let text = glyphMask.makeGlyphLine(
                    string,
                    font: font,
                    color: color,
                    origin: origin,
                    spacing: spacing,
                    scale: scale,
                    stroke: stroke
                )
                text.draw(in: context)
                contextDirty = true

            case .tile(let image, let rect, let pattern, let sampling):
                guard pattern.isValid else { continue }
                let size = CGSize(width: pattern.size.width * scale, height: pattern.size.height * scale)
                let plan = ImageSampling.plan(for: image, to: size, sampling: sampling)
                let sampled = try images.resource(for: image, preparation: plan.preparation) {
                    try $0?.makeImage() ?? image
                }
                if pattern.step == pattern.size, size.width.rounded() == size.width,
                    size.height.rounded() == size.height,
                    CGFloat(sampled.width) == size.width,
                    CGFloat(sampled.height) == size.height
                {
                    withFlippedRect(rect, clip: rect, in: context) {
                        context.interpolationQuality = .none
                        context.draw(sampled, in: CGRect(origin: .zero, size: pattern.size), byTiling: true)
                    }
                } else {
                    let raster = try ImageSampling.raster(of: sampled)
                    try raster.pixels.withUnsafeBytes { bytes in
                        let pixels = bytes.bindMemory(to: SIMD4<UInt8>.self)
                        let useNearest = plan.filter == .nearest
                        try paintPattern(pattern, rect: rect, in: context) { point in
                            let u = point.x / pattern.size.width
                            let v = point.y / pattern.size.height
                            if useNearest {
                                let x = min(raster.width - 1, Int(u * Double(raster.width)))
                                let y = min(raster.height - 1, Int(v * Double(raster.height)))
                                return Color(pixels[y * raster.width + x]) / 255
                            }
                            return sampleBilinear(
                                pixels: pixels,
                                width: raster.width,
                                height: raster.height,
                                u: u,
                                v: v
                            )
                        }
                    }
                }
                contextDirty = true

            case .gradient(let gradient, let rect):
                try paintGradient(gradient, rect: rect, in: context)
                contextDirty = true

            case .image(let image, let rect, let sampling):
                let size = CGSize(width: rect.width * scale, height: rect.height * scale)
                let plan = ImageSampling.plan(for: image, to: size, sampling: sampling)
                let sampled = try images.resource(for: image, preparation: plan.preparation) {
                    try $0?.makeImage() ?? image
                }
                // CGImage coordinates are y-up. Isolate their transform from browser coordinates.
                withFlippedRect(rect, in: context) {
                    context.interpolationQuality =
                        switch plan.filter {
                        case .automatic: .high
                        case .nearest: .none
                        case .linear: .low
                        }
                    context.draw(sampled, in: CGRect(origin: .zero, size: rect.size))
                }
                contextDirty = true

            case .clipOut(let rect, let radii):
                context.saveGState()
                context.addRect(currentClipCSS().integral)
                context.addPath(radii.path(in: rect))
                context.clip(using: .evenOdd)
                clips.append(.exclusion)
                cachedClipCSS = nil
                cachedClipPixels = nil

            case .clip(let rect, let radii):
                context.saveGState()
                context.addPath(radii.path(in: rect))
                context.clip()
                let deviceRect = pixelRect(rect, scale: scale)
                clips.append(BitmapClip(deviceRect, radii: radii.scaled(by: scale)))
                cachedClipCSS = nil
                cachedClipPixels = nil

            case .restore:
                if clips.popLast() != nil {
                    context.restoreGState()
                    cachedClipCSS = nil
                    cachedClipPixels = nil
                }

            case .group(let bounds, var effects, let commands):
                let visible = bounds.intersection(currentClipCSS())
                guard effects.opacity > 0, !visible.isEmpty, !visible.isNull else { continue }
                if let direct = effects.directShadows(for: commands) {
                    let origin = clips.allSatisfy({ $0 == .integral }) ? bitmapOrigin : nil
                    for shadow in direct where shadow.color.w > 0 {
                        let replayed = commands.map { $0.asShadow(shadow) }
                        try paint(replayed, in: context, bitmapOrigin: origin, plainLayer: plainLayer)
                    }
                    contextDirty = true
                    continue
                }
                contextDirty = true
                // The outer clip applies fractional coverage once, at composite time.
                let allocation = pixelRect(visible, scale: scale).integral
                guard allocation.width > 0, allocation.height > 0,
                    allocation.width.isFinite, allocation.height.isFinite
                else { continue }
                if effects.backdrop != nil {
                    if let bitmapOrigin,
                        try paintBackdrop(
                            of: effects,
                            commands: commands,
                            in: allocation,
                            over: context,
                            at: bitmapOrigin
                        )
                    {
                        continue
                    }
                    effects.removeBackdrop()
                }
                if effects.blendMode != .normal, let bitmapOrigin {
                    try blend(
                        command,
                        in: allocation,
                        over: context,
                        at: allocation.offsetBy(dx: -bitmapOrigin.x, dy: -bitmapOrigin.y).origin,
                        coversPixels: clips.allSatisfy { $0 == .integral }
                    )
                    continue
                }
                context.saveGState()
                defer { context.restoreGState() }
                let rect = pixelRect(allocation, scale: 1 / scale)
                context.setAlpha(effects.opacity)
                if effects.needsRasterization, let affine = effects.transform.affine, !effects.preserves3D,
                    !effects.hidesBackface
                {
                    // Singular transforms (e.g. scale(0) or rotateY(90deg) without perspective)
                    // collapse the layer to zero area.
                    guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else { continue }
                    let inverted = affine.inverted()
                    guard inverted.a.isFinite, inverted.b.isFinite, inverted.c.isFinite,
                        inverted.d.isFinite, inverted.tx.isFinite, inverted.ty.isFinite
                    else { continue }
                    guard var contentBounds = DrawCommand.paintBounds(of: commands) else { continue }
                    contentBounds = effects.filterOutputBounds(for: contentBounds)
                    contentBounds = effects.covered(contentBounds)
                    guard !contentBounds.isEmpty, !contentBounds.isNull else { continue }
                    // Resolve coverage in the element's own coordinate space,
                    // then transform the masked result about its origin.
                    let local = contentBounds.intersection(rect.applying(inverted))
                    guard !local.isEmpty, !local.isNull else { continue }
                    guard let fitted = fittedRasterScale(for: affine, localBounds: local) else { continue }
                    let sourceScale = fitted.scale
                    let source = fitted.source
                    let pass = sourceScale == scale ? self : SoftwarePass(scale: sourceScale)
                    let layer = try pass.rasterizeFiltered(commands, in: source, effects: effects)
                    let image = try layer.makeImage()
                    let coverage = try effects.mask.map {
                        try pass.rasterizeMask($0, in: source)
                    }
                    context.concatenate(affine)
                    context.clip(to: effects.clipShape)
                    let area = pixelRect(source, scale: 1 / sourceScale)
                    withFlippedRect(area, in: context) {
                        let target = CGRect(origin: .zero, size: area.size)
                        if let coverage { context.clip(to: target, mask: coverage) }
                        context.draw(image, in: target)
                    }
                } else if effects.needsRasterization {
                    // Each plane applies its own opacity.
                    context.setAlpha(1)
                    let planes = Plane3D.depthSorted(Plane3D.collect(from: commands, effects: effects))
                    if planes.contains(where: { $0.effects.blendMode != .normal }) {
                        // A blended plane mixes only with the planes behind it in this context.
                        let layer = try SoftwareRenderer.bitmap(in: allocation, scale: scale) { surface in
                            for plane in planes {
                                try blend(plane, visible: visible, over: surface, at: allocation.origin)
                            }
                        }
                        let image = try layer.makeImage()
                        withFlippedRect(rect, in: context) {
                            context.interpolationQuality = .none
                            context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                        }
                        continue
                    }
                    for plane in planes {
                        try paint(plane, visible: visible, in: context)
                    }
                } else if !effects.hasSpatialFilters && (effects.colorMatrices?.isEmpty ?? false)
                    && !effects.isPlainLayer && !commands.contains(where: \.isBlended)
                {
                    context.clip(to: rect)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    defer { context.endTransparencyLayer() }
                    try paint(commands, in: context, bitmapOrigin: nil)
                } else if effects.hasSpatialFilters {
                    let layer = try rasterizeFiltered(commands, in: allocation, effects: effects)
                    if let bitmapOrigin, clips.allSatisfy({ $0 == .integral }) {
                        let position = allocation.offsetBy(dx: -bitmapOrigin.x, dy: -bitmapOrigin.y).origin
                        let opacityOnly = GroupEffects(opacity: effects.opacity)
                        if layer.composite(into: context, at: position, blend: opacityOnly.blend) { continue }
                    }
                    let image = try layer.makeImage()
                    withFlippedRect(rect, in: context) {
                        context.interpolationQuality = .none
                        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                    }
                } else {
                    var layer = try rasterize(commands, in: allocation, plainLayer: effects.isPlainLayer)
                    if let bitmapOrigin, clips.allSatisfy({ $0 == .integral }) {
                        let position = allocation.offsetBy(dx: -bitmapOrigin.x, dy: -bitmapOrigin.y).origin
                        if layer.composite(into: context, at: position, blend: effects.blend) { continue }
                    }
                    if !effects.filters.isEmpty { layer.apply(effects, scale: scale) }
                    let image = try layer.makeImage()
                    withFlippedRect(rect, in: context) {
                        context.interpolationQuality = .none
                        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                    }
                }
            }
        }
    }

    private func rasterizeFiltered(
        _ commands: [DrawCommand],
        in target: CGRect,
        effects: GroupEffects
    ) throws -> Raster {
        if effects.hasSpatialFilters {
            let contentBounds = DrawCommand.paintBounds(of: commands).map {
                pixelRect($0, scale: scale).integral
            }
            let input: CGRect
            if let contentBounds, !contentBounds.isEmpty, !contentBounds.isNull {
                input =
                    effects.requiredInputBounds(
                        for: target,
                        contentBounds: contentBounds,
                        scale: scale,
                        maximumDimension: RenderLimits.maximumDimension
                    ).integral
            } else {
                input = target
            }
            var layer = try rasterize(commands, in: input)
            layer.applyFilters(
                effects.filters,
                scale: scale,
                surfaceBounds: input,
                referenceBox: contentBounds ?? target
            )
            return input == target ? layer : layer.cropped(from: input, to: target)
        }
        var layer = try rasterize(commands, in: target)
        if !effects.filters.isEmpty { layer.apply(effects, scale: scale) }
        return layer
    }

    /// Mixes a group with the bitmap below it. Core Graphics has different formulas for some modes.
    private func blend(
        _ group: DrawCommand,
        in bounds: CGRect,
        over context: CGContext,
        at position: CGPoint,
        coversPixels: Bool
    ) throws {
        guard case .group(let frame, var effects, let commands) = group else { return }
        let mode = effects.blendMode
        effects.blendMode = .normal
        effects.removeBackdrop()
        var layer = try rasterize([.group(bounds: frame, effects: effects, commands: commands)], in: bounds)
        if coversPixels, layer.composite(into: context, at: position, blend: mode.mix) { return }
        // Replacing the pixels applies the partial coverage of the clip once.
        layer.mix(over: context, at: position, blend: mode.mix)
        let image = try layer.makeImage()
        context.saveGState()
        defer { context.restoreGState() }
        context.setBlendMode(.copy)
        let area = pixelRect(bounds, scale: 1 / scale)
        withFlippedRect(area, in: context) {
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(origin: .zero, size: area.size))
        }
    }

    private func rasterizeMask(_ mask: GroupMask, in bounds: CGRect) throws -> CGImage {
        guard let layers = mask.layers, !layers.isEmpty else {
            return try rasterize(mask.clippedCommands, in: bounds).makeImage()
        }
        var accumulated = try rasterizeMaskLayer(layers[0], in: bounds)
        for layer in layers.dropFirst() {
            let source = try rasterizeMaskLayer(layer, in: bounds)
            accumulated.compositeMask(source, using: layer.composite)
        }
        return try accumulated.makeImage()
    }

    private func rasterizeMaskLayer(_ layer: GroupMask.Layer, in bounds: CGRect) throws -> Raster {
        let commands = layer.clippedCommands
        guard !commands.isEmpty else {
            return try SoftwareRenderer.bitmap(in: bounds, scale: scale) { _ in }
        }
        var raster = try rasterize(commands, in: bounds)
        if layer.isLuminance { raster.convertToLuminanceMask() }
        return raster
    }

    /// Applies the mask and the clipping shape before a projective transform resamples the layer.
    private func applyCoverage(of effects: GroupEffects, to layer: inout Raster, in bounds: CGRect) throws {
        guard effects.mask != nil || effects.clipShape != nil else { return }
        let image = try layer.makeImage()
        let coverage = try effects.mask.map { try rasterizeMask($0, in: bounds) }
        layer = try SoftwareRenderer.bitmap(in: bounds, scale: scale) { context in
            context.clip(to: effects.clipShape)
            let area = pixelRect(bounds, scale: 1 / scale)
            withFlippedRect(area, in: context) {
                let target = CGRect(origin: .zero, size: area.size)
                if let coverage { context.clip(to: target, mask: coverage) }
                context.interpolationQuality = .none
                context.draw(image, in: target)
            }
        }
    }

    /// Paints a plane onto a surface that starts at the given device pixel.
    private func blend(
        _ plane: Plane3D,
        visible: CGRect,
        over surface: CGContext,
        at origin: CGPoint
    ) throws {
        let mode = plane.effects.blendMode
        let projected = plane.transform.projectedBounds(of: plane.bounds) ?? visible
        let target = pixelRect(projected.intersection(visible), scale: scale).integral
        guard mode != .normal, target.width > 0, target.height > 0 else {
            return try paint(plane, visible: visible, in: surface)
        }
        let layer = try SoftwareRenderer.bitmap(in: target, scale: scale) { context in
            try paint(plane, visible: visible, in: context)
        }
        let position = target.offsetBy(dx: -origin.x, dy: -origin.y).origin
        _ = layer.composite(into: surface, at: position, blend: mode.mix)
    }

    private func paint(_ plane: Plane3D, visible: CGRect, in context: CGContext) throws {
        guard plane.effects.opacity > 0 else { return }
        if plane.effects.hidesBackface && plane.transform.facesBackward { return }
        // Singular homographies (e.g., rotateY(90deg) edge-on) have zero area.
        guard abs(plane.transform.homography.determinant) > 1e-12 else { return }
        let projected = plane.transform.projectedBounds(of: plane.bounds) ?? visible
        let area = projected.intersection(visible)
        guard !area.isEmpty, !area.isNull else { return }
        let target = pixelRect(area, scale: scale).integral
        guard target.width > 0, target.height > 0, target.width.isFinite, target.height.isFinite else {
            return
        }

        if let affine = plane.transform.affine {
            // Fast path: affine plane uses Core Graphics directly.
            guard abs(affine.a * affine.d - affine.b * affine.c) > 1e-12 else { return }
            let inverted = affine.inverted()
            guard inverted.a.isFinite, inverted.b.isFinite, inverted.c.isFinite,
                inverted.d.isFinite, inverted.tx.isFinite, inverted.ty.isFinite
            else { return }
            let contentBounds = plane.effects.covered(plane.bounds)
            let clipped = contentBounds.intersection(area.applying(inverted))
            guard !clipped.isEmpty, !clipped.isNull else { return }
            guard let fitted = fittedRasterScale(for: affine, localBounds: clipped) else { return }
            let sourceScale = fitted.scale
            let local = fitted.source
            let pass = sourceScale == scale ? self : SoftwarePass(scale: sourceScale)
            let layer = try pass.rasterizeFiltered(plane.commands, in: local, effects: plane.effects)
            let image = try layer.makeImage()
            let coverage = try plane.effects.mask.map {
                try pass.rasterizeMask($0, in: local)
            }
            context.saveGState()
            defer { context.restoreGState() }
            context.setAlpha(plane.effects.opacity)
            context.concatenate(affine)
            context.clip(to: plane.effects.clipShape)
            let localCSS = pixelRect(local, scale: 1 / sourceScale)
            withFlippedRect(localCSS, in: context) {
                let dest = CGRect(origin: .zero, size: localCSS.size)
                if let coverage { context.clip(to: dest, mask: coverage) }
                context.draw(image, in: dest)
            }
            return
        }

        // Projective plane: rasterize in local space (clamped to plane bounds and preimage),
        // then warp bilinearly into the visible target area.
        let localBounds = plane.bounds.intersection(
            plane.transform.preimage(of: area).insetBy(dx: -2, dy: -2)
        )
        guard !localBounds.isEmpty, !localBounds.isNull else { return }
        guard let fitted = fittedProjectiveRasterScale(for: plane.transform, localBounds: localBounds) else {
            return
        }
        let sourceScale = fitted.scale
        let source = fitted.source
        let pass = sourceScale == scale ? self : SoftwarePass(scale: sourceScale)
        var layer = try pass.rasterizeFiltered(plane.commands, in: source, effects: plane.effects)
        try pass.applyCoverage(of: plane.effects, to: &layer, in: source)
        let warped = try layer.warped(
            from: source,
            through: plane.transform,
            into: target,
            sourceScale: sourceScale,
            targetScale: scale
        )
        let image = try warped.makeImage()
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(plane.effects.opacity)
        let targetCSS = pixelRect(target, scale: 1 / scale)
        withFlippedRect(targetCSS, in: context) {
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(origin: .zero, size: targetCSS.size))
        }
    }

    /// Computes a local raster scale for an affine transform so scaled text, borders,
    /// and vectors rasterize at destination resolution without exceeding texture limits.
    private func fittedRasterScale(
        for affine: CGAffineTransform,
        localBounds: CGRect
    ) -> (scale: Double, source: CGRect)? {
        let factor = max(hypot(affine.a, affine.b), hypot(affine.c, affine.d))
        guard factor.isFinite, factor > 0 else { return nil }
        return clampedRasterScale(desired: scale * max(1, factor), localBounds: localBounds)
    }

    /// Computes the peak local Jacobian scale of a projective homography across the
    /// visible quad corners, clamped to `RenderLimits.maximumDimension`.
    private func fittedProjectiveRasterScale(
        for transform: Transform3D,
        localBounds: CGRect
    ) -> (scale: Double, source: CGRect)? {
        let h = transform.homography
        let corners = [
            CGPoint(x: localBounds.minX, y: localBounds.minY),
            CGPoint(x: localBounds.maxX, y: localBounds.minY),
            CGPoint(x: localBounds.maxX, y: localBounds.maxY),
            CGPoint(x: localBounds.minX, y: localBounds.maxY),
        ]
        var peak = 1.0
        for corner in corners {
            let p = SIMD3(Double(corner.x), Double(corner.y), 1.0)
            let q = h * p
            guard q.z > 1e-6, q.x.isFinite, q.y.isFinite, q.z.isFinite else { continue }
            let invW2 = 1 / (q.z * q.z)
            let dxdx = (h[0].x * q.z - q.x * h[0].z) * invW2
            let dydx = (h[0].y * q.z - q.y * h[0].z) * invW2
            let dxdy = (h[1].x * q.z - q.x * h[1].z) * invW2
            let dydy = (h[1].y * q.z - q.y * h[1].z) * invW2
            let localScale = max(hypot(dxdx, dydx), hypot(dxdy, dydy))
            if localScale.isFinite, localScale > peak { peak = localScale }
        }
        return clampedRasterScale(desired: scale * peak, localBounds: localBounds)
    }

    private func clampedRasterScale(
        desired: Double,
        localBounds: CGRect
    ) -> (scale: Double, source: CGRect)? {
        guard desired.isFinite, desired > 0, scale.isFinite, scale > 0 else { return nil }
        guard localBounds.width.isFinite, localBounds.height.isFinite,
            localBounds.width > 0, localBounds.height > 0
        else { return nil }
        let maxDim = RenderLimits.maximumDimension
        let largestExtent = max(localBounds.width, localBounds.height)
        // Reserve 2 device pixels for floor/ceil rounding of min/max edges.
        let maxScaleForExtent = max(0, (maxDim - 2) / largestExtent)
        var chosen = min(desired, maxScaleForExtent)
        if abs(chosen - scale) < 1e-4 { chosen = scale }
        guard chosen.isFinite, chosen > 0 else { return nil }
        var source = pixelRect(localBounds, scale: chosen).integral
        if source.width > maxDim || source.height > maxDim {
            let ratio = maxDim / max(source.width, source.height)
            chosen *= ratio
            guard chosen.isFinite, chosen > 0 else { return nil }
            source = pixelRect(localBounds, scale: chosen).integral
        }
        guard source.width > 0, source.height > 0,
            source.width.isFinite, source.height.isFinite,
            source.width <= maxDim, source.height <= maxDim
        else { return nil }
        return (chosen, source)
    }
}

/// Only the texture crosses the actor boundary. The window retains its drawable
/// and does not present it until the renderer has scheduled its single write.
/// Metal textures are thread-safe, but this SDK does not import them as Sendable.
public struct WindowTarget: @unchecked Sendable {
    fileprivate let texture: any MTLTexture
    private let presentation: PresentationTrace?

    @MainActor public init(_ drawable: any CAMetalDrawable) {
        texture = drawable.texture
        presentation = PresentationTrace.enabled ? PresentationTrace(drawable: drawable) : nil
    }

    fileprivate func renderingStarted() {
        presentation?.renderingStarted()
    }

    fileprivate func scheduled() {
        presentation?.scheduled()
    }

    /// This call stays with the window-side drawable so the timestamp is taken
    /// on the main actor immediately before Core Animation receives it.
    @MainActor package func presentationRequested() {
        presentation?.presentationRequested()
    }
}

/// Opt-in records retain the four boundaries needed to tell rendering back
/// pressure from delivery, the main-actor request, or display-presentation
/// delay. They stay off in
/// ordinary browsing so a window target remains a texture-only handoff.
private final class PresentationTrace: Sendable {
    private struct State: Sendable {
        var renderingStarted: CFTimeInterval?
        var scheduled: CFTimeInterval?
        var presentationRequested: CFTimeInterval?
        var outcome: Outcome?
    }

    private enum Outcome: Sendable {
        case presented(CFTimeInterval)
        case notPresented
        case abandoned
    }

    static let enabled = ProcessInfo.processInfo.environment["BROWSER_PRESENTATION_TRACE"] == "1"
    private static let writer = DispatchQueue(label: "browser.presentation-trace")
    private static let nextTraceID = Mutex(UInt64.zero)

    private let traceID: UInt64
    private let drawableID: UInt64
    private let acquired: CFTimeInterval
    private let state = Mutex(State())

    init(drawable: any CAMetalDrawable) {
        traceID = Self.nextTraceID.withLock {
            $0 &+= 1
            return $0
        }
        drawableID = UInt64(drawable.drawableID)
        acquired = CACurrentMediaTime()
        drawable.addPresentedHandler { [self] drawable in
            finish(with: drawable.presentedTime > 0 ? .presented(drawable.presentedTime) : .notPresented)
        }
    }

    deinit {
        finish(with: .abandoned)
    }

    func renderingStarted() {
        state.withLock { $0.renderingStarted = CACurrentMediaTime() }
    }

    func scheduled() {
        state.withLock { $0.scheduled = CACurrentMediaTime() }
    }

    func presentationRequested() {
        state.withLock { $0.presentationRequested = CACurrentMediaTime() }
    }

    private func finish(with outcome: Outcome) {
        let state = state.withLock { state -> State? in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            return state
        }
        guard let state else { return }
        let (name, presented): (String, CFTimeInterval) =
            switch outcome {
            case .presented(let time): ("presented", time)
            case .notPresented: ("not-presented", .zero)
            case .abandoned: ("abandoned", .nan)
            }
        let row = String(
            format:
                "presentation trace=%llu drawable=%llu acquired=%.6f render=%.6f scheduled=%.6f requested=%.6f presented=%.6f outcome=%@\n",
            traceID,
            drawableID,
            acquired,
            state.renderingStarted ?? .nan,
            state.scheduled ?? .nan,
            state.presentationRequested ?? .nan,
            presented,
            name
        )
        Self.writer.async {
            FileHandle.standardError.write(Data(row.utf8))
        }
    }
}

private struct ShaderLibraryKey: Hashable, Sendable {
    let registryID: UInt64
    let framebufferFetch: Bool
}

private final class ShaderLibraryCache: @unchecked Sendable {
    static let shared = ShaderLibraryCache()
    private let lock = OSAllocatedUnfairLock()
    private var libraries: [ShaderLibraryKey: any MTLLibrary] = [:]

    func library(
        for device: any MTLDevice,
        framebufferFetch: Bool,
        source: String
    ) throws -> any MTLLibrary {
        let key = ShaderLibraryKey(registryID: device.registryID, framebufferFetch: framebufferFetch)
        lock.lock()
        if let cached = libraries[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let compiled: any MTLLibrary
        do {
            let options = MTLCompileOptions()
            options.preprocessorMacros = [
                "FRAMEBUFFER_FETCH": NSNumber(value: framebufferFetch ? 1 : 0)
            ]
            compiled = try device.makeLibrary(source: source, options: options)
        } catch {
            throw RenderingError.shaderCompilationFailed(error.localizedDescription)
        }

        lock.lock()
        defer { lock.unlock() }
        if let existing = libraries[key] { return existing }
        libraries[key] = compiled
        return compiled
    }
}

/// A Metal compositor which accepts the same display list as `SoftwareRenderer`.
/// Geometry is drawn by Metal. Text, shadows and images are uploaded as compact
/// item textures, so a normal display list never uploads a CPU-rendered frame.
public final class MetalRenderer {
    private let compositor: GPUCompositor
    private let format: MTLPixelFormat

    public convenience init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw RenderingError.metalUnavailable
        }
        try self.init(device: device, format: .rgba8Unorm, backdrop: .preferred(on: device))
    }

    public convenience init(displaying target: WindowTarget) throws {
        let device = target.texture.device
        try self.init(device: device, format: target.texture.pixelFormat, backdrop: .preferred(on: device))
    }

    enum Backdrop {
        case framebuffer, textureBarrier, copy

        static func preferred(on device: any MTLDevice) -> Self {
            if device.supportsFamily(.apple2) { return .framebuffer }
            return device.supportsFamily(.mac2) ? .textureBarrier : .copy
        }
    }

    init(device: any MTLDevice, format: MTLPixelFormat, backdrop: Backdrop) throws {
        guard let commandQueue = device.makeCommandQueue() else {
            throw RenderingError.commandQueueCreationFailed
        }
        let framebufferFetch = backdrop == .framebuffer
        let library = try ShaderLibraryCache.shared.library(
            for: device,
            framebufferFetch: framebufferFetch,
            source: Self.shaderSource
        )
        guard let vertex = library.makeFunction(name: "itemVertex"),
            let fragment = library.makeFunction(name: "itemFragment")
        else {
            throw RenderingError.shaderCompilationFailed("The embedded shader entry points are missing.")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = format
        let pipeline: any MTLRenderPipelineState
        let batchPipeline: (any MTLRenderPipelineState)?
        let presentation: (any MTLRenderPipelineState)?
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            if framebufferFetch {
                presentation = nil
                guard let batchVertex = library.makeFunction(name: "batchVertex"),
                    let batchFragment = library.makeFunction(name: "batchFragment")
                else {
                    throw RenderingError.shaderCompilationFailed(
                        "The batched shader entry points are missing."
                    )
                }
                descriptor.vertexFunction = batchVertex
                descriptor.fragmentFunction = batchFragment
                batchPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } else {
                batchPipeline = nil
                guard let presentVertex = library.makeFunction(name: "presentVertex"),
                    let presentFragment = library.makeFunction(name: "presentFragment")
                else {
                    throw RenderingError.shaderCompilationFailed(
                        "The presentation shader entry points are missing."
                    )
                }
                descriptor.vertexFunction = presentVertex
                descriptor.fragmentFunction = presentFragment
                presentation = try device.makeRenderPipelineState(descriptor: descriptor)
            }
        } catch let error as RenderingError {
            throw error
        } catch {
            throw RenderingError.pipelineCreationFailed(error.localizedDescription)
        }
        self.format = format
        compositor = try GPUCompositor(
            device: device,
            commandQueue: commandQueue,
            library: library,
            pipeline: pipeline,
            batchPipeline: batchPipeline,
            presentation: presentation,
            backdrop: backdrop,
            pixelFormat: format
        )
    }

    /// Renders an off-screen RGBA8 image, tiling when it exceeds one texture.
    public func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
        guard format == .rgba8Unorm else { throw RenderingError.textureCreationFailed }
        return try compositor.render(list.sampled(at: .now).list, scale: scale)
    }

    /// Draw into the window's swap chain without a CPU image or readback.
    public func render(_ list: DisplayList, scale: Double, into target: WindowTarget) throws {
        try renderSampled(list.sampled(at: .now).list, scale: scale, into: target)
    }

    package func renderSampled(_ list: DisplayList, scale: Double, into target: WindowTarget) throws {
        guard format == target.texture.pixelFormat else { throw RenderingError.textureCreationFailed }
        target.renderingStarted()
        try compositor.render(list, scale: scale, into: target.texture)
        target.scheduled()
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct CornerRadii {
            float4 x;
            float4 y;
        };

        struct ClipRegion {
            float4 rect;
            CornerRadii radii;
            uint exclude;
        };

        struct DrawUniforms {
            float4 rect;
            float4 visible;
            float4 color;
            float4 canvas;
            CornerRadii radii;
            float2 uvOrigin;
            float lineWidth;
            float aspectRatio;
            int kind;
            uint parameterCount;
            uint clipCount;
            uint blendMode;
        };

        struct VertexOutput {
            float4 position [[position]];
            float2 local;
        };

        float roundedCoverage(float2 point, float4 rect, float radius) {
            float cappedRadius = max(0.0, min(radius, min(rect.z, rect.w) * 0.5));
            float2 local = point - rect.xy - rect.zw * 0.5;
            float2 q = abs(local) - (rect.zw * 0.5 - cappedRadius);
            float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - cappedRadius;
            return 1.0 - smoothstep(-0.5, 0.5, distance);
        }

        bool shapeContains(float2 point, float4 rect, CornerRadii radii) {
            if (any(point < rect.xy) || any(point > rect.xy + rect.zw)) return false;
            float2 start = point - rect.xy;
            float2 end = rect.zw - start;
            float4 dx = radii.x - float4(start.x, end.x, end.x, start.x);
            float4 dy = radii.y - float4(start.y, start.y, end.y, end.y);
            for (int i = 0; i < 4; ++i) {
                float2 r = float2(radii.x[i], radii.y[i]);
                if (dx[i] <= 0.0 || dy[i] <= 0.0 || any(r <= 0.0)) continue;
                float2 q = float2(dx[i], dy[i]) / r;
                if (dot(q, q) > 1.0) return false;
            }
            return true;
        }

        float sampledShapeCoverage(float2 point, float4 rect, CornerRadii radii) {
            float samples = 0.0;
            for (int y = 0; y < 4; ++y) {
                for (int x = 0; x < 4; ++x) {
                    float2 offset = (float2(x, y) + 0.5) * 0.25 - 0.5;
                    samples += shapeContains(point + offset, rect, radii) ? 1.0 : 0.0;
                }
            }
            return samples / 16.0;
        }

        float shapeCoverage(float2 point, float4 rect, CornerRadii radii) {
            if (any(rect.zw <= 0.0)) return 0.0;
            if (all(radii.x == radii.x.x) && all(radii.y == radii.x.x)) {
                float coverage = roundedCoverage(point, rect, radii.x.x);
                if (coverage <= 0.0 || coverage >= 1.0) return coverage;
                return sampledShapeCoverage(point, rect, radii);
            }
            // Evaluate each corner against its own center. An individual
            // ellipse may extend past the midpoint of the box.
            float2 start = point - rect.xy;
            float2 end = rect.zw - start;
            float4 dx = radii.x - float4(start.x, end.x, end.x, start.x);
            float4 dy = radii.y - float4(start.y, start.y, end.y, end.y);
            float coverage = roundedCoverage(point, rect, 0.0);
            for (int i = 0; i < 4; ++i) {
                float2 r = float2(radii.x[i], radii.y[i]);
                if (dx[i] <= 0.0 || dy[i] <= 0.0 || any(r <= 0.0)) continue;
                float2 q = float2(dx[i], dy[i]) / r;
                // Normalize the implicit ellipse by its local gradient for
                // a pixel-wide antialiasing transition on either axis.
                float distance = (dot(q, q) - 1.0) / (2.0 * length(q / r));
                coverage = min(coverage, 1.0 - smoothstep(-0.5, 0.5, distance));
            }
            if (coverage <= 0.0 || coverage >= 1.0) return coverage;
            return sampledShapeCoverage(point, rect, radii);
        }

        float clipCoverage(float2 point, constant DrawUniforms& uniforms,
                           const device ClipRegion* clips) {
            // Intersect straight clips before measuring pixel coverage. A repeated
            // boundary must not multiply its own fractional coverage.
            float2 span = min(point + 0.5, uniforms.visible.zw) - max(point - 0.5, uniforms.visible.xy);
            float result = floor(saturate(span.x) * saturate(span.y) * 255.0) / 255.0;
            for (uint i = 0; i < uniforms.clipCount; ++i) {
                const device ClipRegion& clip = clips[i];
                float area = shapeCoverage(point, clip.rect, clip.radii);
                result = min(result, clip.exclude ? 1.0 - area : area);
            }
            return result;
        }

        vertex VertexOutput itemVertex(uint vertexID [[vertex_id]], constant DrawUniforms& uniforms [[buffer(0)]]) {
            constexpr float2 corners[] = {
                float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
                float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
            };
            // Include partially covered pixels even when their centers lie outside the box.
            float2 point = mix(floor(uniforms.visible.xy), ceil(uniforms.visible.zw), corners[vertexID]);
            VertexOutput result;
            float2 localPoint = point - uniforms.canvas.zw;
            result.position = float4(localPoint.x / uniforms.canvas.x * 2.0 - 1.0, 1.0 - localPoint.y / uniforms.canvas.y * 2.0, 0.0, 1.0);
            result.local = (point - uniforms.rect.xy) / uniforms.rect.zw;
            return result;
        }

        float4 layerColor(float2 local, constant DrawUniforms& uniforms,
                          const device float4* stops, texture2d<float> source) {
            if (uniforms.kind == \(RenderKind.tile.rawValue)) {
                constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
                return source.sample(linear, local / uniforms.color.xy);
            }
            if (uniforms.kind == \(RenderKind.nearestTile.rawValue)) {
                constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
                return source.sample(nearest, local / uniforms.color.xy);
            }
            uint count = uniforms.parameterCount;
            stops += 1;
            local -= uniforms.color.xy;
            float d;
            if (uniforms.kind == \(RenderKind.conicGradient.rawValue)) {
                d = 0.0;
                if (any(local != float2(0.0))) {
                    d = precise::atan2(local.x, -local.y) * \(Float(0.5 / Double.pi))f - uniforms.color.z;
                    d -= floor(d);
                    // Metal may fuse the multiply-subtract; guard negative-zero underflow rounding to 1.0.
                    if (d >= 1.0) d = 0.0;
                }
            } else {
                float2 axis = uniforms.color.zw;
                local.y *= uniforms.aspectRatio;
                d = all(axis == float2(0)) ? length(local) : dot(local, axis);
            }
            float start = stops[0].x;
            float period = stops[(count - 1) * 2].x - start;
            if (uniforms.lineWidth > 0.0 && period > 0.0) {
                d -= floor((d - start) / period) * period;
            }
            float4 color = stops[1];
            for (uint i = 1; i < count; ++i) {
                float end = stops[i * 2].x;
                float4 next = stops[i * 2 + 1];
                if (d < end) {
                    if (d > start) color = mix(color, next, (d - start) / (end - start));
                    break;
                }
                start = end;
                color = next;
            }
            return color;
        }

        float4 patternColor(float2 local, float4 pattern, constant DrawUniforms& uniforms,
                            const device float4* stops, texture2d<float> source) {
            float2 step = pattern.zw;
            if (step.x <= 0.0) return layerColor(local, uniforms, stops, source);
            local -= floor(local / step) * step;
            float2 cells = ceil(step);
            if (all(cells == step)) {
                if (any(local >= pattern.xy)) return float4(0.0);
                return layerColor(local, uniforms, stops, source);
            }

            // Match the software sampler's integral texture grid and periodic edges.
            float2 texel = step / cells;
            float2 p = local / texel - 0.5;
            float2 t = fract(p);
            float4 result = 0.0;
            for (int i = 0; i < 4; ++i) {
                float2 offset = float2(i & 1, i >> 1);
                float2 weight = mix(1.0 - t, t, offset);
                float2 index = floor(p) + offset;
                index -= floor(index / cells) * cells;
                weight *= saturate(pattern.xy / texel - index);
                if (all(weight > 0.0)) {
                    result += layerColor((index + 0.5) * texel, uniforms, stops, source) * (weight.x * weight.y);
                }
            }
            return result;
        }

        float4 itemColor(VertexOutput input, constant DrawUniforms& uniforms,
                         const device float4* parameters, const device ClipRegion* clips,
                         texture2d<float> source) {
            constexpr int kindFill = \(RenderKind.fill.rawValue);
            constexpr int kindStroke = \(RenderKind.stroke.rawValue);
            constexpr int kindImageTexture = \(RenderKind.imageTexture.rawValue);
            constexpr int kindGradient = \(RenderKind.gradient.rawValue);
            constexpr int kindConicGradient = \(RenderKind.conicGradient.rawValue);
            constexpr int kindTile = \(RenderKind.tile.rawValue);
            constexpr int kindNearestTile = \(RenderKind.nearestTile.rawValue);

            float2 point = input.position.xy + uniforms.canvas.zw;
            float coverage = clipCoverage(point, uniforms, clips);
            if (coverage <= 0.0) discard_fragment();
            int kind = uniforms.kind;
            if (kind == kindFill || kind == kindStroke) {
                if (any(uniforms.radii.x > 0.0)) {
                    coverage = min(coverage, shapeCoverage(point, uniforms.rect, uniforms.radii));
                }
                if (kind == kindStroke) {
                    float width = uniforms.lineWidth;
                    float4 inner = uniforms.rect + float4(width, width, -2.0 * width, -2.0 * width);
                    if (all(inner.zw > 0.0)) {
                        if (uniforms.parameterCount > 0) {
                            CornerRadii inset = {parameters[0], parameters[1]};
                            coverage *= 1.0 - shapeCoverage(point, inner, inset);
                        } else {
                            coverage *= 1.0 - roundedCoverage(point, inner, uniforms.radii.x.x - width);
                        }
                    }
                }
                return float4(uniforms.color.rgb * uniforms.color.a, uniforms.color.a) * coverage;
            }
            constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            constexpr sampler nearestSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
            if (kind == kindGradient || kind == kindConicGradient || kind == kindTile || kind == kindNearestTile) {
                float4 pattern = (kind == kindTile || kind == kindNearestTile) ? uniforms.color : parameters[0];
                float2 local = point - uniforms.rect.xy;
                return patternColor(local, pattern, uniforms, parameters, source) * coverage;
            }
            float4 sampled = kind == kindImageTexture ? source.sample(linearSampler, input.local) : source.sample(nearestSampler, input.local);
            if (kind == \(RenderKind.groupTexture.rawValue)) {
                if (uniforms.parameterCount > 0) {
                    // Preserve the texture's exact byte values until the final blend.
                    float4 filtered = round(sampled * 255.0);
                    for (uint i = 0; i < uniforms.parameterCount; ++i) {
                        const device float4* columns = parameters + 4 * i;
                        float4x4 transform(columns[0], columns[1], columns[2], columns[3]);
                        float4 result = transform * filtered;
                        filtered = clamp(result, 0.0, result.a);
                    }
                    return filtered * (uniforms.color.a * coverage / 255.0);
                }
                // Transparency layers are first quantized to 8-bit premultiplied
                // channels before they are merged with their destination.
                float alpha = round(sampled.a * uniforms.color.a * 255.0) / 255.0;
                float3 rgb = sampled.a > 0.0
                    ? round(sampled.rgb * (alpha / sampled.a) * 255.0) / 255.0
                    : float3(0.0);
                return float4(rgb, alpha) * coverage;
            }
            return sampled * coverage;
        }

        \(BlendMode.shaderSource)
        fragment float4 itemFragment(
            VertexOutput input [[stage_in]],
          #if FRAMEBUFFER_FETCH
            float4 destination [[color(0)]],
          #else
            texture2d<float, access::read> backdrop [[texture(1)]],
          #endif
            constant DrawUniforms& uniforms [[buffer(0)]],
            const device float4* parameters [[buffer(1)]],
            const device ClipRegion* clips [[buffer(2)]],
            texture2d<float> source [[texture(0)]]
        ) {
            int kind = uniforms.kind;
            bool isR8Mask = kind == \(RenderKind.glyphMask.rawValue)
                || kind == \(RenderKind.layerGlyphMask.rawValue)
                || kind == \(RenderKind.isolatedGlyphMask.rawValue)
                || kind == \(RenderKind.alphaMaskText.rawValue);
            if (isR8Mask) {
                float2 point = input.position.xy + uniforms.canvas.zw;
                float coverage = clipCoverage(point, uniforms, clips);
                if (coverage <= 0.0) discard_fragment();
                float maskAlpha = source.read(uint2(uniforms.uvOrigin + (point - uniforms.rect.xy))).r;
                if (maskAlpha <= 0.0) discard_fragment();
              #if !FRAMEBUFFER_FETCH
                float4 destination = backdrop.read(uint2(input.position.xy));
              #endif
                uint a = uint(round(maskAlpha * 255.0));
                uint4 ink = uint4(round(saturate(uniforms.color) * 255.0));
                bool isolated = kind == \(RenderKind.isolatedGlyphMask.rawValue);
                if (isolated || kind == \(RenderKind.layerGlyphMask.rawValue) ||
                    (kind == \(RenderKind.glyphMask.rawValue) && destination.a == 1.0)) {
                    uint4 bg = uint4(round(destination * 255.0));
                    uint4 backdropPart = isolated ? (bg * (255u - a) + 127u) / 255u : (bg * (256u - a)) >> 8u;
                    return float4(((ink * (a + 1u)) >> 8u) + backdropPart) / 255.0;
                }
                float4 fg = float4((ink * (a + 1u)) >> 8u) / 255.0;
                float4 src = fg * coverage;
                return round((src + destination * (1.0 - src.a)) * 255.0) / 255.0;
            }
            float4 src = itemColor(input, uniforms, parameters, clips, source);
          #if !FRAMEBUFFER_FETCH
            float4 destination = backdrop.read(uint2(input.position.xy));
          #endif
            if (uniforms.blendMode != \(BlendMode.normal.rawValue)) {
                return round(blended(src, destination, uniforms.blendMode) * 255.0) / 255.0;
            }
            if (kind == \(RenderKind.maskTexture.rawValue)) {
                uint4 fg = uint4(round(src * 255.0));
                uint4 bg = uint4(round(destination * 255.0));
                return float4(fg + ((bg * (256u - fg.a)) >> 8u)) / 255.0;
            }
            if (kind == \(RenderKind.groupTexture.rawValue) && uniforms.parameterCount == 0) {
                uint4 fg = uint4(round(src * 255.0));
                uint4 bg = uint4(round(destination * 255.0));
                return float4(fg + ((bg * (255u - fg.a) + 127u) / 255u)) / 255.0;
            }
            // Quantize half-way channel values consistently before the UNorm
            // render target applies its device-specific tie-breaking rule.
            return round((src + destination * (1.0 - src.a)) * 255.0) / 255.0;
        }

        #if FRAMEBUFFER_FETCH
        struct BatchUniforms {
            float4 canvas;
            uint clipCount;
            uint _pad0;
            uint _pad1;
            uint _pad2;
        };

        struct BatchInstance {
            float4 rect;
            float4 visible;
            float4 color;
            CornerRadii radii;
            float2 uvOrigin;
            float lineWidth;
            int kind;
        };

        struct BatchVertexOutput {
            float4 position [[position]];
            float2 texel;
            uint instanceID [[flat]];
        };

        float batchClipCoverage(float2 point, float4 visible, uint clipCount, const device ClipRegion* clips) {
            float2 span = min(point + 0.5, visible.zw) - max(point - 0.5, visible.xy);
            float result = floor(saturate(span.x) * saturate(span.y) * 255.0) / 255.0;
            for (uint i = 0; i < clipCount; ++i) {
                const device ClipRegion& clip = clips[i];
                float area = shapeCoverage(point, clip.rect, clip.radii);
                result = min(result, clip.exclude ? 1.0 - area : area);
            }
            return result;
        }

        vertex BatchVertexOutput batchVertex(
            uint vertexID [[vertex_id]],
            uint instanceID [[instance_id]],
            constant BatchUniforms& batch [[buffer(0)]],
            const device BatchInstance* instances [[buffer(1)]]
        ) {
            constexpr float2 corners[] = {
                float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
                float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
            };
            const device BatchInstance& inst = instances[instanceID];
            float2 point = mix(floor(inst.visible.xy), ceil(inst.visible.zw), corners[vertexID]);
            BatchVertexOutput result;
            float2 localPoint = point - batch.canvas.zw;
            result.position = float4(
                localPoint.x / batch.canvas.x * 2.0 - 1.0,
                1.0 - localPoint.y / batch.canvas.y * 2.0,
                0.0,
                1.0
            );
            result.texel = inst.uvOrigin + (point - inst.rect.xy);
            result.instanceID = instanceID;
            return result;
        }

        fragment float4 batchFragment(
            BatchVertexOutput input [[stage_in]],
            float4 destination [[color(0)]],
            constant BatchUniforms& batch [[buffer(0)]],
            const device BatchInstance* instances [[buffer(1)]],
            const device ClipRegion* clips [[buffer(2)]],
            texture2d<float> atlas [[texture(0)]]
        ) {
            const device BatchInstance& inst = instances[input.instanceID];
            float2 point = input.position.xy + batch.canvas.zw;
            float coverage = batchClipCoverage(point, inst.visible, batch.clipCount, clips);
            if (coverage <= 0.0) discard_fragment();

            int kind = inst.kind;
            constexpr int kindFill = \(RenderKind.fill.rawValue);
            constexpr int kindStroke = \(RenderKind.stroke.rawValue);
            if (kind == kindFill || kind == kindStroke) {
                if (any(inst.radii.x > 0.0)) {
                    coverage = min(coverage, shapeCoverage(point, inst.rect, inst.radii));
                }
                if (kind == kindStroke) {
                    float width = inst.lineWidth;
                    float4 inner = inst.rect + float4(width, width, -2.0 * width, -2.0 * width);
                    if (all(inner.zw > 0.0)) {
                        coverage *= 1.0 - roundedCoverage(point, inner, inst.radii.x.x - width);
                    }
                }
                float4 src = float4(inst.color.rgb * inst.color.a, inst.color.a) * coverage;
                return round((src + destination * (1.0 - src.a)) * 255.0) / 255.0;
            }

            float maskAlpha = atlas.read(uint2(input.texel)).r;
            if (maskAlpha <= 0.0) discard_fragment();
            uint a = uint(round(maskAlpha * 255.0));
            uint4 ink = uint4(round(saturate(inst.color) * 255.0));
            bool isolated = kind == \(RenderKind.isolatedGlyphMask.rawValue);
            if (isolated || kind == \(RenderKind.layerGlyphMask.rawValue) ||
                (kind == \(RenderKind.glyphMask.rawValue) && destination.a == 1.0)) {
                uint4 bg = uint4(round(destination * 255.0));
                uint4 backdropPart = isolated ? (bg * (255u - a) + 127u) / 255u : (bg * (256u - a)) >> 8u;
                return float4(((ink * (a + 1u)) >> 8u) + backdropPart) / 255.0;
            }
            float4 fg = float4((ink * (a + 1u)) >> 8u) / 255.0;
            float4 src = fg * coverage;
            return round((src + destination * (1.0 - src.a)) * 255.0) / 255.0;
        }
        #else
        vertex float4 presentVertex(uint index [[vertex_id]]) {
            constexpr float2 positions[] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};
            return float4(positions[index], 0.0, 1.0);
        }

        fragment float4 presentFragment(float4 position [[position]],
                                       texture2d<float, access::read> frame [[texture(0)]]) {
            return frame.read(uint2(position.xy));
        }
        #endif

        struct BlurUniforms {
            int2 step;
            uint radius;
            uint mirrorsEdges;
        };

        struct BackdropUniforms {
            uint2 origin;
            uint2 size;
            uint factor;
        };

        struct CoverageUniforms {
            float2 origin;
            float2 extent;
        };

        struct DropShadowUniforms {
            float4 premultipliedColor;
            float2 offset;
        };

        kernel void filterColorMatrix(
            texture2d<float, access::read> src [[texture(0)]],
            texture2d<float, access::write> dst [[texture(1)]],
            constant float4x4& matrix [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            float4 color = src.read(gid);
            if (color.a <= 0.0) {
                dst.write(float4(0.0), gid);
                return;
            }
            float4 result = matrix * color;
            float alpha = clamp(result.a, 0.0, 1.0);
            dst.write(clamp(result, 0.0, alpha), gid);
        }

        /// Copies an area at a lower resolution. Each result is the average of a square of pixels.
        kernel void filterBackdrop(
            texture2d<float, access::read> src [[texture(0)]],
            texture2d<float, access::write> dst [[texture(1)]],
            constant BackdropUniforms& uniforms [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            float4 sum = 0.0;
            uint factor = uniforms.factor;
            for (uint y = 0; y < factor; ++y) {
                for (uint x = 0; x < factor; ++x) {
                    uint2 place = min(gid * factor + uint2(x, y), uniforms.size - 1);
                    sum += src.read(uniforms.origin + place);
                }
            }
            dst.write(sum / float(factor * factor), gid);
        }

        /// Multiplies an image, drawn over the extent, with the alpha of a mask.
        kernel void filterCoverage(
            texture2d<float> image [[texture(0)]],
            texture2d<float, access::read> mask [[texture(1)]],
            texture2d<float, access::write> dst [[texture(2)]],
            constant CoverageUniforms& uniforms [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 place = (float2(gid) + 0.5 + uniforms.origin) / uniforms.extent;
            bool inside = all(place >= 0.0) && all(place <= 1.0);
            uint2 last = uint2(mask.get_width(), mask.get_height()) - 1;
            float alpha = inside ? mask.read(min(gid, last)).a : 0.0;
            dst.write(image.sample(linear, place) * alpha, gid);
        }

        kernel void filterBlur1D(
            texture2d<float, access::read> src [[texture(0)]],
            texture2d<float, access::write> dst [[texture(1)]],
            constant BlurUniforms& uniforms [[buffer(0)]],
            const device float* weights [[buffer(1)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            int2 size = int2(dst.get_width(), dst.get_height());
            if (int(gid.x) >= size.x || int(gid.y) >= size.y) return;
            float4 sum = src.read(gid) * weights[0];
            int radius = int(uniforms.radius);
            int2 step = uniforms.step;
            if (uniforms.mirrorsEdges != 0) {
                int count = step.x != 0 ? size.x : size.y;
                int along = step.x != 0 ? int(gid.x) : int(gid.y);
                int2 across = int2(gid) * (1 - step);
                int period = 2 * count;
                for (int k = 1; k <= radius; ++k) {
                    int before = (((along - k) % period) + period) % period;
                    int after = (along + k) % period;
                    before = min(before, period - 1 - before);
                    after = min(after, period - 1 - after);
                    sum += (src.read(uint2(across + step * before)) + src.read(uint2(across + step * after)))
                        * weights[k];
                }
                dst.write(sum, gid);
                return;
            }
            for (int k = 1; k <= radius; ++k) {
                float w = weights[k];
                int2 p1 = int2(gid) - step * k;
                int2 p2 = int2(gid) + step * k;
                if (p1.x >= 0 && p1.y >= 0 && p1.x < size.x && p1.y < size.y) {
                    sum += src.read(uint2(p1)) * w;
                }
                if (p2.x >= 0 && p2.y >= 0 && p2.x < size.x && p2.y < size.y) {
                    sum += src.read(uint2(p2)) * w;
                }
            }
            dst.write(sum, gid);
        }

        kernel void filterDropShadowComposite(
            texture2d<float, access::read> original [[texture(0)]],
            texture2d<float, access::read> blurred [[texture(1)]],
            texture2d<float, access::write> dst [[texture(2)]],
            constant DropShadowUniforms& uniforms [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            int2 size = int2(dst.get_width(), dst.get_height());
            if (int(gid.x) >= size.x || int(gid.y) >= size.y) return;
            float4 src = original.read(gid);
            float2 pos = float2(gid) - uniforms.offset;
            float alpha = 0.0;
            if (isfinite(pos.x) && isfinite(pos.y)
                && pos.x >= -1.0 && pos.x < float(size.x)
                && pos.y >= -1.0 && pos.y < float(size.y)) {
                int2 p0 = int2(floor(pos));
                float2 f = pos - float2(p0);
                for (int dy = 0; dy <= 1; ++dy) {
                    float wy = dy == 0 ? (1.0 - f.y) : f.y;
                    int y = p0.y + dy;
                    if (y < 0 || y >= size.y) continue;
                    for (int dx = 0; dx <= 1; ++dx) {
                        float wx = dx == 0 ? (1.0 - f.x) : f.x;
                        int x = p0.x + dx;
                        if (x < 0 || x >= size.x) continue;
                        alpha += blurred.read(uint2(x, y)).a * (wx * wy);
                    }
                }
            }
            float4 shadow = uniforms.premultipliedColor * alpha;
            dst.write(src + shadow * (1.0 - src.a), gid);
        }
        """
}

public enum RenderLimits {
    public static let maximumDimension = Double(DecodedImage.maximumTextureDimension)
    static let bytesPerPixel = 4
    static let bitsPerComponent = 8
    static let bitsPerPixel = 32
    static let metalRowAlignment = 256
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
}

enum RenderKind: Int32 {
    case fill = 0
    case stroke = 1
    case imageTexture = 2
    case pixelAlignedTexture = 3
    case gradient = 4
    case tile = 5
    case maskTexture = 6
    case groupTexture = 7
    case nearestImageTexture = 8
    case glyphMask = 9
    case layerGlyphMask = 10
    case isolatedGlyphMask = 11
    case alphaMaskText = 12
    case nearestTile = 13
    case conicGradient = 14
}

func pixelRect(_ rect: CGRect, scale: Double) -> CGRect {
    CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        .standardized
}

func withFlippedRect(
    _ rect: CGRect,
    clip: CGRect? = nil,
    in context: CGContext,
    _ body: () -> Void
) {
    context.saveGState()
    if let clip { context.clip(to: clip) }
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    body()
    context.restoreGState()
}

func checkedByteCount(bytesPerRow: Int, height: Int) throws -> Int {
    let (byteCount, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
    guard !overflow else {
        throw RenderingError.invalidCanvasSize(CGSize(width: bytesPerRow, height: height))
    }
    return byteCount
}

func checkedByteCount(width: Int, height: Int) throws -> Int {
    let (bytesPerRow, overflowRow) = width.multipliedReportingOverflow(by: RenderLimits.bytesPerPixel)
    guard !overflowRow else {
        throw RenderingError.invalidCanvasSize(CGSize(width: width, height: height))
    }
    return try checkedByteCount(bytesPerRow: bytesPerRow, height: height)
}

/// A software image does not have to fit into a single Metal texture.
package func rasterDimensions(size: CGSize, scale: Double, requiresTexture: Bool = true) throws -> (
    width: Int, height: Int
) {
    guard scale.isFinite, scale > 0 else {
        throw RenderingError.invalidScale(scale)
    }
    guard size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0 else {
        throw RenderingError.invalidCanvasSize(size)
    }
    // Dividing the viewport by page zoom and then scaling back can land one
    // representable value above a whole pixel. Keep the drawable's exact size.
    func scaled(_ length: CGFloat) -> CGFloat {
        let pixels = length * scale
        let whole = pixels.rounded(.down)
        return whole > 0 && pixels == whole.nextUp ? whole : pixels
    }
    let scaledWidth = scaled(size.width)
    let scaledHeight = scaled(size.height)
    guard let width = Int(exactly: scaledWidth.rounded(.up)),
        let height = Int(exactly: scaledHeight.rounded(.up)),
        DecodedImage.canRepresentRGBA(width: width, height: height),
        !requiresTexture || max(width, height) <= DecodedImage.maximumTextureDimension
    else {
        throw RenderingError.invalidCanvasSize(size)
    }
    return (width, height)
}

func alignedBytesPerRow(for width: Int) -> Int {
    let raw = width * RenderLimits.bytesPerPixel
    let alignment = RenderLimits.metalRowAlignment
    return (raw + alignment - 1) & ~(alignment - 1)
}

func image(width: Int, height: Int, pixels: Data) throws -> CGImage {
    guard let provider = CGDataProvider(data: pixels as CFData),
        let result = CGImage(
            width: width,
            height: height,
            bitsPerComponent: RenderLimits.bitsPerComponent,
            bitsPerPixel: RenderLimits.bitsPerPixel,
            bytesPerRow: width * RenderLimits.bytesPerPixel,
            space: RenderLimits.colorSpace,
            bitmapInfo: RenderLimits.bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    else {
        throw RenderingError.imageCreationFailed
    }
    return result
}

extension Float {
    fileprivate func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private func sampleBilinear(
    pixels: UnsafeBufferPointer<SIMD4<UInt8>>,
    width: Int,
    height: Int,
    u: Double,
    v: Double
) -> Color {
    let fx = u * Double(width) - 0.5
    let fy = v * Double(height) - 0.5
    let x0 = Int(floor(fx))
    let y0 = Int(floor(fy))
    let tx = Float(fx - Double(x0))
    let ty = Float(fy - Double(y0))
    func load(_ x: Int, _ y: Int) -> Color {
        let cx = min(max(x, 0), width - 1)
        let cy = min(max(y, 0), height - 1)
        return Color(pixels[cy * width + cx]) / 255
    }
    let c00 = load(x0, y0)
    let c10 = load(x0 + 1, y0)
    let c01 = load(x0, y0 + 1)
    let c11 = load(x0 + 1, y0 + 1)
    let top = c00 + (c10 - c00) * tx
    let bottom = c01 + (c11 - c01) * tx
    return top + (bottom - top) * ty
}

/// Evaluate just the visible raster, independent of how many tiles fit into it.
private func paintPattern(
    _ pattern: TilePattern?,
    rect: CGRect,
    in context: CGContext,
    sample: (SIMD2<Double>) -> Color
) throws {
    let scale = Double(abs(context.ctm.a))
    let visible = rect.intersection(context.boundingBoxOfClipPath)
    guard !visible.isEmpty else { return }
    let device = pixelRect(visible, scale: scale).integral
    let area = pixelRect(device, scale: 1 / scale)
    let (w, h) = try rasterDimensions(size: device.size, scale: 1)
    let offset = SIMD2<Double>(area.minX - rect.minX, area.minY - rect.minY)
    let sampler = pattern.map { PatternSampler($0, scale: scale) }
    var pixels = [SIMD4<UInt8>](repeating: .zero, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let point = SIMD2(Double(x) + 0.5, Double(y) + 0.5) / scale + offset
            let color = sampler?.color(at: point, sample: sample) ?? sample(point)
            let channels = simd_clamp(color, .zero, Color(repeating: 1)) * 255
            pixels[y * w + x] = SIMD4<UInt8>(channels.rounded(.toNearestOrEven))
        }
    }
    let bitmap = try image(width: w, height: h, pixels: pixels.withUnsafeBytes { Data($0) })
    withFlippedRect(area, clip: rect, in: context) {
        context.draw(bitmap, in: CGRect(origin: .zero, size: area.size))
    }
}

private func paintGradient(_ gradient: Gradient, rect: CGRect, in context: CGContext) throws {
    // Use the same device-space precision as Metal at discontinuous color stops.
    let scale = Double(abs(context.ctm.a))
    let isConic = gradient.conicStartAngle != nil
    let stops = gradient.stops.map {
        (offset: isConic ? Float($0.offset) : Float($0.offset * scale), color: $0.color)
    }
    let period = stops[stops.count - 1].offset - stops[0].offset
    let origin = SIMD2<Float>(gradient.origin * scale)
    let axis = gradient.direction.map { SIMD2<Float>($0) }
    let startAngle = gradient.conicStartAngle ?? 0
    try paintPattern(gradient.pattern, rect: rect, in: context) { point in
        var vector = SIMD2<Float>(point * scale) - origin
        var distance: Float
        if isConic {
            distance = 0
            if vector.x != 0 || vector.y != 0 {
                // Compute in Double so atan2(0, -1) rounds to exact 0.5 turns like Metal's precise::atan2.
                var turns =
                    atan2(Double(vector.x), Double(-vector.y)) * (0.5 / Double.pi) - startAngle
                turns -= floor(turns)
                distance = Float(turns)
                if distance >= 1 { distance = 0 }
            }
        } else {
            vector.y *= Float(gradient.aspectRatio)
            distance = axis.map { simd_dot(vector, $0) } ?? simd_length(vector)
        }
        if gradient.repeating, period > 0 {
            distance -= floor((distance - stops[0].offset) / period) * period
        }
        var last = stops[0]
        var color = last.color
        for next in stops.dropFirst() {
            if distance < next.offset {
                if distance > last.offset {
                    let t = (distance - last.offset) / (next.offset - last.offset)
                    color = last.color + (next.color - last.color) * t
                }
                break
            }
            last = next
            color = next.color
        }
        return color
    }
}

extension CGContext {
    fileprivate func clip(to shape: ClipShape?) {
        guard let shape else { return }
        addPath(shape.path)
        // An empty path would leave the clip unchanged.
        if shape.path.isEmpty { clip(to: CGRect.zero) } else { clip(using: shape.rule) }
    }
}
