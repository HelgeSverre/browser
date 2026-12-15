import CoreText
import Foundation

/// Measurement, line breaking and painting must use the same shaping settings.
package func attributedText(
    _ text: String, font: CTFont, spacing: Double, color: CGColor? = nil
) -> NSAttributedString {
    var attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
    // An explicit zero kern disables the font's own pair adjustments.
    if spacing != 0 { attributes[.init(kCTTrackingAttributeName as String)] = spacing }
    if let color { attributes[.init(kCTForegroundColorAttributeName as String)] = color }
    return NSAttributedString(string: text, attributes: attributes)
}
