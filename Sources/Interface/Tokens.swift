import AppKit

/// A colour in sRGB: a 24-bit value and an alpha. Kit colours are stored exactly as the design states them.
public struct RGBA: Hashable, Sendable, CustomStringConvertible {
    /// The colour as `0xRRGGBB`.
    public let hex: UInt32
    public let alpha: Double

    public init(_ hex: UInt32, alpha: Double = 1) {
        self.hex = hex & 0xFFFFFF
        self.alpha = alpha
    }

    public static let clear = RGBA(0x000000, alpha: 0)
    public static let white = RGBA(0xFFFFFF)
    public static let black = RGBA(0x000000)

    /// The channels as integers from 0 to 255.
    public var red8: Int { Int((hex >> 16) & 0xFF) }
    public var green8: Int { Int((hex >> 8) & 0xFF) }
    public var blue8: Int { Int(hex & 0xFF) }

    public init(red: Int, green: Int, blue: Int, alpha: Double = 1) {
        func clamp(_ value: Int) -> UInt32 { UInt32(min(max(value, 0), 255)) }
        self.init(clamp(red) << 16 | clamp(green) << 8 | clamp(blue), alpha: alpha)
    }

    public func withAlpha(_ alpha: Double) -> RGBA { RGBA(hex, alpha: alpha) }

    /// Moves each channel `amount` (0 to 1) of the way to `other`. Alpha is kept.
    public func mixed(with other: RGBA, amount: Double) -> RGBA {
        func mix(_ from: Int, _ to: Int) -> Int {
            Int((Double(from) + (Double(to) - Double(from)) * amount).rounded())
        }
        return RGBA(
            red: mix(red8, other.red8),
            green: mix(green8, other.green8),
            blue: mix(blue8, other.blue8),
            alpha: alpha
        )
    }

    /// The opaque colour seen when this colour is drawn over an opaque backdrop.
    public func composited(over backdrop: RGBA) -> RGBA {
        backdrop.withAlpha(1).mixed(with: withAlpha(1), amount: alpha)
    }

    /// Relative luminance as WCAG 2 defines it. Alpha is ignored.
    public var relativeLuminance: Double {
        func linear(_ channel: Int) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red8) + 0.7152 * linear(green8) + 0.0722 * linear(blue8)
    }

    /// The WCAG 2 contrast ratio between two opaque colours, from 1 to 21.
    public func contrast(against other: RGBA) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    public var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat(red8) / 255,
            green: CGFloat(green8) / 255,
            blue: CGFloat(blue8) / 255,
            alpha: CGFloat(alpha)
        )
    }

    public var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red8) / 255,
            green: CGFloat(green8) / 255,
            blue: CGFloat(blue8) / 255,
            alpha: CGFloat(alpha)
        )
    }

    /// The colour as `#RRGGBB`, with a two-digit alpha suffix when it is not opaque.
    public var description: String {
        let base = "#" + String(format: "%06X", hex)
        return alpha >= 1 ? base : base + String(format: "%02X", Int((alpha * 255).rounded()))
    }
}

public enum Scheme: Sendable, CaseIterable {
    case dark, light

    /// The scheme an AppKit appearance stands for.
    public init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    /// The AppKit appearance that selects this scheme for a view or window.
    public var appearance: NSAppearance {
        NSAppearance(named: self == .dark ? .darkAqua : .aqua)!
    }
}

/// The six hues used for accents, grouping lines and letter tiles.
public enum Hue: CaseIterable, Sendable {
    case blue, orange, green, purple, pink, teal

    /// The hue's colours in a scheme. They never change with the accent.
    public func colors(in scheme: Scheme) -> HueColors {
        let solid: UInt32
        let ink: UInt32
        switch (scheme, self) {
        case (.dark, .blue): (solid, ink) = (0x8AB4FF, 0xA9C8FF)
        case (.dark, .orange): (solid, ink) = (0xF2A65A, 0xF5BB80)
        case (.dark, .green): (solid, ink) = (0x7DD3A0, 0x9BE0B8)
        // The design defines three inks. The other three use the same shift: a quarter of the way to white
        // in the dark scheme, and channels scaled to 0.6 in the light scheme.
        case (.dark, .purple): (solid, ink) = (0xB79CFF, 0xC9B5FF)
        case (.dark, .pink): (solid, ink) = (0xF28DB8, 0xF5AACA)
        case (.dark, .teal): (solid, ink) = (0x6FD0DA, 0x93DCE3)
        case (.light, .blue): (solid, ink) = (0x2F5FD0, 0x1B3A85)
        case (.light, .orange): (solid, ink) = (0xB4530A, 0x6E3104)
        case (.light, .green): (solid, ink) = (0x1F7A46, 0x0F4A29)
        case (.light, .purple): (solid, ink) = (0x7445C7, 0x462977)
        case (.light, .pink): (solid, ink) = (0xB93A7A, 0x6F2349)
        case (.light, .teal): (solid, ink) = (0x0F7480, 0x09464D)
        }
        return HueColors(solid: RGBA(solid), ink: RGBA(ink))
    }
}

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

