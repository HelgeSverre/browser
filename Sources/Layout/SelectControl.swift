import CoreGraphics
import DOM
import Foundation
import Graphics

/// The selected label and preferred menu width are determined by the same
/// option list. Measure once when building the formatting tree for this style.
final class SelectControl {
    let label: String
    let widestLabel: Double
    private let indicatorWidth: CGFloat
    private var indicator: CGImage?

    init(_ box: Box, engine: Engine) {
        var widest = 0.0
        var selected: String?
        for option in box.node.descendants where option.tag == "option" {
            let group = option.parent?.tag == "optgroup" ? option.parent : nil
            let disabled = option["disabled"] != nil || group?["disabled"] != nil
            let label: String
            if let explicit = option["label"], !explicit.isEmpty {
                label = explicit
            } else {
                label = option.textContent.split { " \t\n\r\u{c}".contains($0) }.joined(separator: " ")
            }
            if option["selected"] != nil || (selected == nil && !disabled) { selected = label }
            let indent = group == nil ? 0 : ceil(box.fontSize)
            widest = max(widest, ceil(engine.textWidth(label, box: box)) + indent)
        }
        self.label = selected ?? ""
        widestLabel = widest
        let native =
            box["appearance"] != "none" && box["-webkit-appearance"] != "none"
            && box.node["multiple"] == nil && (Int(box.node["size"] ?? "") ?? 1) <= 1
        indicatorWidth = native ? (engine.scrollbarStyle == .classic ? 16 : 12) : 0
    }

    /// Native menu decoration consumes extra space inside the author padding.
    func addInsets(to padding: inout Edges) {
        guard indicatorWidth > 0 else { return }
        padding.left += 4
        padding.right += indicatorWidth
        padding.top += 1
        padding.bottom += 1
    }

    func indicatorCommand(in bounds: CGRect, color: Color, scale: Double) -> DrawCommand? {
        guard indicatorWidth > 0, bounds.width >= indicatorWidth, bounds.height >= 6 else { return nil }
        // Leave one point on either side of the chevron for the stroke.
        let width = Int(ceil(min(scale, 4))) * 10
        if indicator?.width != width {
            guard
                let context = CGContext(
                    data: nil,
                    width: width,
                    height: width,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return nil }
            context.scaleBy(x: CGFloat(width) / 10, y: CGFloat(width) / 10)
            context.setStrokeColor(
                red: CGFloat(color.x),
                green: CGFloat(color.y),
                blue: CGFloat(color.z),
                alpha: CGFloat(color.w)
            )
            context.setLineWidth(2)
            context.move(to: CGPoint(x: 1, y: 7))
            context.addLine(to: CGPoint(x: 5, y: 3))
            context.addLine(to: CGPoint(x: 9, y: 7))
            context.strokePath()
            indicator = context.makeImage()
        }
        let centerX = bounds.maxX - indicatorWidth / 2
        let centerY = floor(bounds.midY * scale) / scale
        let rect = CGRect(x: centerX - 5, y: centerY - 5, width: 10, height: 10)
        return indicator.map { .image($0, rect.snapped(to: scale)) }
    }
}
