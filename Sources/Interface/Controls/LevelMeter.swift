import AppKit

public struct LevelMeterAppearance: Hashable, Sendable {
    public let track, fill: RGBA
}

public enum LevelMeterStyle {
    public static let height: CGFloat = 4
    public static let radius: CGFloat = 2

    public static func resolve(_ theme: Theme) -> LevelMeterAppearance {
        LevelMeterAppearance(track: theme.palette.track, fill: theme.hue(.green).solid)
    }
}

/// A thin bar that shows a level between nothing and full, such as the input of a microphone.
public final class LevelMeter: KitView {
    /// The level from 0 to 1. A value outside is held to the nearest end.
    public var level: Double {
        didSet {
            level = Self.clamped(level)
            if level != oldValue { needsLayout = true }
        }
    }

    /// What the meter measures, read by assistive technology.
    public var label: String

    private let bar = NSView()

    public init(label: String = "Input level", level: Double = 0) {
        self.label = label
        self.level = Self.clamped(level)
        super.init(frame: .zero)
        bar.wantsLayer = true
        addSubview(bar)
    }

    private static func clamped(_ level: Double) -> Double {
        level.isNaN ? 0 : min(max(level, 0), 1)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: LevelMeterStyle.height)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where the filled part is drawn, for a test.
    public var barFrame: NSRect {
        NSRect(x: 0, y: 0, width: (bounds.width * level).rounded(), height: bounds.height)
    }

    public override func layout() {
        super.layout()
        // A level follows its source at once; an animated bar would lag behind it.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.frame = barFrame
        CATransaction.commit()
    }

    public override func refresh() { apply(LevelMeterStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: LevelMeterAppearance) {
        layer?.backgroundColor = appearance.track.cgColor
        layer?.cornerRadius = LevelMeterStyle.radius
        bar.layer?.backgroundColor = appearance.fill.cgColor
        bar.layer?.cornerRadius = LevelMeterStyle.radius
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { level }
    public override func accessibilityMinValue() -> Any? { 0.0 }
    public override func accessibilityMaxValue() -> Any? { 1.0 }
    public override func accessibilityChildren() -> [Any]? { [] }
}
