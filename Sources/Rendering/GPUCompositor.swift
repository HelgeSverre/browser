import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal
import MetalPerformanceShaders
import os

struct FilterPipelines {
    let colorMatrix: any MTLComputePipelineState
    let blur1D: any MTLComputePipelineState
    let dropShadowComposite: any MTLComputePipelineState
    let backdrop: any MTLComputePipelineState
    let coverage: any MTLComputePipelineState
}

private struct BlurUniforms {
    var step: SIMD2<Int32>
    var radius: UInt32
    var mirrorsEdges: UInt32
}

private struct BackdropUniforms {
    var origin: SIMD2<UInt32>
    var size: SIMD2<UInt32>
    var factor: UInt32
}

private struct CoverageUniforms {
    var origin: SIMD2<Float>
    var extent: SIMD2<Float>
}

private struct DropShadowUniforms {
    var premultipliedColor: SIMD4<Float>
    var offset: SIMD2<Float>
}

private enum CompositorConstants {
    static let quadVertexCount = 6
    static let atlasSize = 2048
    static let maxAtlasRunSide = 512
    static let inlineByteLimit = 4096
    static let defaultArenaCapacity = 512 * 1024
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

/// Mirrors the Metal DrawUniforms layout, including the alignment of the SIMD fields (128 bytes).
private struct DrawUniforms {
    var rect: SIMD4<Float>
    var visible: SIMD4<Float>
    var color: SIMD4<Float>
    var canvas: SIMD4<Float>
    var radii: CornerRadii
    var uvOrigin: SIMD2<Float>
    var lineWidth: Float
    var aspectRatio: Float
    var kind: Int32
    var parameterCount: UInt32
    var clipCount: UInt32
    var blendMode: UInt32
}

/// Mirrors the Metal BatchUniforms layout (32 bytes).
private struct BatchUniforms {
    var canvas: SIMD4<Float>
    var clipCount: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

/// Mirrors the Metal BatchInstance layout (96 bytes).
private struct BatchInstance {
    var rect: SIMD4<Float>
    var visible: SIMD4<Float>
    var color: SIMD4<Float>
    var radii: CornerRadii
    var uvOrigin: SIMD2<Float>
    var lineWidth: Float
    var kind: Int32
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

    var isShape: Bool { radii != .zero || exclude != 0 }

    var isIntegral: Bool { exclude == 0 && radii == .zero && bounds == bounds.integral }
}

/// Tracks the clip stack with O(1) current bounds, shape-clip list, and integrality checks
/// to avoid per-draw `clips.filter` and `clips.reduce` allocations.
private struct ClipStack {
    private(set) var regions: [ClipRegion] = []
    private(set) var shapeRegions: [ClipRegion] = []
    private var boundsStack: [CGRect]
    private var nonIntegralCount = 0

    init(viewport: CGRect) {
        boundsStack = [viewport]
    }

    var currentBounds: CGRect { boundsStack[boundsStack.count - 1] }
    var allIntegral: Bool { nonIntegralCount == 0 }
    var hasShapeClips: Bool { !shapeRegions.isEmpty }

    mutating func push(_ region: ClipRegion) {
        regions.append(region)
        boundsStack.append(currentBounds.intersection(region.bounds))
        if region.isShape { shapeRegions.append(region) }
        if !region.isIntegral { nonIntegralCount += 1 }
    }

    @discardableResult
    mutating func pop() -> Bool {
        guard let removed = regions.popLast() else { return false }
        boundsStack.removeLast()
        if removed.isShape { shapeRegions.removeLast() }
        if !removed.isIntegral { nonIntegralCount -= 1 }
        return true
    }

    func allowsGlyphMask(in bounds: CGRect) -> Bool {
        if allIntegral { return true }
        return regions.allSatisfy {
            $0.exclude == 0 && BitmapClip($0.bounds, radii: $0.radii).allowsGlyphMask(in: bounds)
        }
    }
}

private struct MaskRunKey: Hashable {
    let text: String
    let font: ObjectIdentifier
    let spacing: TextSpacing
    let scale: Double
    let phaseX: UInt8
    let positionsHash: Int
}

private struct ColorTextKey: Hashable {
    let text: String
    let font: ObjectIdentifier
    let color: Color
    let spacing: TextSpacing
    let scale: Double
    let phaseX: Double
    let stroke: TextStroke?
}

private struct StandaloneMaskRun {
    // Keep the key's font identity alive for the lifetime of the texture.
    let font: CTFont
    let texture: any MTLTexture
    let bounds: CGRect
}

private struct ColorTextTexture {
    // Keep the key's font identity alive for the lifetime of the texture.
    let font: CTFont
    let texture: any MTLTexture
    let bounds: CGRect
}

private struct AtlasGlyphEntry {
    let atlasX: Int
    let atlasY: Int
    let offsetX: Int
    let offsetY: Int
    let width: Int
    let height: Int

    var isEmpty: Bool { width == 0 || height == 0 }
}

private struct AtlasRunEntry {
    let atlasX: Int
    let atlasY: Int
    let bounds: CGRect
}

/// Persistent shelf-packed `.r8Unorm` glyph and text mask atlas.
/// Generations are strictly append-only so resetting allocates a fresh `MTLTexture`
/// and never overwrites slots referenced by an in-flight `MTLCommandBuffer`.
private final class GlyphAtlas {
    private struct Shelf {
        let y: Int
        let height: Int
        var nextX: Int
    }

    private let device: any MTLDevice
    let size: Int
    private(set) var texture: any MTLTexture
    private(set) var generation: UInt64 = 0
    private var shelves: [Shelf] = []
    private var nextShelfY = 0
    private var glyphs: [GlyphCoverageKey: AtlasGlyphEntry] = [:]
    private var runs: [MaskRunKey: AtlasRunEntry] = [:]
    // Keep font identities alive without ARC traffic on every atlas dictionary hit.
    private var retainedFonts: [ObjectIdentifier: CTFont] = [:]
    private var scratch = GrayScratchContext()

    init(device: any MTLDevice, size: Int = CompositorConstants.atlasSize) throws {
        self.device = device
        self.size = size
        self.texture = try Self.makeAtlasTexture(device: device, size: size)
    }

    private static func makeAtlasTexture(device: any MTLDevice, size: Int) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: size,
            height: size,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw RenderingError.textureCreationFailed
        }
        return texture
    }

    private func reset() throws {
        texture = try Self.makeAtlasTexture(device: device, size: size)
        generation &+= 1
        shelves.removeAll(keepingCapacity: true)
        nextShelfY = 0
        glyphs.removeAll(keepingCapacity: true)
        runs.removeAll(keepingCapacity: true)
        retainedFonts.removeAll(keepingCapacity: true)
    }

    private func allocate(width: Int, height: Int) -> (x: Int, y: Int)? {
        let paddedW = width + 1
        let paddedH = height + 1
        guard paddedW <= size, paddedH <= size else { return nil }
        for index in shelves.indices {
            let shelf = shelves[index]
            if shelf.height >= paddedH, shelf.height <= paddedH + 8, shelf.nextX + paddedW <= size {
                let x = shelf.nextX
                shelves[index].nextX = x + paddedW
                return (x, shelf.y)
            }
        }
        if nextShelfY + paddedH <= size {
            let y = nextShelfY
            shelves.append(Shelf(y: y, height: paddedH, nextX: paddedW))
            nextShelfY = y + paddedH
            return (0, y)
        }
        return nil
    }

