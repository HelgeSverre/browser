import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal

private enum CompositorConstants {
  static let maxClipRegions = 4
  static let quadVertexCount = 6
  static let textPaddingPixels = 2.0
}

/// Matches the Metal `DrawUniforms` declaration exactly. Every field is 16-byte aligned.
private struct DrawUniforms {
  var rect: SIMD4<Float>
  var color: SIMD4<Float>
  var style: SIMD4<Float>
  var canvas: SIMD4<Float>
  var clip0: SIMD4<Float>
  var clip1: SIMD4<Float>
  var clip2: SIMD4<Float>
  var clip3: SIMD4<Float>
  var clipRadii: SIMD4<Float>

  init(
    rect: SIMD4<Float>, color: Color, style: SIMD4<Float>, canvas: SIMD4<Float>, clips: [ClipRegion]
  ) {
    self.rect = rect
    self.color = color
    self.style = style
    self.canvas = canvas
    let latest = Array(clips.suffix(CompositorConstants.maxClipRegions))
    let empty = SIMD4<Float>(0, 0, 0, 0)
    clip0 = latest.indices.contains(0) ? latest[0].rect : empty
    clip1 = latest.indices.contains(1) ? latest[1].rect : empty
    clip2 = latest.indices.contains(2) ? latest[2].rect : empty
    clip3 = latest.indices.contains(3) ? latest[3].rect : empty
    clipRadii = SIMD4(
      latest.indices.contains(0) ? latest[0].radius : -1,
      latest.indices.contains(1) ? latest[1].radius : -1,
      latest.indices.contains(2) ? latest[2].radius : -1,
      latest.indices.contains(3) ? latest[3].radius : -1
    )
  }
}

private struct ClipRegion {
  let rect: SIMD4<Float>
  let radius: Float

  init(rect: CGRect, radius: Double, scale: Double) {
    let pixels = pixelRect(rect, scale: scale)
    self.rect = SIMD4(
      Float(pixels.minX), Float(pixels.minY), Float(pixels.width), Float(pixels.height))
    self.radius = Float(max(0, radius * scale))
  }

  var bounds: CGRect {
    CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y), width: CGFloat(rect.z), height: CGFloat(rect.w))
  }
}

private struct PositionedRaster {
  let raster: Raster
  let bounds: CGRect

  init(raster: Raster, logicalOrigin: CGPoint, scale: Double) {
    self.raster = raster
    self.bounds = CGRect(
      x: logicalOrigin.x * CGFloat(scale),
      y: logicalOrigin.y * CGFloat(scale),
      width: CGFloat(raster.width),
      height: CGFloat(raster.height)
    )
  }
}

private struct EncodeContext {
  let canvas: SIMD4<Float>
  let encoder: any MTLRenderCommandEncoder
  let width: Int
  let height: Int
}

final class GPUCompositor {
  private let images = ImageResourceCache<any MTLTexture>()
  private let device: any MTLDevice
  private let commandQueue: any MTLCommandQueue
  private let pipeline: any MTLRenderPipelineState
  private let transparentTexture: any MTLTexture

  init(
    device: any MTLDevice, commandQueue: any MTLCommandQueue, pipeline: any MTLRenderPipelineState
  ) throws {
    self.device = device
    self.commandQueue = commandQueue
    self.pipeline = pipeline
    let transparent = [UInt8](repeating: 0, count: RenderLimits.bytesPerPixel)
    self.transparentTexture = try transparent.withUnsafeBytes { bytes in
      try Self.makeSharedTexture(
        device: device, width: 1, height: 1, bytes: bytes.baseAddress!,
        bytesPerRow: RenderLimits.bytesPerPixel
      )
    }
  }

