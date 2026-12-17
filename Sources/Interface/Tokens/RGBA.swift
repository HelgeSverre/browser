import AppKit

/// A colour in sRGB: a 24-bit value and an alpha. Kit colours are stored exactly as the design states them.
public struct RGBA: Hashable, Sendable, CustomStringConvertible {
    /// The colour as `0xRRGGBB`.
    public let hex: UInt32
    public let alpha: Double

    public init(_ hex: UInt32, alpha: Double = 1) {
        self.hex = hex & 0xFFFFFF
        self.alpha = alpha
    }

    public static let clear = RGBA(0x000000, alpha: 0)
    public static let white = RGBA(0xFFFFFF)
    public static let black = RGBA(0x000000)

    /// The channels as integers from 0 to 255.
    public var red8: Int { Int((hex >> 16) & 0xFF) }
    public var green8: Int { Int((hex >> 8) & 0xFF) }
    public var blue8: Int { Int(hex & 0xFF) }

    public init(red: Int, green: Int, blue: Int, alpha: Double = 1) {
        func clamp(_ value: Int) -> UInt32 { UInt32(min(max(value, 0), 255)) }
        self.init(clamp(red) << 16 | clamp(green) << 8 | clamp(blue), alpha: alpha)
    }

    public func withAlpha(_ alpha: Double) -> RGBA { RGBA(hex, alpha: alpha) }

    /// Moves each channel `amount` (0 to 1) of the way to `other`. Alpha is kept.
    public func mixed(with other: RGBA, amount: Double) -> RGBA {
        func mix(_ from: Int, _ to: Int) -> Int {
            Int((Double(from) + (Double(to) - Double(from)) * amount).rounded())
        }
        return RGBA(
            red: mix(red8, other.red8),
            green: mix(green8, other.green8),
            blue: mix(blue8, other.blue8),
            alpha: alpha
        )
    }

    /// The opaque colour seen when this colour is drawn over an opaque backdrop.
    public func composited(over backdrop: RGBA) -> RGBA {
        backdrop.withAlpha(1).mixed(with: withAlpha(1), amount: alpha)
    }

    /// Relative luminance as WCAG 2 defines it. Alpha is ignored.
    public var relativeLuminance: Double {
        func linear(_ channel: Int) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red8) + 0.7152 * linear(green8) + 0.0722 * linear(blue8)
    }

    /// The WCAG 2 contrast ratio between two opaque colours, from 1 to 21.
    public func contrast(against other: RGBA) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(red8) / 255,
            green: CGFloat(green8) / 255,
            blue: CGFloat(blue8) / 255,
            alpha: CGFloat(alpha)
        )
    }

    public var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red8) / 255,
            green: CGFloat(green8) / 255,
            blue: CGFloat(blue8) / 255,
            alpha: CGFloat(alpha)
        )
    }

    /// The colour as `#RRGGBB`, with a two-digit alpha suffix when it is not opaque.
    public var description: String {
        let base = "#" + String(format: "%06X", hex)
        return alpha >= 1 ? base : base + String(format: "%02X", Int((alpha * 255).rounded()))
    }
}