/// The neutral and semantic colours of one scheme.
public struct Palette: Sendable, Equatable {
    public let window, page, surface, raised, field, tile, card, hover, border, outline: RGBA
    public let text, text2, text3, textMenu, accent, onAccent, glow, danger, onDanger, track, disabled: RGBA
    /// The colours of a message log: the text and the tint of a whole row for an error and for a
    /// warning, the colours of a string, a number and a keyword in code, and the rule between rows.
    public let error, errorRow, warning, warningRow, string, number, keyword, rule: RGBA

    /// Every token with its name, in declaration order.
    public var named: [(name: String, color: RGBA)] {
        [
            ("window", window), ("page", page), ("surface", surface), ("raised", raised), ("field", field),
            ("tile", tile), ("card", card), ("hover", hover), ("border", border), ("outline", outline),
            ("text", text), ("text2", text2), ("text3", text3), ("textMenu", textMenu), ("accent", accent),
            ("onAccent", onAccent), ("glow", glow), ("danger", danger), ("onDanger", onDanger),
            ("track", track), ("disabled", disabled),
            ("error", error), ("errorRow", errorRow), ("warning", warning), ("warningRow", warningRow),
            ("string", string), ("number", number), ("keyword", keyword), ("rule", rule),
        ]
    }

    static func base(_ scheme: Scheme) -> Palette {
        switch scheme {
        case .dark:
            Palette(
                window: RGBA(0x18191C),
                page: RGBA(0x111214),
                surface: RGBA(0x2B2D33),
                raised: RGBA(0x2B2D33),
                field: RGBA(0x0F1012),
                tile: RGBA(0x1C1D21),
                card: RGBA(0x1C1D21),
                hover: RGBA(0x26282D),
                border: RGBA(0x34373E),
                outline: RGBA(0x3D4048),
                text: RGBA(0xECEDEF),
                text2: RGBA(0xB1B5BD),
                text3: RGBA(0x8E939D),
                textMenu: RGBA(0xA4A8B1),
                accent: RGBA(0x7C9CFF),
                onAccent: RGBA(0x0E1220),
                glow: RGBA(0x7C9CFF, alpha: 0.3),
                danger: RGBA(0xFF8A80),
                onDanger: RGBA(0x2A0B09),
                track: RGBA(0x4A4E57),
                disabled: RGBA(0x5C606A),
                error: RGBA(0xFF8A80),
                errorRow: RGBA(0xFF6B6B, alpha: Double(0x14) / 255),
                warning: RGBA(0xF2C46D),
                warningRow: RGBA(0xF2C46D, alpha: Double(0x12) / 255),
                string: RGBA(0x7DD3A0),
                number: RGBA(0xB79CFF),
                keyword: RGBA(0x8AB4FF),
                rule: RGBA(0x202226)
            )
        case .light:
            Palette(
                window: RGBA(0xE8E9EC),
                page: RGBA(0xFFFFFF),
                surface: RGBA(0xFFFFFF),
                raised: RGBA(0xFFFFFF),
                field: RGBA(0xFBFBFC),
                tile: RGBA(0xF3F4F6),
                card: RGBA(0xFFFFFF),
                hover: RGBA(0xDCDEE3),
                border: RGBA(0xCFD2D8),
                outline: RGBA(0xCFD2D8),
                text: RGBA(0x1B1C1F),
                text2: RGBA(0x4E5259),
                text3: RGBA(0x5F636B),
                textMenu: RGBA(0x5F636B),
                accent: RGBA(0x3457D5),
                onAccent: RGBA(0xFFFFFF),
                glow: RGBA(0x3457D5, alpha: 0.25),
                danger: RGBA(0xB3261E),
                onDanger: RGBA(0xFFFFFF),
                track: RGBA(0xB4B8C1),
                disabled: RGBA(0x9A9EA7),
                error: RGBA(0xB3261E),
                errorRow: RGBA(0xB3261E, alpha: Double(0x0F) / 255),
                warning: RGBA(0x8A5A00),
                warningRow: RGBA(0x8A5A00, alpha: Double(0x12) / 255),
                string: RGBA(0x1F7A46),
                number: RGBA(0x7445C7),
                keyword: RGBA(0x2F5FD0),
                rule: RGBA(0xECEDF0)
            )
        }
    }

