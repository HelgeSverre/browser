import AppKit

/// The neutral and semantic colours of one scheme.
public struct Palette: Sendable, Equatable {
    public let window, page, surface, raised, field, tile, card, hover, border, outline: RGBA
    public let text, text2, text3, textMenu, accent, onAccent, glow, danger, onDanger, track, disabled: RGBA
    /// Text and icons on a tint of the accent and of the danger colour, and the fill of a secondary
    /// button on a raised surface.
    public let accentText, dangerText, button: RGBA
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
            ("accentText", accentText), ("dangerText", dangerText), ("button", button),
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
                accentText: RGBA(0xB4C6FF),
                dangerText: RGBA(0xFFB4AD),
                button: RGBA(0x383B43),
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
                accentText: RGBA(0x1B3A85),
                dangerText: RGBA(0x8C1D18),
                button: RGBA(0xF3F4F6),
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

    func with(accent: RGBA, glow: RGBA, accentText: RGBA) -> Palette {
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
            accentText: accentText,
            dangerText: dangerText,
            button: button,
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
