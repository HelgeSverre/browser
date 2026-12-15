import CoreGraphics
import CoreText
import Foundation
import Graphics
import Metal
import QuartzCore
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
    case .commandFailed(let message): "Metal command execution failed. \(message)"
    }
  }
}

/// A deterministic CPU renderer used by unit tests and as the correctness oracle
/// for the Metal compositor. Coordinates are CSS pixels with a top-left origin.
public enum SoftwareRenderer {
  /// Renders a display list into a standard sRGB, premultiplied-RGBA image.
  public static func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
    try rasterize(list, scale: scale).image
  }

  static func rasterize(_ list: DisplayList, scale: Double) throws -> Raster {
    guard scale.isFinite, scale > 0 else {
      throw RenderingError.invalidScale(scale)
    }
    guard list.size.width.isFinite, list.size.height.isFinite,
      list.size.width >= 0, list.size.height >= 0
    else {
      throw RenderingError.invalidCanvasSize(list.size)
    }

    let (width, height) = try rasterDimensions(size: list.size, scale: scale)
    let byteCount = try checkedByteCount(width: width, height: height)
    var pixels = [UInt8](repeating: 0, count: byteCount)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    try pixels.withUnsafeMutableBytes { bytes in
      guard
        let context = CGContext(
          data: bytes.baseAddress,
          width: width,
          height: height,
          bitsPerComponent: 8,
          bytesPerRow: width * 4,
          space: colorSpace,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        )
      else {
        throw RenderingError.bitmapContextCreationFailed
      }

      // Core Graphics bitmaps use a bottom-left origin. Browser geometry does not.
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
      context.setShouldAntialias(true)
      context.setAllowsAntialiasing(true)
      try paint(list.commands, in: context)
    }

    let data = Data(pixels)
    guard let provider = CGDataProvider(data: data as CFData),
      let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(
          rawValue:
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
      )
    else {
      throw RenderingError.imageCreationFailed
    }
    return Raster(width: width, height: height, pixels: data, image: image)
  }

  private static func paint(_ commands: [DrawCommand], in context: CGContext) throws {
    var savedClipCount = 0
    defer {
      while savedClipCount > 0 {
        context.restoreGState()
        savedClipCount -= 1
      }
    }

    for command in commands {
      switch command {
      case .fill(let rect, let color, let radius):
        context.saveGState()
        context.setFillColor(cgColor(color))
        context.addPath(roundedPath(rect, radius: radius))
        context.fillPath()
        context.restoreGState()

      case .stroke(let rect, let color, let width, let radius):
        guard width > 0 else { continue }
        context.saveGState()
        // CSS borders are inside their border box. Clipping preserves that edge.
        context.addPath(roundedPath(rect, radius: radius))
        context.clip()
        context.setStrokeColor(cgColor(color))
        context.setLineWidth(CGFloat(width * 2))
        context.addPath(roundedPath(rect, radius: radius))
        context.strokePath()
        context.restoreGState()

      case .shadow(let rect, let color, let radius, let blur, let offset):
        context.saveGState()
        // Render only the shadow exterior. The opaque source is clipped away.
        // Four blur radii contain the visible contribution without creating an
        // unbounded clipping path for a small shadow.
        let extent = max(1, max(abs(offset.width), abs(offset.height)) + max(0, blur) * 4)
        let exterior = CGRect(
          x: rect.minX - extent,
          y: rect.minY - extent,
          width: rect.width + extent * 2,
          height: rect.height + extent * 2
        )
        let mask = CGMutablePath()
        mask.addRect(exterior)
        mask.addPath(roundedPath(rect, radius: radius))
        context.addPath(mask)
        context.clip(using: .evenOdd)
        // CSS uses y-down coordinates while Core Graphics shadows use y-up.
        context.setShadow(
          offset: CGSize(width: offset.width, height: -offset.height), blur: CGFloat(max(0, blur)),
          color: cgColor(color))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(roundedPath(rect, radius: radius))
        context.fillPath()
        context.restoreGState()

      case .text(let string, let font, let color, let origin, let spacing):
        context.saveGState()
        let attributes: [NSAttributedString.Key: Any] = [
          kCTFontAttributeName as NSAttributedString.Key: font,
          kCTForegroundColorAttributeName as NSAttributedString.Key: cgColor(color),
          kCTKernAttributeName as NSAttributedString.Key: CGFloat(spacing),
        ]
        let attributed = NSAttributedString(string: string, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed)
        // Core Text glyph outlines are y-up. The browser canvas is y-down.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = origin
        CTLineDraw(line, context)
        context.restoreGState()

      case .tile(let image, let rect, let size):
        context.saveGState()
        context.clip(to: rect)
        context.interpolationQuality = .none
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: size), byTiling: true)
        context.restoreGState()

      case .gradient(let gradient, let rect):
        try paintGradient(gradient, rect: rect, in: context)

      case .image(let image, let rect):
        context.saveGState()
        context.interpolationQuality = .high
        // CGImage coordinates are y-up. Isolate their transform from browser coordinates.
        context.translateBy(x: rect.minX, y: rect.minY + rect.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()

      case .clip(let rect, let radius):
        context.saveGState()
        context.addPath(roundedPath(rect, radius: radius))
        context.clip()
        savedClipCount += 1

      case .restore:
        if savedClipCount > 0 {
          context.restoreGState()
          savedClipCount -= 1
        }
      }
    }
  }
}

