import AppKit
import Testing

@testable import Interface

/// Renders components in a window that is never shown and samples flat fills, each at least three
/// points from any edge, corner or text.
@MainActor
@Suite("Rendered probes", .serialized)
struct ProbeTests {
    /// Hosts views on the window colour of a scheme and returns the picture with the theme used.
    private func render(
        _ scheme: Scheme,
        accent: Hue = .blue,
        size: NSSize = NSSize(width: 240, height: 60),
        _ views: [NSView]
    ) throws -> (NSBitmapImageRep, Theme) {
        let root = ThemeRoot(accent: accent, frame: NSRect(origin: .zero, size: size))
        root.appearance = scheme.appearance
        let backdrop = Backdrop(frame: root.bounds)
        root.addSubview(backdrop)
        for view in views { root.addSubview(view) }
        let bitmap = try #require(Offscreen.bitmap(of: root))
        #expect(bitmap.pixelsWide == Int(size.width))
        #expect(bitmap.pixelsHigh == Int(size.height))
        return (bitmap, root.theme)
    }

    /// The pixel at an offset from a view's top left corner, for a view placed in the root.
    private func pixel(_ bitmap: NSBitmapImageRep, in view: NSView, x: CGFloat, y: CGFloat) throws -> RGBA {
        try #require(
            bitmap.rgba(x: Int(view.frame.minX + x), y: bitmap.pixelsHigh - Int(view.frame.maxY) + Int(y))
        )
    }

    private func expectClose(_ measured: RGBA, _ expected: RGBA, _ what: String) {
        let delta = max(
            abs(measured.red8 - expected.red8),
            abs(measured.green8 - expected.green8),
            abs(measured.blue8 - expected.blue8)
        )
        #expect(delta <= 1, "\(what): measured \(measured), expected \(expected)")
    }

    @Test(arguments: Scheme.allCases)
    func tabItemFills(scheme: Scheme) throws {
        let rest = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        let hover = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        let active = TabItem("Grid layout", leading: .letter("Grid layout", .blue))
        rest.interactionOverride = []
        hover.interactionOverride = .hovered
        active.isSelected = true
        for (index, tab) in [rest, hover, active].enumerated() {
            tab.frame = NSRect(x: 10 + CGFloat(index) * 150, y: 16, width: 140, height: 28)
        }
        let (bitmap, theme) = try render(scheme, size: NSSize(width: 470, height: 60), [rest, hover, active])
        // Centre left: four points in, between the edge and the leading mark.
        expectClose(try pixel(bitmap, in: rest, x: 4, y: 14), theme.palette.window, "resting tab")
        expectClose(try pixel(bitmap, in: hover, x: 4, y: 14), theme.palette.hover, "hovered tab")
        expectClose(try pixel(bitmap, in: active, x: 4, y: 14), theme.palette.surface, "active tab")
        // The letter tile keeps the light hue in both schemes.
        expectClose(try pixel(bitmap, in: active, x: 11, y: 9), RGBA(0x2F5FD0), "letter tile")
        // Outside the item the window shows.
        expectClose(try #require(bitmap.rgba(x: 4, y: 30)), theme.palette.window, "backdrop")
    }

    @Test(arguments: Scheme.allCases, [Hue.blue, .orange])
    func buttonFills(scheme: Scheme, accent: Hue) throws {
        let buttons = Button.Kind.allCases.map { Button("Continue", kind: $0) }
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 10 + CGFloat(index) * 110, y: 14, width: 100, height: 32)
        }
        let hovered = Button("Continue")
        hovered.interactionOverride = .hovered
        hovered.frame = NSRect(x: 450, y: 14, width: 100, height: 32)
        let (bitmap, theme) = try render(
            scheme,
            accent: accent,
            size: NSSize(width: 560, height: 60),
            buttons + [hovered]
        )
        let palette = theme.palette
        let fills = [palette.accent, palette.surface, palette.window, palette.danger]
        for (button, fill) in zip(buttons, fills) {
            // Six points in from the left edge, at mid height, before the title starts.
            expectClose(try pixel(bitmap, in: button, x: 6, y: 16), fill, "\(button.kind) button")
        }
        expectClose(try pixel(bitmap, in: hovered, x: 6, y: 16), palette.hover, "hovered button")
        // The outline of a secondary button is one pixel of the border colour on the edge.
        expectClose(try pixel(bitmap, in: buttons[1], x: 0, y: 16), palette.border, "secondary outline")
        // The title is drawn: some pixel in the middle row differs from the fill.
        let middle = (30..<70).compactMap {
            bitmap.rgba(x: Int(buttons[0].frame.minX) + $0, y: bitmap.pixelsHigh - 30)
        }
        #expect(middle.contains { $0 != palette.accent })
    }

    @Test(arguments: Scheme.allCases)
    func chipLineAndItemFills(scheme: Scheme) throws {
        let chip = Pill("Reading", hue: .green)
        chip.interactionOverride = []
        chip.frame = NSRect(origin: NSPoint(x: 10, y: 30), size: chip.fittingSize)
        let solid = Pill("Reading", hue: .purple, variant: .solid)
        solid.interactionOverride = []
        solid.frame = NSRect(origin: NSPoint(x: 90, y: 30), size: solid.fittingSize)
        let line = GroupLine(hue: .green)
        line.frame = NSRect(x: 10, y: 20, width: 120, height: 2)
        let item = ItemButton("Docs", leading: .icon(.folder))
        item.isOpen = true
        item.frame = NSRect(origin: NSPoint(x: 170, y: 30), size: item.fittingSize)
        let tool = IconButton(.sidebar, label: "Side panel")
        tool.isOn = true
        tool.frame = NSRect(x: 250, y: 20, width: 30, height: 30)
        let rule = Separator()
        rule.frame = NSRect(x: 10, y: 8, width: 280, height: 1)
        let (bitmap, theme) = try render(
            scheme,
            size: NSSize(width: 300, height: 60),
            [chip, solid, line, item, tool, rule]
        )
        let window = theme.palette.window
        expectClose(
            try pixel(bitmap, in: chip, x: 4, y: 11),
            theme.hue(.green).tint.composited(over: window),
            "chip tint"
        )
        expectClose(try pixel(bitmap, in: solid, x: 4, y: 11), theme.hue(.purple).solid, "solid chip")
        expectClose(
            try pixel(bitmap, in: line, x: 60, y: 1),
            theme.hue(.green).line.composited(over: window),
            "group line"
        )
        expectClose(try pixel(bitmap, in: item, x: 4, y: 12), theme.palette.hover, "open item")
        expectClose(try pixel(bitmap, in: tool, x: 3, y: 15), theme.palette.hover, "icon button that is on")
        expectClose(try pixel(bitmap, in: rule, x: 140, y: 0), theme.palette.border, "separator")
        // The icon is stroked in the accent: the divider of the side panel glyph crosses the middle row.
        let row = (6..<24).compactMap { try? pixel(bitmap, in: tool, x: CGFloat($0), y: 15) }
        #expect(row.contains { $0.contrast(against: theme.palette.hover) > 2 })
    }

    @Test func aSubtreeCanShowTheOtherScheme() throws {
        // Dark and light halves in one window, as the gallery shows them.
        let halves = Scheme.allCases.map { scheme in
            let half = ThemeRoot(frame: NSRect(x: scheme == .dark ? 0 : 120, y: 0, width: 120, height: 60))
            half.appearance = scheme.appearance
            half.addSubview(Backdrop(frame: half.bounds))
            let button = Button("Go", kind: .primary)
            button.frame = NSRect(x: 10, y: 14, width: 100, height: 32)
            half.addSubview(button)
            return half
        }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        for half in halves { host.addSubview(half) }
        let bitmap = try #require(Offscreen.bitmap(of: host))
        expectClose(try #require(bitmap.rgba(x: 16, y: 30)), RGBA(0x7C9CFF), "dark accent")
        expectClose(try #require(bitmap.rgba(x: 136, y: 30)), RGBA(0x3457D5), "light accent")
        expectClose(try #require(bitmap.rgba(x: 4, y: 4)), RGBA(0x18191C), "dark window")
        expectClose(try #require(bitmap.rgba(x: 124, y: 4)), RGBA(0xE8E9EC), "light window")
    }
}

/// Fills its bounds with the window colour of the theme.
private final class Backdrop: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = interfaceTheme.palette.window.cgColor }
}
