import AppKit

public struct SeparatorAppearance: Hashable, Sendable {
    public let fill: RGBA
}

public enum SeparatorStyle {
    public static let thickness: CGFloat = 1

    public static func resolve(_ theme: Theme) -> SeparatorAppearance {
        SeparatorAppearance(fill: theme.palette.border)
    }
}

/// A one-point rule between regions.
public final class Separator: KitView {
    public enum Axis: Sendable { case horizontal, vertical }

    public let axis: Axis

    public init(_ axis: Axis = .horizontal) {
        self.axis = axis
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    public override var intrinsicContentSize: NSSize {
        switch axis {
        case .horizontal: NSSize(width: NSView.noIntrinsicMetric, height: SeparatorStyle.thickness)
        case .vertical: NSSize(width: SeparatorStyle.thickness, height: NSView.noIntrinsicMetric)
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override func refresh() { apply(SeparatorStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: SeparatorAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
    }
}
