import AppKit
import Testing

@testable import Interface

@MainActor
@Suite("Status pill")
struct StatusPillTests {
    /// The look the design draws for each scheme, transcribed from its values: the fill, the inks of
    /// the prefix, the primary text and the tail, and the ring and shadow.
    @Test(arguments: Scheme.allCases, Hue.allCases)
    func looksAsDesignedInEachSchemeWhateverTheAccent(scheme: Scheme, accent: Hue) {
        let expected =
            switch scheme {
            case .dark:
                StatusPillAppearance(
                    fill: RGBA(0x2B2D33),
                    prefix: RGBA(0x8E939D),
                    primary: RGBA(0xECEDEF),
                    tail: RGBA(0xB1B5BD),
                    shadow: Shadow(
                        color: RGBA(0x000000, alpha: 0.35),
                        offset: 4,
                        blur: 12,
                        ring: RGBA(0x3D4048)
                    )
                )
            case .light:
                StatusPillAppearance(
                    fill: RGBA(0xFFFFFF),
                    prefix: RGBA(0x5F636B),
                    primary: RGBA(0x1B1C1F),
                    tail: RGBA(0x4E5259),
                    shadow: Shadow(
                        color: RGBA(0x14161C, alpha: 0.12),
                        offset: 4,
                        blur: 12,
                        ring: RGBA(0xCFD2D8)
                    )
                )
            }
        let look = StatusPillStyle.resolve(Theme.resolve(scheme: scheme, accent: accent))
        #expect(look == expected)
        // The primary text and the tail are readable on the fill. The prefix, which only repeats the
        // kind of thing named, is the design's quietest ink: 4.46 to 1 on the dark fill, just under 4.5.
        #expect(look.primary.contrast(against: look.fill) >= 4.5)
        #expect(look.tail.contrast(against: look.fill) >= 4.5)
        #expect(look.prefix.contrast(against: look.fill) >= 4.4)
    }

    @Test func appliesItsLookToTheLayerAndTheRuns() throws {
        let pill = StatusPill(prefix: "https://", primary: "example.org", tail: "/guides")
        pill.frame = NSRect(origin: .zero, size: pill.fittingSize)
        let look = StatusPillStyle.resolve(Theme.resolve(scheme: .light, accent: .blue))
        pill.apply(look)
        let layer = try #require(pill.layer)
        #expect(layer.backgroundColor == look.fill.cgColor)
        #expect(layer.borderWidth == 1)
        #expect(layer.borderColor == look.shadow.ring.cgColor)
        #expect(layer.cornerRadius == StatusPillStyle.radius)
        #expect(layer.shadowRadius == 6)
        #expect(layer.shadowOffset == CGSize(width: 0, height: -4))
        #expect(abs(layer.shadowOpacity - 0.12) < 0.0001)
        #expect(pill.runs.map(\.ink) == [look.prefix, look.primary, look.tail])
    }

    /// The width each run is given, for runs wanting 50, 80 and 100 points within a pill whose padding
    /// is 10 on each side.
    @Test(
        arguments: [
            (260, [50, 80, 100]),
            // The tail is cut first.
            (200, [50, 80, 50]),
            (150, [50, 80, 0]),
            // The primary text is cut only when it does not fit even without the tail.
            (120, [50, 50, 0]),
            (60, [40, 0, 0]),
            (10, [0, 0, 0]),
        ] as [(CGFloat, [CGFloat])]
    )
    func cutsTheTailBeforeThePrimaryText(width: CGFloat, expected: [CGFloat]) {
        #expect(StatusPillStyle.runWidths([50, 80, 100], within: width) == expected)
    }

    @Test func anEmptyRunTakesNoRoom() {
        #expect(StatusPillStyle.runWidths([0, 80, 0], within: 100) == [0, 80, 0])
    }

    /// Where a pill that would be 200 wide sits over an area, with and without the pointer in its way.
    @Test(
        arguments: [
            // At the bottom leading corner, six in.
            (NSRect(x: 0, y: 0, width: 800, height: 500), nil, NSRect(x: 6, y: 6, width: 200, height: 24)),
            (
                NSRect(x: 0, y: 0, width: 800, height: 500), NSPoint(x: 400, y: 300),
                NSRect(x: 6, y: 6, width: 200, height: 24)
            ),
            (
                NSRect(x: 0, y: 0, width: 800, height: 500), NSPoint(x: 206, y: 10),
                NSRect(x: 6, y: 6, width: 200, height: 24)
            ),
            // The pointer where the pill would be sends it to the trailing corner.
            (
                NSRect(x: 0, y: 0, width: 800, height: 500), NSPoint(x: 10, y: 10),
                NSRect(x: 594, y: 6, width: 200, height: 24)
            ),
            (
                NSRect(x: 0, y: 0, width: 800, height: 500), NSPoint(x: 205, y: 29),
                NSRect(x: 594, y: 6, width: 200, height: 24)
            ),
            // At most half the area wide, and placed in the area's own coordinates.
            (NSRect(x: 0, y: 0, width: 301, height: 200), nil, NSRect(x: 6, y: 6, width: 144, height: 24)),
            (
                NSRect(x: 100, y: 50, width: 300, height: 200), NSPoint(x: 110, y: 60),
                NSRect(x: 250, y: 56, width: 144, height: 24)
            ),
        ] as [(NSRect, NSPoint?, NSRect)]
    )
    func sitsAtTheBottomLeadingCornerUnlessThePointerIsThere(
        area: NSRect,
        pointer: NSPoint?,
        expected: NSRect
    ) {
        #expect(StatusPillPlacement.frame(width: 200, in: area, avoiding: pointer) == expected)
    }

    @Test func aNarrowPillCutsItsTailAndKeepsItsPrefixAndPrimaryTextWhole() {
        let pill = StatusPill(
            prefix: "https://",
            primary: "standards.example.org",
            tail: "/drafts/css/grid-layout/level-2/sections/track-sizing-and-placement"
        )
        let natural = pill.runs.map(\.textWidth)
        #expect(pill.fittingSize == NSSize(width: natural.reduce(20, +), height: 24))

        let width = (20 + natural[0] + natural[1] + natural[2] / 3).rounded()
        pill.frame = NSRect(x: 0, y: 0, width: width, height: 24)
        pill.layoutSubtreeIfNeeded()
        let frames = pill.runs.map(\.frame)
        // A label's frame is its text with the cell's inset on each side.
        #expect(frames[0].width == natural[0] + 2 * Label.inset)
        #expect(frames[1].width == natural[1] + 2 * Label.inset)
        #expect(frames[2].width < natural[2] / 2)
        #expect(frames[0].minX + Label.inset == StatusPillStyle.padding)
        #expect(frames[1].minX == frames[0].maxX - 2 * Label.inset)
        #expect(frames[2].minX == frames[1].maxX - 2 * Label.inset)
        #expect(frames[2].maxX - Label.inset <= width - StatusPillStyle.padding)
        #expect(pill.runs.allSatisfy { !$0.isHidden })

        // With no room left for it, the tail is not drawn at all.
        pill.frame.size.width = (20 + natural[0] + natural[1]).rounded(.up)
        pill.layoutSubtreeIfNeeded()
        #expect(pill.runs.map(\.isHidden) == [false, false, true])
        pill.tail = ""
        pill.frame.size.width = pill.fittingSize.width
        pill.layoutSubtreeIfNeeded()
        #expect(pill.runs.map(\.isHidden) == [false, false, true])
        #expect(pill.text == "https://standards.example.org")
    }
}
