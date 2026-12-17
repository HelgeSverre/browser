import AppKit
import Interface
import Profile
import Workspace

/// Where the start page puts its parts, as a pure function of the page size and what it holds. The
/// measures are the design's; y grows downwards from the top of the page.
enum StartPageLayout {
    /// The widest the column gets, its side padding included.
    private static let maximumColumnWidth: CGFloat = 608
    private static let sidePadding = Space.x24
    static let top: CGFloat = 150
    /// Space between the column's parts.
    static let gap: CGFloat = 32
    private static let searchHeight: CGFloat = 48
    private static let favoriteColumns = 8
    private static let favoriteGap = Space.x8
    static let chipGap = Space.x8
    /// The page never lays out shorter than this; a shorter window scrolls.
    static let minimumHeight: CGFloat = 560
    private static let customizeRight = Space.x20
    private static let customizeBottom = Space.x16
    /// The narrowest page that shows the corner grids: below it the top-right grid comes within
    /// `motifClearance` of the search field.
    static let minimumMotifWidth: CGFloat = 1080
    /// How far every dot of a shown grid stays from the column and the Customize button.
    static let motifClearance = Space.x24

    /// What the page holds, with the sizes that depend on text measured by the views.
    struct Content {
        var favorites = 0
        var chipWidths: [CGFloat] = []
        /// The height of the empty state at a width. It is shown while there are no favorites.
        var emptyHeight: (CGFloat) -> CGFloat = { _ in 0 }
        var customizeWidth: CGFloat = 0
    }

    /// Where the two grid boxes go.
    struct Motif: Equatable {
        var topRight: CGRect
        var bottomLeft: CGRect

        func box(_ corner: DotGrid.Corner) -> CGRect {
            corner == .topRight ? topRight : bottomLeft
        }

        /// Every dot of both grids in page coordinates.
        var dots: [CGPoint] {
            DotGrid.Corner.allCases.flatMap { corner in
                let box = box(corner)
                return DotGrid.dots(of: corner).map {
                    CGPoint(x: box.minX + $0.center.x, y: box.minY + $0.center.y)
                }
            }
        }

        /// Whether every dot, with its radius, stays at least `clearance` away from each rectangle.
        func keepsClear(of rectangles: [CGRect], by clearance: CGFloat) -> Bool {
            dots.allSatisfy { dot in
                rectangles.allSatisfy {
                    StartPageLayout.distance(from: dot, to: $0) >= clearance + DotGrid.radius
                }
            }
        }
    }

    struct Frames: Equatable {
        /// The scrolled document: the page's size, or taller when the content needs more room.
        var document: CGSize
        /// The column's parts, from the top of the search field to the bottom of the last part.
        var column: CGRect
        var search: CGRect
        var favorites: [CGRect]
        var empty: CGRect?
        var chips: [CGRect]
        var customize: CGRect
        /// The grid boxes, or nil when the page is too narrow or a grid would come too close.
        var motif: Motif?
    }

    static func frames(size: CGSize, content: Content) -> Frames {
        let outer = min(maximumColumnWidth, size.width)
        let x = ((size.width - outer) / 2).rounded() + sidePadding
        let width = max(0, outer - 2 * sidePadding)
        let search = CGRect(x: x, y: top, width: width, height: searchHeight)
        var bottom = search.maxY + gap
        var favorites: [CGRect] = []
        var empty: CGRect?
        if content.favorites > 0 {
            let gaps = CGFloat(favoriteColumns - 1) * favoriteGap
            let cell = ((width - gaps) / CGFloat(favoriteColumns)).rounded(.down)
            for start in stride(from: 0, to: content.favorites, by: favoriteColumns) {
                if start > 0 { bottom += favoriteGap }
                let count = min(content.favorites - start, favoriteColumns)
                let used = CGFloat(count) * cell + CGFloat(count - 1) * favoriteGap
                var left = x + ((width - used) / 2).rounded()
                for _ in 0..<count {
                    favorites.append(
                        CGRect(x: left, y: bottom, width: cell, height: StartPageStyle.tileHeight)
                    )
                    left += cell + favoriteGap
                }
                bottom += StartPageStyle.tileHeight
            }
        } else {
            let block = CGRect(x: x, y: bottom, width: width, height: content.emptyHeight(width))
            empty = block
            bottom = block.maxY
        }
        let chips = chipFrames(widths: content.chipWidths, x: x, width: width, top: bottom + gap)
        if let last = chips.last { bottom = last.maxY }
        let column = CGRect(x: x, y: top, width: width, height: bottom - top)
        let height = max(
            size.height,
            minimumHeight,
            bottom + gap + StartPageStyle.customizeHeight + customizeBottom
        )
        let customize = CGRect(
            x: size.width - customizeRight - content.customizeWidth,
            y: height - customizeBottom - StartPageStyle.customizeHeight,
            width: content.customizeWidth,
            height: StartPageStyle.customizeHeight
        )
        let motif = Motif(
            topRight: CGRect(x: size.width - DotGrid.side, y: 0, width: DotGrid.side, height: DotGrid.side),
            bottomLeft: CGRect(x: 0, y: height - DotGrid.side, width: DotGrid.side, height: DotGrid.side)
        )
        let showsMotif =
            size.width >= minimumMotifWidth && motif.keepsClear(of: [column, customize], by: motifClearance)
        return Frames(
            document: CGSize(width: size.width, height: height),
            column: column,
            search: search,
            favorites: favorites,
            empty: empty,
            chips: chips,
            customize: customize,
            motif: showsMotif ? motif : nil
        )
    }

    /// Chips in as many lines as the width needs, each line centred, starting at `top`.
    static func chipFrames(widths: [CGFloat], x: CGFloat, width: CGFloat, top: CGFloat) -> [CGRect] {
        var lines: [[CGFloat]] = []
        var used: CGFloat = 0
        for chip in widths {
            if let line = lines.last, !line.isEmpty, used + chipGap + chip <= width {
                lines[lines.count - 1].append(chip)
                used += chipGap + chip
            } else {
                lines.append([chip])
                used = chip
            }
        }
        var frames: [CGRect] = []
        var y = top
        for line in lines {
            let total = line.reduce(0, +) + CGFloat(line.count - 1) * chipGap
            var left = x + ((width - total) / 2).rounded()
            for chip in line {
                frames.append(CGRect(x: left, y: y, width: chip, height: StartPageStyle.chipHeight))
                left += chip + chipGap
            }
            y += StartPageStyle.chipHeight + chipGap
        }
        return frames
    }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}
