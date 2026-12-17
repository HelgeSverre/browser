import AppKit
import Interface

/// Places items of one height in lines from the leading edge, starting a new line when the next
/// item does not fit.
enum FlowLayout {
    /// Where each item goes in a line `width` wide, and the height of all the lines.
    static func frames(
        widths: [CGFloat],
        in width: CGFloat,
        itemHeight: CGFloat,
        gap: CGFloat,
        lineGap: CGFloat
    ) -> (frames: [CGRect], height: CGFloat) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        for item in widths {
            if x > 0, x + item > width {
                x = 0
                y += itemHeight + lineGap
            }
            frames.append(CGRect(x: x, y: y, width: item, height: itemHeight))
            x += item + gap
        }
        return (frames, widths.isEmpty ? 0 : y + itemHeight)
    }
}
