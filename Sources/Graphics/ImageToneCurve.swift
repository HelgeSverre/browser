import ColorSync
import CoreGraphics
import Foundation

/// ColorSync adds a linear segment near black to some pure power curves.
/// For matrix profiles with sRGB primaries, the embedded exponent alone
/// determines how to convert each channel to sRGB before filtering.
package struct ImageToneCurve {
    package let space: CGColorSpace
    private let table: [UInt8]
    private let gamma: Double

    package init?(_ image: CGImage) {
        guard image.bitsPerComponent == 8, let space = image.colorSpace, space.model == .rgb,
            let srgb = CGColorSpace(name: CGColorSpace.sRGB), space != srgb,
            let source = Self.profile(space), let target = Self.profile(srgb),
            let curve = Self.tag("rTRC", in: source),
            curve.count == 14, curve.starts(with: "curv".utf8),
            curve[8..<12].elementsEqual([0, 0, 0, 1]),
            Self.tag("gTRC", in: source) == curve, Self.tag("bTRC", in: source) == curve,
            CGColorSpaceCreateLinearized(space) != nil
        else { return nil }
        for channel in ["rXYZ", "gXYZ", "bXYZ"] {
            guard let primary = Self.tag(channel, in: source), primary == Self.tag(channel, in: target)
            else { return nil }
        }
        // ICC curveType with one entry stores gamma as a big-endian u8Fixed8.
        let gamma = Double(curve[12]) + Double(curve[13]) / 256
        guard gamma > 0 else { return nil }
        self.space = space
        self.gamma = gamma
        table = (0...255).map { Self.convert(UInt8($0), alpha: 255, gamma: gamma) }
    }

    private static func profile(_ space: CGColorSpace) -> ColorSyncProfile? {
        guard let data = space.copyICCData() else { return nil }
        return ColorSyncProfileCreate(data, nil)?.takeRetainedValue()
    }

    private static func tag(_ key: String, in profile: ColorSyncProfile) -> Data? {
        ColorSyncProfileCopyTag(profile, key as CFString)?.takeRetainedValue() as Data?
    }

    private static func convert(_ value: UInt8, alpha: UInt8, gamma: Double) -> UInt8 {
        let linear = pow(Double(min(value, alpha)) / Double(alpha), gamma)
        let encoded = linear <= 0.0031308 ? 12.92 * linear : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return UInt8((encoded * Double(alpha)).rounded())
    }

    package func apply(to pixels: UnsafeMutableBufferPointer<SIMD4<UInt8>>) {
        for index in pixels.indices {
            var pixel = pixels[index]
            if pixel.w == 255 {
                pixel.x = table[Int(pixel.x)]
                pixel.y = table[Int(pixel.y)]
                pixel.z = table[Int(pixel.z)]
            } else if pixel.w > 0 {
                for channel in 0..<3 {
                    pixel[channel] = Self.convert(pixel[channel], alpha: pixel.w, gamma: gamma)
                }
            }
            pixels[index] = pixel
        }
    }
}
