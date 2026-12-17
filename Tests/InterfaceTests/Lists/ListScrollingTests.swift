import AppKit
import Testing

@testable import Interface

@Suite("List scrolling")
struct ListScrollingTests {
    /// Sixty rows of 28 with 6 above and below, in a list 300 high.
    static let rows = 60
    static let row: CGFloat = 28
    static let inset: CGFloat = 6
    static let content = CGFloat(rows) * row + 2 * inset
    static let viewport: CGFloat = 300

    /// The offset after the highlight moves to row `index`, as the list reveals it: the row and the
    /// inset around it.
    private func reveal(_ index: Int, from offset: CGFloat) -> CGFloat {
        ListScrolling.offset(
            offset,
            revealing: Self.inset + CGFloat(index) * Self.row - Self.inset,
            height: Self.row + 2 * Self.inset,
            content: Self.content,
            viewport: Self.viewport
        )
    }

    private func isShownWhole(_ index: Int, at offset: CGFloat) -> Bool {
        let top = Self.inset + CGFloat(index) * Self.row - offset
        return top >= 0 && top + Self.row <= Self.viewport
    }

    @Test func movingDownAndUpKeepsTheRowInViewAndMovesOnlyWhenItMust() {
        #expect(ListScrolling.maximumOffset(content: Self.content, viewport: Self.viewport) == 1392)
        var offset: CGFloat = 0
        var down: [CGFloat] = []
        for index in 0..<Self.rows {
            offset = reveal(index, from: offset)
            #expect(isShownWhole(index, at: offset), "row \(index) moving down")
            down.append(offset)
        }
        // The first ten rows fit with room under them; after that each step moves one row, keeping the
        // highlighted row with the inset under it at the bottom, until the end of the content.
        let expectedDown: [CGFloat] = (0..<Self.rows).map { (index: Int) -> CGFloat in
            max(0, CGFloat(index) * Self.row + Self.row + 2 * Self.inset - Self.viewport)
        }
        #expect(down == expectedDown)
        #expect(down.last == 1392)

        var up: [CGFloat] = []
        for index in (0..<Self.rows).reversed() {
            offset = reveal(index, from: offset)
            #expect(isShownWhole(index, at: offset), "row \(index) moving up")
            up.append(offset)
        }
        // Going back up the list stays put until the row reaches the top, then follows it there.
        let expectedUp: [CGFloat] = (0..<Self.rows).reversed().map { (index: Int) -> CGFloat in
            min(1392, CGFloat(index) * Self.row)
        }
        #expect(up == expectedUp)
        #expect(up.last == 0)

        // A wrap from the last row to the first goes straight back to the top.
        #expect(reveal(0, from: 1392) == 0)
        #expect(reveal(59, from: 0) == 1392)
    }

    @Test func offsetsStayInsideTheContent() {
        #expect(ListScrolling.clamp(-40, content: Self.content, viewport: Self.viewport) == 0)
        #expect(ListScrolling.clamp(5000, content: Self.content, viewport: Self.viewport) == 1392)
        #expect(ListScrolling.clamp(700, content: Self.content, viewport: Self.viewport) == 700)
        // Content that fits never moves.
        #expect(ListScrolling.maximumOffset(content: 200, viewport: Self.viewport) == 0)
        #expect(ListScrolling.clamp(30, content: 200, viewport: Self.viewport) == 0)
        // A span taller than the viewport shows its top.
        #expect(ListScrolling.offset(0, revealing: 500, height: 400, content: 2000, viewport: 300) == 500)
    }

    @Test func theThumbFollowsTheOffsetAlongItsTrack() {
        func thumb(_ offset: CGFloat, content: CGFloat = Self.content) -> (top: CGFloat, length: CGFloat)? {
            ListScrolling.thumb(
                offset: offset,
                content: content,
                viewport: Self.viewport,
                track: Self.viewport - 2 * Self.inset,
                minimumLength: 24
            )
        }
        // The track is 288 long and the list shows 300 of 1692, so the thumb is 51 long.
        #expect(thumb(0)?.top == 0)
        #expect(thumb(0)?.length == 51)
        #expect(thumb(1392)?.top == 237)
        #expect(thumb(696)?.top == 119)
        // A very long list keeps the thumb long enough to see; a short one has none.
        #expect(thumb(0, content: 100_000)?.length == 24)
        #expect(thumb(0, content: 280) == nil)
    }
}
