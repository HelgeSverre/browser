import AppKit
import Interface

@MainActor
extension Board {
    /// The status pill over a page: at its leading corner, cut at the end of a long line, moved to the
    /// trailing corner by the pointer, and with no tail.
    static func statusPills(_ canvas: Canvas) {
        canvas.section("Status pill over a page, six in from its corner")
        func page(_ name: String, _ runs: (String, String, String), pointerOverLeadingCorner: Bool = false) {
            let page = Swatch(ring: { $0.palette.border }, fill: { $0.palette.page })
            page.setFrameSize(NSSize(width: canvas.contentWidth, height: 48))
            canvas.place(page, x: Canvas.margin, y: canvas.cursor)
            canvas.space(page.frame.height + 12)
            let pill = StatusPill(prefix: runs.0, primary: runs.1, tail: runs.2)
            let pointer = NSPoint(x: StatusPillStyle.inset + 4, y: StatusPillStyle.inset + 4)
            pill.frame = StatusPillPlacement.frame(
                width: pill.fittingSize.width,
                in: page.bounds,
                avoiding: pointerOverLeadingCorner ? pointer : nil
            )
            page.addSubview(pill)
            pill.layoutSubtreeIfNeeded()
            canvas.probe("status-pill.\(name)", pill, at: NSPoint(x: 5, y: 12), measuresSize: false) {
                $0.palette.surface
            }
        }

        page("short", ("https://", "example.org", "/guides/layout"))
        page(
            "long",
            (
                "https://", "standards.example.org",
                "/drafts/css/grid-layout/level-2/sections/track-sizing-and-placement?view=single#algorithm"
            )
        )
        page("trailing", ("https://", "example.org", "/guides/layout"), pointerOverLeadingCorner: true)
        page("no-tail", ("mailto:", "hello@example.org", ""))
        canvas.space(16)
    }
}
