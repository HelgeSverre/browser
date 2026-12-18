import DOM
import Foundation

/// The physical content rect is relative to the padding edge. The size arrays
/// use logical inline and block dimensions in the target's writing mode.
package struct ResizeBox {
    package var contentRect: CGRect = .zero
    package var content: CGSize = .zero
    package var border: CGSize = .zero
    package var devicePixels: CGSize = .zero

    package static let empty = ResizeBox()

    private init() {}

    init(_ box: Box, frame: CGRect, scale: Double) {
        guard !box.isInlineContainer else { return }
        let rect = box.contentBox(in: frame)
        contentRect = CGRect(origin: CGPoint(x: box.padding.left, y: box.padding.top), size: rect.size)
        let mode = box["writing-mode"]
        let vertical = mode.hasPrefix("vertical-") || mode.hasPrefix("sideways-")
        func logical(_ size: CGSize) -> CGSize {
            vertical ? CGSize(width: size.height, height: size.width) : size
        }
        content = logical(rect.size)
        border = logical(frame.size)
        let snapped = rect.snapped(to: scale)
        devicePixels = logical(
            CGSize(
                width: (snapped.width * scale).rounded(),
                height: (snapped.height * scale).rounded()
            )
        )
    }
}

extension Box {
    /// Visit only on demand. No paint translations, scroll, inline hit fragments
    /// or viewport substitutions from the CSSOM client dimensions apply here.
    func resizeBoxes(for targets: Set<ObjectIdentifier>, scale: Double) -> [ObjectIdentifier: ResizeBox] {
        var result: [ObjectIdentifier: ResizeBox] = [:]
        func visit(_ box: Box, origin: CGPoint, parentSize: CGSize) {
            guard !box.isGenerated, box.node.tag != "#text", result.count < targets.count else { return }
            let frame = box.positionedFrame(at: origin, parentSize: parentSize)
            let id = ObjectIdentifier(box.node)
            if targets.contains(id), box.display != "contents" {
                result[id] = ResizeBox(box, frame: frame, scale: scale)
            }
            let content = box.flowContent(in: frame)
            for child in box.children {
                visit(
                    child,
                    origin: child.positioning == .fixed ? .zero : content.origin,
                    parentSize: frame.size
                )
            }
        }
        visit(self, origin: .zero, parentSize: viewport)
        return result
    }
}
