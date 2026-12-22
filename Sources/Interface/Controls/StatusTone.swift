import AppKit

/// What a permission surface tells the user: a site asks for something, a device is in use, or
/// nothing needs attention.
public enum StatusTone: Sendable, Hashable, CaseIterable {
    /// A request that waits for an answer, in the accent.
    case ask
    /// A camera, microphone or screen in use, in the danger colour.
    case live
    /// A fact with no urgency, such as a blocked device.
    case quiet
}

public struct StatusToneAppearance: Hashable, Sendable {
    /// The tint behind the text or icon.
    public let fill: RGBA
    public let ink: RGBA
}

public enum StatusToneStyle {
    public static func resolve(_ tone: StatusTone, _ theme: Theme) -> StatusToneAppearance {
        let palette = theme.palette
        return switch tone {
        case .ask:
            StatusToneAppearance(fill: palette.accent.withAlpha(HueColors.tintAlpha), ink: palette.accentText)
        case .live:
            StatusToneAppearance(fill: palette.danger.withAlpha(HueColors.tintAlpha), ink: palette.dangerText)
        case .quiet: StatusToneAppearance(fill: palette.hover, ink: palette.text2)
        }
    }
}
