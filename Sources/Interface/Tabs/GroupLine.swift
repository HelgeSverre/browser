import AppKit

public struct GroupLineAppearance: Hashable, Sendable {
    public let fill: RGBA
}

public enum GroupLineStyle {
    public static let thickness: CGFloat = 2

    public static func resolve(_ hue: Hue, _ theme: Theme) -> GroupLineAppearance {
        GroupLineAppearance(fill: theme.hue(hue).line)
    }
}

/// The line drawn under a run of items that belong together.
public final class GroupLine: KitView {
    public var hue: Hue {
        didSet { needsDisplay = true }
    }

    public init(hue: Hue) {
        self.hue = hue
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: GroupLineStyle.thickness)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override func refresh() { apply(GroupLineStyle.resolve(hue, interfaceTheme)) }

    public func apply(_ appearance: GroupLineAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
    }
}