    func glyph(
        font: CTFont,
        fontID: ObjectIdentifier,
        glyph: CGGlyph,
        glyphBounds: CGRect,
        phase: UInt8,
        scale: Double,
        onBeforeReset: () throws -> Void
    ) throws -> AtlasGlyphEntry? {
        let key = GlyphCoverageKey(font: fontID, glyph: glyph, phase: phase, scale: scale)
        if let hit = glyphs[key] { return hit }
        var created: AtlasGlyphEntry?
        let ok = try scratch.rasterizeGlyph(
            font: font,
            glyph: glyph,
            glyphBounds: glyphBounds,
            phase: phase,
            scale: scale
        ) { offsetX, offsetY, width, height, basePtr, bytesPerRow in
            if width == 0 || height == 0 || basePtr == nil {
                let empty = AtlasGlyphEntry(
                    atlasX: 0,
                    atlasY: 0,
                    offsetX: 0,
                    offsetY: 0,
                    width: 0,
                    height: 0
                )
                retainedFonts[fontID] = font
                glyphs[key] = empty
                created = empty
                return
            }
            guard width + 1 <= size, height + 1 <= size else { return }
            let slot: (x: Int, y: Int)
            if let existing = allocate(width: width, height: height) {
                slot = existing
            } else {
                try onBeforeReset()
                try reset()
                guard let fresh = allocate(width: width, height: height) else { return }
                slot = fresh
            }
            texture.replace(
                region: MTLRegionMake2D(slot.x, slot.y, width, height),
                mipmapLevel: 0,
                withBytes: basePtr!,
                bytesPerRow: bytesPerRow
            )
            let entry = AtlasGlyphEntry(
                atlasX: slot.x,
                atlasY: slot.y,
                offsetX: offsetX,
                offsetY: offsetY,
                width: width,
                height: height
            )
            retainedFonts[fontID] = font
            glyphs[key] = entry
            created = entry
        }
        return ok ? created : nil
    }

    func runMask(
        key: MaskRunKey,
        line: GlyphLine,
        bounds: CGRect,
        pixelsOrigin: CGPoint,
        font: CTFont,
        onBeforeReset: () throws -> Void
    ) throws -> AtlasRunEntry? {
        if let hit = runs[key] { return hit }
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        guard width > 0, height > 0,
            width <= CompositorConstants.maxAtlasRunSide,
            height <= CompositorConstants.maxAtlasRunSide,
            let mask = scratch.bitmap(width: width, height: height),
            let buffer = mask.data
        else { return nil }
        let pitch = mask.bytesPerRow
        for y in 0..<height { memset(buffer + y * pitch, 0, width) }
        line.draw(in: mask, maskBounds: bounds)
        mask.flush()

        let slot: (x: Int, y: Int)
        if let existing = allocate(width: width, height: height) {
            slot = existing
        } else {
            try onBeforeReset()
            try reset()
            guard let fresh = allocate(width: width, height: height) else { return nil }
            slot = fresh
        }
        texture.replace(
            region: MTLRegionMake2D(slot.x, slot.y, width, height),
            mipmapLevel: 0,
            withBytes: buffer,
            bytesPerRow: pitch
        )
        let entry = AtlasRunEntry(
            atlasX: slot.x,
            atlasY: slot.y,
            bounds: bounds.offsetBy(dx: -pixelsOrigin.x, dy: -pixelsOrigin.y)
        )
        retainedFonts[ObjectIdentifier(font)] = font
        runs[key] = entry
        return entry
    }

    func makeStandaloneR8Texture(for line: GlyphLine, bounds: CGRect) throws -> any MTLTexture {
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        _ = try rasterDimensions(size: bounds.size, scale: 1)
        guard let mask = scratch.bitmap(width: width, height: height), let buffer = mask.data else {
            throw RenderingError.bitmapContextCreationFailed
        }
        let pitch = mask.bytesPerRow
        for y in 0..<height { memset(buffer + y * pitch, 0, width) }
        line.draw(in: mask, maskBounds: bounds)
        mask.flush()

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: descriptor) else {
            throw RenderingError.textureCreationFailed
        }
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: buffer,
            bytesPerRow: pitch
        )
        return tex
    }
}

private struct RecycledBuffers: @unchecked Sendable {
    let buffers: [any MTLBuffer]
}

/// Thread-safe recycle pool for shared GPU batch buffers returned once their
/// `MTLCommandBuffer` finishes executing.
private final class BufferPool: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var available: [any MTLBuffer] = []
    private let maxCachedBuffers = 4

    func acquire(device: any MTLDevice, minimumLength: Int) throws -> any MTLBuffer {
        lock.lock()
        if let index = available.firstIndex(where: { $0.length >= minimumLength }) {
            let buffer = available.remove(at: index)
            lock.unlock()
            return buffer
        }
        lock.unlock()

        let length = max(minimumLength, CompositorConstants.defaultArenaCapacity)
        guard length <= device.maxBufferLength,
            let buffer = device.makeBuffer(length: length, options: .storageModeShared)
        else {
            throw RenderingError.bufferCreationFailed
        }
        return buffer
    }

    func recycle(_ recycled: RecycledBuffers) {
        guard !recycled.buffers.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for buffer in recycled.buffers {
            if available.count < maxCachedBuffers {
                available.append(buffer)
            } else if let smallest = available.indices.min(by: {
                available[$0].length < available[$1].length
            }), available[smallest].length < buffer.length {
                available[smallest] = buffer
            }
        }
    }
}

/// Per-command-buffer linear arena allocator backed by `BufferPool`.
private final class FrameArena {
    private let device: any MTLDevice
    private let pool: BufferPool
    private(set) var usedBuffers: [any MTLBuffer] = []
    private var current: (any MTLBuffer)?
    private var offset = 0

    init(device: any MTLDevice, pool: BufferPool) {
        self.device = device
        self.pool = pool
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws -> (buffer: any MTLBuffer, offset: Int) {
        let alignedOffset = (offset + 15) & ~15
        if let current, alignedOffset + bytes.count <= current.length {
            current.contents().advanced(by: alignedOffset).copyMemory(
                from: bytes.baseAddress!,
                byteCount: bytes.count
            )
            offset = alignedOffset + bytes.count
            return (current, alignedOffset)
        }
        let fresh = try pool.acquire(device: device, minimumLength: bytes.count)
        fresh.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        usedBuffers.append(fresh)
        current = fresh
        offset = bytes.count
        return (fresh, 0)
    }
}

private enum ActivePipeline {
    case none
    case item
    case batch
}

private final class CommandStream {
    var current: any MTLCommandBuffer

    init(_ buffer: any MTLCommandBuffer) {
        self.current = buffer
    }
}

private final class EncodeContext {
    let target: any MTLTexture
    let snapshot: (any MTLTexture)?
    let commandStream: CommandStream
    let arena: FrameArena
    let canvas: SIMD4<Float>
    let viewport: CGRect
    var encoder: (any MTLRenderCommandEncoder)?
    var activePipeline: ActivePipeline = .none
    var boundTextureID: ObjectIdentifier?
    var pendingBatch: [BatchInstance] = []

    var commandBuffer: any MTLCommandBuffer { commandStream.current }

    init(
        target: any MTLTexture,
        snapshot: (any MTLTexture)?,
        commandStream: CommandStream,
        arena: FrameArena,
        origin: CGPoint
    ) {
        self.target = target
        self.snapshot = snapshot
        self.commandStream = commandStream
        self.arena = arena
        canvas = SIMD4(Float(target.width), Float(target.height), Float(origin.x), Float(origin.y))
        viewport = CGRect(origin: origin, size: CGSize(width: target.width, height: target.height))
    }