  func render(_ list: DisplayList, scale: Double) throws -> CGImage {
    let (width, height) = try rasterDimensions(size: list.size, scale: scale)

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.renderTarget]
    descriptor.storageMode = .private
    guard let target = device.makeTexture(descriptor: descriptor) else {
      throw RenderingError.textureCreationFailed
    }
    let bytesPerRow = alignedBytesPerRow(for: width)
    let readbackLength = try checkedByteCount(bytesPerRow: bytesPerRow, height: height)
    guard let readback = device.makeBuffer(length: readbackLength, options: .storageModeShared)
    else {
      throw RenderingError.bufferCreationFailed
    }
    let commandBuffer = try draw(list, scale: scale, into: target)
    guard let blit = commandBuffer.makeBlitCommandEncoder() else {
      throw RenderingError.commandBufferCreationFailed
    }
    blit.copy(
      from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
      sourceSize: MTLSize(width: width, height: height, depth: 1), to: readback,
      destinationOffset: 0,
      destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: readbackLength
    )
    blit.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    try checkCommandStatus(commandBuffer)
    defer { withExtendedLifetime(readback) {} }
    let rowBytes = width * RenderLimits.bytesPerPixel
    let padded = Data(bytesNoCopy: readback.contents(), count: readbackLength, deallocator: .none)
    var compact = Data(capacity: rowBytes * height)
    padded.withUnsafeBytes { source in
      for row in 0..<height {
        compact.append(
          source.baseAddress!.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt8.self),
          count: rowBytes)
      }
    }
    return try image(width: width, height: height, pixels: compact)
  }

  func render(_ list: DisplayList, scale: Double, into target: any MTLTexture) throws {
    let (width, height) = try rasterDimensions(size: list.size, scale: scale)
    guard target.width == width, target.height == height, target.device === device else {
      throw RenderingError.invalidCanvasSize(list.size)
    }
    let buffer = try draw(list, scale: scale, into: target)
    buffer.commit()
    // CAMetalLayer.presentsWithTransaction pairs presentation with the resize.
    buffer.waitUntilScheduled()
    try checkCommandStatus(buffer)
  }

  private func checkCommandStatus(_ buffer: any MTLCommandBuffer) throws {
    if buffer.status == .error {
      throw RenderingError.commandFailed(buffer.error?.localizedDescription ?? "Unknown GPU failure.")
    }
  }

  private func draw(_ list: DisplayList, scale: Double, into target: any MTLTexture) throws -> any MTLCommandBuffer {
    guard let commandBuffer = commandQueue.makeCommandBuffer() else {
      throw RenderingError.commandBufferCreationFailed
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      throw RenderingError.renderPassCreationFailed
    }
    defer { encoder.endEncoding() }
    encoder.setRenderPipelineState(pipeline)
    try encode(list.commands, into: encoder, width: target.width, height: target.height, scale: scale)
    return commandBuffer
  }

  private func encode(
    _ commands: [DrawCommand], into encoder: any MTLRenderCommandEncoder, width: Int, height: Int,
    scale: Double
  ) throws {
    var clips: [ClipRegion] = []
    var empty = SIMD4<Float>.zero
    encoder.setFragmentBytes(&empty, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
    let context = EncodeContext(
      canvas: SIMD4<Float>(Float(width), Float(height), 0, 0),
      encoder: encoder,
      width: width,
      height: height
    )
    for command in commands {
      switch command {
      case .clip(let rect, let radius):
        clips.append(ClipRegion(rect: rect, radius: radius, scale: scale))
      case .restore:
        if !clips.isEmpty { clips.removeLast() }
      case .fill(let rect, let color, let radius):
        try encodeItem(
          pixelRect(rect, scale: scale), color: color, kind: .fill, radius: Float(radius * scale),
          clips: clips, context: context)
      case .stroke(let rect, let color, let lineWidth, let radius):
        guard lineWidth > 0 else { continue }
        try encodeItem(
          pixelRect(rect, scale: scale), color: color, kind: .stroke, radius: Float(radius * scale),
          lineWidth: Float(lineWidth * scale), clips: clips, context: context)
      case .gradient(let gradient, let rect):
        let origin = gradient.origin * scale
        let axis = gradient.direction ?? .zero
        var stops = [SIMD4<Float>]()
        for stop in gradient.stops {
            stops.append(SIMD4(Float(stop.offset * scale), 0, 0, 0))
            stops.append(stop.color)
        }
        stops.withUnsafeBytes {
            encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1)
        }
        let geometry = SIMD4<Float>(Float(origin.x), Float(origin.y), Float(axis.x), Float(axis.y))
        try encodeItem(
          pixelRect(rect, scale: scale), color: geometry, kind: .gradient,
          radius: Float(gradient.stops.count), lineWidth: gradient.repeating ? 1 : 0,
          clips: clips, context: context)
      case .tile(let image, let rect, let size):
        guard size.width > 0, size.height > 0 else { continue }
        let texture = try imageTexture(image, size: CGSize(width: image.width, height: image.height))
        try encodeItem(
          pixelRect(rect, scale: scale), color: .zero, kind: .tile,
          radius: Float(size.width * scale), lineWidth: Float(size.height * scale),
          texture: texture, clips: clips, context: context)
      case .image(let image, let rect):
        guard rect.width > 0, rect.height > 0 else { continue }
        let bounds = pixelRect(rect, scale: scale)
        let texture = try imageTexture(image, size: bounds.size)
        try encodeItem(
          bounds, color: SIMD4(1, 1, 1, 1), kind: .imageTexture,
          texture: texture, clips: clips, context: context)
      case .text(let string, let font, let color, let origin, let spacing):
        let text = try rasterizeText(
          string, font: font, color: color, origin: origin, spacing: spacing, scale: scale)
        try encodeItem(
          text.bounds, color: SIMD4(1, 1, 1, 1), kind: .pixelAlignedTexture,
          texture: try makeTexture(from: text.raster), clips: clips, context: context)
      case .shadow(let rect, let color, let radius, let blur, let offset):
        let shadow = try rasterizeShadow(
          rect, color: color, radius: radius, blur: blur, offset: offset, scale: scale)
        try encodeItem(
          shadow.bounds, color: SIMD4(1, 1, 1, 1), kind: .pixelAlignedTexture,
          texture: try makeTexture(from: shadow.raster), clips: clips, context: context)
      }
    }
  }

  private func encodeItem(
    _ bounds: CGRect, color: Color, kind: RenderKind, radius: Float = 0, lineWidth: Float = 0,
    texture: (any MTLTexture)? = nil, clips: [ClipRegion], context: EncodeContext
  ) throws {
    guard bounds.width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else {
      return
    }
    let viewport = CGRect(x: 0, y: 0, width: context.width, height: context.height)
    let clipBounds = clips.reduce(viewport) { $0.intersection($1.bounds) }
    let scissor = bounds.intersection(clipBounds).integral.intersection(viewport)
    guard !scissor.isEmpty, !scissor.isNull else { return }
    context.encoder.setScissorRect(
      MTLScissorRect(
        x: Int(scissor.minX), y: Int(scissor.minY), width: Int(scissor.width),
        height: Int(scissor.height)))
    var uniforms = DrawUniforms(
      rect: SIMD4(
        Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height)),
      color: color,
      style: SIMD4(radius, lineWidth, Float(kind.rawValue), 0), canvas: context.canvas, clips: clips
    )
    context.encoder.setVertexBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
    context.encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
    context.encoder.setFragmentTexture(texture ?? transparentTexture, index: 0)
    context.encoder.drawPrimitives(
      type: .triangle, vertexStart: 0, vertexCount: CompositorConstants.quadVertexCount)
  }

  private func imageTexture(_ image: CGImage, size: CGSize) throws -> any MTLTexture {
    try images.resource(for: image, size: size) { reduction in
      try makeTexture(from: reduction ?? ImageSampling.raster(of: image))
    }
  }

  private func makeTexture(from raster: Raster) throws -> any MTLTexture {
    try raster.pixels.withUnsafeBytes { bytes in
      try Self.makeSharedTexture(
        device: device, width: raster.width, height: raster.height, bytes: bytes.baseAddress!,
        bytesPerRow: raster.width * RenderLimits.bytesPerPixel
      )
    }
  }

  private static func makeSharedTexture(
    device: any MTLDevice, width: Int, height: Int, bytes: UnsafeRawPointer, bytesPerRow: Int
  ) throws -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.shaderRead]
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw RenderingError.textureCreationFailed
    }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes,
      bytesPerRow: bytesPerRow)
    return texture
  }
}

