import CoreGraphics
import CoreText

/// Snap pixel edges and baselines in backing coordinates. Half-pixel ties
/// resolve toward increasing coordinates on both sides of the origin.
package extension CGFloat {
    func snapped(to scale: Double) -> CGFloat { floor(self * scale + 0.5) / scale }
}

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
    case text(String, CTFont, Color, origin: CGPoint, spacing: TextSpacing)
    case image(CGImage, CGRect)
    case tile(CGImage, CGRect, pattern: TilePattern)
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

/// The painted size of one tile and the distance to the next tile on each axis.
public struct TilePattern: Sendable {
    public let size: CGSize
    public let step: CGSize

    public var isValid: Bool {
        size.width > 0 && size.height > 0 && step.width >= size.width && step.height >= size.height
            && step.width.isFinite && step.height.isFinite
    }

    public init(size: CGSize, spacing: CGSize = .zero) {
        self.size = size
        step = CGSize(width: size.width + spacing.width, height: size.height + spacing.height)
    }
}

/// Gradient coordinates are local to the paint box. Stops carry premultiplied
/// colors so interpolating through transparent black preserves the visible hue.
public struct Gradient {
    public let origin: SIMD2<Double>
    public let direction: SIMD2<Double>?
    public let repeating: Bool
    /// Ratio of horizontal to vertical radius for elliptical gradients.
    public let aspectRatio: Double
    /// Background tiling is independent of repetition within a gradient.
    public let pattern: TilePattern?
    public let stops: [(offset: Double, color: Color)]

    public init?(origin: SIMD2<Double>, direction: SIMD2<Double>? = nil,
                 repeating: Bool, stops: [(Double, Color)], aspectRatio: Double = 1,
                 pattern: TilePattern? = nil) {
        guard pattern?.isValid != false, aspectRatio.isFinite && aspectRatio > 0,
              (2...64).contains(stops.count), origin.x.isFinite, origin.y.isFinite,
              stops.allSatisfy({ $0.0.isFinite }) else { return nil }
        self.origin = origin
        self.direction = direction
        self.repeating = repeating
        self.aspectRatio = aspectRatio
        self.pattern = pattern
        self.stops = stops
    }
}
