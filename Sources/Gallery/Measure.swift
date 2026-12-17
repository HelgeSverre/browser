import AppKit
import Interface

/// What a probe found on a rendered board.
struct Measurement: Encodable {
    let name: String
    /// The sampled pixel, from the board's top left corner.
    let x: Int
    let y: Int
    let expected: String
    let measured: String
    /// Largest difference in any channel.
    let delta: Int
    /// Size of the filled shape around the sample, found by its edge against the backdrop.
    let width: Int?
    let height: Int?
    /// Size of the view the probe belongs to.
    let viewWidth: Int
    let viewHeight: Int
    /// Colour of the shape's outermost pixel at the height of the sample: its ring, or its fill.
    let edge: String?
}

func channelDelta(_ first: RGBA, _ second: RGBA) -> Int {
    max(abs(first.red8 - second.red8), abs(first.green8 - second.green8), abs(first.blue8 - second.blue8))
}

extension BoardView {
    /// Renders the board and reads every probe from the picture.
    func measure() -> (bitmap: NSBitmapImageRep, measurements: [Measurement])? {
        guard let bitmap = Offscreen.bitmap(of: self) else { return nil }
        var results: [Measurement] = []
        for half in halves {
            let theme = half.root.theme
            let backdrop = theme.palette.window
            for probe in half.canvas.probes {
                // Kit views are not flipped, so the offset from the top is turned into the view's own space.
                let local = NSPoint(
                    x: probe.offset.x,
                    y: probe.view.isFlipped ? probe.offset.y : probe.view.bounds.height - probe.offset.y
                )
                let point = convert(local, from: probe.view)
                let x = Int(point.x.rounded(.down))
                let y = Int(point.y.rounded(.down))
                guard let measured = bitmap.rgba(x: x, y: y) else { continue }
                let expected = probe.expected(theme)
                var extent: (minX: Int, maxX: Int, minY: Int, maxY: Int)?
                if probe.measuresSize, channelDelta(measured, backdrop) > 2 {
                    extent = shape(in: bitmap, from: (x: x, y: y), backdrop: backdrop)
                }
                results.append(
                    Measurement(
                        name: "\(half.scheme)/\(probe.name)",
                        x: x,
                        y: y,
                        expected: expected.description,
                        measured: measured.description,
                        delta: channelDelta(measured, expected),
                        width: extent.map { $0.maxX - $0.minX + 1 },
                        height: extent.map { $0.maxY - $0.minY + 1 },
                        viewWidth: Int(probe.view.frame.width),
                        viewHeight: Int(probe.view.frame.height),
                        edge: extent.flatMap { bitmap.rgba(x: $0.minX, y: y)?.description }
                    )
                )
            }
        }
        return (bitmap, results)
    }

    /// The bounds of the connected run of pixels around `start` that differ from the backdrop, or nil
    /// when the run is larger than any kit shape.
    private func shape(
        in bitmap: NSBitmapImageRep,
        from start: (x: Int, y: Int),
        backdrop: RGBA
    ) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? {
        let width = bitmap.pixelsWide
        var seen = Set<Int>([start.y * width + start.x])
        var queue = [start]
        var extent = (minX: start.x, maxX: start.x, minY: start.y, maxY: start.y)
        while let (x, y) = queue.popLast() {
            // No kit shape is this large; the sample is not on a shape set against the backdrop.
            guard seen.count < 40_000 else { return nil }
            extent = (min(extent.minX, x), max(extent.maxX, x), min(extent.minY, y), max(extent.maxY, y))
            for (nextX, nextY) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] {
                guard let color = bitmap.rgba(x: nextX, y: nextY), channelDelta(color, backdrop) > 2,
                    seen.insert(nextY * width + nextX).inserted
                else { continue }
                queue.append((nextX, nextY))
            }
        }
        return extent
    }
}
