import AppKit

/// Text sizes and weights in the system font. Line height is 1.3 everywhere.
public enum TextStyle: Sendable, CaseIterable {
    case title, heading, body, bodyStrong, label, labelStrong, caption, captionStrong, compact, compactStrong,
        large, subheading

    public var size: CGFloat {
        switch self {
        case .title: 28
        case .heading: 15
        case .large: 14
        case .subheading: 13.5
        case .body, .bodyStrong: 13
        case .compact, .compactStrong: 12.5
        case .label, .labelStrong: 12
        case .caption, .captionStrong: 11.5
        }
    }

    public var weight: NSFont.Weight {
        switch self {
        case .title, .heading, .subheading, .labelStrong, .captionStrong: .semibold
        case .bodyStrong, .compactStrong: .medium
        case .body, .label, .caption, .compact, .large: .regular
        }
    }

    /// Extra space between letters, in points.
    public var tracking: CGFloat { self == .title ? -0.01 * size : 0 }

    public var lineHeight: CGFloat { size * 1.3 }

    public var font: NSFont { .systemFont(ofSize: size, weight: weight) }
}