private func pixelRect(_ rect: CGRect, scale: Double) -> CGRect {
  CGRect(
    x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale,
    height: rect.height * scale
  ).standardized
}

private func rasterizeText(
  _ string: String, font: CTFont, color: Color, origin: CGPoint, spacing: Double, scale: Double
) throws -> PositionedRaster {
  let line = makeTextLine(string, font: font, color: color, spacing: spacing)
  var ascent: CGFloat = 0
  var descent: CGFloat = 0
  var leading: CGFloat = 0
  let lineWidth = max(1, CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading)))
  let padding = CGFloat(CompositorConstants.textPaddingPixels / scale)
  let lineBounds = CGRect(
    x: origin.x, y: origin.y - ascent, width: lineWidth,
    height: max(1 / CGFloat(scale), ascent + descent + leading))
  // Align only the texture to the device pixel grid. Core Text needs the
  // fractional glyph origin inside it to match direct rendering.
  let bounds = pixelRect(lineBounds.insetBy(dx: -padding, dy: -padding), scale: scale).integral
  let topLeft = CGPoint(x: bounds.minX / scale, y: bounds.minY / scale)
  let baseline = CGPoint(x: origin.x - topLeft.x, y: origin.y - topLeft.y)
  let list = DisplayList(
    size: CGSize(width: bounds.width / scale, height: bounds.height / scale),
    commands: [.text(string, font, color, origin: baseline, spacing: spacing)])
  let raster = try SoftwareRenderer.rasterize(list, scale: scale)
  return PositionedRaster(raster: raster, logicalOrigin: topLeft, scale: scale)
}

private func rasterizeShadow(
  _ rect: CGRect, color: Color, radius: Double, blur: Double, offset: CGSize, scale: Double
) throws -> PositionedRaster {
  let extent = shadowExtent(blur: blur, offset: offset, minimum: CompositorConstants.textPaddingPixels / scale)
  let bounds = rect.insetBy(dx: -extent, dy: -extent)
  let local = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
  let raster = try SoftwareRenderer.rasterize(
    DisplayList(
      size: bounds.size,
      commands: [.shadow(local, color, radius: radius, blur: blur, offset: offset)]), scale: scale
  )
  return PositionedRaster(raster: raster, logicalOrigin: bounds.origin, scale: scale)
}
