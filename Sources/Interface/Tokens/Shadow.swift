import AppKit

/// A drop shadow with the one-pixel ring the design draws around floating surfaces.
public struct Shadow: Sendable, Hashable {
    public let color: RGBA
    /// Downward offset in points.
    public let offset: CGFloat
    /// Blur as CSS states it. A layer's `shadowRadius` is half of it.
    public let blur: CGFloat
    public let ring: RGBA
}