/// Only the texture crosses the actor boundary. The window retains its drawable
/// and does not present it until the renderer has scheduled its single write.
/// Metal textures are thread-safe, but this SDK does not import them as Sendable.
public struct WindowTarget: @unchecked Sendable {
  fileprivate let texture: any MTLTexture
  @MainActor public init(_ drawable: any CAMetalDrawable) { texture = drawable.texture }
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
    try self.init(device: device, format: .rgba8Unorm)
  }

  public convenience init(displaying target: WindowTarget) throws {
    try self.init(device: target.texture.device, format: target.texture.pixelFormat)
  }

  private init(device: any MTLDevice, format: MTLPixelFormat) throws {
    guard let commandQueue = device.makeCommandQueue() else {
      throw RenderingError.commandQueueCreationFailed
    }
    let library: any MTLLibrary
    do {
      library = try device.makeLibrary(source: Self.shaderSource, options: nil)
    } catch {
      throw RenderingError.shaderCompilationFailed(error.localizedDescription)
    }
    guard let vertex = library.makeFunction(name: "itemVertex"),
      let fragment = library.makeFunction(name: "itemFragment")
    else {
      throw RenderingError.shaderCompilationFailed("The embedded shader entry points are missing.")
    }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = vertex
    descriptor.fragmentFunction = fragment
    descriptor.colorAttachments[0].pixelFormat = format
    descriptor.colorAttachments[0].isBlendingEnabled = true
    descriptor.colorAttachments[0].rgbBlendOperation = .add
    descriptor.colorAttachments[0].alphaBlendOperation = .add
    descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
    descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
    let pipeline: any MTLRenderPipelineState
    do {
      pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    } catch {
      throw RenderingError.pipelineCreationFailed(error.localizedDescription)
    }
    self.format = format
    compositor = try GPUCompositor(device: device, commandQueue: commandQueue, pipeline: pipeline)
  }

  /// Renders into an off-screen RGBA8 Metal texture and synchronously reads it back.
  public func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
    guard format == .rgba8Unorm else { throw RenderingError.textureCreationFailed }
    return try compositor.render(list, scale: scale)
  }

  /// Draw directly into the window's swap chain. No CPU image or readback.
  public func render(_ list: DisplayList, scale: Double, into target: WindowTarget) throws {
    guard format == target.texture.pixelFormat else { throw RenderingError.textureCreationFailed }
    try compositor.render(list, scale: scale, into: target.texture)
  }

  private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DrawUniforms {
        float4 rect;
        float4 color;
        float4 style;
        float4 canvas;
        float4 clip0;
        float4 clip1;
        float4 clip2;
        float4 clip3;
        float4 clipRadii;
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

    float clipCoverage(float2 point, DrawUniforms uniforms) {
        float result = 1.0;
        if (uniforms.clipRadii.x >= 0.0) result *= roundedCoverage(point, uniforms.clip0, uniforms.clipRadii.x);
        if (uniforms.clipRadii.y >= 0.0) result *= roundedCoverage(point, uniforms.clip1, uniforms.clipRadii.y);
        if (uniforms.clipRadii.z >= 0.0) result *= roundedCoverage(point, uniforms.clip2, uniforms.clipRadii.z);
        if (uniforms.clipRadii.w >= 0.0) result *= roundedCoverage(point, uniforms.clip3, uniforms.clipRadii.w);
        return result;
    }

    vertex VertexOutput itemVertex(uint vertexID [[vertex_id]], constant DrawUniforms& uniforms [[buffer(0)]]) {
        constexpr float2 corners[] = {
            float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
            float2(0.0, 1.0), float2(1.0, 0.0), float2(1.0, 1.0)
        };
        float2 point = uniforms.rect.xy + corners[vertexID] * uniforms.rect.zw;
        VertexOutput result;
        result.position = float4(point.x / uniforms.canvas.x * 2.0 - 1.0, 1.0 - point.y / uniforms.canvas.y * 2.0, 0.0, 1.0);
        result.local = corners[vertexID];
        return result;
    }

    fragment float4 itemFragment(
        VertexOutput input [[stage_in]],
        constant DrawUniforms& uniforms [[buffer(0)]],
        constant float4* stops [[buffer(1)]],
        texture2d<float> source [[texture(0)]]
    ) {
        float coverage = clipCoverage(input.position.xy, uniforms);
        if (coverage <= 0.0) discard_fragment();
        if (uniforms.style.z == 0.0) {
            coverage *= roundedCoverage(input.position.xy, uniforms.rect, uniforms.style.x);
            return float4(uniforms.color.rgb * uniforms.color.a, uniforms.color.a) * coverage;
        }
        if (uniforms.style.z == 1.0) {
            float outer = roundedCoverage(input.position.xy, uniforms.rect, uniforms.style.x);
            float4 inner = uniforms.rect + float4(uniforms.style.y, uniforms.style.y, -2.0 * uniforms.style.y, -2.0 * uniforms.style.y);
            float innerRadius = max(0.0, uniforms.style.x - uniforms.style.y);
            coverage *= outer * (1.0 - roundedCoverage(input.position.xy, inner, innerRadius));
            return float4(uniforms.color.rgb * uniforms.color.a, uniforms.color.a) * coverage;
        }
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        constexpr sampler nearestSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
        if (uniforms.style.z == 4.0) {
            int count = int(uniforms.style.x);
            float2 local = input.position.xy - uniforms.rect.xy - uniforms.color.xy;
            float2 axis = uniforms.color.zw;
            float d = all(axis == float2(0)) ? length(local) : dot(local, axis);
            float start = stops[0].x;
            float period = stops[(count - 1) * 2].x - start;
            if (uniforms.style.y > 0.0 && period > 0.0) {
                d -= floor((d - start) / period) * period;
            }
            float4 color = stops[1];
            for (int i = 1; i < count; ++i) {
                float end = stops[i * 2].x;
                float4 next = stops[i * 2 + 1];
                if (d < end) {
                    if (d > start) color = mix(color, next, (d - start) / (end - start));
                    break;
                }
                start = end;
                color = next;
            }
            return color * coverage;
        }
        if (uniforms.style.z == 5.0) {
            float2 uv = fract((input.position.xy - uniforms.rect.xy) / uniforms.style.xy);
            return source.sample(nearestSampler, uv) * coverage;
        }
        float4 sampled = uniforms.style.z == 2.0 ? source.sample(linearSampler, input.local) : source.sample(nearestSampler, input.local);
        return sampled * coverage;
    }
    """
}

struct Raster {
  let width: Int
  let height: Int
  let pixels: Data
  let image: CGImage
}

private func roundedPath(_ rect: CGRect, radius: Double) -> CGPath {
  let normalized = rect.standardized
  let capped = max(0, min(CGFloat(radius), min(normalized.width, normalized.height) / 2))
  return CGPath(roundedRect: normalized, cornerWidth: capped, cornerHeight: capped, transform: nil)
}

func cgColor(_ color: Color) -> CGColor {
  CGColor(
    srgbRed: CGFloat(color.x.clamped(to: 0...1)),
    green: CGFloat(color.y.clamped(to: 0...1)),
    blue: CGFloat(color.z.clamped(to: 0...1)),
    alpha: CGFloat(color.w.clamped(to: 0...1))
  )
}

func checkedByteCount(width: Int, height: Int) throws -> Int {
  let (area, overflowArea) = width.multipliedReportingOverflow(by: height)
  let (byteCount, overflowBytes) = area.multipliedReportingOverflow(by: 4)
  guard !overflowArea, !overflowBytes else {
    throw RenderingError.invalidCanvasSize(CGSize(width: width, height: height))
  }
  return byteCount
}

/// Keeps public rendering APIs from allocating unbounded CPU bitmaps or GPU readback buffers.
func rasterDimensions(size: CGSize, scale: Double) throws -> (width: Int, height: Int) {
  let scaledWidth = size.width * scale
  let scaledHeight = size.height * scale
  let maximumDimension = 16_384.0
  let maximumPixels = 67_108_864
  guard scaledWidth.isFinite, scaledHeight.isFinite, scaledWidth > 0, scaledHeight > 0,
    scaledWidth <= maximumDimension, scaledHeight <= maximumDimension
  else {
    throw RenderingError.invalidCanvasSize(size)
  }
  let width = Int(scaledWidth.rounded(.up))
  let height = Int(scaledHeight.rounded(.up))
  let (area, overflow) = width.multipliedReportingOverflow(by: height)
  guard !overflow, area <= maximumPixels else {
    throw RenderingError.invalidCanvasSize(size)
  }
  return (width, height)
}

func alignedBytesPerRow(for width: Int) -> Int {
  let raw = width * 4
  return (raw + 255) & ~255
}

func image(width: Int, height: Int, pixels: Data) throws -> CGImage {
  guard let provider = CGDataProvider(data: pixels as CFData),
    let result = CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(
        rawValue:
          CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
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

private func paintGradient(_ gradient: Gradient, rect: CGRect, in context: CGContext) throws {
    let area = rect.intersection(context.boundingBoxOfClipPath).integral
    guard !area.isEmpty else { return }
    let scale = Double(abs(context.ctm.a))
    let (w, h) = try rasterDimensions(size: area.size, scale: scale)
    let stops = gradient.stops
    let period = stops[stops.count - 1].offset - stops[0].offset
    let origin = gradient.origin + SIMD2(rect.minX - area.minX, rect.minY - area.minY)
    var pixels = [SIMD4<UInt8>]()
    pixels.reserveCapacity(w * h)
    for y in 0..<h {
        for x in 0..<w {
            let vector = SIMD2(Double(x) + 0.5, Double(y) + 0.5) / scale - origin
            var distance = gradient.direction.map { simd_dot(vector, $0) } ?? simd_length(vector)
            if gradient.repeating, period > 0 {
                distance -= floor((distance - stops[0].offset) / period) * period
            }
            var last = stops[0]
            var color = last.color
            for next in stops.dropFirst() {
                if distance < next.offset {
                    if distance > last.offset {
                        let t = Float((distance - last.offset) / (next.offset - last.offset))
                        color = last.color + (next.color - last.color) * t
                    }
                    break
                }
                last = next
                color = next.color
            }
            let channels = simd_clamp(color, Color.zero, Color(repeating: 1)) * 255
            pixels.append(SIMD4<UInt8>(channels.rounded(.toNearestOrEven)))
        }
    }
    let bitmap = try image(width: w, height: h, pixels: pixels.withUnsafeBytes { Data($0) })
    context.saveGState()
    context.clip(to: rect)
    context.translateBy(x: area.minX, y: area.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(bitmap, in: CGRect(origin: .zero, size: area.size))
    context.restoreGState()
}
