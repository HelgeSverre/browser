import AppKit

/// One hue in one scheme: the solid colour, the text colour on a tint, the tint and the line.
public struct HueColors: Sendable, Hashable {
    public let solid, ink, tint, line: RGBA

    /// Alpha of the tint behind a label, `2E` of 255.
    public static let tintAlpha = Double(0x2E) / 255
    /// Alpha of the line under a group, `8C` of 255.
    public static let lineAlpha = Double(0x8C) / 255

    public init(solid: RGBA, ink: RGBA) {
        self.solid = solid
        self.ink = ink
        tint = solid.withAlpha(Self.tintAlpha)
        line = solid.withAlpha(Self.lineAlpha)
    }
}
