import AppKit

/// A layer-backed view whose look is set by `refresh()`, which AppKit calls through `updateLayer()`.
public class KitView: NSView, ThemeFollowing {
    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var wantsUpdateLayer: Bool { true }
    public override func updateLayer() { refresh() }

    /// Resolves the style for the current state and theme and applies it. Tests may call it directly.
    public func refresh() {}

    public func themeDidChange() { needsDisplay = true }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        needsDisplay = true
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    public override var fittingSize: NSSize { intrinsicContentSize }
}
