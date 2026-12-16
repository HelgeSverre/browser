import AppKit

public struct SliderAppearance: Hashable, Sendable {
    /// The whole track, and the part of it before the thumb.
    public let track, fill: RGBA
    public let thumb, thumbRing: RGBA
    public let glow: RGBA?
}

public enum SliderStyle {
    public static let width: CGFloat = 180
    public static let height: CGFloat = 18
    public static let trackHeight = Space.x4
    public static let thumb: CGFloat = 18
    /// Width of the ring drawn outside the thumb.
    public static let ringWidth: CGFloat = 1

    public static func resolve(_ interaction: InteractionOverride, _ theme: Theme) -> SliderAppearance {
        let palette = theme.palette
        if interaction.contains(.disabled) {
            return SliderAppearance(
                track: palette.border,
                fill: palette.disabled,
                thumb: RGBA.white.mixed(with: palette.window, amount: 0.4),
                thumbRing: palette.disabled,
                glow: nil
            )
        }
        let active = !interaction.isDisjoint(with: [.hovered, .pressed])
        return SliderAppearance(
            track: palette.track,
            fill: palette.accent,
            // The thumb is white in both schemes, as the design draws it.
            thumb: .white,
            thumbRing: active ? palette.text2 : palette.text3,
            glow: interaction.contains(.focused) ? palette.glow : nil
        )
    }
}

/// A slider for a value in a range.
public final class Slider: KitControl {
    public var range: ClosedRange<Double> {
        didSet { value = clamped(value) }
    }

    public var value: Double {
        didSet {
            needsLayout = true
            needsDisplay = true
        }
    }

    /// The distance between values the slider can take, and the amount an arrow key moves it.
    /// When nil the slider is continuous and an arrow key moves it a twentieth of the range.
    public var step: Double?

    /// The name of the setting, read by assistive technology.
    public var label: String

    /// Called while the user moves the thumb.
    public var onChange: ((Double) -> Void)?

    private let track = NSView()
    private let fill = NSView()
    private let thumb = NSView()

    public init(label: String, value: Double = 0, in range: ClosedRange<Double> = 0...1, step: Double? = nil)
    {
        self.label = label
        self.range = range
        self.step = step
        self.value = min(max(value, range.lowerBound), range.upperBound)
        super.init(frame: .zero)
        for view in [track, fill, thumb] {
            view.wantsLayer = true
            addSubview(view)
        }
    }

    private func clamped(_ value: Double) -> Double {
        var value = min(max(value, range.lowerBound), range.upperBound)
        if let step, step > 0 {
            value = range.lowerBound + ((value - range.lowerBound) / step).rounded() * step
            value = min(value, range.upperBound)
        }
        return value
    }

    /// Where the value lies in the range, from 0 to 1.
    public var fraction: Double {
        let span = range.upperBound - range.lowerBound
        return span > 0 ? (value - range.lowerBound) / span : 0
    }

    /// Sets the value as the user would, telling the owner when it changed.
    public func setValueFromUser(_ newValue: Double) {
        let next = clamped(newValue)
        guard isEnabled, next != value else { return }
        value = next
        onChange?(next)
        if let action { NSApplication.shared.sendAction(action, to: target, from: self) }
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: SliderStyle.width, height: SliderStyle.height)
    }

    /// The thumb's centre moves between half a thumb from each end, so the thumb stays inside.
    private var thumbCenter: CGFloat {
        let half = SliderStyle.thumb / 2
        return half + CGFloat(fraction) * max(0, bounds.width - SliderStyle.thumb)
    }

    private var thumbFrame: NSRect {
        let side = SliderStyle.thumb + 2 * SliderStyle.ringWidth
        return NSRect(
            x: (thumbCenter - side / 2).rounded(),
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
    }

    public override func layout() {
        super.layout()
        let height = SliderStyle.trackHeight
        let y = ((bounds.height - height) / 2).rounded()
        track.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
        fill.frame = NSRect(x: 0, y: y, width: thumbCenter.rounded(), height: height)
        thumb.frame = thumbFrame
    }

    public override func refresh() { apply(SliderStyle.resolve(interaction, interfaceTheme)) }

    public func apply(_ appearance: SliderAppearance) {
        track.layer?.backgroundColor = appearance.track.cgColor
        track.layer?.cornerRadius = SliderStyle.trackHeight / 2
        fill.layer?.backgroundColor = appearance.fill.cgColor
        fill.layer?.cornerRadius = SliderStyle.trackHeight / 2
        thumb.layer?.backgroundColor = appearance.thumb.cgColor
        thumb.layer?.cornerRadius = thumbFrame.width / 2
        thumb.layer?.borderWidth = SliderStyle.ringWidth
        thumb.layer?.borderColor = appearance.thumbRing.cgColor
        setGlow(appearance.glow, cornerRadius: thumbFrame.width / 2, around: thumbFrame)
    }

    // MARK: Pointer and keys

    private func follow(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let travel = bounds.width - SliderStyle.thumb
        guard travel > 0 else { return }
        let fraction = Double(min(max((x - SliderStyle.thumb / 2) / travel, 0), 1))
        setValueFromUser(range.lowerBound + fraction * (range.upperBound - range.lowerBound))
    }

    public override func mouseDown(with event: NSEvent) {
        tooltip.hide()
        guard isEnabled else { return }
        liveInteraction.insert(.pressed)
        follow(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        if liveInteraction.contains(.pressed) { follow(event) }
    }

    public override func mouseUp(with event: NSEvent) { liveInteraction.remove(.pressed) }

    private var keyStep: Double { step ?? (range.upperBound - range.lowerBound) / 20 }

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 125: setValueFromUser(value - keyStep)
        case 124, 126: setValueFromUser(value + keyStep)
        default: super.keyDown(with: event)
        }
    }

    // A slider is moved, not pressed.
    public override func performPress() {}

    public override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { value }
    public override func accessibilityMinValue() -> Any? { range.lowerBound }
    public override func accessibilityMaxValue() -> Any? { range.upperBound }
    public override func accessibilityPerformPress() -> Bool { false }

    public override func accessibilityPerformIncrement() -> Bool {
        setValueFromUser(value + keyStep)
        return isEnabled
    }

    public override func accessibilityPerformDecrement() -> Bool {
        setValueFromUser(value - keyStep)
        return isEnabled
    }
}
