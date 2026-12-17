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
            "The visible compositing groups exceed the surface budget. Got \(size)."
        case .commandFailed(let message): "Metal command execution failed. \(message)"
        }
    }
}

/// A deterministic CPU renderer used by unit tests and as the correctness oracle
/// for the Metal compositor. Coordinates are CSS pixels with a top-left origin.
public enum SoftwareRenderer {
    /// Renders a display list into a standard sRGB, premultiplied-RGBA image.
    public static func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
        try rasterize(list, scale: scale).makeImage()
    }

    static func rasterize(_ list: DisplayList, scale: Double) throws -> Raster {
        let (width, height) = try rasterDimensions(size: list.size, scale: scale)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        return try SoftwarePass(scale: scale).rasterize(list.commands, in: bounds)
    }
}

private final class SoftwarePass {
    let scale: Double
    private let images = ImageResourceCache<CGImage>()
    private var remainingGroupPixels = RenderLimits.maximumGroupPixels

    init(scale: Double) { self.scale = scale }

    func rasterize(_ commands: [DrawCommand], in bounds: CGRect) throws -> Raster {
        let width = Int(bounds.width)
        let height = Int(bounds.height)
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
            context.setShouldAntialias(true)
            context.setAllowsAntialiasing(true)
            context.setShouldSubpixelPositionFonts(true)
            context.setShouldSubpixelQuantizeFonts(false)
            context.setShouldSmoothFonts(false)
            context.setAllowsFontSmoothing(false)
            try paint(commands, in: context, bitmapOrigin: bounds.origin)
        }

