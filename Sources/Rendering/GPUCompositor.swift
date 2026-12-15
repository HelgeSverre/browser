import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal

private enum RenderKind: Int32 {
  case fill
  case stroke
  case imageTexture
  case pixelAlignedTexture
  case gradient
  case tile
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
    let latest = Array(clips.suffix(4))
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

private struct TextRaster {
  let raster: Raster
  let bounds: CGRect
}

private struct ShadowRaster {
  let raster: Raster
  let bounds: CGRect
}

final class GPUCompositor {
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
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
    descriptor.usage = [.shaderRead]
    descriptor.storageMode = .shared
    guard let transparentTexture = device.makeTexture(descriptor: descriptor) else {
      throw RenderingError.textureCreationFailed
    }
    let transparent = [UInt8](repeating: 0, count: 4)
    transparent.withUnsafeBytes {
      transparentTexture.replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!,
        bytesPerRow: 4)
    }
    self.transparentTexture = transparentTexture
  }

  func render(_ list: DisplayList, scale: Double) throws -> CGImage {
    guard scale.isFinite, scale > 0 else { throw RenderingError.invalidScale(scale) }
    guard list.size.width.isFinite, list.size.height.isFinite, list.size.width >= 0,
      list.size.height >= 0
    else {
      throw RenderingError.invalidCanvasSize(list.size)
    }
    let (width, height) = try rasterDimensions(size: list.size, scale: scale)

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.renderTarget]
    descriptor.storageMode = .private
    guard let target = device.makeTexture(descriptor: descriptor) else {
      throw RenderingError.textureCreationFailed
    }
    let bytesPerRow = alignedBytesPerRow(for: width)
    let readbackLength = try checkedByteCount(width: bytesPerRow, height: height)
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
    if commandBuffer.status == .error {
      throw RenderingError.commandFailed(
        commandBuffer.error?.localizedDescription ?? "Unknown GPU failure.")
    }
    defer { withExtendedLifetime(readback) {} }
    let padded = Data(bytesNoCopy: readback.contents(), count: readbackLength, deallocator: .none)
    var compact = Data(capacity: width * height * 4)
    padded.withUnsafeBytes { source in
      for row in 0..<height {
        compact.append(
          source.baseAddress!.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt8.self),
          count: width * 4)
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
    let canvas = SIMD4<Float>(Float(width), Float(height), 0, 0)
    for command in commands {
      switch command {
      case .clip(let rect, let radius):
        clips.append(ClipRegion(rect: rect, radius: radius, scale: scale))
      case .restore:
        if !clips.isEmpty { clips.removeLast() }
      case .fill(let rect, let color, let radius):
        try encodeItem(
          pixelRect(rect, scale: scale), color: color, kind: .fill, radius: Float(radius * scale),
          lineWidth: 0, texture: nil, clips: clips, canvas: canvas, encoder: encoder, width: width,
          height: height)
      case .stroke(let rect, let color, let lineWidth, let radius):
        guard lineWidth > 0 else { continue }
        try encodeItem(
          pixelRect(rect, scale: scale), color: color, kind: .stroke, radius: Float(radius * scale),
          lineWidth: Float(lineWidth * scale), texture: nil, clips: clips, canvas: canvas,
          encoder: encoder, width: width, height: height)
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
        try encodeItem(pixelRect(rect, scale: scale), color: geometry, kind: .gradient,
                      radius: Float(gradient.stops.count), lineWidth: gradient.repeating ? 1 : 0,
                      texture: nil, clips: clips, canvas: canvas, encoder: encoder, width: width, height: height)
      case .tile(let image, let rect, let size):
        guard size.width > 0, size.height > 0 else { continue }
        let texture = try makeTexture(from: rasterizeImage(image))
        try encodeItem(pixelRect(rect, scale: scale), color: .zero, kind: .tile,
                      radius: Float(size.width * scale), lineWidth: Float(size.height * scale),
                      texture: texture, clips: clips, canvas: canvas, encoder: encoder, width: width, height: height)
      case .image(let image, let rect):
        guard rect.width > 0, rect.height > 0 else { continue }
        let texture = try makeTexture(from: rasterizeImage(image))
        try encodeItem(
          pixelRect(rect, scale: scale), color: SIMD4(1, 1, 1, 1), kind: .imageTexture, radius: 0,
          lineWidth: 0, texture: texture, clips: clips, canvas: canvas, encoder: encoder,
          width: width, height: height)
      case .text(let string, let font, let color, let origin, let spacing):
        let text = try rasterizeText(
          string, font: font, color: color, origin: origin, spacing: spacing, scale: scale)
        try encodeItem(
          text.bounds, color: SIMD4(1, 1, 1, 1), kind: .pixelAlignedTexture, radius: 0,
          lineWidth: 0,
          texture: try makeTexture(from: text.raster), clips: clips, canvas: canvas,
          encoder: encoder, width: width, height: height)
      case .shadow(let rect, let color, let radius, let blur, let offset):
        let shadow = try rasterizeShadow(
          rect, color: color, radius: radius, blur: blur, offset: offset, scale: scale)
        try encodeItem(
          shadow.bounds, color: SIMD4(1, 1, 1, 1), kind: .pixelAlignedTexture, radius: 0,
          lineWidth: 0,
          texture: try makeTexture(from: shadow.raster), clips: clips, canvas: canvas,
          encoder: encoder, width: width, height: height)
      }
    }
  }

  private func encodeItem(
    _ bounds: CGRect, color: Color, kind: RenderKind, radius: Float, lineWidth: Float,
    texture: (any MTLTexture)?, clips: [ClipRegion], canvas: SIMD4<Float>,
    encoder: any MTLRenderCommandEncoder, width: Int, height: Int
  ) throws {
    guard bounds.width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else {
      return
    }
    let viewport = CGRect(x: 0, y: 0, width: width, height: height)
    let clipBounds = clips.reduce(viewport) { $0.intersection($1.bounds) }
    let scissor = bounds.intersection(clipBounds).integral.intersection(viewport)
    guard !scissor.isEmpty, !scissor.isNull else { return }
    encoder.setScissorRect(
      MTLScissorRect(
        x: Int(scissor.minX), y: Int(scissor.minY), width: Int(scissor.width),
        height: Int(scissor.height)))
    var uniforms = DrawUniforms(
      rect: SIMD4(
        Float(bounds.minX), Float(bounds.minY), Float(bounds.width), Float(bounds.height)),
      color: color,
      style: SIMD4(radius, lineWidth, Float(kind.rawValue), 0), canvas: canvas, clips: clips
    )
    encoder.setVertexBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 0)
    encoder.setFragmentTexture(texture ?? transparentTexture, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
  }

  private func makeTexture(from raster: Raster) throws -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: raster.width, height: raster.height, mipmapped: false)
    descriptor.usage = [.shaderRead]
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw RenderingError.textureCreationFailed
    }
    raster.pixels.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, raster.width, raster.height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: raster.width * 4)
    }
    return texture
  }
}

