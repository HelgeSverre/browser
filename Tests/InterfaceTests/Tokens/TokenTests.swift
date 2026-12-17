import AppKit
import Testing

@testable import Interface

@Suite("Tokens equal the design's values")
struct TokenTests {
    // Transcribed from the design files, independently of the palette in the kit.
    static let dark: [String: RGBA] = [
        "window": RGBA(0x18191C), "page": RGBA(0x111214), "surface": RGBA(0x2B2D33), "raised": RGBA(0x2B2D33),
        "field": RGBA(0x0F1012), "tile": RGBA(0x1C1D21), "card": RGBA(0x1C1D21), "hover": RGBA(0x26282D),
        "border": RGBA(0x34373E), "outline": RGBA(0x3D4048), "text": RGBA(0xECEDEF), "text2": RGBA(0xB1B5BD),
        "text3": RGBA(0x8E939D), "textMenu": RGBA(0xA4A8B1), "accent": RGBA(0x7C9CFF),
        "onAccent": RGBA(0x0E1220),
        "glow": RGBA(0x7C9CFF, alpha: 0.3), "danger": RGBA(0xFF8A80), "onDanger": RGBA(0x2A0B09),
        "track": RGBA(0x4A4E57), "disabled": RGBA(0x5C606A),
        "error": RGBA(0xFF8A80), "errorRow": RGBA(0xFF6B6B, alpha: Double(0x14) / 255),
        "warning": RGBA(0xF2C46D), "warningRow": RGBA(0xF2C46D, alpha: Double(0x12) / 255),
        "string": RGBA(0x7DD3A0), "number": RGBA(0xB79CFF), "keyword": RGBA(0x8AB4FF), "rule": RGBA(0x202226),
    ]
    static let light: [String: RGBA] = [
        "window": RGBA(0xE8E9EC), "page": RGBA(0xFFFFFF), "surface": RGBA(0xFFFFFF), "raised": RGBA(0xFFFFFF),
        "field": RGBA(0xFBFBFC), "tile": RGBA(0xF3F4F6), "card": RGBA(0xFFFFFF), "hover": RGBA(0xDCDEE3),
        "border": RGBA(0xCFD2D8), "outline": RGBA(0xCFD2D8), "text": RGBA(0x1B1C1F), "text2": RGBA(0x4E5259),
        "text3": RGBA(0x5F636B), "textMenu": RGBA(0x5F636B), "accent": RGBA(0x3457D5),
        "onAccent": RGBA(0xFFFFFF),
        "glow": RGBA(0x3457D5, alpha: 0.25), "danger": RGBA(0xB3261E), "onDanger": RGBA(0xFFFFFF),
        "track": RGBA(0xB4B8C1), "disabled": RGBA(0x9A9EA7),
        "error": RGBA(0xB3261E), "errorRow": RGBA(0xB3261E, alpha: Double(0x0F) / 255),
        "warning": RGBA(0x8A5A00), "warningRow": RGBA(0x8A5A00, alpha: Double(0x12) / 255),
        "string": RGBA(0x1F7A46), "number": RGBA(0x7445C7), "keyword": RGBA(0x2F5FD0), "rule": RGBA(0xECEDF0),
    ]
    static let solids: [Scheme: [Hue: UInt32]] = [
        .dark: [
            .blue: 0x8AB4FF, .orange: 0xF2A65A, .green: 0x7DD3A0, .purple: 0xB79CFF, .pink: 0xF28DB8,
            .teal: 0x6FD0DA,
        ],
        .light: [
            .blue: 0x2F5FD0, .orange: 0xB4530A, .green: 0x1F7A46, .purple: 0x7445C7, .pink: 0xB93A7A,
            .teal: 0x0F7480,
        ],
    ]
    static let definedInks: [Scheme: [Hue: UInt32]] = [
        .dark: [.blue: 0xA9C8FF, .orange: 0xF5BB80, .green: 0x9BE0B8],
        .light: [.blue: 0x1B3A85, .orange: 0x6E3104, .green: 0x0F4A29],
    ]

    @Test(arguments: Scheme.allCases)
    func paletteMatchesTheDesign(scheme: Scheme) {
        let expected = scheme == .dark ? Self.dark : Self.light
        let named = Theme.resolve(scheme: scheme, accent: .blue).palette.named
        #expect(named.count == 29)
        #expect(Set(named.map(\.name)) == Set(expected.keys))
        for token in named {
            #expect(token.color == expected[token.name], "\(scheme) \(token.name)")
        }
    }