        return Raster(width: width, height: height, pixels: pixels)
    }

    private func paint(_ commands: [DrawCommand], in context: CGContext, bitmapOrigin: CGPoint?) throws {
        var complexClips: [Bool] = []
        defer {
            for _ in complexClips { context.restoreGState() }
        }

        for command in commands {
            switch command {
            case .fill(let rect, let color, let radii):
                context.saveGState()
                context.setFillColor(cgColor(color))
                context.addPath(radii.path(in: rect))
                context.fillPath()
                context.restoreGState()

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
                context.setFillColor(cgColor(color))
                context.fillPath(using: .evenOdd)
                context.restoreGState()

            case .shadow(let shadow):
                let clip = pixelRect(context.boundingBoxOfClipPath, scale: scale)
                guard let tile = try ShadowRaster(shadow, scale: scale, clip: clip) else { continue }
                // Direct bitmap access would bypass a transparency layer.
                if let bitmapOrigin, !complexClips.contains(true),
                    tile.composite(into: context, origin: bitmapOrigin)
                {
                    continue
                }
                let rect = pixelRect(tile.bounds, scale: 1 / scale)
                let image = try tile.raster.makeImage()
                withFlippedRect(rect, in: context) {
                    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                }

            case .text(let string, let font, let color, let origin, let spacing):
                let line = makeTextLine(string, font: font, color: color, spacing: spacing)
                drawText(line, color: color, origin: origin, scale: scale, in: context)

            case .tile(let image, let rect, let pattern):
                guard pattern.isValid else { continue }
                let size = CGSize(width: pattern.size.width * scale, height: pattern.size.height * scale)
                let sampled = try images.resource(for: image, size: size) { try $0?.makeImage() ?? image }
                if pattern.step == pattern.size, size.width.rounded() == size.width,
                    size.height.rounded() == size.height
                {
                    withFlippedRect(rect, clip: rect, in: context) {
                        context.interpolationQuality = .none
                        context.draw(sampled, in: CGRect(origin: .zero, size: pattern.size), byTiling: true)
                    }
                } else {
                    let raster = try ImageSampling.raster(of: sampled)
                    try raster.pixels.withUnsafeBytes { bytes in
                        let pixels = bytes.bindMemory(to: SIMD4<UInt8>.self)
                        try paintPattern(pattern, rect: rect, in: context) { point in
                            let x = min(
                                raster.width - 1,
                                Int(point.x / pattern.size.width * Double(raster.width))
                            )
                            let y = min(
                                raster.height - 1,
                                Int(point.y / pattern.size.height * Double(raster.height))
                            )
                            return Color(pixels[y * raster.width + x]) / 255
                        }
                    }
                }

            case .gradient(let gradient, let rect):
                try paintGradient(gradient, rect: rect, in: context)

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

            case .clipOut(let rect, let radii):
                context.saveGState()
                context.addRect(context.boundingBoxOfClipPath.integral)
                context.addPath(radii.path(in: rect))
                context.clip(using: .evenOdd)
                complexClips.append(true)

            case .clip(let rect, let radii):
                context.saveGState()
                context.addPath(radii.path(in: rect))
                context.clip()
                let deviceRect = pixelRect(rect, scale: scale)
                complexClips.append(radii != .zero || deviceRect.integral != deviceRect)

            case .restore:
                if complexClips.popLast() != nil { context.restoreGState() }

            case .group(let bounds, let effects, let commands):
                let visible = bounds.intersection(context.boundingBoxOfClipPath)
                guard effects.opacity > 0, !visible.isEmpty, !visible.isNull else { continue }
                // The outer clip applies fractional coverage once, at composite time.
                let allocation = pixelRect(visible, scale: scale).integral
                let area = allocation.width * allocation.height
                guard area <= CGFloat(remainingGroupPixels) else {
                    throw RenderingError.groupLimitExceeded(allocation.size)
                }
                remainingGroupPixels -= Int(area)
                context.saveGState()
                defer {
                    context.restoreGState()
                    remainingGroupPixels += Int(area)
                }
                let rect = pixelRect(allocation, scale: 1 / scale)
                context.setAlpha(effects.opacity)
                if effects.filters.isEmpty {
                    context.clip(to: rect)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    defer { context.endTransparencyLayer() }
                    try paint(commands, in: context, bitmapOrigin: nil)
                } else {
                    var layer = try rasterize(commands, in: allocation)
                    if let bitmapOrigin, !complexClips.contains(true) {
                        let position = allocation.offsetBy(dx: -bitmapOrigin.x, dy: -bitmapOrigin.y).origin
                        if layer.composite(into: context, at: position, blend: effects.blend) { continue }
                    }
                    layer.apply(effects)
                    let image = try layer.makeImage()
                    withFlippedRect(rect, in: context) {
                        context.interpolationQuality = .none
                        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                    }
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
        let library: any MTLLibrary
        do {
            let options = MTLCompileOptions()
            options.preprocessorMacros = [
                "FRAMEBUFFER_FETCH": NSNumber(value: framebufferFetch ? 1 : 0)
            ]
            library = try device.makeLibrary(source: Self.shaderSource, options: options)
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
        let pipeline: any MTLRenderPipelineState
        let presentation: (any MTLRenderPipelineState)?
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            if framebufferFetch {
                presentation = nil
            } else {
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
            pipeline: pipeline,
            presentation: presentation,
            backdrop: backdrop,
            pixelFormat: format
        )
    }

    /// Renders into an off-screen RGBA8 Metal texture and synchronously reads it back.
    public func render(_ list: DisplayList, scale: Double = 1) throws -> CGImage {
        guard format == .rgba8Unorm else { throw RenderingError.textureCreationFailed }
        return try compositor.render(list, scale: scale)
    }

    /// Draw into the window's swap chain without a CPU image or readback.
    public func render(_ list: DisplayList, scale: Double, into target: WindowTarget) throws {
        guard format == target.texture.pixelFormat else { throw RenderingError.textureCreationFailed }
        try compositor.render(list, scale: scale, into: target.texture)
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
            float4 style;
            float4 canvas;
            CornerRadii radii;
            ClipRegion clips[4];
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

        float clipCoverage(float2 point, constant DrawUniforms& uniforms) {
            // Intersect straight clips before measuring pixel coverage. A repeated
            // boundary must not multiply its own fractional coverage.
            float2 span = min(point + 0.5, uniforms.visible.zw) - max(point - 0.5, uniforms.visible.xy);
            float result = floor(saturate(span.x) * saturate(span.y) * 255.0) / 255.0;
            for (int i = 0; i < 4; ++i) {
                constant ClipRegion& clip = uniforms.clips[i];
                if (clip.rect.z == 0.0) break;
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
                          constant float4* stops, texture2d<float> source) {
            if (int(uniforms.style.z) == \(RenderKind.tile.rawValue)) {
                constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
                return source.sample(nearest, local / uniforms.color.xy);
            }
            int count = int(uniforms.style.x);
            stops += 1;
            local -= uniforms.color.xy;
            float2 axis = uniforms.color.zw;
            local.y *= uniforms.style.w;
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
            return color;
        }

        float4 patternColor(float2 local, float4 pattern, constant DrawUniforms& uniforms,
                            constant float4* stops, texture2d<float> source) {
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
                         constant float4* parameters, texture2d<float> source) {
            constexpr int kindFill = \(RenderKind.fill.rawValue);
            constexpr int kindStroke = \(RenderKind.stroke.rawValue);
            constexpr int kindImageTexture = \(RenderKind.imageTexture.rawValue);
            constexpr int kindGradient = \(RenderKind.gradient.rawValue);
            constexpr int kindTile = \(RenderKind.tile.rawValue);

            float2 point = input.position.xy + uniforms.canvas.zw;
            float coverage = clipCoverage(point, uniforms);
            if (coverage <= 0.0) discard_fragment();
            int kind = int(uniforms.style.z);
            if (kind == kindFill || kind == kindStroke) {
                if (any(uniforms.radii.x > 0.0)) {
                    coverage = min(coverage, shapeCoverage(point, uniforms.rect, uniforms.radii));
                }
                if (kind == kindStroke) {
                    float width = uniforms.style.y;
                    float4 inner = uniforms.rect + float4(width, width, -2.0 * width, -2.0 * width);
                    if (all(inner.zw > 0.0)) {
                        if (uniforms.style.x > 0.0) {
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
            if (kind == kindGradient || kind == kindTile) {
                float4 pattern = kind == kindTile ? uniforms.color : parameters[0];
                float2 local = point - uniforms.rect.xy;
                return patternColor(local, pattern, uniforms, parameters, source) * coverage;
            }
            float4 sampled = kind == kindImageTexture ? source.sample(linearSampler, input.local) : source.sample(nearestSampler, input.local);
            if (kind == \(RenderKind.groupTexture.rawValue)) {
                if (uniforms.style.x > 0.0) {
                    // Preserve the texture's exact byte values until the final blend.
                    float4 filtered = round(sampled * 255.0);
                    for (int i = 0; i < int(uniforms.style.x); ++i) {
                        constant float4* columns = parameters + 4 * i;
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

        fragment float4 itemFragment(
            VertexOutput input [[stage_in]],
          #if FRAMEBUFFER_FETCH
            float4 destination [[color(0)]],
          #else
            texture2d<float, access::read> backdrop [[texture(1)]],
          #endif
            constant DrawUniforms& uniforms [[buffer(0)]],
            constant float4* parameters [[buffer(1)]],
            texture2d<float> source [[texture(0)]]
        ) {
            float4 src = itemColor(input, uniforms, parameters, source);
          #if !FRAMEBUFFER_FETCH
            float4 destination = backdrop.read(uint2(input.position.xy));
          #endif
            if (int(uniforms.style.z) == \(RenderKind.maskTexture.rawValue)) {
                uint4 fg = uint4(round(src * 255.0));
                uint4 bg = uint4(round(destination * 255.0));
                return float4(fg + ((bg * (256u - fg.a)) >> 8u)) / 255.0;
            }
            if (int(uniforms.style.z) == \(RenderKind.groupTexture.rawValue) && uniforms.style.x == 0.0) {
                uint4 fg = uint4(round(src * 255.0));
                uint4 bg = uint4(round(destination * 255.0));
                return float4(fg + ((bg * (255u - fg.a) + 127u) / 255u)) / 255.0;
            }
            // Quantize half-way channel values consistently before the UNorm
            // render target applies its device-specific tie-breaking rule.
            return round((src + destination * (1.0 - src.a)) * 255.0) / 255.0;
        }

        #if !FRAMEBUFFER_FETCH
        vertex float4 presentVertex(uint index [[vertex_id]]) {
            constexpr float2 positions[] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};
            return float4(positions[index], 0.0, 1.0);
        }

        fragment float4 presentFragment(float4 position [[position]],
                                       texture2d<float, access::read> frame [[texture(0)]]) {
            return frame.read(uint2(position.xy));
        }
        #endif
        """
}

public enum RenderLimits {
    public static let maximumDimension = 16_384.0
    public static let maximumPixels = 67_108_864
    /// All in-flight group surfaces on the same compositor share this cap.
    public static let maximumGroupPixels = 16_777_216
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
}

func makeTextLine(_ string: String, font: CTFont, color: Color, spacing: TextSpacing) -> CTLine {
    let text = attributedText(string, font: font, spacing: spacing, color: cgColor(color))
    return CTLineCreateWithAttributedString(text)
}

/// Snap each shaped glyph independently in backing pixels. A single translation
/// of the whole line cannot retain the fractional offsets between glyphs.
private func drawText(_ line: CTLine, color: Color, origin: CGPoint, scale: Double, in context: CGContext) {
    context.saveGState()
    defer {
        context.restoreGState()
        // The text matrix and position are separate from the saved graphics state.
        context.textMatrix = .identity
        context.textPosition = .zero
    }
    let baseline = origin.y.snapped(to: scale)
    guard let runs = horizontalRuns(in: line, origin: origin.x, scale: scale) else {
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: origin.x, y: baseline)
        CTLineDraw(line, context)
        return
    }
    context.translateBy(x: 0, y: baseline)
    context.scaleBy(x: 1, y: -1)
    context.textMatrix = .identity
    context.textPosition = .zero
    context.setFillColor(cgColor(color))
    for run in runs {
        CTFontDrawGlyphs(run.font, run.glyphs, run.positions, run.glyphs.count, context)
    }
}

private struct HorizontalRun {
    let font: CTFont
    let glyphs: [CGGlyph]
    let positions: [CGPoint]
}

/// Keep color fonts, bidirectional text, marks and transformed runs on Core Text's
/// whole-line path. Check every run before painting any glyphs.
private func horizontalRuns(in line: CTLine, origin: CGFloat, scale: Double) -> [HorizontalRun]? {
    var result: [HorizontalRun] = []
    for value in CTLineGetGlyphRuns(line) as NSArray {
        let run = value as! CTRun
        let count = CTRunGetGlyphCount(run)
        guard count > 0, !CTRunGetStatus(run).contains(.rightToLeft),
            CTRunGetTextMatrix(run).isIdentity,
            let fontValue = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName]
        else { return nil }
        let font = fontValue as! CTFont
        guard CTFontGetMatrix(font).isIdentity,
            !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        else { return nil }
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        for index in positions.indices {
            guard glyphs[index] != 0, positions[index].y == 0 else { return nil }
            positions[index].x = (origin + positions[index].x).snapped(to: scale * 4)
        }
        result.append(HorizontalRun(font: font, glyphs: glyphs, positions: positions))
    }
    return result
}

func pixelRect(_ rect: CGRect, scale: Double) -> CGRect {
    CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        .standardized
}

private func withFlippedRect(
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

func cgColor(_ color: Color) -> CGColor {
    CGColor(
        srgbRed: CGFloat(color.x.clamped(to: 0...1)),
        green: CGFloat(color.y.clamped(to: 0...1)),
        blue: CGFloat(color.z.clamped(to: 0...1)),
        alpha: CGFloat(color.w.clamped(to: 0...1))
    )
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

/// Keeps public rendering APIs from allocating unbounded CPU bitmaps or GPU readback buffers.
func rasterDimensions(size: CGSize, scale: Double) throws -> (width: Int, height: Int) {
    guard scale.isFinite, scale > 0 else {
        throw RenderingError.invalidScale(scale)
    }
    guard size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0 else {
        throw RenderingError.invalidCanvasSize(size)
    }
    let scaledWidth = size.width * scale
    let scaledHeight = size.height * scale
    guard scaledWidth.isFinite, scaledHeight.isFinite, scaledWidth > 0, scaledHeight > 0,
        scaledWidth <= RenderLimits.maximumDimension, scaledHeight <= RenderLimits.maximumDimension
    else {
        throw RenderingError.invalidCanvasSize(size)
    }
    let width = Int(scaledWidth.rounded(.up))
    let height = Int(scaledHeight.rounded(.up))
    let (area, overflow) = width.multipliedReportingOverflow(by: height)
    guard !overflow, area <= RenderLimits.maximumPixels else {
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
    let stops = gradient.stops.map { (offset: Float($0.offset * scale), color: $0.color) }
    let period = stops[stops.count - 1].offset - stops[0].offset
    let origin = SIMD2<Float>(gradient.origin * scale)
    let axis = gradient.direction.map { SIMD2<Float>($0) }
    try paintPattern(gradient.pattern, rect: rect, in: context) { point in
        var vector = SIMD2<Float>(point * scale) - origin
        vector.y *= Float(gradient.aspectRatio)
        var distance = axis.map { simd_dot(vector, $0) } ?? simd_length(vector)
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