private func pixelRect(_ rect: CGRect, scale: Double) -> CGRect {
  CGRect(
    x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale,
    height: rect.height * scale
  ).standardized
}

private func rasterizeImage(_ source: CGImage) throws -> Raster {
  try SoftwareRenderer.rasterize(
    DisplayList(
      size: CGSize(width: source.width, height: source.height),
      commands: [.image(source, CGRect(x: 0, y: 0, width: source.width, height: source.height))]),
    scale: 1)
}

private func rasterizeText(
  _ string: String, font: CTFont, color: Color, origin: CGPoint, spacing: Double, scale: Double
) throws -> TextRaster {
  let attributes: [NSAttributedString.Key: Any] = [
    kCTFontAttributeName as NSAttributedString.Key: font,
    kCTForegroundColorAttributeName as NSAttributedString.Key: cgColor(color),
    kCTKernAttributeName as NSAttributedString.Key: CGFloat(spacing),
  ]
  let line = CTLineCreateWithAttributedString(
    NSAttributedString(string: string, attributes: attributes))
  var ascent: CGFloat = 0
  var descent: CGFloat = 0
  var leading: CGFloat = 0
  let lineWidth = max(1, CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading)))
  let padding = 2 / CGFloat(scale)
  let bounds = CGRect(
    x: origin.x - padding, y: origin.y - ascent - padding, width: lineWidth + padding * 2,
    height: max(1 / CGFloat(scale), ascent + descent + leading + padding * 2))
  let list = DisplayList(
    size: bounds.size,
    commands: [
      .text(string, font, color, origin: CGPoint(x: padding, y: ascent + padding), spacing: spacing)
    ])
  let raster = try SoftwareRenderer.rasterize(list, scale: scale)
  return TextRaster(
    raster: raster,
    bounds: CGRect(
      x: bounds.minX * CGFloat(scale), y: bounds.minY * CGFloat(scale),
      width: CGFloat(raster.width),
      height: CGFloat(raster.height)))
}

private func rasterizeShadow(
  _ rect: CGRect, color: Color, radius: Double, blur: Double, offset: CGSize, scale: Double
) throws -> ShadowRaster {
  let extent = max(2 / scale, max(0, blur) * 4 + max(abs(offset.width), abs(offset.height)))
  let bounds = rect.insetBy(dx: -extent, dy: -extent)
  let local = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
  let raster = try SoftwareRenderer.rasterize(
    DisplayList(
      size: bounds.size,
      commands: [.shadow(local, color, radius: radius, blur: blur, offset: offset)]), scale: scale
  )
  return ShadowRaster(
    raster: raster,
    bounds: CGRect(
      x: bounds.minX * CGFloat(scale), y: bounds.minY * CGFloat(scale),
      width: CGFloat(raster.width),
      height: CGFloat(raster.height)))
}