    func endEncoding() {
        encoder?.endEncoding()
        encoder = nil
        activePipeline = .none
        boundTextureID = nil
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

private struct OffscreenKey: Equatable {
    let width: Int
    let height: Int
    let pixelFormat: MTLPixelFormat
    let shaderRead: Bool
}

private struct ShadowKey: Hashable {
    let shadow: BoxShadow
    let scale: Double
    let clip: CGRect
}

final class GPUCompositor {
    private let images = ImageResourceCache<any MTLTexture>()
    private let shadows = ResourceCache<ShadowKey, (bounds: CGRect, texture: any MTLTexture)>()
    private let shapedRuns = ResourceCache<ShapedRunKey, ShapedLine>(
        totalCostLimit: 8 * 1024 * 1024,
        countLimit: 4096
    )
    private let standaloneMasks = ResourceCache<MaskRunKey, StandaloneMaskRun>(
        totalCostLimit: 16 * 1024 * 1024,
        countLimit: 1024
    )
    private let colorText = ResourceCache<ColorTextKey, ColorTextTexture>(
        totalCostLimit: 16 * 1024 * 1024,
        countLimit: 1024
    )
    private let glyphAtlas: GlyphAtlas
    private let bufferPool = BufferPool()
    private let device: any MTLDevice
    private let commandQueue: any MTLCommandQueue
    private let library: any MTLLibrary
    private let pipeline: any MTLRenderPipelineState
    private let batchPipeline: (any MTLRenderPipelineState)?
    private let presentation: (any MTLRenderPipelineState)?
    private var cachedFilterPipelines: FilterPipelines?
    private let backdrop: MetalRenderer.Backdrop
    private let pixelFormat: MTLPixelFormat
    private let transparentTexture: any MTLTexture
    private var cachedOffscreenTarget: (key: OffscreenKey, texture: any MTLTexture)?
    private var cachedOffscreenReadback: (key: OffscreenKey, buffer: any MTLBuffer)?
    private struct PlacedAtlasGlyph {
        let atlasX: Int
        let atlasY: Int
        let destX: Int
        let destY: Int
        let width: Int
        let height: Int
    }

    private var placedAtlasGlyphs: [PlacedAtlasGlyph] = []

    init(
        device: any MTLDevice,
        commandQueue: any MTLCommandQueue,
        library: any MTLLibrary,
        pipeline: any MTLRenderPipelineState,
        batchPipeline: (any MTLRenderPipelineState)?,
        presentation: (any MTLRenderPipelineState)?,
        backdrop: MetalRenderer.Backdrop,
        pixelFormat: MTLPixelFormat
    ) throws {
        self.device = device
        self.commandQueue = commandQueue
        self.library = library
        self.pipeline = pipeline
        self.batchPipeline = batchPipeline
        self.presentation = presentation
        self.backdrop = backdrop
        self.pixelFormat = pixelFormat
        self.glyphAtlas = try GlyphAtlas(device: device)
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

    private func filterPipelines() throws -> FilterPipelines {
        if let cachedFilterPipelines { return cachedFilterPipelines }
        guard let colorMatrixFn = library.makeFunction(name: "filterColorMatrix"),
            let blur1DFn = library.makeFunction(name: "filterBlur1D"),
            let dropShadowFn = library.makeFunction(name: "filterDropShadowComposite"),
            let backdropFn = library.makeFunction(name: "filterBackdrop"),
            let coverageFn = library.makeFunction(name: "filterCoverage")
        else {
            throw RenderingError.shaderCompilationFailed(
                "The filter compute shader entry points are missing."
            )
        }
        do {
            let compiled = FilterPipelines(
                colorMatrix: try device.makeComputePipelineState(function: colorMatrixFn),
                blur1D: try device.makeComputePipelineState(function: blur1DFn),
                dropShadowComposite: try device.makeComputePipelineState(function: dropShadowFn),
                backdrop: try device.makeComputePipelineState(function: backdropFn),
                coverage: try device.makeComputePipelineState(function: coverageFn)
            )
            cachedFilterPipelines = compiled
            return compiled
        } catch {
            throw RenderingError.pipelineCreationFailed(error.localizedDescription)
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
        let byteCount = try checkedByteCount(bytesPerRow: rowBytes, height: height)
        // Each tile unconditionally overwrites its region via readback copy, so skip zero-filling.
        let storage = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        do {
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
                            into: storage.advanced(by: offset),
                            rowStride: rowBytes
                        )
                    }
                }
            }
        } catch {
            storage.deallocate()
            throw error
        }
        let pixels = Data(
            bytesNoCopy: storage,
            count: byteCount,
            deallocator: .custom { pointer, _ in pointer.deallocate() }
        )
        return try image(width: width, height: height, pixels: pixels)
    }

    private func reusableOffscreenTarget(
        width: Int,
        height: Int,
        shaderRead: Bool
    ) throws -> any MTLTexture {
        let key = OffscreenKey(width: width, height: height, pixelFormat: pixelFormat, shaderRead: shaderRead)
        if let cached = cachedOffscreenTarget, cached.key == key {
            return cached.texture
        }
        let texture = try makeRenderTarget(width: width, height: height, shaderRead: shaderRead)
        cachedOffscreenTarget = (key, texture)
        return texture
    }

    private func reusableOffscreenReadback(
        width: Int,
        height: Int,
        shaderRead: Bool,
        length: Int
    ) throws -> any MTLBuffer {
        let key = OffscreenKey(width: width, height: height, pixelFormat: pixelFormat, shaderRead: shaderRead)
        if let cached = cachedOffscreenReadback, cached.key == key, cached.buffer.length >= length {
            return cached.buffer
        }
        guard length <= device.maxBufferLength,
            let buffer = device.makeBuffer(length: length, options: .storageModeShared)
        else {
            throw RenderingError.bufferCreationFailed
        }
        cachedOffscreenReadback = (key, buffer)
        return buffer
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
        let shaderRead = presentation != nil
        let target = try reusableOffscreenTarget(width: width, height: height, shaderRead: shaderRead)
        let bytesPerRow = alignedBytesPerRow(for: width)
        let readbackLength = try checkedByteCount(bytesPerRow: bytesPerRow, height: height)
        let readback = try reusableOffscreenReadback(
            width: width,
            height: height,
            shaderRead: shaderRead,
            length: readbackLength
        )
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
            let copyBytes = width * RenderLimits.bytesPerPixel
            if bytesPerRow == rowStride && copyBytes == rowStride {
                output.copyMemory(from: source, byteCount: bytesPerRow * height)
            } else {
                for row in 0..<height {
                    output.advanced(by: row * rowStride).copyMemory(
                        from: source.advanced(by: row * bytesPerRow),
                        byteCount: copyBytes
                    )
                }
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
        } else if target.isFramebufferOnly, DrawCommand.hasBackdropFilter(in: list.commands) {
            // A backdrop filter reads the pixels back.
            let frame = try makeRenderTarget(width: width, height: height, shaderRead: true)
            buffer = try draw(list, scale: scale, into: frame) { buffer in
                try copy(frame, to: target, commandBuffer: buffer)
            }
        } else {
            buffer = try draw(list, scale: scale, into: target)
        }
        // CAMetalLayer.presentsWithTransaction pairs presentation with the resize.
        buffer.waitUntilScheduled()
        try checkCommandStatus(buffer)
    }

    private func copy(
        _ frame: any MTLTexture,
        to target: any MTLTexture,
        commandBuffer: any MTLCommandBuffer
    ) throws {
        let context = EncodeContext(
            target: target,
            snapshot: nil,
            commandStream: CommandStream(commandBuffer),
            arena: FrameArena(device: device, pool: bufferPool),
            origin: .zero
        )
        defer { context.endEncoding() }
        _ = try beginPass(context, action: .clear)
        try encodeItem(
            context.viewport,
            color: SIMD4(1, 1, 1, 1),
            kind: .pixelAlignedTexture,
            texture: frame,
            clips: ClipStack(viewport: context.viewport),
            context: context
        )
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
        let stream = CommandStream(buffer)
        let arena = FrameArena(device: device, pool: bufferPool)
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
            commandStream: stream,
            arena: arena,
            scale: scale
        )
        let finalBuffer = stream.current
        try finish(finalBuffer)
        let usedBuffers = arena.usedBuffers
        if !usedBuffers.isEmpty {
            let pool = bufferPool
            let recycled = RecycledBuffers(buffers: usedBuffers)
            finalBuffer.addCompletedHandler { _ in
                pool.recycle(recycled)
            }
        }
        finalBuffer.commit()
        return finalBuffer
    }

