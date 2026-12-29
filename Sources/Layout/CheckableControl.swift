import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

extension Box {
    var usesDarkControlScheme: Bool { style.usesDarkColorScheme }

    // Author sizing on one axis does not establish an aspect ratio for the other.
    var nativeCheckable: Node.CheckableType? {
        guard let type = node.checkableType, appearanceKind != .none,
            webkitAppearanceKind != .none
        else { return nil }
        return type
    }

    func paintCheckable(
        _ type: Node.CheckableType,
        in bounds: CGRect,
        rasters: CheckableRasters? = nil,
        surface: Color? = nil,
        commands: inout [DrawCommand]
    ) {
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let radius = side / 2
        let rect = CGRect(x: bounds.midX - radius, y: bounds.midY - radius, width: side, height: side)
        let mixed = type == .checkbox && node.inputIndeterminate
        let marked = node.inputChecked || mixed
        let isDark = usesDarkControlScheme
        let ink =
            node.isDisabledFormControl
            ? (isDark ? Color(0.45, 0.45, 0.45, 1) : Color(0.75, 0.75, 0.75, 1))
            : marked
                ? controlAccent
                : CSSSystemColor.buttonBorder.rgba(isDark: isDark)
        let paper = CSSSystemColor.field.rgba(isDark: isDark)
        // The native checkbox has a fixed corner on the stroke centerline. Only
        // radio buttons grow their corner radius with the control.
        let corner = type == .radio ? radius : min(2, radius)
        if type == .checkbox, marked {
            commands.append(.fill(rect, ink, radius: corner))
            let useDarkMark = !node.isDisabledFormControl && ink.relativeLuminance > 0.35
            if mixed {
                let bar = rect.insetBy(dx: side / 5, dy: side * 0.42)
                let markColor = useDarkMark ? Color(0, 0, 0, 1) : paper
                commands.append(.fill(bar, markColor, radius: bar.height / 2))
            } else if let mark = useDarkMark ? Self.darkCheckmark : Self.lightCheckmark {
                commands.append(.image(mark, rect))
            }
            return
        }
        // Pull the backing away from the antialiased outer edge of the rim.
        let border = min(1, radius)
        let inset = border / 5
        if !marked,
            let image = rasters?.image(
                in: rect,
                corner: corner,
                inset: inset,
                ink: ink,
                paper: paper,
                surface: surface
            )
        {
            commands.append(.image(image, rect))
        } else {
            commands.append(.fill(rect.insetBy(dx: inset, dy: inset), paper, radius: corner))
            commands.append(.stroke(rect, ink, width: border, radius: min(radius, corner + border / 2)))
        }
        if marked {
            let dot = rect.insetBy(dx: radius / 2, dy: radius / 2)
            commands.append(.fill(dot, ink, radius: radius / 2))
        }
    }

    private static let lightCheckmark = makeCheckmark(gray: 1)
    private static let darkCheckmark = makeCheckmark(gray: 0)

    private static func makeCheckmark(gray: CGFloat) -> CGImage? {
        guard
            let context = CGContext(
                data: nil,
                width: 64,
                height: 64,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        context.setStrokeColor(gray: gray, alpha: 1)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(9)
        context.move(to: CGPoint(x: 14, y: 32))
        context.addLine(to: CGPoint(x: 27, y: 18))
        context.addLine(to: CGPoint(x: 50, y: 46))
        context.strokePath()
        return context.makeImage()
    }
}

extension Color {
    /// WCAG 2.1 relative luminance of an opaque sRGB color in `0...1`.
    var relativeLuminance: Float {
        func linearize(_ channel: Float) -> Float {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(x) + 0.7152 * linearize(y) + 0.0722 * linearize(z)
    }
}
