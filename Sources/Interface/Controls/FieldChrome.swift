import AppKit

public struct FieldChromeState: Hashable, Sendable {
    public var isFocused: Bool
    public var isInvalid: Bool
    public var isEnabled: Bool

    public init(isFocused: Bool = false, isInvalid: Bool = false, isEnabled: Bool = true) {
        self.isFocused = isFocused
        self.isInvalid = isInvalid
        self.isEnabled = isEnabled
    }
}

public struct FieldChromeAppearance: Hashable, Sendable {
    public let fill: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA
    /// The focus glow outside the edge.
    public let glow: RGBA?
}

public enum FieldChromeStyle {
    public static func resolve(_ state: FieldChromeState, _ theme: Theme) -> FieldChromeAppearance {
        let palette = theme.palette
        guard state.isEnabled else {
            return FieldChromeAppearance(fill: palette.field, outline: palette.border, glow: nil)
        }
        if state.isInvalid {
            return FieldChromeAppearance(
                fill: palette.field,
                outline: palette.danger,
                glow: state.isFocused ? palette.danger.withAlpha(palette.glow.alpha) : nil
            )
        }
        return FieldChromeAppearance(
            fill: palette.field,
            outline: state.isFocused ? palette.accent : palette.border,
            glow: state.isFocused ? palette.glow : nil
        )
    }
}

/// The container drawn behind an editable field: its fill, its ring and the glow while it has focus.
/// It takes no pointer events, so the field in front of it receives them.
public final class FieldChrome: KitView {
    public var radius: CGFloat {
        didSet { needsDisplay = true }
    }

    public var isFocused = false {
        didSet { if isFocused != oldValue { needsDisplay = true } }
    }

    public var isInvalid = false {
        didSet { if isInvalid != oldValue { needsDisplay = true } }
    }

    public var isEnabled = true {
        didSet { if isEnabled != oldValue { needsDisplay = true } }
    }

    private let glow = GlowView()

    public init(radius: CGFloat = Radius.control) {
        self.radius = radius
        super.init(frame: .zero)
        glow.isHidden = true
        addSubview(glow)
        setAccessibilityElement(false)
    }

    public var state: FieldChromeState {
        FieldChromeState(isFocused: isFocused, isInvalid: isInvalid, isEnabled: isEnabled)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        glow.frame = bounds.insetBy(dx: -focusGlowWidth, dy: -focusGlowWidth)
    }

    public override func refresh() { apply(FieldChromeStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: FieldChromeAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = radius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.outline.cgColor
        glow.isHidden = appearance.glow == nil
        glow.frame = bounds.insetBy(dx: -focusGlowWidth, dy: -focusGlowWidth)
        glow.layer?.cornerRadius = radius + focusGlowWidth
        glow.layer?.borderWidth = focusGlowWidth
        glow.layer?.borderColor = appearance.glow?.cgColor
    }
}

/// A borderless `NSTextField` that reports when it takes keyboard focus.
/// Shared by `TextField`, `CompactField`, and `PromptField`.
final class FocusReportingField: NSTextField {
    var onFocus: (() -> Void)?

    convenience init(font: NSFont, singleLine: Bool = true) {
        self.init(frame: .zero)
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        self.font = font
        if singleLine {
            cell?.usesSingleLineMode = true
            cell?.wraps = false
            cell?.isScrollable = true
        } else {
            maximumNumberOfLines = 0
            cell?.usesSingleLineMode = false
            cell?.wraps = true
            cell?.isScrollable = false
            cell?.lineBreakMode = .byWordWrapping
            allowsEditingTextAttributes = false
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocus?()
        return true
    }

    /// A system field is represented to assistive technology by its cell, so both are described.
    func mirrorAccessibility(label: String, help: String? = nil) {
        for element in [self, cell].compactMap({ $0 as (any NSAccessibilityProtocol)? }) {
            element.setAccessibilityLabel(label)
            if help != nil || element.accessibilityHelp() != nil {
                element.setAccessibilityHelp(help)
            }
        }
    }
}
