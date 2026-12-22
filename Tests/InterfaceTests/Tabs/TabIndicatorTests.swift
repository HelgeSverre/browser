import AppKit
import Testing

@testable import Interface

@MainActor
@Suite("Tab indicators")
struct TabIndicatorTests {
    private let capture = TabIndicator.capture(.camera, label: "Using the camera")

    /// A laid-out item of a width, with its automation identifier set.
    private func item(_ indicator: TabIndicator, title: String = "Notes", width: CGFloat = 168) -> TabItem {
        let item = TabItem(title, leading: .letter(title, .green))
        item.automationIdentifier = "tab"
        item.indicator = indicator
        item.frame = NSRect(x: 0, y: 0, width: width, height: TabItemStyle.height)
        item.layoutSubtreeIfNeeded()
        return item
    }

    private func mark(of item: TabItem) throws -> NSView {
        try #require(children(of: item).last as? NSView)
    }

    @Test func anIndicatorIsAnImageWithANameAfterTheTitle() throws {
        #expect(children(of: item(.none)).isEmpty)
        #expect(TabIndicator.none.label == nil)

        let using = item(capture)
        var image = try mark(of: using)
        #expect(image.accessibilityRole() == .image)
        #expect(image.accessibilityLabel() == "Using the camera")
        #expect(image.accessibilityIdentifier() == "tab.capture")
        // It keeps its place before the room of the close mark: 168 less 6, 18 and 4.
        #expect(image.frame.size == NSSize(width: 14, height: 14))
        #expect(image.frame.maxX == 140)
        #expect(image.frame.midY == using.bounds.midY)

        let waiting = item(.waiting)
        image = try mark(of: waiting)
        #expect(image.accessibilityLabel() == "Waiting for an answer")
        #expect(image.accessibilityIdentifier() == "tab.waiting")
        #expect(image.frame.size == NSSize(width: 8, height: 8))
        // The dot keeps three points after it.
        #expect(image.frame.maxX == 137)

        // The audio mark stays beside the title, before the indicator.
        using.isAudible = true
        using.layoutSubtreeIfNeeded()
        let parts = children(of: using).compactMap { $0 as? NSView }
        #expect(parts.map { $0.accessibilityIdentifier() } == ["tab.audio", "tab.capture"])
        #expect(parts[0].frame.maxX <= parts[1].frame.minX - TabItemStyle.gap)

        // Taking the indicator away takes the image away.
        using.indicator = .none
        #expect(children(of: using).map { ($0 as? NSView)?.accessibilityIdentifier() } == ["tab.audio"])
    }

    @Test func anIndicatorWidensTheItemUpToItsLimit() {
        let plain = TabItem("Mail").fittingSize.width
        func width(_ indicator: TabIndicator) -> CGFloat {
            let item = TabItem("Mail")
            item.indicator = indicator
            return item.fittingSize.width
        }
        #expect(width(capture) == plain + 8 + 14)
        #expect(width(.waiting) == plain + 8 + 8 + 3)
        let long = TabItem(String(repeating: "A long title ", count: 8))
        long.indicator = capture
        #expect(long.fittingSize.width == TabItemStyle.maxWidth)
    }

    @Test func anItemThatShowsOnlyItsMarkShowsTheDeviceInItsPlace() throws {
        let pinned = item(capture, title: "Call", width: TabItemStyle.pinnedWidth)
        pinned.isPinned = true
        pinned.isAudible = true
        pinned.layoutSubtreeIfNeeded()
        #expect(pinned.fittingSize.width == TabItemStyle.pinnedWidth)
        // The device in use replaces the page's mark and its sound.
        let parts = children(of: pinned).compactMap { $0 as? NSView }
        #expect(parts.map { $0.accessibilityIdentifier() } == ["tab.capture"])
        #expect(parts[0].frame.midX == pinned.bounds.midX)
        #expect(parts[0].frame.midY == pinned.bounds.midY)

        // The dot sits on the corner of the mark, which stays.
        pinned.indicator = .waiting
        pinned.layoutSubtreeIfNeeded()
        let both = children(of: pinned).compactMap { $0 as? NSView }
        #expect(both.map { $0.accessibilityIdentifier() } == ["tab.audio", "tab.waiting"])
        #expect(both[1].frame.size == NSSize(width: 8, height: 8))
        #expect(pinned.bounds.contains(both[1].frame))
    }

    @Test(arguments: StyleTests.themes)
    func indicatorsUseTheDangerAndAccentColours(theme: Theme) {
        for selected in [false, true] {
            for interaction: InteractionOverride in [[], .hovered] {
                let look = TabItemStyle.resolve(
                    TabItemState(isSelected: selected, interaction: interaction),
                    theme
                )
                #expect(look.capture == theme.palette.danger)
                #expect(look.waiting == theme.palette.accent)
                let fill = look.fill.composited(over: theme.palette.window)
                #expect(look.capture.contrast(against: fill) >= 3)
                #expect(look.waiting.contrast(against: fill) >= 3)
            }
        }
    }

    @Test func theTooltipOverTheIndicatorSaysWhatItMeans() throws {
        let window = testWindow()
        let using = item(capture)
        using.tooltip = Tooltip(scheduler: ManualScheduler())
        window.contentView?.addSubview(using)
        using.layoutSubtreeIfNeeded()
        func move(to x: CGFloat) throws {
            let point = using.convert(NSPoint(x: x, y: using.bounds.midY), to: nil)
            using.mouseMoved(with: try mouse(.mouseMoved, at: point, in: window))
        }
        // The title fits, so it has no tooltip of its own.
        try move(to: 40)
        #expect(using.tooltipText == nil)
        try move(to: 133)
        #expect(using.tooltipText == "Using the camera")
        try move(to: 40)
        #expect(using.tooltipText == nil)
    }

    @Test func theIndicatorIsDrawnInItsColour() throws {
        let root = ThemeRoot()
        root.appearance = Scheme.dark.appearance
        let theme = Theme.resolve(scheme: .dark, accent: .blue)
        let waiting = item(.waiting)
        root.addSubview(waiting)
        waiting.refresh()
        let dot = try mark(of: waiting)
        dot.layoutSubtreeIfNeeded()
        #expect(dot.layer?.backgroundColor == theme.palette.accent.cgColor)
        #expect(dot.layer?.cornerRadius == 4)
        #expect(!dot.isHidden)
        waiting.indicator = .none
        #expect(dot.isHidden)
    }
}
