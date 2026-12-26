import CoreGraphics
import DOM
import Foundation
import Graphics

/// The selected label and preferred menu width are determined by the same
/// option list. Measure once when building the formatting tree for this style.
final class SelectControl {
    let label: String
    let widestLabel: Double
    let selectedLabelWidth: Double
    private let indicatorWidth: CGFloat
    private var indicator: CGImage?
    private var indicatorColor: Color?

    init(_ box: Box, engine: Engine) {
        if box.node.isListBox {
            label = ""
            indicatorWidth = 0
            let widest = box.children.reduce(0) { widest, row in
                max(widest, ceil(engine.textWidth(row.rowLabel, box: row)) + row.rowIndent + 4)
            }
            widestLabel = widest
            selectedLabelWidth = widest
            return
        }
        var widest = 0.0
        var selectedWidth = 0.0
        var selected: String?
        for option in box.node.options {
            let label = option.optionLabel
            let indent = option.optionGroup == nil ? 0 : ceil(box.fontSize)
            let width = ceil(engine.textWidth(label, box: box)) + indent
            if selected == nil && option.optionSelected {
                selected = label
                selectedWidth = width
            }
            widest = max(widest, width)
        }
        self.label = selected ?? ""
        widestLabel = widest
        selectedLabelWidth = selectedWidth
        let native =
            box["appearance"] != "none" && box["-webkit-appearance"] != "none"
            && box.node.isDropDownSelect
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
        guard let width = Int(exactly: ceil(scale) * 10), width > 0, width <= Int.max / 4 / width else {
            return nil
        }
        if indicator?.width != width || indicatorColor != color {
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
            indicatorColor = color
        }
        let centerX = bounds.maxX - indicatorWidth / 2
        let centerY = floor(bounds.midY * scale) / scale
        let rect = CGRect(x: centerX - 5, y: centerY - 5, width: 10, height: 10)
        return indicator.map { .image($0, rect.snapped(to: scale)) }
    }
}
