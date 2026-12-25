import CoreGraphics
import Graphics
import simd

extension BlendMode {
    /// Metal functions for Compositing and Blending 1 §9 to §10. `blended` takes and returns
    /// premultiplied colors.
    static let shaderSource = """
        float luminosity(float3 color) { return dot(color, float3(0.3, 0.59, 0.11)); }

        float saturationOf(float3 color) {
            return max(color.r, max(color.g, color.b)) - min(color.r, min(color.g, color.b));
        }

        float3 withLuminosity(float3 color, float target) {
            color += target - luminosity(color);
            float lum = luminosity(color);
            float low = min(color.r, min(color.g, color.b));
            float high = max(color.r, max(color.g, color.b));
            if (low < 0.0) color = lum + (color - lum) * lum / (lum - low);
            if (high > 1.0) color = lum + (color - lum) * (1.0 - lum) / (high - lum);
            return color;
        }

        float3 withSaturation(float3 color, float target) {
            float low = min(color.r, min(color.g, color.b));
            float range = saturationOf(color);
            return range > 0.0 ? (color - low) * target / range : float3(0.0);
        }

        float hardLight(float backdrop, float source) {
            return source <= 0.5
                ? 2.0 * source * backdrop : 1.0 - 2.0 * (1.0 - source) * (1.0 - backdrop);
        }

        float softLight(float backdrop, float source) {
            if (source <= 0.5) return backdrop - (1.0 - 2.0 * source) * backdrop * (1.0 - backdrop);
            float curve = backdrop <= 0.25
                ? ((16.0 * backdrop - 12.0) * backdrop + 4.0) * backdrop : sqrt(backdrop);
            return backdrop + (2.0 * source - 1.0) * (curve - backdrop);
        }

        float separable(float backdrop, float source, uint mode) {
            switch (mode) {
            case \(BlendMode.multiply.rawValue): return backdrop * source;
            case \(BlendMode.screen.rawValue): return backdrop + source - backdrop * source;
            case \(BlendMode.overlay.rawValue): return hardLight(source, backdrop);
            case \(BlendMode.darken.rawValue): return min(backdrop, source);
            case \(BlendMode.lighten.rawValue): return max(backdrop, source);
            case \(BlendMode.colorDodge.rawValue):
                if (backdrop <= 0.0) return 0.0;
                return source >= 1.0 ? 1.0 : min(1.0, backdrop / (1.0 - source));
            case \(BlendMode.colorBurn.rawValue):
                if (backdrop >= 1.0) return 1.0;
                return source <= 0.0 ? 0.0 : 1.0 - min(1.0, (1.0 - backdrop) / source);
            case \(BlendMode.hardLight.rawValue): return hardLight(backdrop, source);
            case \(BlendMode.softLight.rawValue): return softLight(backdrop, source);
            case \(BlendMode.difference.rawValue): return abs(backdrop - source);
            case \(BlendMode.exclusion.rawValue): return backdrop + source - 2.0 * backdrop * source;
            default: return source;
            }
        }

        float4 blended(float4 source, float4 destination, uint mode) {
            if (mode == \(BlendMode.plusLighter.rawValue)) return min(source + destination, 1.0);
            if (source.a <= 0.0) return destination;
            if (destination.a <= 0.0) return source;
            float3 front = saturate(source.rgb / source.a);
            float3 back = saturate(destination.rgb / destination.a);
            float3 mixed;
            switch (mode) {
            case \(BlendMode.hue.rawValue):
                mixed = withLuminosity(withSaturation(front, saturationOf(back)), luminosity(back));
                break;
            case \(BlendMode.saturation.rawValue):
                mixed = withLuminosity(withSaturation(back, saturationOf(front)), luminosity(back));
                break;
            case \(BlendMode.color.rawValue):
                mixed = withLuminosity(front, luminosity(back));
                break;
            case \(BlendMode.luminosity.rawValue):
                mixed = withLuminosity(back, luminosity(front));
                break;
            default:
                mixed = float3(
                    separable(back.r, front.r, mode),
                    separable(back.g, front.g, mode),
                    separable(back.b, front.b, mode)
                );
            }
            float3 color = source.rgb * (1.0 - destination.a) + destination.rgb * (1.0 - source.a)
                + source.a * destination.a * mixed;
            return float4(color, source.a + destination.a * (1.0 - source.a));
        }

        """
}

