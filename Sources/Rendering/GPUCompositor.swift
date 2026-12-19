import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal
import MetalPerformanceShaders

struct FilterPipelines {
    let colorMatrix: any MTLComputePipelineState
    let blur1D: any MTLComputePipelineState
    let dropShadowComposite: any MTLComputePipelineState
}

private struct BlurUniforms {
    var step: SIMD2<Int32>
    var radius: UInt32
}

private struct DropShadowUniforms {
    var premultipliedColor: SIMD4<Float>
    var offset: SIMD2<Float>
}

private enum CompositorConstants {
    static let quadVertexCount = 6
}

extension TilePattern {
    fileprivate func deviceGeometry(scale: Double) -> SIMD4<Float> {
        SIMD4(
            Float(size.width * scale),
            Float(size.height * scale),
            Float(step.width * scale),
            Float(step.height * scale)
        )
    }
}

/// Mirrors the Metal DrawUniforms layout, including the alignment of the SIMD fields.
private struct DrawUniforms {
    var rect: SIMD4<Float>
    var visible: SIMD4<Float>
    var color: SIMD4<Float>
    var canvas: SIMD4<Float>
    var radii: CornerRadii
    var lineWidth: Float
    var aspectRatio: Float
    var kind: Int32
    var parameterCount: UInt32
    var clipCount: UInt32
}

private struct ClipRegion {
    let rect: SIMD4<Float>
    let radii: CornerRadii
    let exclude: UInt32

    init(rect: CGRect, radii: CornerRadii, scale: Double, exclude: Bool = false) {
        self.exclude = exclude ? 1 : 0
        let pixels = pixelRect(rect, scale: scale)
        self.rect = SIMD4(
            Float(pixels.minX),
            Float(pixels.minY),
            Float(pixels.width),
            Float(pixels.height)
        )
        self.radii = radii.scaled(by: scale)
    }

    var bounds: CGRect {
        exclude != 0
            ? .infinite
            : CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y), width: CGFloat(rect.z), height: CGFloat(rect.w))
    }

    var isIntegral: Bool { exclude == 0 && radii == .zero && bounds == bounds.integral }
}

private struct TextTextureKey: Hashable {
    let text: String
    let font: ObjectIdentifier
    let color: Color
    let spacing: TextSpacing
    let scale: Double
    let phase: SIMD2<Double>
}

private struct TextTexture {
    // Keep the key's font identity alive for the lifetime of the texture.
    let font: CTFont
    let texture: any MTLTexture
    let bounds: CGRect
    let canUseMask: Bool
}

private final class EncodeContext {
    let target: any MTLTexture
    let snapshot: (any MTLTexture)?
    let commandBuffer: any MTLCommandBuffer
    let canvas: SIMD4<Float>
    let viewport: CGRect
    var encoder: (any MTLRenderCommandEncoder)?

    init(
        target: any MTLTexture,
        snapshot: (any MTLTexture)?,
        commandBuffer: any MTLCommandBuffer,
        origin: CGPoint
    ) {
        self.target = target
        self.snapshot = snapshot
        self.commandBuffer = commandBuffer
        canvas = SIMD4(Float(target.width), Float(target.height), Float(origin.x), Float(origin.y))
        viewport = CGRect(origin: origin, size: CGSize(width: target.width, height: target.height))
    }

    func endEncoding() {
        encoder?.endEncoding()
        encoder = nil
    }

    /// A device without attachment reads needs a distinct, completed source.
    /// Copy only pixels touched by this draw, in the target's local coordinates.
    func snapshotBackdrop(in rect: MTLScissorRect) throws {
        guard let snapshot else { return }
        endEncoding()
        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw RenderingError.commandBufferCreationFailed
        }
        let origin = MTLOrigin(x: rect.x, y: rect.y, z: 0)
        blit.copy(
            from: target,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: origin,
            sourceSize: MTLSize(width: rect.width, height: rect.height, depth: 1),
            to: snapshot,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: origin
        )
        blit.endEncoding()
    }
}

