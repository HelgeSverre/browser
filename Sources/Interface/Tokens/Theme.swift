import AppKit

/// A scheme with its palette and the chosen accent. Every kit style is a pure function of a theme.
public struct Theme: Sendable, Equatable {
    public let scheme: Scheme
    public let palette: Palette
    public let accent: Hue

    public func hue(_ hue: Hue) -> HueColors { hue.colors(in: scheme) }

    /// The theme of a scheme. The accent changes `accent`, `glow` and `accentText` only; blue keeps the
    /// design's values.
    public static func resolve(scheme: Scheme, accent: Hue) -> Theme {
        let base = Palette.base(scheme)
        guard accent != .blue else { return Theme(scheme: scheme, palette: base, accent: accent) }
        let colors = accent.colors(in: scheme)
        return Theme(
            scheme: scheme,
            palette: base.with(
                accent: colors.solid,
                glow: colors.solid.withAlpha(base.glow.alpha),
                accentText: colors.ink
            ),
            accent: accent
        )
    }
}