extension BlendMode {
    /// The software counterpart of `blended`, for one pixel of the group and its backdrop.
    func mix(_ source: Raster.Pixel, _ destination: Raster.Pixel) -> Raster.Pixel {
        let source = SIMD4<Float>(source) / 255
        let destination = SIMD4<Float>(destination) / 255
        var result = source + destination
        if self != .plusLighter {
            if source.w <= 0 { return Raster.Pixel(destination * 255, rounding: .toNearestOrAwayFromZero) }
            let front = simd_clamp(source.rgb / source.w, .zero, .one)
            let back = simd_clamp(destination.rgb / max(destination.w, .leastNormalMagnitude), .zero, .one)
            let color =
                source.rgb * (1 - destination.w) + destination.rgb * (1 - source.w)
                + source.w * destination.w * mixed(back, front)
            result = SIMD4(color, source.w + destination.w * (1 - source.w))
        }
        return Raster.Pixel(simd_clamp(result, .zero, .one) * 255, rounding: .toNearestOrAwayFromZero)
    }

    private func mixed(_ back: SIMD3<Float>, _ front: SIMD3<Float>) -> SIMD3<Float> {
        switch self {
        case .hue: Self.withLuminosity(Self.withSaturation(front, of: back), of: back)
        case .saturation: Self.withLuminosity(Self.withSaturation(back, of: front), of: back)
        case .color: Self.withLuminosity(front, of: back)
        case .luminosity: Self.withLuminosity(back, of: front)
        default:
            SIMD3(separable(back.x, front.x), separable(back.y, front.y), separable(back.z, front.z))
        }
    }

    private func separable(_ back: Float, _ front: Float) -> Float {
        switch self {
        case .multiply: return back * front
        case .screen: return back + front - back * front
        case .overlay: return Self.hardLight(front, back)
        case .darken: return min(back, front)
        case .lighten: return max(back, front)
        case .colorDodge:
            if back <= 0 { return 0 }
            return front >= 1 ? 1 : min(1, back / (1 - front))
        case .colorBurn:
            if back >= 1 { return 1 }
            return front <= 0 ? 0 : 1 - min(1, (1 - back) / front)
        case .hardLight: return Self.hardLight(back, front)
        case .softLight:
            if front <= 0.5 { return back - (1 - 2 * front) * back * (1 - back) }
            let curve = back <= 0.25 ? ((16 * back - 12) * back + 4) * back : back.squareRoot()
            return back + (2 * front - 1) * (curve - back)
        case .difference: return abs(back - front)
        case .exclusion: return back + front - 2 * back * front
        case .normal, .hue, .saturation, .color, .luminosity, .plusLighter: return front
        }
    }

    private static func hardLight(_ back: Float, _ front: Float) -> Float {
        front <= 0.5 ? 2 * front * back : 1 - 2 * (1 - front) * (1 - back)
    }

    private static func luminosity(_ color: SIMD3<Float>) -> Float {
        simd_dot(color, SIMD3(0.3, 0.59, 0.11))
    }

    private static func withLuminosity(_ color: SIMD3<Float>, of other: SIMD3<Float>) -> SIMD3<Float> {
        var color = color + (luminosity(other) - luminosity(color))
        let lum = luminosity(color)
        let low = color.min()
        let high = color.max()
        if low < 0 { color = lum + (color - lum) * lum / (lum - low) }
        if high > 1 { color = lum + (color - lum) * (1 - lum) / (high - lum) }
        return color
    }

    private static func withSaturation(_ color: SIMD3<Float>, of other: SIMD3<Float>) -> SIMD3<Float> {
        let range = color.max() - color.min()
        return range > 0 ? (color - color.min()) * (other.max() - other.min()) / range : .zero
    }
}

extension SIMD4<Float> {
    fileprivate var rgb: SIMD3<Float> { SIMD3(x, y, z) }
}

extension Raster {
    /// Replaces each pixel with its mix with the pixel at the same place in the bitmap of the context.
    mutating func mix(over context: CGContext, at origin: CGPoint, blend: (Pixel, Pixel) -> Pixel) {
        guard let storage = context.data else { return }
        context.flush()
        let stride = context.bytesPerRow
        let left = Int(origin.x)
        let top = Int(origin.y)
        pixels.withUnsafeMutableBytes { bytes in
            let layer = bytes.bindMemory(to: Pixel.self)
            for y in 0..<height where (0..<context.height).contains(top + y) {
                let row = (storage + (top + y) * stride).assumingMemoryBound(to: Pixel.self)
                for x in 0..<width where (0..<context.width).contains(left + x) {
                    layer[y * width + x] = blend(layer[y * width + x], row[left + x])
                }
            }
        }
    }
}