final class GPUCompositor {
    private let images = ImageResourceCache<any MTLTexture>()
    private let text = ResourceCache<TextTextureKey, TextTexture>()
    private let device: any MTLDevice
    private let commandQueue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private let presentation: (any MTLRenderPipelineState)?
    private let filterPipelines: FilterPipelines
    private let backdrop: MetalRenderer.Backdrop
    private let pixelFormat: MTLPixelFormat
    private let transparentTexture: any MTLTexture

    init(
        device: any MTLDevice,
        commandQueue: any MTLCommandQueue,
        pipeline: any MTLRenderPipelineState,
        presentation: (any MTLRenderPipelineState)?,
        filterPipelines: FilterPipelines,
        backdrop: MetalRenderer.Backdrop,
        pixelFormat: MTLPixelFormat
    ) throws {
        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.presentation = presentation
        self.filterPipelines = filterPipelines
        self.backdrop = backdrop
        self.pixelFormat = pixelFormat
        let transparent = [UInt8](repeating: 0, count: RenderLimits.bytesPerPixel)
        self.transparentTexture = try transparent.withUnsafeBytes { bytes in
            try Self.makeSharedTexture(
                device: device,
                width: 1,
                height: 1,
                bytes: bytes.baseAddress!,
                bytesPerRow: RenderLimits.bytesPerPixel
            )
        }
    }