    @Test(arguments: Scheme.allCases, Hue.allCases)
    func huesMatchTheDesign(scheme: Scheme, hue: Hue) throws {
        let colors = Theme.resolve(scheme: scheme, accent: .blue).hue(hue)
        let solid = RGBA(try #require(Self.solids[scheme]?[hue]))
        #expect(colors.solid == solid)
        #expect(colors.tint == RGBA(solid.hex, alpha: Double(0x2E) / 255))
        #expect(colors.line == RGBA(solid.hex, alpha: Double(0x8C) / 255))
        if let ink = Self.definedInks[scheme]?[hue] {
            #expect(colors.ink == RGBA(ink))
        } else {
            // The inks the design leaves out follow the shift of the three it defines.
            let derived =
                scheme == .dark
                ? solid.mixed(with: .white, amount: 0.25) : solid.mixed(with: .black, amount: 0.4)
            #expect(colors.ink == derived)
        }
    }

    @Test(arguments: Scheme.allCases, Hue.allCases)
    func accentChangesOnlyAccentAndGlow(scheme: Scheme, accent: Hue) {
        let base = Theme.resolve(scheme: scheme, accent: .blue)
        let theme = Theme.resolve(scheme: scheme, accent: accent)
        #expect(theme.accent == accent)
        for (token, original) in zip(theme.palette.named, base.palette.named)
        where token.name != "accent" && token.name != "glow" {
            #expect(token.color == original.color, "\(token.name)")
        }
        let expected = accent == .blue ? base.palette.accent : base.hue(accent).solid
        #expect(theme.palette.accent == expected)
        #expect(theme.palette.glow == expected.withAlpha(scheme == .dark ? 0.3 : 0.25))
        // Group hues never follow the accent.
        for hue in Hue.allCases { #expect(theme.hue(hue) == base.hue(hue)) }
    }

    @Test func scalesHoldTheDesignValues() {
        #expect(
            [Radius.dot, Radius.glyph, Radius.mini, Radius.item, Radius.tab, Radius.control, Radius.field]
                == [3, 4, 5, 6, 7, 8, 9]
        )
        #expect([Radius.menu, Radius.track, Radius.card] == [10, 11, 12])
        #expect(
            [Height.mini, Height.chip, Height.barItem, Height.segment, Height.row] == [18, 22, 24, 26, 28]
        )
        #expect([Height.toolButton, Height.control, Height.suggestion, Height.band] == [30, 32, 38, 44])
        #expect([Height.groupCard, Height.tile] == [56, 84])
        #expect(
            [
                Space.x2, Space.x4, Space.x6, Space.x8, Space.x10, Space.x12, Space.x14, Space.x16, Space.x20,
                Space.x24,
            ]
                == [2, 4, 6, 8, 10, 12, 14, 16, 20, 24]
        )
    }

    @Test(arguments: [
        (TextStyle.title, CGFloat(28), NSFont.Weight.semibold), (.heading, 15, .semibold),
        (.large, 14, .regular),
        (.body, 13, .regular), (.bodyStrong, 13, .medium), (.compact, 12.5, .regular),
        (.compactStrong, 12.5, .medium), (.label, 12, .regular), (.labelStrong, 12, .semibold),
        (.caption, 11.5, .regular), (.captionStrong, 11.5, .semibold),
    ])
    func textStylesHoldTheDesignValues(style: TextStyle, size: CGFloat, weight: NSFont.Weight) {
        #expect(style.size == size)
        #expect(style.weight == weight)
        #expect(style.lineHeight == size * 1.3)
        #expect(style.font.pointSize == size)
        #expect(style.tracking == (style == .title ? -0.28 : 0))
    }

    @Test func elevationsMatchTheDesign() {
        let dark = Theme.resolve(scheme: .dark, accent: .blue)
        let light = Theme.resolve(scheme: .light, accent: .blue)
        #expect(
            Elevation.popover(dark)
                == Shadow(color: RGBA(0x000000, alpha: 0.45), offset: 12, blur: 32, ring: RGBA(0x3D4048))
        )
        #expect(
            Elevation.popover(light)
                == Shadow(color: RGBA(0x14161C, alpha: 0.16), offset: 12, blur: 32, ring: RGBA(0xCFD2D8))
        )
        #expect(
            Elevation.tooltip(dark)
                == Shadow(color: RGBA(0x000000, alpha: 0.4), offset: 6, blur: 16, ring: RGBA(0x3D4048))
        )
        #expect(
            Elevation.tooltip(light)
                == Shadow(color: RGBA(0x14161C, alpha: 0.14), offset: 6, blur: 16, ring: RGBA(0xCFD2D8))
        )
    }

    @Test func colourArithmetic() {
        #expect(RGBA(0x102030).red8 == 0x10)
        #expect(RGBA(0x102030).green8 == 0x20)
        #expect(RGBA(0x102030).blue8 == 0x30)
        #expect(RGBA.black.mixed(with: .white, amount: 0.5) == RGBA(0x808080))
        #expect(RGBA(0xFFFFFF, alpha: 0.5).composited(over: .black) == RGBA(0x808080))
        #expect(RGBA(0x336699, alpha: 0).composited(over: RGBA(0x18191C)) == RGBA(0x18191C))
        #expect(abs(RGBA.white.contrast(against: .black) - 21) < 0.001)
        #expect(RGBA(0x777777).contrast(against: RGBA(0x777777)) == 1)
        #expect(RGBA(0x0F1012).description == "#0F1012")
        #expect(RGBA(0x8AB4FF, alpha: Double(0x2E) / 255).description == "#8AB4FF2E")
        #expect(RGBA(0x7C9CFF).cgColor.components == [CGFloat(124) / 255, CGFloat(156) / 255, 1, 1])
    }

    @Test func schemeFollowsTheAppearance() {
        #expect(Scheme(NSAppearance(named: .darkAqua)!) == .dark)
        #expect(Scheme(NSAppearance(named: .aqua)!) == .light)
        #expect(Scheme(NSAppearance(named: .vibrantDark)!) == .dark)
        #expect(Scheme(Scheme.dark.appearance) == .dark)
        #expect(Scheme(Scheme.light.appearance) == .light)
    }
}

