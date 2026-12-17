import AppKit

public enum Elevation {
    public static func popover(_ theme: Theme) -> Shadow {
        Shadow(
            color: theme.scheme == .dark ? RGBA(0x000000, alpha: 0.45) : RGBA(0x14161C, alpha: 0.16),
            offset: 12,
            blur: 32,
            ring: theme.palette.outline
        )
    }

    public static func tooltip(_ theme: Theme) -> Shadow {
        Shadow(
            color: theme.scheme == .dark ? RGBA(0x000000, alpha: 0.4) : RGBA(0x14161C, alpha: 0.14),
            offset: 6,
            blur: 16,
            ring: theme.palette.outline
        )
    }
}
