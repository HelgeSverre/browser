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
    case clip(CGRect, radius: Double)
    case restore
}
