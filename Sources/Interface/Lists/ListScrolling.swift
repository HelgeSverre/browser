import Foundation

/// The vertical scroll position of a list whose rows need more height than it has. Offsets are
/// measured down from the top of the content: zero shows the content's top edge at the top.
public enum ListScrolling {
    /// How far the content can move up: zero when it fits.
    public static func maximumOffset(content: CGFloat, viewport: CGFloat) -> CGFloat {
        max(0, content - viewport)
    }

    /// `offset` held between zero and the maximum.
    public static func clamp(_ offset: CGFloat, content: CGFloat, viewport: CGFloat) -> CGFloat {
        min(max(0, offset), maximumOffset(content: content, viewport: viewport))
    }

    /// The offset nearest to `offset` that shows the span from `top` down `height` points whole. A
    /// span taller than the viewport shows its top.
    public static func offset(
        _ offset: CGFloat,
        revealing top: CGFloat,
        height: CGFloat,
        content: CGFloat,
        viewport: CGFloat
    ) -> CGFloat {
        var result = offset
        if top + height > result + viewport { result = top + height - viewport }
        if top < result { result = top }
        return clamp(result, content: content, viewport: viewport)
    }

    /// The thumb of a scroll indicator in a track `track` points long: its top, from the top of the
    /// track, and its length. Nil when the content fits and there is nothing to indicate.
    public static func thumb(
        offset: CGFloat,
        content: CGFloat,
        viewport: CGFloat,
        track: CGFloat,
        minimumLength: CGFloat
    ) -> (top: CGFloat, length: CGFloat)? {
        let maximum = maximumOffset(content: content, viewport: viewport)
        guard maximum > 0, track > 0 else { return nil }
        let length = min(track, max(minimumLength, (track * viewport / content).rounded()))
        let travel = track - length
        let top = (travel * clamp(offset, content: content, viewport: viewport) / maximum).rounded()
        return (top, length)
    }
}
