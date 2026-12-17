import AppKit
import Testing

@testable import Interface

@Suite("Popover placement")
struct PopoverPlacementTests {
    static let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
    static let size = NSSize(width: 200, height: 300)

    private func place(
        _ anchor: NSRect,
        _ edge: PopoverEdge,
        _ alignment: PopoverAlignment = .start
    ) -> (frame: NSRect, edge: PopoverEdge) {
        PopoverPlacement.frame(
            size: Self.size,
            anchor: anchor,
            edge: edge,
            alignment: alignment,
            gap: 4,
            within: Self.screen
        )
    }

    @Test func opensOnTheAskedEdgeWhenThereIsRoom() {
        let anchor = NSRect(x: 400, y: 400, width: 100, height: 30)
        #expect(place(anchor, .below).frame == NSRect(x: 400, y: 96, width: 200, height: 300))
        #expect(place(anchor, .above).frame == NSRect(x: 400, y: 434, width: 200, height: 300))
        #expect(place(anchor, .trailing).frame == NSRect(x: 504, y: 130, width: 200, height: 300))
        #expect(place(anchor, .leading).frame == NSRect(x: 196, y: 130, width: 200, height: 300))
        #expect(place(anchor, .below, .center).frame.minX == 350)
        #expect(place(anchor, .below, .end).frame.maxX == 500)
        for edge in PopoverEdge.allCases { #expect(place(anchor, edge).edge == edge) }
    }

    @Test func flipsAtTheScreenEdges() {
        // Too near the bottom to open below.
        let low = NSRect(x: 400, y: 100, width: 100, height: 30)
        #expect(place(low, .below).edge == .above)
        #expect(place(low, .below).frame.minY == 134)
        // Too near the top to open above.
        let high = NSRect(x: 400, y: 700, width: 100, height: 30)
        #expect(place(high, .above).edge == .below)
        #expect(place(high, .above).frame.maxY == 696)
        // Too near the right edge for a submenu to open after it.
        let right = NSRect(x: 850, y: 400, width: 100, height: 30)
        #expect(place(right, .trailing).edge == .leading)
        #expect(place(right, .trailing).frame.maxX == 846)
        let left = NSRect(x: 50, y: 400, width: 100, height: 30)
        #expect(place(left, .leading).edge == .trailing)
    }

    @Test func staysOnTheScreenAlongTheEdge() {
        // An anchor at the right edge: the panel is moved left to fit.
        let right = NSRect(x: 950, y: 400, width: 40, height: 30)
        #expect(place(right, .below).frame.maxX == 1000)
        let left = NSRect(x: -20, y: 400, width: 40, height: 30)
        #expect(place(left, .below, .center).frame.minX == 0)
        // A submenu near the bottom is moved up.
        let low = NSRect(x: 400, y: 100, width: 100, height: 30)
        #expect(place(low, .trailing).frame.minY == 0)
        // With no room on either side the asked edge is kept and the panel is held on the screen.
        let small = NSRect(x: 0, y: 0, width: 1000, height: 320)
        let tight = PopoverPlacement.frame(
            size: Self.size,
            anchor: NSRect(x: 400, y: 150, width: 100, height: 30),
            edge: .below,
            gap: 4,
            within: small
        )
        #expect(tight.edge == .below)
        #expect(tight.frame.minY == 0)
    }

    /// A panel of scrolling content, 2000 high, in a screen of 800 with a margin of 8.
    private func scrolling(
        _ anchor: NSRect,
        _ edge: PopoverEdge,
        height: CGFloat = 2000,
        maximumHeight: CGFloat = .infinity
    ) -> (frame: NSRect, edge: PopoverEdge) {
        PopoverPlacement.frame(
            size: NSSize(width: 200, height: height),
            anchor: anchor,
            edge: edge,
            gap: 4,
            within: Self.screen,
            maximumHeight: maximumHeight,
            margin: 8
        )
    }

    @Test func shortensScrollingContentToTheRoomOnTheRoomierSide() {
        // Under an anchor near the top there are 700 - 4 - 8 points below and far fewer above.
        let high = NSRect(x: 400, y: 700, width: 100, height: 30)
        #expect(scrolling(high, .below).frame == NSRect(x: 400, y: 8, width: 200, height: 688))
        #expect(scrolling(high, .below).edge == .below)
        // Asked to open above it, there is no room there, so it flips below and is shortened.
        #expect(scrolling(high, .above).frame == NSRect(x: 400, y: 8, width: 200, height: 688))
        #expect(scrolling(high, .above).edge == .below)
        // Near the bottom it flips above and ends at the margin under the top.
        let low = NSRect(x: 400, y: 50, width: 100, height: 30)
        #expect(scrolling(low, .below).frame == NSRect(x: 400, y: 84, width: 200, height: 708))
        #expect(scrolling(low, .below).edge == .above)
        // A list that fits keeps its height and flips as before, now clear of the margin.
        #expect(scrolling(low, .below, height: 300).frame == NSRect(x: 400, y: 84, width: 200, height: 300))
        let middle = NSRect(x: 400, y: 400, width: 100, height: 30)
        #expect(scrolling(middle, .below, height: 300).frame.minY == 96)
        // A smaller maximum wins over the room there is.
        #expect(
            scrolling(middle, .below, maximumHeight: 240).frame
                == NSRect(x: 400, y: 156, width: 200, height: 240)
        )
        // Beside a row it is as tall as the screen less the margins, moved to stay inside them.
        let row = NSRect(x: 400, y: 400, width: 200, height: 28)
        let submenu = scrolling(row, .trailing)
        #expect(submenu.frame == NSRect(x: 604, y: 8, width: 200, height: 784))
        #expect(submenu.edge == .trailing)
        // Content that does not scroll keeps its height, as it always did.
        let fixed = PopoverPlacement.frame(
            size: NSSize(width: 200, height: 2000),
            anchor: high,
            edge: .below,
            gap: 4,
            within: Self.screen
        )
        #expect(fixed.frame.height == 2000)
    }
}