    func render(_ list: DisplayList, scale: Double) throws -> CGImage {
        let (width, height) = try rasterDimensions(size: list.size, scale: scale, requiresTexture: false)
        let tileWidth = min(width, DecodedImage.maximumTextureDimension)
        let tileHeight = min(
            height,
            DecodedImage.maximumTextureDimension,
            device.maxBufferLength / alignedBytesPerRow(for: tileWidth)
        )
        guard tileHeight > 0 else { throw RenderingError.bufferCreationFailed }

        // Keep every draw in page coordinates so clipping, groups and gradients line up at tile edges.
        let rowBytes = width * RenderLimits.bytesPerPixel
        var pixels = Data(count: try checkedByteCount(bytesPerRow: rowBytes, height: height))
        try pixels.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            for y in stride(from: 0, to: height, by: tileHeight) {
                for x in stride(from: 0, to: width, by: tileWidth) {
                    try autoreleasepool {
                        let offset = y * rowBytes + x * RenderLimits.bytesPerPixel
                        try renderTile(
                            list,
                            scale: scale,
                            origin: CGPoint(x: x, y: y),
                            width: min(width - x, tileWidth),
                            height: min(height - y, tileHeight),
                            into: output.baseAddress!.advanced(by: offset),
                            rowStride: rowBytes
                        )
                    }
                }
            }
        }
        return try image(width: width, height: height, pixels: pixels)
    }

    private func renderTile(
        _ list: DisplayList,
        scale: Double,
        origin: CGPoint,
        width: Int,
        height: Int,
        into output: UnsafeMutableRawPointer,
        rowStride: Int
    ) throws {
        let target = try makeRenderTarget(width: width, height: height, shaderRead: presentation != nil)
        let bytesPerRow = alignedBytesPerRow(for: width)
        let readbackLength = try checkedByteCount(bytesPerRow: bytesPerRow, height: height)
        guard readbackLength <= device.maxBufferLength,
            let readback = device.makeBuffer(length: readbackLength, options: .storageModeShared)
        else {
            throw RenderingError.bufferCreationFailed
        }
        let commandBuffer = try draw(list, scale: scale, into: target, origin: origin) { buffer in
            guard let blit = buffer.makeBlitCommandEncoder() else {
                throw RenderingError.commandBufferCreationFailed
            }
            blit.copy(
                from: target,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: readback,
                destinationOffset: 0,
                destinationBytesPerRow: bytesPerRow,
                destinationBytesPerImage: readbackLength
            )
            blit.endEncoding()
        }
        commandBuffer.waitUntilCompleted()
        try checkCommandStatus(commandBuffer)
        withExtendedLifetime(readback) {
            let source = readback.contents()
            for row in 0..<height {
                output.advanced(by: row * rowStride).copyMemory(
                    from: source.advanced(by: row * bytesPerRow),
                    byteCount: width * RenderLimits.bytesPerPixel
                )
            }
        }
    }

    func render(_ list: DisplayList, scale: Double, into target: any MTLTexture) throws {
        let (width, height) = try rasterDimensions(size: list.size, scale: scale)
        guard target.width == width, target.height == height, target.device === device else {
            throw RenderingError.invalidCanvasSize(list.size)
        }
        let buffer: any MTLCommandBuffer
        // A framebuffer-only drawable cannot be sampled. On the texture-feedback
        // path use a readable intermediate, then present it in one render pass.
        if let presentation, target.isFramebufferOnly || !target.usage.contains(.shaderRead) {
            let frame = try makeRenderTarget(width: width, height: height, shaderRead: true)
            buffer = try draw(list, scale: scale, into: frame) { buffer in
                let encoder = try makeEncoder(target: target, commandBuffer: buffer, loadAction: .dontCare)
                encoder.setRenderPipelineState(presentation)
                encoder.setFragmentTexture(frame, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                encoder.endEncoding()
            }
        } else {
            buffer = try draw(list, scale: scale, into: target)
        }
        // CAMetalLayer.presentsWithTransaction pairs presentation with the resize.
        buffer.waitUntilScheduled()
        try checkCommandStatus(buffer)
    }

    private func checkCommandStatus(_ buffer: any MTLCommandBuffer) throws {
        if buffer.status == .error {
            throw RenderingError.commandFailed(buffer.error?.localizedDescription ?? "Unknown GPU failure.")
        }
    }

    private func draw(
        _ list: DisplayList,
        scale: Double,
        into target: any MTLTexture,
        origin: CGPoint = .zero,
        finish: (any MTLCommandBuffer) throws -> Void = { _ in }
    ) throws -> any MTLCommandBuffer {
        guard let buffer = commandQueue.makeCommandBuffer() else {
            throw RenderingError.commandBufferCreationFailed
        }
        // Every isolated group is clipped to its parent. A single private
        // texture therefore fits every draw, even through nested passes.
        let snapshot =
            backdrop == .copy
            ? try makeRenderTarget(width: target.width, height: target.height, shaderRead: true) : nil
        try encode(
            list.commands,
            into: target,
            snapshot: snapshot,
            origin: origin,
            commandBuffer: buffer,
            scale: scale
        )
        try finish(buffer)
        buffer.commit()
        return buffer
    }

    private func encode(
        _ commands: [DrawCommand],
        into target: any MTLTexture,
        snapshot: (any MTLTexture)?,
        origin: CGPoint,
        commandBuffer: any MTLCommandBuffer,
        scale: Double,
        layer: GroupEffects? = nil
    ) throws {
        let pass = EncodeContext(
            target: target,
            snapshot: snapshot,
            commandBuffer: commandBuffer,
            origin: origin
        )
        defer { pass.endEncoding() }
        _ = try beginPass(pass, action: .clear)
        let plainLayer = layer?.isPlainLayer == true
        let hasFilters = layer.map { $0.hasSpatialFilters || !($0.colorMatrices?.isEmpty ?? true) } ?? false
        let transparencyLayer = layer != nil && !hasFilters && !plainLayer
        var clips: [ClipRegion] = []
        for command in commands {
            let isolated = command.isolatedText(
                underIntegralClip: !transparencyLayer && clips.allSatisfy(\.isIntegral)
                    ? pixelRect(clips.reduce(pass.viewport) { $0.intersection($1.bounds) }, scale: 1 / scale)
                    : nil
            )
            switch isolated ?? command {
            case .clipOut(let rect, let radii):
                clips.append(ClipRegion(rect: rect, radii: radii, scale: scale, exclude: true))
            case .clip(let rect, let radii):
                clips.append(ClipRegion(rect: rect, radii: radii, scale: scale))
            case .restore:
                if !clips.isEmpty { clips.removeLast() }
            case .fill(let rect, let color, let radii):
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: color,
                    kind: .fill,
                    radii: radii.scaled(by: scale),
                    clips: clips,
                    context: pass
                )
            case .stroke(let rect, let color, let lineWidth, let radii):
                guard lineWidth > 0 else { continue }
                let inner = rect.insetBy(dx: lineWidth, dy: lineWidth)
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: color,
                    kind: .stroke,
                    radii: radii.scaled(by: scale),
                    parameterCount: radii.uniform == nil ? 2 : nil,
                    lineWidth: Float(lineWidth * scale),
                    clips: clips,
                    context: pass
                ) { encoder in
                    if radii.uniform == nil {
                        var inset = radii.inset(from: rect, to: inner).scaled(by: scale)
                        encoder.setFragmentBytes(&inset, length: MemoryLayout<CornerRadii>.stride, index: 1)
                    }
                }
            case .gradient(let gradient, let rect):
                let gradientOrigin = gradient.origin * scale
                let axis = gradient.direction ?? .zero
                var stops = [gradient.pattern?.deviceGeometry(scale: scale) ?? .zero]
                for stop in gradient.stops {
                    stops.append(SIMD4(Float(stop.offset * scale), 0, 0, 0))
                    stops.append(stop.color)
                }
                let geometry = SIMD4<Float>(
                    Float(gradientOrigin.x),
                    Float(gradientOrigin.y),
                    Float(axis.x),
                    Float(axis.y)
                )
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: geometry,
                    kind: .gradient,
                    parameterCount: gradient.stops.count,
                    lineWidth: gradient.repeating ? 1 : 0,
                    aspectRatio: Float(gradient.aspectRatio),
                    clips: clips,
                    context: pass
                ) { encoder in
                    try bind(stops, to: encoder, at: 1)
                }
            case .tile(let image, let rect, let pattern):
                guard pattern.isValid else { continue }
                let size = CGSize(width: pattern.size.width * scale, height: pattern.size.height * scale)
                let texture = try imageTexture(image, size: size)
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: pattern.deviceGeometry(scale: scale),
                    kind: .tile,
                    texture: texture,
                    clips: clips,
                    context: pass
                )
            case .image(let image, let rect, let sampling):
                guard rect.width > 0, rect.height > 0 else { continue }
                let bounds = pixelRect(rect, scale: scale)
                let plan = ImageSampling.plan(for: image, to: bounds.size, sampling: sampling)
                let texture = try imageTexture(image, preparation: plan.preparation)
                try encodeItem(
                    bounds,
                    color: SIMD4(1, 1, 1, 1),
                    kind: plan.filter == .nearest ? .nearestImageTexture : .imageTexture,
                    texture: texture,
                    clips: clips,
                    context: pass
                )
            case .text(let string, let font, let color, let textOrigin, let spacing):
                let position = SIMD2(textOrigin.x, textOrigin.y) * scale
                guard position.x.isFinite, position.y.isFinite, spacing.letter.isFinite,
                    spacing.word.isFinite,
                    color.x.isFinite, color.y.isFinite, color.z.isFinite, color.w.isFinite
                else { continue }
                let pixels = position.rounded(.down)
                let key = TextTextureKey(
                    text: string,
                    font: ObjectIdentifier(font),
                    color: color,
                    spacing: spacing,
                    scale: scale,
                    phase: position - pixels
                )
                let run = try text.value(for: key) {
                    let line = GlyphLine(
                        string,
                        font: font,
                        color: color,
                        origin: textOrigin,
                        spacing: spacing,
                        scale: scale
                    )
                    let bounds = line.bounds
                    let texture = try makeTexture(from: line.rasterize(in: bounds))
                    let run = TextTexture(
                        font: font,
                        texture: texture,
                        bounds: bounds.offsetBy(dx: -pixels.x, dy: -pixels.y),
                        canUseMask: line.canUseMask
                    )
                    return (run, texture.allocatedSize + string.utf8.count)
                }
                let bounds = run.bounds.offsetBy(dx: pixels.x, dy: pixels.y)
                let mask =
                    run.canUseMask && !transparencyLayer
                    && clips.allSatisfy {
                        $0.exclude == 0 && BitmapClip($0.bounds, radii: $0.radii).allowsGlyphMask(in: bounds)
                    }
                let glyphKind: RenderKind =
                    isolated != nil ? .isolatedGlyphMask : plainLayer ? .layerGlyphMask : .glyphMask
                try encodeItem(
                    bounds,
                    color: color,
                    kind: mask ? glyphKind : .pixelAlignedTexture,
                    texture: run.texture,
                    clips: clips,
                    context: pass
                )
            case .shadow(let value):
                let clip = clips.reduce(pass.viewport) { $0.intersection($1.bounds) }
                guard let shadow = try ShadowRaster(value, scale: scale, clip: clip) else { continue }
                try encodeItem(
                    shadow.bounds,
                    color: SIMD4(1, 1, 1, 1),
                    kind: .maskTexture,
                    texture: try makeTexture(from: shadow.raster),
                    clips: clips,
                    context: pass
                )
            case .group(let bounds, let effects, let commands):
                guard effects.opacity > 0 else { continue }
                // Keep ancestor clips for the final composite. Cropping the isolated
                // surface to a fractional clip would apply its edge coverage before
                // group opacity and change the resulting color.
                let allocationBounds = clips.reduce(pixelRect(bounds, scale: scale)) {
                    $0.intersection($1.bounds)
                }
                let groupBounds = allocationBounds.intersection(pass.viewport).integral
                guard !groupBounds.isEmpty, !groupBounds.isNull else { continue }
                if effects.needsRasterization {
                    // Rasterize just this isolated layer. Ancestor clips and
                    // source-over blending remain on the destination pass.
                    let layer = try SoftwarePass(scale: scale).rasterize([command], in: groupBounds)
                    try encodeItem(
                        groupBounds,
                        color: SIMD4(1, 1, 1, 1),
                        kind: .pixelAlignedTexture,
                        texture: try makeTexture(from: layer),
                        clips: clips,
                        context: pass
                    )
                    continue
                }
                pass.endEncoding()
                if effects.hasSpatialFilters {
                    let contentBounds = DrawCommand.paintBounds(of: commands).map {
                        pixelRect($0, scale: scale).integral
                    }
                    let inputBounds: CGRect
                    if let contentBounds, !contentBounds.isEmpty, !contentBounds.isNull {
                        inputBounds =
                            effects.requiredInputBounds(
                                for: groupBounds,
                                contentBounds: contentBounds,
                                scale: scale,
                                maximumDimension: RenderLimits.maximumDimension
                            ).integral
                    } else {
                        inputBounds = groupBounds
                    }
                    let sourceTexture = try makeGroupTexture(bounds: inputBounds)
                    let groupSnapshot: (any MTLTexture)?
                    if let snapshot,
                        sourceTexture.width > snapshot.width || sourceTexture.height > snapshot.height
                    {
                        groupSnapshot = try makeRenderTarget(
                            width: sourceTexture.width,
                            height: sourceTexture.height,
                            shaderRead: true
                        )
                    } else {
                        groupSnapshot = snapshot
                    }
                    try encode(
                        commands,
                        into: sourceTexture,
                        snapshot: groupSnapshot,
                        origin: inputBounds.origin,
                        commandBuffer: commandBuffer,
                        scale: scale,
                        layer: effects
                    )
                    let filteredTexture = try applySpatialFilters(
                        effects.filters,
                        to: sourceTexture,
                        scale: scale,
                        commandBuffer: commandBuffer
                    )
                    try encodeItem(
                        inputBounds,
                        drawBounds: groupBounds,
                        color: SIMD4(1, 1, 1, Float(effects.opacity)),
                        kind: .groupTexture,
                        parameterCount: 0,
                        texture: filteredTexture,
                        clips: clips,
                        context: pass
                    )
                    continue
                }
                let texture = try makeGroupTexture(bounds: groupBounds)
                try encode(
                    commands,
                    into: texture,
                    snapshot: snapshot,
                    origin: groupBounds.origin,
                    commandBuffer: commandBuffer,
                    scale: scale,
                    layer: effects
                )
                let matrices = effects.colorMatrices ?? []
                try encodeItem(
                    groupBounds,
                    color: SIMD4(1, 1, 1, Float(effects.opacity)),
                    kind: .groupTexture,
                    parameterCount: matrices.count,
                    texture: texture,
                    clips: clips,
                    context: pass
                ) { encoder in
                    try bind(matrices, to: encoder, at: 1)
                }
            }
        }
    }

    private func beginPass(
        _ context: EncodeContext,
        action: MTLLoadAction
    ) throws -> any MTLRenderCommandEncoder {
        let encoder = try makeEncoder(
            target: context.target,
            commandBuffer: context.commandBuffer,
            loadAction: action
        )
        encoder.setRenderPipelineState(pipeline)
        if backdrop != .framebuffer {
            encoder.setFragmentTexture(context.snapshot ?? context.target, index: 1)
        }
        var empty = SIMD4<Float>.zero
        encoder.setFragmentBytes(&empty, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setFragmentBytes(&empty, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        context.encoder = encoder
        return encoder
    }

    private func makeEncoder(
        target: any MTLTexture,
        commandBuffer: any MTLCommandBuffer,
        loadAction: MTLLoadAction
    ) throws -> any MTLRenderCommandEncoder {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = loadAction
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RenderingError.renderPassCreationFailed
        }
        return encoder
    }

    private func makeGroupTexture(bounds: CGRect) throws -> any MTLTexture {
        guard (1...RenderLimits.maximumDimension).contains(bounds.width),
            (1...RenderLimits.maximumDimension).contains(bounds.height)
        else {
            throw RenderingError.groupLimitExceeded(bounds.size)
        }
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        return try makeRenderTarget(width: width, height: height, shaderRead: true)
    }

    private func makeRenderTarget(width: Int, height: Int, shaderRead: Bool) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = shaderRead ? [.renderTarget, .shaderRead] : [.renderTarget]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RenderingError.textureCreationFailed
        }
        return texture
    }

    /// Metal accepts at most 4 KiB of inline fragment data. Keep larger arrays in a buffer.
    private func bind<Element>(
        _ values: [Element],
        to encoder: any MTLRenderCommandEncoder,
        at index: Int
    ) throws {
        guard !values.isEmpty else { return }
        try values.withUnsafeBytes { bytes in
            if bytes.count <= 4096 {
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: index)
            } else {
                guard bytes.count <= device.maxBufferLength,
                    let buffer = device.makeBuffer(
                        bytes: bytes.baseAddress!,
                        length: bytes.count,
                        options: .storageModeShared
                    )
                else { throw RenderingError.bufferCreationFailed }
                encoder.setFragmentBuffer(buffer, offset: 0, index: index)
            }
        }
    }

    private func makeFilterTexture(width: Int, height: Int) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RenderingError.textureCreationFailed
        }
        return texture
    }

    private func dispatch(
        _ pipeline: any MTLComputePipelineState,
        width: Int,
        height: Int,
        on encoder: any MTLComputeCommandEncoder
    ) {
        let threadWidth = min(16, max(1, pipeline.threadExecutionWidth))
        let threadHeight = min(16, max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth))
        let threadsPerGroup = MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        let groups = MTLSize(
            width: (width + threadWidth - 1) / threadWidth,
            height: (height + threadHeight - 1) / threadHeight,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
    }

    private func encodeGaussianBlur(
        source: any MTLTexture,
        destination: any MTLTexture,
        scratch: any MTLTexture,
        sigma: Double,
        commandBuffer: any MTLCommandBuffer
    ) throws {
        if sigma > directGaussianMaxSigma {
            let maxSigma = min(
                Double(max(source.width, source.height)) * 2,
                RenderLimits.maximumDimension * 2
            )
            let clamped = Float(min(sigma, maxSigma))
            guard clamped.isFinite, clamped > 0 else { return }
            let mps = MPSImageGaussianBlur(device: device, sigma: clamped)
            mps.edgeMode = .zero
            mps.encode(commandBuffer: commandBuffer, sourceTexture: source, destinationTexture: destination)
            return
        }
        let weights = gaussianWeights(sigma: sigma)
        let radius = UInt32(weights.count - 1)
        let width = source.width
        let height = source.height

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RenderingError.commandBufferCreationFailed
        }
        encoder.setComputePipelineState(filterPipelines.blur1D)
        try weights.withUnsafeBytes { bytes in
            if bytes.count <= 4096 {
                encoder.setBytes(bytes.baseAddress!, length: bytes.count, index: 1)
            } else {
                guard bytes.count <= device.maxBufferLength,
                    let buffer = device.makeBuffer(
                        bytes: bytes.baseAddress!,
                        length: bytes.count,
                        options: .storageModeShared
                    )
                else { throw RenderingError.bufferCreationFailed }
                encoder.setBuffer(buffer, offset: 0, index: 1)
            }
        }

        // Horizontal pass: source -> scratch
        var horizontal = BlurUniforms(step: SIMD2(1, 0), radius: radius)
        encoder.setBytes(&horizontal, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(scratch, index: 1)
        dispatch(filterPipelines.blur1D, width: width, height: height, on: encoder)

        // Vertical pass: scratch -> destination
        var vertical = BlurUniforms(step: SIMD2(0, 1), radius: radius)
        encoder.setBytes(&vertical, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encoder.setTexture(scratch, index: 0)
        encoder.setTexture(destination, index: 1)
        dispatch(filterPipelines.blur1D, width: width, height: height, on: encoder)
        encoder.endEncoding()
    }

    private func applySpatialFilters(
        _ filters: [FilterOperation],
        to source: any MTLTexture,
        scale: Double,
        commandBuffer: any MTLCommandBuffer
    ) throws -> any MTLTexture {
        let width = source.width
        let height = source.height
        var current: any MTLTexture = source
        var ping: (any MTLTexture)?
        var pong: (any MTLTexture)?
        var aux: (any MTLTexture)?

        func nextTarget() throws -> any MTLTexture {
            if let existing = ping, existing !== current { return existing }
            if let existing = pong, existing !== current { return existing }
            let created = try makeFilterTexture(width: width, height: height)
            if ping == nil {
                ping = created
            } else {
                pong = created
            }
            return created
        }

        func scratchTexture(excluding a: any MTLTexture, and b: any MTLTexture) throws -> any MTLTexture {
            if let existing = aux, existing !== a, existing !== b { return existing }
            if let existing = ping, existing !== a, existing !== b { return existing }
            if let existing = pong, existing !== a, existing !== b { return existing }
            let created = try makeFilterTexture(width: width, height: height)
            aux = created
            return created
        }

        for operation in filters {
            switch operation {
            case .colorMatrix(var matrix):
                let destination = try nextTarget()
                guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                    throw RenderingError.commandBufferCreationFailed
                }
                encoder.setComputePipelineState(filterPipelines.colorMatrix)
                encoder.setTexture(current, index: 0)
                encoder.setTexture(destination, index: 1)
                encoder.setBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 0)
                dispatch(filterPipelines.colorMatrix, width: width, height: height, on: encoder)
                encoder.endEncoding()
                current = destination

            case .blur(let radius) where radius > 0:
                let sigma = clampedBlurSigma(radius: radius, scale: scale, width: width, height: height)
                guard sigma > 0 else { continue }
                let destination = try nextTarget()
                let scratch = try scratchTexture(excluding: current, and: destination)
                try encodeGaussianBlur(
                    source: current,
                    destination: destination,
                    scratch: scratch,
                    sigma: sigma,
                    commandBuffer: commandBuffer
                )
                current = destination

            case .blur:
                break

            case .dropShadow(let offset, let blur, let color):
                let clampedColor = simd_clamp(color, .zero, SIMD4(repeating: 1))
                guard clampedColor.w > 0 else { continue }
                let dx = offset.width * scale
                let dy = offset.height * scale
                guard dx.isFinite, dy.isFinite,
                    abs(dx) <= Double(width) + 1, abs(dy) <= Double(height) + 1
                else { continue }
                let destination = try nextTarget()
                let blurredSource: any MTLTexture
                let sigma = clampedBlurSigma(radius: blur, scale: scale, width: width, height: height)
                if sigma > 0 {
                    let blurred = try scratchTexture(excluding: current, and: destination)
                    try encodeGaussianBlur(
                        source: current,
                        destination: blurred,
                        scratch: destination,
                        sigma: sigma,
                        commandBuffer: commandBuffer
                    )
                    blurredSource = blurred
                } else {
                    blurredSource = current
                }
                guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                    throw RenderingError.commandBufferCreationFailed
                }
                var uniforms = DropShadowUniforms(
                    premultipliedColor: SIMD4(
                        clampedColor.x * clampedColor.w,
                        clampedColor.y * clampedColor.w,
                        clampedColor.z * clampedColor.w,
                        clampedColor.w
                    ),
                    offset: SIMD2(Float(dx), Float(dy))
                )
                encoder.setComputePipelineState(filterPipelines.dropShadowComposite)
                encoder.setTexture(current, index: 0)
                encoder.setTexture(blurredSource, index: 1)
                encoder.setTexture(destination, index: 2)
                encoder.setBytes(&uniforms, length: MemoryLayout<DropShadowUniforms>.stride, index: 0)
                dispatch(filterPipelines.dropShadowComposite, width: width, height: height, on: encoder)
                encoder.endEncoding()
                current = destination
            }
        }
        return current
    }

    private func encodeItem(
        _ bounds: CGRect,
        drawBounds: CGRect? = nil,
        color: Color,
        kind: RenderKind,
        radii: CornerRadii = .zero,
        parameterCount: Int? = nil,
        lineWidth: Float = 0,
        aspectRatio: Float = 1,
        texture: (any MTLTexture)? = nil,
        clips: [ClipRegion],
        context: EncodeContext,
        bindParameters: (any MTLRenderCommandEncoder) throws -> Void = { _ in }
    ) throws {
        guard bounds.width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else {
            return
        }
        let viewport = context.viewport
        let clipBounds = clips.reduce(viewport) { $0.intersection($1.bounds) }
        var visible = bounds.intersection(clipBounds)
        if let drawBounds { visible = visible.intersection(drawBounds) }
        let scissor = visible.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            .integral.intersection(CGRect(origin: .zero, size: viewport.size))
        guard !scissor.isEmpty, !scissor.isNull else { return }
        let region = MTLScissorRect(
            x: Int(scissor.minX),
            y: Int(scissor.minY),
            width: Int(scissor.width),
            height: Int(scissor.height)
        )
        try context.snapshotBackdrop(in: region)
        let encoder = try context.encoder ?? beginPass(context, action: .load)
        if backdrop == .textureBarrier {
            encoder.memoryBarrier(scope: .renderTargets, after: .fragment, before: .fragment)
        }
        encoder.setScissorRect(region)
        try bindParameters(encoder)
        // Straight clips already intersect the scissor and visible rectangle.
        let shapes = clips.filter { $0.radii != .zero || $0.exclude != 0 }
        guard let clipCount = UInt32(exactly: shapes.count),
            let count = UInt32(exactly: parameterCount ?? 0)
        else { throw RenderingError.bufferCreationFailed }
        try bind(shapes, to: encoder, at: 2)
        var uniforms = DrawUniforms(
            rect: SIMD4(
                Float(bounds.minX),
                Float(bounds.minY),
                Float(bounds.width),
                Float(bounds.height)
            ),
            visible: SIMD4(
                Float(visible.minX),
                Float(visible.minY),
                Float(visible.maxX),
                Float(visible.maxY)
            ),
            color: color,
            canvas: context.canvas,
            radii: radii,
            lineWidth: lineWidth,
            aspectRatio: aspectRatio,
            kind: kind.rawValue,
            parameterCount: count,
            clipCount: clipCount
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture ?? transparentTexture, index: 0)
        encoder.drawPrimitives(
            type: .triangle,
            vertexStart: 0,
            vertexCount: CompositorConstants.quadVertexCount
        )
    }

    private func imageTexture(_ image: CGImage, size: CGSize) throws -> any MTLTexture {
        let plan = ImageSampling.plan(for: image, to: size, sampling: .auto)
        return try imageTexture(image, preparation: plan.preparation)
    }

    private func imageTexture(_ image: CGImage, preparation: ImageSampling.Preparation) throws
        -> any MTLTexture
    {
        try images.resource(for: image, preparation: preparation) { prepared in
            try makeTexture(from: prepared ?? ImageSampling.raster(of: image))
        }
    }

    private func makeTexture(from raster: Raster) throws -> any MTLTexture {
        try raster.pixels.withUnsafeBytes { bytes in
            try Self.makeSharedTexture(
                device: device,
                width: raster.width,
                height: raster.height,
                bytes: bytes.baseAddress!,
                bytesPerRow: raster.width * RenderLimits.bytesPerPixel
            )
        }
    }

    private static func makeSharedTexture(
        device: any MTLDevice,
        width: Int,
        height: Int,
        bytes: UnsafeRawPointer,
        bytesPerRow: Int
    ) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RenderingError.textureCreationFailed
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: bytes,
            bytesPerRow: bytesPerRow
        )
        return texture
    }
}
