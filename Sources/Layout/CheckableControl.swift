import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

extension Box {
    /// CSS Color Adjustment 1 §2.2: resolves whether native control chrome uses
    /// dark-scheme defaults, matching `PaintPass.canvasBaseColor()`.
    var usesDarkControlScheme: Bool {
        let schemes = splitWhitespace(style.effectiveColorScheme ?? "").map(ColorSchemeKeyword.init)
        guard schemes.contains(.dark) else { return false }
        if !schemes.contains(.light) { return true }
        return color.relativeLuminance > 0.35
    }

    // Author sizing on one axis does not establish an aspect ratio for the other.
    var nativeCheckable: Node.CheckableType? {
        guard let type = node.checkableType, appearanceKind != .none,
            webkitAppearanceKind != .none
        else { return nil }
        return type
    }

    func paintCheckable(_ type: Node.CheckableType, in bounds: CGRect, commands: inout [DrawCommand]) {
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
                : (isDark ? Color(0.62, 0.62, 0.62, 1) : Color(0.46, 0.46, 0.46, 1))
        let paper =
            isDark
            ? Color(Float(0x2B) / 255, Float(0x2B) / 255, Float(0x2B) / 255, 1)
            : Color(repeating: 1)
        let corner = type == .radio ? radius : side / 5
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
        // Keep the backing under the rim, but pull it away from the
        // antialiased outer edge as in Chromium's PaintCheckboxRadioCommon.
        let border = min(1, radius)
        let inset = type == .radio ? border / 5 : 0
        commands.append(.fill(rect.insetBy(dx: inset, dy: inset), paper, radius: corner))
        commands.append(.stroke(rect, ink, width: border, radius: corner))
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
