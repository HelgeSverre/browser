import CSS
import CoreGraphics
import Graphics

struct InsetClip {
    let rect: CGRect
    let radii: CornerRadii
}

extension Box {
    var insetClipPath: CSSInsetClipPath? {
        style["clip-path"].flatMap(CSSInsetClipPath.init)
    }

    func insetClip(in frame: CGRect) -> InsetClip? {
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
        let insetRect = CGRect(
            x: reference.minX + x.offset,
            y: reference.minY + y.offset,
            width: x.size,
            height: y.size
        )

        let radii: CornerRadii
        if let roundX = shape.roundX, let roundY = shape.roundY,
            roundX.count == 4, roundY.count == 4
        {
            guard let tlX = lengths.resolve(roundX[0], basis: insetRect.width),
                let trX = lengths.resolve(roundX[1], basis: insetRect.width),
                let brX = lengths.resolve(roundX[2], basis: insetRect.width),
                let blX = lengths.resolve(roundX[3], basis: insetRect.width),
                let tlY = lengths.resolve(roundY[0], basis: insetRect.height),
                let trY = lengths.resolve(roundY[1], basis: insetRect.height),
                let brY = lengths.resolve(roundY[2], basis: insetRect.height),
                let blY = lengths.resolve(roundY[3], basis: insetRect.height)
            else { return nil }
            radii = CornerRadii(
                topLeft: CGSize(width: max(0, tlX), height: max(0, tlY)),
                topRight: CGSize(width: max(0, trX), height: max(0, trY)),
                bottomRight: CGSize(width: max(0, brX), height: max(0, brY)),
                bottomLeft: CGSize(width: max(0, blX), height: max(0, blY))
            ).fitted(to: insetRect.size)
        } else {
            radii = .zero
        }
        return InsetClip(rect: insetRect, radii: radii)
    }
}
