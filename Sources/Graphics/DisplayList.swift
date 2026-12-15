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
    case shadow(BoxShadow)
    case text(String, CTFont, Color, origin: CGPoint, spacing: Double)
    case image(CGImage, CGRect)
    case tile(CGImage, CGRect, size: CGSize)
    case gradient(Gradient, CGRect)
    case clip(CGRect, radius: Double)
    case restore
}

/// The border box clips an outer shadow. The padding box clips an inset shadow.
/// Spread and offset only change the silhouette that casts the shadow.
public struct BoxShadow {
    public var box: CGRect
    public let color: Color
    public let radius: Double
    public let blur: Double
    public let offset: CGSize
    public let spread: Double
    public let inset: Bool

    public init(_ box: CGRect, color: Color, radius: Double = 0, blur: Double = 0,
                offset: CGSize = .zero, spread: Double = 0, inset: Bool = false) {
        self.box = box
        self.color = color
        self.radius = max(0, min(radius, box.width / 2, box.height / 2))
        self.blur = max(0, blur)
        self.offset = offset
        self.spread = spread
        self.inset = inset
    }

    public var silhouette: CGRect {
        let amount = inset ? -spread : spread
        return CGRect(x: box.minX - amount + offset.width, y: box.minY - amount + offset.height,
                      width: max(0, box.width + 2 * amount), height: max(0, box.height + 2 * amount))
    }

    public var silhouetteRadius: Double {
        var amount = inset ? -spread : spread
        if amount > radius {
            // CSS Backgrounds 3 §6.1.1 keeps sharp corners sharp during expansion.
            let ratio = radius / amount - 1
            amount *= 1 + ratio * ratio * ratio
        }
        return max(0, min(radius + amount, silhouette.width / 2, silhouette.height / 2))
    }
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