    func with(accent: RGBA, glow: RGBA) -> Palette {
        Palette(
            window: window,
            page: page,
            surface: surface,
            raised: raised,
            field: field,
            tile: tile,
            card: card,
            hover: hover,
            border: border,
            outline: outline,
            text: text,
            text2: text2,
            text3: text3,
            textMenu: textMenu,
            accent: accent,
            onAccent: onAccent,
            glow: glow,
            danger: danger,
            onDanger: onDanger,
            track: track,
            disabled: disabled,
            error: error,
            errorRow: errorRow,
            warning: warning,
            warningRow: warningRow,
            string: string,
            number: number,
            keyword: keyword,
            rule: rule
        )
    }
}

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

/// Corner radii.
public enum Radius {
    public static let dot: CGFloat = 3
    public static let glyph: CGFloat = 4
    public static let mini: CGFloat = 5
    public static let item: CGFloat = 6
    public static let tab: CGFloat = 7
    public static let control: CGFloat = 8
    public static let field: CGFloat = 9
    public static let menu: CGFloat = 10
    public static let track: CGFloat = 11
    public static let card: CGFloat = 12
}

/// Heights of controls and rows.
public enum Height {
    public static let mini: CGFloat = 18
    public static let chip: CGFloat = 22
    public static let barItem: CGFloat = 24
    public static let segment: CGFloat = 26
    public static let row: CGFloat = 28
    public static let toolButton: CGFloat = 30
    public static let control: CGFloat = 32
    public static let suggestion: CGFloat = 38
    public static let band: CGFloat = 44
    public static let groupCard: CGFloat = 56
    public static let tile: CGFloat = 84
}

/// Spacing steps.
public enum Space {
    public static let x2: CGFloat = 2
    public static let x4: CGFloat = 4
    public static let x6: CGFloat = 6
    public static let x8: CGFloat = 8
    public static let x10: CGFloat = 10
    public static let x12: CGFloat = 12
    public static let x14: CGFloat = 14
    public static let x16: CGFloat = 16
    public static let x20: CGFloat = 20
    public static let x24: CGFloat = 24
}

/// Text sizes and weights in the system font. Line height is 1.3 everywhere.
public enum TextStyle: Sendable, CaseIterable {
    case title, heading, body, bodyStrong, label, labelStrong, caption, captionStrong, compact, compactStrong,
        large

    public var size: CGFloat {
        switch self {
        case .title: 28
        case .heading: 15
        case .large: 14
        case .body, .bodyStrong: 13
        case .compact, .compactStrong: 12.5
        case .label, .labelStrong: 12
        case .caption, .captionStrong: 11.5
        }
    }

    public var weight: NSFont.Weight {
        switch self {
        case .title, .heading, .labelStrong, .captionStrong: .semibold
        case .bodyStrong, .compactStrong: .medium
        case .body, .label, .caption, .compact, .large: .regular
        }
    }

    /// Extra space between letters, in points.
    public var tracking: CGFloat { self == .title ? -0.01 * size : 0 }

    public var lineHeight: CGFloat { size * 1.3 }

    public var font: NSFont { .systemFont(ofSize: size, weight: weight) }
}

/// Code and the text of a message log: the system's monospaced face at 12 points on an 18 point line.
public enum CodeText {
    public static let size: CGFloat = 12
    public static let lineHeight: CGFloat = 18
    public static var font: NSFont { NSFont.monospacedSystemFont(ofSize: size, weight: .regular) }

    /// How far a line's text is raised so that it sits in the middle of the line.
    public static var baselineOffset: CGFloat { baselineOffset(of: font) }

    static func baselineOffset(of font: NSFont) -> CGFloat {
        let natural = font.ascender - font.descender + font.leading
        return ((lineHeight - natural) / 2).rounded(.down)
    }

    /// The attributes of code in a colour, wrapped at words and inside a word too long for a line.
    /// Another face of the same line height can replace the code face, as for a value in a list.
    public static func attributes(ink: RGBA, font: NSFont = CodeText.font) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        return [
            .font: font,
            .foregroundColor: ink.nsColor,
            .paragraphStyle: paragraph,
            .baselineOffset: baselineOffset(of: font),
        ]
    }
}

/// A drop shadow with the one-pixel ring the design draws around floating surfaces.
public struct Shadow: Sendable, Hashable {
    public let color: RGBA
    /// Downward offset in points.
    public let offset: CGFloat
    /// Blur as CSS states it. A layer's `shadowRadius` is half of it.
    public let blur: CGFloat
    public let ring: RGBA
}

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
