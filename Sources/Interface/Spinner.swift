import AppKit

public struct SpinnerAppearance: Hashable, Sendable {
    public let track, arc: RGBA
}

public enum SpinnerStyle {
    public static let lineWidth: CGFloat = 2

    public static func resolve(_ theme: Theme) -> SpinnerAppearance {
        SpinnerAppearance(track: theme.palette.border, arc: theme.palette.accent)
    }
}

/// A ring with a turning quarter arc, shown while something loads.
public final class Spinner: KitView {
    public var side: CGFloat {
        didSet {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// Whether the arc turns. A still spinner shows the arc at the top.
    public var isAnimating = true {
        didSet { updateAnimation() }
    }

    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()

    public init(side: CGFloat = 12) {
        self.side = side
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        for shape in [track, arc] {
            shape.fillColor = nil
            shape.lineWidth = SpinnerStyle.lineWidth
            layer?.addSublayer(shape)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Loading")
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let box = NSRect(
            x: ((bounds.width - side) / 2).rounded(),
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
        let radius = (side - SpinnerStyle.lineWidth) / 2
        let center = CGPoint(x: side / 2, y: side / 2)
        track.frame = box
        arc.frame = box
        track.path = CGPath(
            ellipseIn: CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: 2 * radius,
                height: 2 * radius
            ),
            transform: nil
        )
        // The top quarter, in a layer whose y axis points up.
        let quarter = CGMutablePath()
        quarter.addArc(
            center: center,
            radius: radius,
            startAngle: .pi / 4,
            endAngle: 3 * .pi / 4,
            clockwise: false
        )
        arc.path = quarter
        CATransaction.commit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    private func updateAnimation() {
        let key = "turn"
        let turns =
            isAnimating && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard turns else {
            arc.removeAnimation(forKey: key)
            return
        }
        guard arc.animation(forKey: key) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = 0.8
        turn.repeatCount = .infinity
        arc.add(turn, forKey: key)
    }

    public override func refresh() { apply(SpinnerStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: SpinnerAppearance) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.strokeColor = appearance.track.cgColor
        arc.strokeColor = appearance.arc.cgColor
        CATransaction.commit()
    }
}
