import CSS
import CoreText
import Foundation

/// One axis of a variable font.
struct VariationAxis {
    let tag: String
    let identifier: NSNumber
    let range: ClosedRange<Double>
    let initial: Double

    static func all(of font: CTFont) -> [VariationAxis] {
        guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] else { return [] }
        return axes.compactMap { axis in
            guard let identifier = axis[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                let minimum = (axis[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                let maximum = (axis[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue,
                let initial = (axis[kCTFontVariationAxisDefaultValueKey] as? NSNumber)?.doubleValue,
                minimum <= maximum
            else { return nil }
            let code = identifier.uint32Value
            let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
            return VariationAxis(
                tag: String(decoding: bytes, as: UTF8.self),
                identifier: identifier,
                range: minimum...maximum,
                initial: initial
            )
        }
    }

    /// Whether the axis uses the scale of `font-weight` or `font-width`. Some Apple fonts do not.
    var usesCSSUnits: Bool {
        range.contains(tag == "wdth" ? CSSFontWidth.normal : CSSFontWeight.normal)
    }

    /// Core Text ignores an optical size that equals the default and takes the point size instead. The
    /// smallest useful step away from the default selects the same outlines.
    fileprivate func explicitOpticalSize(_ value: Double) -> Double {
        guard value == initial, range.lowerBound < range.upperBound else { return value }
        let step = (range.upperBound - range.lowerBound) / 10_000
        return value + step <= range.upperBound ? value + step : value - step
    }
}

/// CSS Fonts 4 §7.2. Coordinates by tag, set from the lowest to the highest precedence.
struct FontVariations {
    private var values: [String: Double] = [:]

    var rawValues: [String: Double] { values }

    mutating func set(_ tag: String, to value: Double) { values[tag] = value }

    mutating func set(_ settings: [CSSFontSetting]) {
        for setting in settings { values[setting.tag] = setting.value }
    }

    /// The coordinate that a font with these axes uses.
    func value(_ tag: String, in axes: [VariationAxis]) -> Double? {
        guard let axis = axes.first(where: { $0.tag == tag }), let value = values[tag] else { return nil }
        return min(axis.range.upperBound, max(axis.range.lowerBound, value))
    }

    /// The font at these coordinates, or nil if it has none of the axes.
    func font(
        _ descriptor: CTFontDescriptor,
        axes: [VariationAxis],
        size: CGFloat,
        hasOpticalSizing: Bool
    ) -> CTFont? {
        var coordinates: [NSNumber: Double] = [:]
        for axis in axes {
            if axis.tag == "opsz" {
                guard let value = value(axis.tag, in: axes) ?? (hasOpticalSizing ? nil : axis.initial) else {
                    continue
                }
                coordinates[axis.identifier] = axis.explicitOpticalSize(value)
            } else if let value = value(axis.tag, in: axes) {
                coordinates[axis.identifier] = value
            }
        }
        guard !coordinates.isEmpty else { return nil }
        let adjusted = CTFontDescriptorCreateCopyWithAttributes(
            descriptor,
            [kCTFontVariationAttribute: coordinates] as CFDictionary
        )
        return CTFontCreateWithFontDescriptor(adjusted, size, nil)
    }
}