@Suite("Icons are drawn inside their box")
struct IconTests {
    @Test(arguments: Icon.allCases)
    func outlineStaysInsideTheBox(icon: Icon) {
        let bounds = icon.path.boundingBoxOfPath
        #expect(!icon.path.isEmpty)
        #expect(bounds.minX >= 0 && bounds.minY >= 0 && bounds.maxX <= Icon.box && bounds.maxY <= Icon.box)
        #expect(bounds.width > 6 || bounds.height > 6)
        // A stroke of the icon's width still fits.
        #expect(bounds.insetBy(dx: -icon.lineWidth / 2, dy: -icon.lineWidth / 2).minX >= 0)
    }

    @Test func pathDataFollowsTheSVGRules() {
        func bounds(_ data: String) -> CGRect { PathData.path(data).boundingBoxOfPath }
        func close(_ rect: CGRect, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Bool {
            abs(rect.minX - x) < 0.01 && abs(rect.minY - y) < 0.01 && abs(rect.width - width) < 0.01
                && abs(rect.height - height) < 0.01
        }
        // Relative lines, with a sign or a second decimal point starting the next number.
        #expect(close(bounds("M2 3l4-1 .5.5"), 2, 2, 4.5, 1))
        // Horizontal and vertical runs in both cases, and a closed shape.
        #expect(close(bounds("M4 5h16v14H4z"), 4, 5, 16, 14))
        // Two half arcs make a whole circle around (11, 11).
        #expect(close(bounds("M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14z"), 4, 4, 14, 14))
        // A sweep of one bulges to the right of a downward chord, and flags may touch.
        let bulge = bounds("M16 9a4 4 0 010 6")
        #expect(bulge.minX >= 16 - 0.01 && bulge.maxX > 17 && bulge.maxX < 18)
        // A cubic curve ends where it says.
        #expect(PathData.path("M0 0c0 4 4 8 8 8").currentPoint == CGPoint(x: 8, y: 8))
    }

    @Test func scaledPathFlipsForALayer() {
        let bounds = Icon.back.path(side: 12).boundingBoxOfPath
        // "M15 5l-7 7 7 7" spans x 8 to 15 and y 5 to 19 of 24.
        #expect(bounds == CGRect(x: 4, y: 2.5, width: 3.5, height: 7))
    }
}