    private func encode(
        _ commands: [DrawCommand],
        into target: any MTLTexture,
        snapshot: (any MTLTexture)?,
        origin: CGPoint,
        commandStream: CommandStream,
        arena: FrameArena,
        scale: Double,
        layer: GroupEffects? = nil,
        paintingFirst underlay: (ClipStack, EncodeContext) throws -> Void = { _, _ in }
    ) throws {
        let pass = EncodeContext(
            target: target,
            snapshot: snapshot,
            commandStream: commandStream,
            arena: arena,
            origin: origin
        )
        var clips = ClipStack(viewport: pass.viewport)
        defer {
            try? flushBatch(clips: clips, context: pass)
            pass.endEncoding()
        }
        _ = try beginPass(pass, action: .clear)
        try underlay(clips, pass)
        let plainLayer = layer?.isPlainLayer == true
        let hasFilters = layer.map { $0.hasSpatialFilters || !($0.colorMatrices?.isEmpty ?? true) } ?? false
        let transparencyLayer = layer != nil && !hasFilters && !plainLayer
        for command in DrawCommand.exposingBackdrops(in: commands) {
            let isolated = command.isolatedText(
                underIntegralClip: !transparencyLayer && clips.allIntegral
                    ? pixelRect(clips.currentBounds, scale: 1 / scale)
                    : nil
            )
            switch isolated ?? command {
            case .clipOut(let rect, let radii):
                try flushBatch(clips: clips, context: pass)
                clips.push(ClipRegion(rect: rect, radii: radii, scale: scale, exclude: true))
            case .clip(let rect, let radii):
                try flushBatch(clips: clips, context: pass)
                clips.push(ClipRegion(rect: rect, radii: radii, scale: scale))
            case .restore:
                try flushBatch(clips: clips, context: pass)
                clips.pop()
            case .fill(let rect, let color, let radii):
                let bounds = pixelRect(rect, scale: scale)
                let scaledRadii = radii.scaled(by: scale)
                if batchPipeline != nil {
                    enqueueBatchItem(
                        bounds,
                        color: color,
                        kind: .fill,
                        radii: scaledRadii,
                        clips: clips,
                        context: pass
                    )
                } else {
                    try encodeItem(
                        bounds,
                        color: color,
                        kind: .fill,
                        radii: scaledRadii,
                        clips: clips,
                        context: pass
                    )
                }
            case .stroke(let rect, let color, let lineWidth, let radii):
                guard lineWidth > 0 else { continue }
                let bounds = pixelRect(rect, scale: scale)
                let scaledRadii = radii.scaled(by: scale)
                let scaledWidth = Float(lineWidth * scale)
                if batchPipeline != nil, radii.uniform != nil {
                    enqueueBatchItem(
                        bounds,
                        color: color,
                        kind: .stroke,
                        radii: scaledRadii,
                        lineWidth: scaledWidth,
                        clips: clips,
                        context: pass
                    )
                } else {
                    let inner = rect.insetBy(dx: lineWidth, dy: lineWidth)
                    try encodeItem(
                        bounds,
                        color: color,
                        kind: .stroke,
                        radii: scaledRadii,
                        parameterCount: radii.uniform == nil ? 2 : nil,
                        lineWidth: scaledWidth,
                        clips: clips,
                        context: pass
                    ) { encoder in
                        if radii.uniform == nil {
                            var inset = radii.inset(from: rect, to: inner).scaled(by: scale)
                            encoder.setFragmentBytes(
                                &inset,
                                length: MemoryLayout<CornerRadii>.stride,
                                index: 1
                            )
                        }
                    }
                }
            case .gradient(let gradient, let rect):
                let gradientOrigin = gradient.origin * scale
                let isConic = gradient.conicStartAngle != nil
                let axis = gradient.direction ?? .zero
                var stops = [gradient.pattern?.deviceGeometry(scale: scale) ?? .zero]
                for stop in gradient.stops {
                    let offset = isConic ? Float(stop.offset) : Float(stop.offset * scale)
                    stops.append(SIMD4(offset, 0, 0, 0))
                    stops.append(stop.color)
                }
                let geometry = SIMD4<Float>(
                    Float(gradientOrigin.x),
                    Float(gradientOrigin.y),
                    isConic ? Float(gradient.conicStartAngle ?? 0) : Float(axis.x),
                    isConic ? 0 : Float(axis.y)
                )
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: geometry,
                    kind: isConic ? .conicGradient : .gradient,
                    parameterCount: gradient.stops.count,
                    lineWidth: gradient.repeating ? 1 : 0,
                    aspectRatio: Float(gradient.aspectRatio),
                    clips: clips,
                    context: pass
                ) { encoder in
                    try bind(stops, to: encoder, at: 1)
                }
            case .tile(let image, let rect, let pattern, let sampling):
                guard pattern.isValid else { continue }
                let size = CGSize(width: pattern.size.width * scale, height: pattern.size.height * scale)
                let plan = ImageSampling.plan(for: image, to: size, sampling: sampling)
                let texture = try imageTexture(image, preparation: plan.preparation)
                try encodeItem(
                    pixelRect(rect, scale: scale),
                    color: pattern.deviceGeometry(scale: scale),
                    kind: plan.filter == .nearest ? .nearestTile : .tile,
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
                try encodeText(
                    string,
                    font: font,
                    color: color,
                    origin: textOrigin,
                    spacing: spacing,
                    scale: scale,
                    clips: clips,
                    transparencyLayer: transparencyLayer,
                    plainLayer: plainLayer,
                    isolated: isolated != nil,
                    context: pass
                )
            case .strokedText(let string, let font, let color, let textOrigin, let spacing, let stroke):
                try encodeText(
                    string,
                    font: font,
                    color: color,
                    origin: textOrigin,
                    spacing: spacing,
                    scale: scale,
                    stroke: stroke,
                    clips: clips,
                    transparencyLayer: transparencyLayer,
                    plainLayer: plainLayer,
                    isolated: isolated != nil,
                    context: pass
                )
            case .shadow(let value):
                // ShadowRaster crops the bitmap to the clip. Reuse only that exact
                // region when a new frame changes other parts of the display list.
                let key = ShadowKey(shadow: value, scale: scale, clip: clips.currentBounds)
                let shadow: (bounds: CGRect, texture: any MTLTexture)
                if let cached = shadows.existingValue(for: key) {
                    shadow = cached
                } else {
                    guard let tile = try ShadowRaster(value, scale: scale, clip: key.clip) else { continue }
                    shadow = (tile.bounds, try makeTexture(from: tile.raster))
                    shadows.setValue(shadow, cost: shadow.texture.allocatedSize, for: key)
                }
                try encodeItem(
                    shadow.bounds,
                    color: SIMD4(1, 1, 1, 1),
                    kind: .maskTexture,
                    texture: shadow.texture,
                    clips: clips,
                    context: pass
                )
            case .group(let bounds, var effects, let commands):
                guard effects.opacity > 0 else { continue }
                // Keep ancestor clips for the final composite. Cropping the isolated
                // surface to a fractional clip would apply its edge coverage before
                // group opacity and change the resulting color.
                let groupBounds = pixelRect(bounds, scale: scale)
                    .intersection(clips.currentBounds)
                    .intersection(pass.viewport)
                    .integral
                guard !groupBounds.isEmpty, !groupBounds.isNull else { continue }
                if effects.backdrop != nil {
                    if try encodeBackdrop(
                        of: effects,
                        commands: commands,
                        in: groupBounds,
                        scale: scale,
                        clips: clips,
                        context: pass
                    ) {
                        continue
                    }
                    effects.removeBackdrop()
                }
                if let direct = effects.directShadows(for: commands) {
                    for shadow in direct where shadow.color.w > 0 {
                        for child in commands {
                            switch child.asShadow(shadow) {
                            case .text(let string, let font, let color, let textOrigin, let spacing):
                                try encodeText(
                                    string,
                                    font: font,
                                    color: color,
                                    origin: textOrigin,
                                    spacing: spacing,
                                    scale: scale,
                                    clips: clips,
                                    transparencyLayer: transparencyLayer,
                                    plainLayer: plainLayer,
                                    isolated: false,
                                    context: pass
                                )
                            case .strokedText(
                                let string,
                                let font,
                                let color,
                                let textOrigin,
                                let spacing,
                                let stroke
                            ):
                                try encodeText(
                                    string,
                                    font: font,
                                    color: color,
                                    origin: textOrigin,
                                    spacing: spacing,
                                    scale: scale,
                                    stroke: stroke,
                                    clips: clips,
                                    transparencyLayer: transparencyLayer,
                                    plainLayer: plainLayer,
                                    isolated: false,
                                    context: pass
                                )
                            case .fill(let rect, let color, let radii):
                                let fillBounds = pixelRect(rect, scale: scale)
                                let scaledRadii = radii.scaled(by: scale)
                                if batchPipeline != nil {
                                    enqueueBatchItem(
                                        fillBounds,
                                        color: color,
                                        kind: .fill,
                                        radii: scaledRadii,
                                        clips: clips,
                                        context: pass
                                    )
                                } else {
                                    try encodeItem(
                                        fillBounds,
                                        color: color,
                                        kind: .fill,
                                        radii: scaledRadii,
                                        clips: clips,
                                        context: pass
                                    )
                                }
                            default:
                                break
                            }
                        }
                    }
                    continue
                }
                if effects.needsRasterization || effects.hasSVGFilter {
                    // Rasterize just this isolated layer. Ancestor clips and
                    // blending remain on the destination pass.
                    var isolated = effects
                    isolated.blendMode = .normal
                    let layer = try SoftwarePass(scale: scale).rasterize(
                        [.group(bounds: bounds, effects: isolated, commands: commands)],
                        in: groupBounds
                    )
                    try encodeItem(
                        groupBounds,
                        color: SIMD4(1, 1, 1, 1),
                        kind: .pixelAlignedTexture,
                        blendMode: effects.blendMode,
                        texture: try makeTexture(from: layer),
                        clips: clips,
                        context: pass
                    )
                    continue
                }
                try flushBatch(clips: clips, context: pass)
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
                        commandStream: commandStream,
                        arena: arena,
                        scale: scale,
                        layer: effects
                    )
                    let filteredTexture = try applySpatialFilters(
                        effects.filters,
                        to: sourceTexture,
                        scale: scale,
                        commandBuffer: pass.commandBuffer
                    )
                    try encodeItem(
                        inputBounds,
                        drawBounds: groupBounds,
                        color: SIMD4(1, 1, 1, Float(effects.opacity)),
                        kind: .groupTexture,
                        parameterCount: 0,
                        blendMode: effects.blendMode,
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
                    commandStream: commandStream,
                    arena: arena,
                    scale: scale,
                    layer: effects
                )
                let matrices = effects.colorMatrices ?? []
                try encodeItem(
                    groupBounds,
                    color: SIMD4(1, 1, 1, Float(effects.opacity)),
                    kind: .groupTexture,
                    parameterCount: matrices.count,
                    blendMode: effects.blendMode,
                    texture: texture,
                    clips: clips,
                    context: pass
                ) { encoder in
                    try bind(matrices, to: encoder, at: 1)
                }
            }
        }
        try flushBatch(clips: clips, context: pass)
    }

    private func encodeText(
        _ string: String,
        font: CTFont,
        color: Color,
        origin textOrigin: CGPoint,
        spacing: TextSpacing,
        scale: Double,
        stroke: TextStroke? = nil,
        clips: ClipStack,
        transparencyLayer: Bool,
        plainLayer: Bool,
        isolated: Bool,
        context: EncodeContext
    ) throws {
        let position = SIMD2(textOrigin.x, textOrigin.y) * scale
        guard position.x.isFinite, position.y.isFinite, spacing.letter.isFinite,
            spacing.word.isFinite,
            color.x.isFinite, color.y.isFinite, color.z.isFinite, color.w.isFinite
        else { return }

        let baselinePxDouble = floor(position.y + 0.5)
        let line = GlyphLine(
            string,
            font: font,
            color: color,
            origin: textOrigin,
            spacing: spacing,
            scale: scale,
            stroke: stroke,
            shapedCache: shapedRuns
        )
        let lineBounds = line.bounds
        guard !lineBounds.isNull, !lineBounds.isEmpty else { return }
        guard !lineBounds.intersection(clips.currentBounds).isEmpty else { return }

        if line.canUseMask, let shaped = line.shaped {
            let maskAllowed = !transparencyLayer && clips.allowsGlyphMask(in: lineBounds)
            let renderKind: RenderKind =
                if maskAllowed {
                    isolated ? .isolatedGlyphMask : plainLayer ? .layerGlyphMask : .glyphMask
                } else {
                    .alphaMaskText
                }
            let limit = Double(Int.max / 8)
            let snapScale = scale * 4

            // Per-glyph R8 atlas path for non-overlapping runs.
            if abs(baselinePxDouble) < limit {
                let baselinePx = Int(baselinePxDouble)
                var attempt = 0
                while attempt < 2 {
                    attempt += 1
                    let startGeneration = glyphAtlas.generation
                    placedAtlasGlyphs.removeAll(keepingCapacity: true)
                    var runningMaxX = Int.min
                    var fallbackToWholeRun = false
                    outer: for run in shaped.runs {
                        let fontID = ObjectIdentifier(run.font)
                        let count = run.glyphs.count
                        for i in 0..<count {
                            let qVal = floor((textOrigin.x + run.relativeX[i]) * snapScale + 0.5)
                            guard qVal.isFinite, abs(qVal) < limit else {
                                fallbackToWholeRun = true
                                break outer
                            }
                            let q = Int(qVal)
                            let intPx = q >> 2
                            let phase = UInt8(q & 3)
                            guard
                                let entry = try glyphAtlas.glyph(
                                    font: run.font,
                                    fontID: fontID,
                                    glyph: run.glyphs[i],
                                    glyphBounds: run.glyphBounds[i],
                                    phase: phase,
                                    scale: scale,
                                    onBeforeReset: {
                                        try flushBatch(clips: clips, context: context)
                                    }
                                )
                            else {
                                fallbackToWholeRun = true
                                break outer
                            }
                            if glyphAtlas.generation != startGeneration {
                                // Atlas reset mid-line: re-collect all glyphs on the fresh generation.
                                fallbackToWholeRun = true
                                break outer
                            }
                            if entry.isEmpty { continue }
                            let gx = intPx + entry.offsetX
                            let gy = baselinePx + entry.offsetY
                            if gx < runningMaxX {
                                fallbackToWholeRun = true
                                break outer
                            }
                            runningMaxX = gx + entry.width
                            placedAtlasGlyphs.append(
                                PlacedAtlasGlyph(
                                    atlasX: entry.atlasX,
                                    atlasY: entry.atlasY,
                                    destX: gx,
                                    destY: gy,
                                    width: entry.width,
                                    height: entry.height
                                )
                            )
                        }
                    }
                    if glyphAtlas.generation != startGeneration {
                        continue
                    }
                    if !fallbackToWholeRun {
                        if batchPipeline != nil {
                            let clipBounds = clips.currentBounds
                            let fullyInside =
                                clips.allIntegral && clipBounds.contains(lineBounds)
                                && context.viewport.contains(lineBounds)
                            context.pendingBatch.reserveCapacity(
                                context.pendingBatch.count + placedAtlasGlyphs.count
                            )
                            if fullyInside {
                                let kindRaw = renderKind.rawValue
                                for placed in placedAtlasGlyphs {
                                    let x = Float(placed.destX)
                                    let y = Float(placed.destY)
                                    let w = Float(placed.width)
                                    let h = Float(placed.height)
                                    context.pendingBatch.append(
                                        BatchInstance(
                                            rect: SIMD4(x, y, w, h),
                                            visible: SIMD4(x, y, x + w, y + h),
                                            color: color,
                                            radii: .zero,
                                            uvOrigin: SIMD2(Float(placed.atlasX), Float(placed.atlasY)),
                                            lineWidth: 0,
                                            kind: kindRaw
                                        )
                                    )
                                }
                            } else {
                                for placed in placedAtlasGlyphs {
                                    let bounds = CGRect(
                                        x: placed.destX,
                                        y: placed.destY,
                                        width: placed.width,
                                        height: placed.height
                                    )
                                    enqueueBatchItem(
                                        bounds,
                                        color: color,
                                        kind: renderKind,
                                        uvOrigin: SIMD2(Float(placed.atlasX), Float(placed.atlasY)),
                                        clips: clips,
                                        context: context
                                    )
                                }
                            }
                        } else {
                            for placed in placedAtlasGlyphs {
                                let bounds = CGRect(
                                    x: placed.destX,
                                    y: placed.destY,
                                    width: placed.width,
                                    height: placed.height
                                )
                                try encodeItem(
                                    bounds,
                                    color: color,
                                    kind: renderKind,
                                    uvOrigin: SIMD2(Float(placed.atlasX), Float(placed.atlasY)),
                                    texture: glyphAtlas.texture,
                                    clips: clips,
                                    context: context
                                )
                            }
                        }
                        return
                    }
                    break
                }
            }

            // Overlapping maskable run (italics / negative tracking) or oversized glyph:
            // cache as color-independent `.r8Unorm` mask with snapped baselineY (`phase.y == 0`)
            // and quarter-pixel quantized `phaseX`.
            let originQVal = floor(textOrigin.x * snapScale + 0.5)
            let originQ = (originQVal.isFinite && abs(originQVal) < limit) ? Int(originQVal) : 0
            let intX = originQ >> 2
            let phaseX = UInt8(originQ & 3)
            var hasher = Hasher()
            for run in shaped.runs {
                for relX in run.relativeX {
                    let qVal = floor((textOrigin.x + relX) * snapScale + 0.5)
                    let q = (qVal.isFinite && abs(qVal) < limit) ? Int(qVal) - intX * 4 : 0
                    hasher.combine(q)
                }
            }
            let maskKey = MaskRunKey(
                text: string,
                font: ObjectIdentifier(font),
                spacing: spacing,
                scale: scale,
                phaseX: phaseX,
                positionsHash: hasher.finalize()
            )
            let pixelsOrigin = CGPoint(x: CGFloat(intX), y: baselinePxDouble)
            if Int(lineBounds.width) <= CompositorConstants.maxAtlasRunSide,
                Int(lineBounds.height) <= CompositorConstants.maxAtlasRunSide,
                let atlasRun = try glyphAtlas.runMask(
                    key: maskKey,
                    line: line,
                    bounds: lineBounds,
                    pixelsOrigin: pixelsOrigin,
                    font: font,
                    onBeforeReset: {
                        try flushBatch(clips: clips, context: context)
                    }
                )
            {
                let bounds = atlasRun.bounds.offsetBy(dx: pixelsOrigin.x, dy: pixelsOrigin.y)
                let uvOrigin = SIMD2<Float>(Float(atlasRun.atlasX), Float(atlasRun.atlasY))
                if batchPipeline != nil {
                    enqueueBatchItem(
                        bounds,
                        color: color,
                        kind: renderKind,
                        uvOrigin: uvOrigin,
                        clips: clips,
                        context: context
                    )
                } else {
                    try encodeItem(
                        bounds,
                        color: color,
                        kind: renderKind,
                        uvOrigin: uvOrigin,
                        texture: glyphAtlas.texture,
                        clips: clips,
                        context: context
                    )
                }
                return
            }

            let standalone = try standaloneMasks.value(for: maskKey) {
                let texture = try glyphAtlas.makeStandaloneR8Texture(for: line, bounds: lineBounds)
                let run = StandaloneMaskRun(
                    font: font,
                    texture: texture,
                    bounds: lineBounds.offsetBy(dx: -pixelsOrigin.x, dy: -pixelsOrigin.y)
                )
                return (run, texture.allocatedSize + string.utf8.count)
            }
            let bounds = standalone.bounds.offsetBy(dx: pixelsOrigin.x, dy: pixelsOrigin.y)
            try encodeItem(
                bounds,
                color: color,
                kind: renderKind,
                texture: standalone.texture,
                clips: clips,
                context: context
            )
            return
        }

        // Non-maskable text (color emoji, RTL, translucent ink, non-identity matrix):
        // color-keyed RGBA8 texture with snapped baselineY (`phase.y == 0`).
        let pixels = SIMD2(floor(position.x), baselinePxDouble)
        let colorKey = ColorTextKey(
            text: string,
            font: ObjectIdentifier(font),
            color: color,
            spacing: spacing,
            scale: scale,
            phaseX: position.x - pixels.x,
            stroke: stroke
        )
        let run = try colorText.value(for: colorKey) {
            let texture = try makeTexture(from: line.rasterize(in: lineBounds))
            let entry = ColorTextTexture(
                font: font,
                texture: texture,
                bounds: lineBounds.offsetBy(dx: -pixels.x, dy: -pixels.y)
            )
            return (entry, texture.allocatedSize + string.utf8.count)
        }
        let bounds = run.bounds.offsetBy(dx: pixels.x, dy: pixels.y)
        try encodeItem(
            bounds,
            color: color,
            kind: .pixelAlignedTexture,
            texture: run.texture,
            clips: clips,
            context: context
        )
    }

    /// Paints the filtered pixels of the target. Returns false if the content must still paint on top.
    private func encodeBackdrop(
        of effects: GroupEffects,
        commands: [DrawCommand],
        in target: CGRect,
        scale: Double,
        clips: ClipStack,
        context: EncodeContext
    ) throws -> Bool {
        guard let backdrop = effects.backdrop,
            let plan = BackdropPlan(
                effects: effects,
                commands: commands,
                in: target,
                surface: context.viewport,
                scale: scale
            )
        else { return false }
        try flushBatch(clips: clips, context: context)
        context.endEncoding()
        let filtered = try filteredBackdrop(
            in: plan.source,
            filters: backdrop.filters,
            scale: plan.filterScale,
            context: context
        )
        let isComplex = effects.needsRasterization || effects.hasSpatialFilters
        let software = SoftwarePass(scale: scale)
        var texture = filtered.texture
        let area = isComplex ? plan.input : plan.source
        if isComplex || filtered.extent != area {
            let shape =
                isComplex
                ? try software.rasterize(plan.shape, in: area)
                : Raster(width: 1, height: 1, pixels: Data(repeating: 255, count: 4))
            texture = try covered(
                texture,
                extent: filtered.extent,
                by: makeTexture(from: shape),
                in: area,
                commandBuffer: context.commandBuffer
            )
        }
        func paintFiltered(_ clips: ClipStack, _ context: EncodeContext) throws {
            var clips = clips
            if !isComplex {
                clips.push(ClipRegion(rect: backdrop.area, radii: backdrop.radii, scale: scale))
            }
            try encodeItem(
                area,
                color: SIMD4(1, 1, 1, 1),
                kind: .groupTexture,
                texture: texture,
                clips: clips,
                context: context
            )
        }
        if effects.paintsBackdropDirectly {
            try paintFiltered(clips, context)
            return false
        }

        let layer = try makeGroupTexture(bounds: plan.input)
        var snapshot = context.snapshot
        if let current = snapshot, layer.width > current.width || layer.height > current.height {
            snapshot = try makeRenderTarget(width: layer.width, height: layer.height, shaderRead: true)
        }
        // The content of a transformed element is a bitmap, like any such group.
        let content = isComplex ? try software.rasterize([plan.content], in: plan.input) : nil
        try encode(
            isComplex ? [] : [plan.content],
            into: layer,
            snapshot: snapshot,
            origin: plan.input.origin,
            commandStream: context.commandStream,
            arena: context.arena,
            scale: scale
        ) { clips, context in
            try paintFiltered(clips, context)
            guard let content else { return }
            try encodeItem(
                plan.input,
                color: SIMD4(1, 1, 1, 1),
                kind: .pixelAlignedTexture,
                blendMode: effects.blendMode,
                texture: makeTexture(from: content),
                clips: clips,
                context: context
            )
        }
        var result: any MTLTexture = layer
        if !effects.filters.isEmpty {
            if Self.containsSVGFilter(effects.filters) {
                result = try applyCPUFilters(
                    effects.filters,
                    to: result,
                    origin: MTLOrigin(x: 0, y: 0, z: 0),
                    width: result.width,
                    height: result.height,
                    scale: scale,
                    mirrorsEdges: false,
                    context: context
                )
            } else {
                result = try applySpatialFilters(
                    effects.filters,
                    to: result,
                    scale: scale,
                    commandBuffer: context.commandBuffer
                )
            }
        }
        if let clip = plan.clip {
            result = try covered(
                result,
                extent: plan.input,
                by: makeTexture(from: software.rasterize(clip, in: plan.input)),
                in: plan.input,
                commandBuffer: context.commandBuffer
            )
        }
        try encodeItem(
            plan.input,
            drawBounds: target,
            color: SIMD4(1, 1, 1, Float(effects.opacity)),
            kind: .groupTexture,
            texture: result,
            clips: clips,
            context: context
        )
        return true
    }

    private static func containsSVGFilter(_ filters: [FilterOperation]) -> Bool {
        filters.contains {
            if case .svgFilter = $0 { return true }
            return false
        }
    }

    /// Reads back a texture region to CPU, evaluates the full filter chain at full scale via
    /// `Raster.applyFilters` for exact CPU/GPU parity on SVG filter graphs and mixed chains,
    /// and uploads the filtered raster back to a GPU texture.
    private func applyCPUFilters(
        _ filters: [FilterOperation],
        to source: any MTLTexture,
        origin: MTLOrigin,
        width: Int,
        height: Int,
        scale: Double,
        mirrorsEdges: Bool,
        context: EncodeContext
    ) throws -> any MTLTexture {
        let bytesPerRow = alignedBytesPerRow(for: width)
        let readbackLength = try checkedByteCount(bytesPerRow: bytesPerRow, height: height)
        guard let readback = device.makeBuffer(length: readbackLength, options: .storageModeShared) else {
            throw RenderingError.bufferCreationFailed
        }
        guard let blit = context.commandBuffer.makeBlitCommandEncoder() else {
            throw RenderingError.commandBufferCreationFailed
        }
        blit.copy(
            from: source,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: origin,
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: readback,
            destinationOffset: 0,
            destinationBytesPerRow: bytesPerRow,
            destinationBytesPerImage: readbackLength
        )
        blit.endEncoding()

        let finished = context.commandStream.current
        finished.commit()
        finished.waitUntilCompleted()
        try checkCommandStatus(finished)
        guard let next = commandQueue.makeCommandBuffer() else {
            throw RenderingError.commandBufferCreationFailed
        }
        context.commandStream.current = next

        let rowBytes = width * RenderLimits.bytesPerPixel
        var pixels = Data(count: rowBytes * height)
        let swapRB = source.pixelFormat == .bgra8Unorm || source.pixelFormat == .bgra8Unorm_srgb
        withExtendedLifetime(readback) {
            let srcBase = readback.contents().assumingMemoryBound(to: UInt8.self)
            pixels.withUnsafeMutableBytes { dstBuffer in
                let dstBase = dstBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
                if !swapRB {
                    for row in 0..<height {
                        dstBase.advanced(by: row * rowBytes).update(
                            from: srcBase.advanced(by: row * bytesPerRow),
                            count: rowBytes
                        )
                    }
                } else {
                    for row in 0..<height {
                        let srcRow = srcBase.advanced(by: row * bytesPerRow)
                        let dstRow = dstBase.advanced(by: row * rowBytes)
                        for col in 0..<width {
                            let offset = col * 4
                            dstRow[offset] = srcRow[offset + 2]
                            dstRow[offset + 1] = srcRow[offset + 1]
                            dstRow[offset + 2] = srcRow[offset]
                            dstRow[offset + 3] = srcRow[offset + 3]
                        }
                    }
                }
            }
        }

        var raster = Raster(width: width, height: height, pixels: pixels)
        raster.applyFilters(filters, scale: scale, mirrorsEdges: mirrorsEdges)
        return try makeTexture(from: raster)
    }

    /// Returns the filtered pixels of an area and the device rectangle that the texture covers. A large
    /// blur works at a lower resolution, where its deviation fits the direct convolution.
    private func filteredBackdrop(
        in area: CGRect,
        filters: [FilterOperation],
        scale: Double,
        context: EncodeContext
    ) throws -> (texture: any MTLTexture, extent: CGRect) {
        let width = Int(area.width)
        let height = Int(area.height)
        var origin = MTLOrigin(
            x: Int(area.minX - context.viewport.minX),
            y: Int(area.minY - context.viewport.minY),
            z: 0
        )
        if Self.containsSVGFilter(filters) {
            let texture = try applyCPUFilters(
                filters,
                to: context.target,
                origin: origin,
                width: width,
                height: height,
                scale: scale,
                mirrorsEdges: true,
                context: context
            )
            return (texture, area)
        }
        let deviation = filters.reduce(0.0) { largest, filter in
            guard case .blur(let radius) = filter else { return largest }
            return max(largest, clampedBlurSigma(radius: radius, scale: scale, width: width, height: height))
        }
        let factor = max(1, Int((deviation / directGaussianMaxSigma).rounded(.up)))
        var source = context.target
        if !source.usage.contains(.shaderRead) {
            source = try makeRenderTarget(width: width, height: height, shaderRead: true)
            guard let blit = context.commandBuffer.makeBlitCommandEncoder() else {
                throw RenderingError.commandBufferCreationFailed
            }
            blit.copy(
                from: context.target,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: origin,
                sourceSize: MTLSize(width: width, height: height, depth: 1),
                to: source,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            origin = MTLOrigin(x: 0, y: 0, z: 0)
        }
        let reduced = try makeFilterTexture(
            width: (width + factor - 1) / factor,
            height: (height + factor - 1) / factor
        )
        let pipeline = try filterPipelines().backdrop
        guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
            throw RenderingError.commandBufferCreationFailed
        }
        var uniforms = BackdropUniforms(
            origin: SIMD2(UInt32(origin.x), UInt32(origin.y)),
            size: SIMD2(UInt32(width), UInt32(height)),
            factor: UInt32(factor)
        )
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(reduced, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<BackdropUniforms>.stride, index: 0)
        dispatch(pipeline, width: reduced.width, height: reduced.height, on: encoder)
        encoder.endEncoding()
        let texture = try applySpatialFilters(
            filters,
            to: reduced,
            scale: scale / Double(factor),
            mirrorsEdges: true,
            commandBuffer: context.commandBuffer
        )
        let extent = CGRect(
            x: area.minX,
            y: area.minY,
            width: Double(reduced.width * factor),
            height: Double(reduced.height * factor)
        )
        return (texture, extent)
    }

    /// Draws an image over its extent and multiplies it with the alpha of a mask for the target.
    private func covered(
        _ image: any MTLTexture,
        extent: CGRect,
        by mask: any MTLTexture,
        in target: CGRect,
        commandBuffer: any MTLCommandBuffer
    ) throws -> any MTLTexture {
        let result = try makeFilterTexture(width: Int(target.width), height: Int(target.height))
        let pipeline = try filterPipelines().coverage
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw RenderingError.commandBufferCreationFailed
        }
        var uniforms = CoverageUniforms(
            origin: SIMD2(Float(target.minX - extent.minX), Float(target.minY - extent.minY)),
            extent: SIMD2(Float(extent.width), Float(extent.height))
        )
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(image, index: 0)
        encoder.setTexture(mask, index: 1)
        encoder.setTexture(result, index: 2)
        encoder.setBytes(&uniforms, length: MemoryLayout<CoverageUniforms>.stride, index: 0)
        dispatch(pipeline, width: result.width, height: result.height, on: encoder)
        encoder.endEncoding()
        return result
    }

    private func enqueueBatchItem(
        _ bounds: CGRect,
        color: Color,
        kind: RenderKind,
        radii: CornerRadii = .zero,
        uvOrigin: SIMD2<Float> = .zero,
        lineWidth: Float = 0,
        clips: ClipStack,
        context: EncodeContext
    ) {
        guard bounds.width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else {
            return
        }
        let visible = bounds.intersection(clips.currentBounds)
        guard !visible.isEmpty, !visible.isNull else { return }
        let scissor = visible.offsetBy(dx: -context.viewport.minX, dy: -context.viewport.minY)
            .integral.intersection(CGRect(origin: .zero, size: context.viewport.size))
        guard !scissor.isEmpty, !scissor.isNull else { return }
        context.pendingBatch.append(
            BatchInstance(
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
                radii: radii,
                uvOrigin: uvOrigin,
                lineWidth: lineWidth,
                kind: kind.rawValue
            )
        )
    }

    private func flushBatch(clips: ClipStack, context: EncodeContext) throws {
        guard !context.pendingBatch.isEmpty, let batchPipeline else { return }
        defer { context.pendingBatch.removeAll(keepingCapacity: true) }

        let viewport = context.viewport
        let scissor = clips.currentBounds.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            .integral.intersection(CGRect(origin: .zero, size: viewport.size))
        guard !scissor.isEmpty, !scissor.isNull else { return }

        let encoder = try context.encoder ?? beginPass(context, action: .load)
        if context.activePipeline != .batch {
            encoder.setRenderPipelineState(batchPipeline)
            context.activePipeline = .batch
        }
        encoder.setScissorRect(
            MTLScissorRect(
                x: Int(scissor.minX),
                y: Int(scissor.minY),
                width: Int(scissor.width),
                height: Int(scissor.height)
            )
        )
        let atlasTexture = glyphAtlas.texture
        let atlasID = ObjectIdentifier(atlasTexture)
        if context.boundTextureID != atlasID {
            encoder.setFragmentTexture(atlasTexture, index: 0)
            context.boundTextureID = atlasID
        }
        let shapeCount: UInt32
        if clips.hasShapeClips {
            guard let count = UInt32(exactly: clips.shapeRegions.count) else {
                throw RenderingError.bufferCreationFailed
            }
            shapeCount = count
            try bind(clips.shapeRegions, to: encoder, at: 2)
        } else {
            shapeCount = 0
        }
        var uniforms = BatchUniforms(canvas: context.canvas, clipCount: shapeCount)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<BatchUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<BatchUniforms>.stride, index: 0)

        let instanceCount = context.pendingBatch.count
        try context.pendingBatch.withUnsafeBytes { bytes in
            if bytes.count <= CompositorConstants.inlineByteLimit {
                encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 1)
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 1)
            } else {
                let allocation = try context.arena.write(bytes)
                encoder.setVertexBuffer(allocation.buffer, offset: allocation.offset, index: 1)
                encoder.setFragmentBuffer(allocation.buffer, offset: allocation.offset, index: 1)
            }
        }
        encoder.drawPrimitives(
            type: .triangle,
            vertexStart: 0,
            vertexCount: CompositorConstants.quadVertexCount,
            instanceCount: instanceCount
        )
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
        context.activePipeline = .item
        context.boundTextureID = nil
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
            if bytes.count <= CompositorConstants.inlineByteLimit {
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
        mirrorsEdges: Bool = false,
        filterPipelines: FilterPipelines,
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
            if bytes.count <= CompositorConstants.inlineByteLimit {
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
        var horizontal = BlurUniforms(step: SIMD2(1, 0), radius: radius, mirrorsEdges: mirrorsEdges ? 1 : 0)
        encoder.setBytes(&horizontal, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(scratch, index: 1)
        dispatch(filterPipelines.blur1D, width: width, height: height, on: encoder)

        // Vertical pass: scratch -> destination
        var vertical = BlurUniforms(step: SIMD2(0, 1), radius: radius, mirrorsEdges: mirrorsEdges ? 1 : 0)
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
        mirrorsEdges: Bool = false,
        commandBuffer: any MTLCommandBuffer
    ) throws -> any MTLTexture {
        let pipelines = try filterPipelines()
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
                encoder.setComputePipelineState(pipelines.colorMatrix)
                encoder.setTexture(current, index: 0)
                encoder.setTexture(destination, index: 1)
                encoder.setBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 0)
                dispatch(pipelines.colorMatrix, width: width, height: height, on: encoder)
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
                    mirrorsEdges: mirrorsEdges,
                    filterPipelines: pipelines,
                    commandBuffer: commandBuffer
                )
                current = destination

            case .blur:
                break

            case .svgFilter:
                // HTML groups with `.svgFilter` take the `SoftwarePass` path for exact parity.
                break

            case .dropShadow, .shadows:
                let shadows = operation.castShadows
                let replacesSource: Bool
                if case .shadows = operation { replacesSource = true } else { replacesSource = false }
                // Every shadow of one operation is cast by the same input,
                // which ping-pong targets would otherwise overwrite.
                // `source` is never reused as a ping-pong target, and may have
                // a different pixel format than filter textures, so only copy
                // when `current` is already one of our filter textures.
                var caster = current
                if current !== source, replacesSource || shadows.count > 1 {
                    caster = try makeFilterTexture(width: width, height: height)
                    guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                        throw RenderingError.commandBufferCreationFailed
                    }
                    blit.copy(from: current, to: caster)
                    blit.endEncoding()
                }
                if replacesSource {
                    // Start from a transparent surface so only the shadows remain.
                    let cleared = try nextTarget()
                    guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                        throw RenderingError.commandBufferCreationFailed
                    }
                    var zero = simd_float4x4()
                    encoder.setComputePipelineState(pipelines.colorMatrix)
                    encoder.setTexture(current, index: 0)
                    encoder.setTexture(cleared, index: 1)
                    encoder.setBytes(&zero, length: MemoryLayout<simd_float4x4>.stride, index: 0)
                    dispatch(pipelines.colorMatrix, width: width, height: height, on: encoder)
                    encoder.endEncoding()
                    current = cleared
                }
                var blurTarget: (any MTLTexture)?
                for shadow in shadows {
                    let clampedColor = simd_clamp(shadow.color, .zero, SIMD4(repeating: 1))
                    guard clampedColor.w > 0 else { continue }
                    let dx = shadow.offset.width * scale
                    let dy = shadow.offset.height * scale
                    guard dx.isFinite, dy.isFinite,
                        abs(dx) <= Double(width) + 1, abs(dy) <= Double(height) + 1
                    else { continue }
                    let destination = try nextTarget()
                    let blurredSource: any MTLTexture
                    let sigma = clampedBlurSigma(
                        radius: shadow.blur,
                        scale: scale,
                        width: width,
                        height: height
                    )
                    if sigma > 0 {
                        let blurred: any MTLTexture
                        if shadows.count > 1 {
                            blurred = try blurTarget ?? makeFilterTexture(width: width, height: height)
                            blurTarget = blurred
                        } else {
                            blurred = try scratchTexture(excluding: current, and: destination)
                        }
                        try encodeGaussianBlur(
                            source: caster,
                            destination: blurred,
                            scratch: destination,
                            sigma: sigma,
                            filterPipelines: pipelines,
                            commandBuffer: commandBuffer
                        )
                        blurredSource = blurred
                    } else {
                        blurredSource = caster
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
                    encoder.setComputePipelineState(pipelines.dropShadowComposite)
                    encoder.setTexture(current, index: 0)
                    encoder.setTexture(blurredSource, index: 1)
                    encoder.setTexture(destination, index: 2)
                    encoder.setBytes(&uniforms, length: MemoryLayout<DropShadowUniforms>.stride, index: 0)
                    dispatch(pipelines.dropShadowComposite, width: width, height: height, on: encoder)
                    encoder.endEncoding()
                    current = destination
                }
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
        uvOrigin: SIMD2<Float> = .zero,
        parameterCount: Int? = nil,
        lineWidth: Float = 0,
        aspectRatio: Float = 1,
        blendMode: BlendMode = .normal,
        texture: (any MTLTexture)? = nil,
        clips: ClipStack,
        context: EncodeContext,
        bindParameters: (any MTLRenderCommandEncoder) throws -> Void = { _ in }
    ) throws {
        guard bounds.width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else {
            return
        }
        let viewport = context.viewport
        var visible = bounds.intersection(clips.currentBounds)
        if let drawBounds { visible = visible.intersection(drawBounds) }
        let scissor = visible.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            .integral.intersection(CGRect(origin: .zero, size: viewport.size))
        guard !scissor.isEmpty, !scissor.isNull else { return }

        try flushBatch(clips: clips, context: context)

        let region = MTLScissorRect(
            x: Int(scissor.minX),
            y: Int(scissor.minY),
            width: Int(scissor.width),
            height: Int(scissor.height)
        )
        try context.snapshotBackdrop(in: region)
        let encoder = try context.encoder ?? beginPass(context, action: .load)
        if context.activePipeline != .item {
            encoder.setRenderPipelineState(pipeline)
            context.activePipeline = .item
        }
        if backdrop == .textureBarrier {
            encoder.memoryBarrier(scope: .renderTargets, after: .fragment, before: .fragment)
        }
        encoder.setScissorRect(region)
        try bindParameters(encoder)
        let clipCount: UInt32
        if clips.hasShapeClips {
            guard let count = UInt32(exactly: clips.shapeRegions.count) else {
                throw RenderingError.bufferCreationFailed
            }
            clipCount = count
            try bind(clips.shapeRegions, to: encoder, at: 2)
        } else {
            clipCount = 0
        }
        guard let count = UInt32(exactly: parameterCount ?? 0) else {
            throw RenderingError.bufferCreationFailed
        }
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
            uvOrigin: uvOrigin,
            lineWidth: lineWidth,
            aspectRatio: aspectRatio,
            kind: kind.rawValue,
            parameterCount: count,
            clipCount: clipCount,
            blendMode: blendMode.rawValue
        )
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
        let boundTexture = texture ?? transparentTexture
        let textureID = ObjectIdentifier(boundTexture)
        if context.boundTextureID != textureID {
            encoder.setFragmentTexture(boundTexture, index: 0)
            context.boundTextureID = textureID
        }
        encoder.drawPrimitives(
            type: .triangle,
            vertexStart: 0,
            vertexCount: CompositorConstants.quadVertexCount
        )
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
