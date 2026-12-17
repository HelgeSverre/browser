import AppKit

/// A scheme with its palette and the chosen accent. Every kit style is a pure function of a theme.
public struct Theme: Sendable, Equatable {
    public let scheme: Scheme
    public let palette: Palette
    public let accent: Hue

    public func hue(_ hue: Hue) -> HueColors { hue.colors(in: scheme) }

    /// The theme of a scheme. The accent changes `accent` and `glow` only; blue keeps the design's accent value.
    public static func resolve(scheme: Scheme, accent: Hue) -> Theme {
        let base = Palette.base(scheme)
        guard accent != .blue else { return Theme(scheme: scheme, palette: base, accent: accent) }
        let solid = accent.colors(in: scheme).solid
        return Theme(
            scheme: scheme,
            palette: base.with(accent: solid, glow: solid.withAlpha(base.glow.alpha)),
            accent: accent
        )
    }
}
