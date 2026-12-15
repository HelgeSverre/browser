import CoreGraphics
import CoreText

/// Straight alpha sRGB components, in the range 0...1.
public typealias Color = SIMD4<Float>

public struct DisplayList {
    public var size: CGSize
    public var commands: [DrawCommand]

    public init(size: CGSize, commands: [DrawCommand] = []) {
        self.size = size
        self.commands = commands
    }
}

/// CSS pixels from the top left. Text origins specify the baseline.
public enum DrawCommand {
    case fill(CGRect, Color, radius: Double)
    case stroke(CGRect, Color, width: Double, radius: Double)
    case shadow(CGRect, Color, radius: Double, blur: Double, offset: CGSize)
    case text(String, CTFont, Color, origin: CGPoint, spacing: Double)
    case image(CGImage, CGRect)
    case tile(CGImage, CGRect, size: CGSize)
    case gradient(Gradient, CGRect)
    case clip(CGRect, radius: Double)
    case restore
}

/// Gradient coordinates are local to the paint box. Stops carry premultiplied
/// colors so interpolating through transparent black preserves the visible hue.
public struct Gradient {
    public let origin: SIMD2<Double>
    public let direction: SIMD2<Double>?
    public let repeating: Bool
    public let stops: [(offset: Double, color: Color)]

    public init?(origin: SIMD2<Double>, direction: SIMD2<Double>? = nil,
                 repeating: Bool, stops: [(Double, Color)]) {
        guard (2...64).contains(stops.count), origin.x.isFinite, origin.y.isFinite,
              stops.allSatisfy({ $0.0.isFinite }) else { return nil }
        self.origin = origin
        self.direction = direction
        self.repeating = repeating
        self.stops = stops
    }
}
