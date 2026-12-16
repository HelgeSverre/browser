import CSS
import CoreGraphics

extension Box {
    var insetClipPath: CSSInsetClipPath? {
        style["clip-path"].flatMap(CSSInsetClipPath.init)
    }

    func insetClip(in frame: CGRect) -> CGRect? {
        guard let shape = insetClipPath else { return nil }
        let reference: CGRect
        switch shape.reference {
        case .margin:
            reference = frame.inset(
                by: Edges(top: -margin.top, right: -margin.right, bottom: -margin.bottom, left: -margin.left)
            )
        case .border:
            reference = frame
        case .halfBorder:
            reference = frame.inset(
                by: Edges(
                    top: border.top / 2,
                    right: border.right / 2,
                    bottom: border.bottom / 2,
                    left: border.left / 2
                )
            )
        case .padding:
            reference = frame.inset(by: border)
        case .content:
            reference = contentBox(in: frame)
        }
        let lengths = self.lengths
        guard let top = lengths.resolve(shape.top, basis: reference.height),
            let right = lengths.resolve(shape.right, basis: reference.width),
            let bottom = lengths.resolve(shape.bottom, basis: reference.height),
            let left = lengths.resolve(shape.left, basis: reference.width)
        else { return nil }

        // CSS Shapes proportionally reduces opposing offsets when their sum
        // exceeds the corresponding dimension, leaving a zero-width or zero-height clip.
        func axis(_ size: Double, _ start: Double, _ end: Double) -> (offset: Double, size: Double) {
            let extent = start + end
            if extent > size { return (start * size / extent, 0) }
            return (start, size - extent)
        }
        let x = axis(reference.width, left, right)
        let y = axis(reference.height, top, bottom)
        return CGRect(
            x: reference.minX + x.offset,
            y: reference.minY + y.offset,
            width: x.size,
            height: y.size
        )
    }
}
