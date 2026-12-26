import CoreGraphics
import DOM
import Graphics

extension Box {
    var isColorInput: Bool {
        node.namespace == .html && node.tag == "input" && node.inputType == "color"
    }

    var usesNativeColor: Bool {
        isColorInput && self["appearance"].lowercased() != "none"
            && self["-webkit-appearance"].lowercased() != "none"
    }

    /// Parses an HTML `<input type="color">` simple color string (`#rrggbb`),
    /// falling back to opaque black per HTML §4.10.5.1.14.
    var colorInputValue: Color {
        Self.parseSimpleColor(node.controlValue)
    }

    static func parseSimpleColor(_ raw: String) -> Color {
        let bytes = Array(raw.utf8)
        guard bytes.count == 7, bytes[0] == UInt8(ascii: "#"),
            let r = hexByte(bytes[1], bytes[2]),
            let g = hexByte(bytes[3], bytes[4]),
            let b = hexByte(bytes[5], bytes[6])
        else { return Color(0, 0, 0, 1) }
        return Color(Float(r) / 255, Float(g) / 255, Float(b) / 255, 1)
    }

    private static func hexByte(_ high: UInt8, _ low: UInt8) -> UInt8? {
        guard let hi = hexNibble(high), let lo = hexNibble(low) else { return nil }
        return (hi << 4) | lo
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    func paintColorInput(in bounds: CGRect, commands: inout [DrawCommand]) {
        guard usesNativeColor, bounds.width > 0, bounds.height > 0 else { return }
        let isDark = usesDarkControlScheme
        let opacity: Float = node.isDisabledFormControl ? 0.5 : 1.0
        var fill = colorInputValue
        fill.w = opacity
        let inset = min(2.0, min(bounds.width, bounds.height) * 0.25)
        let swatch = bounds.insetBy(dx: inset, dy: inset)
        guard swatch.width > 0, swatch.height > 0 else { return }
        let corner = min(1.0, min(swatch.width, swatch.height) * 0.25)
        let borderWidth = min(1.0, min(swatch.width, swatch.height) * 0.5)
        let border =
            isDark
            ? Color(0.55, 0.55, 0.55, opacity)
            : Color(0.46, 0.46, 0.46, opacity)
        commands.append(.fill(swatch, fill, radius: corner))
        commands.append(.stroke(swatch, border, width: borderWidth, radius: corner))
    }
}
