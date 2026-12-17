import AppKit
import Interface

/// One scheme's half of a board. Views are placed from the top down with a running cursor.
final class Canvas: NSView {
    static let margin: CGFloat = 28

    private(set) var cursor: CGFloat = Canvas.margin
    private(set) var probes: [Probe] = []

    override var isFlipped: Bool { true }

    var contentWidth: CGFloat { bounds.width - 2 * Canvas.margin }

    func space(_ amount: CGFloat) { cursor += amount }

    func title(_ text: String) {
        add(Label(text, style: .heading), below: 16)
    }

    func section(_ text: String) {
        add(Label(text, style: .labelStrong, tone: .tertiary), below: 8)
    }

    func note(_ text: String) {
        add(Label(text, style: .label, tone: .secondary), below: 8)
    }

    private func add(_ label: Label, below gap: CGFloat) {
        let size = label.fittingSize
        label.frame = NSRect(x: Canvas.margin - 2, y: cursor, width: size.width, height: size.height)
        addSubview(label)
        cursor += size.height + gap
    }

    /// Places views in a row, centred on the tallest, with an optional caption under each.
    /// A view with a frame size keeps it; any other takes its fitting size.
    func row(_ views: [NSView], gap: CGFloat = 10, captions: [String] = [], below: CGFloat = 20) {
        for view in views where view.frame.size == .zero { view.setFrameSize(view.fittingSize) }
        let height = views.map(\.frame.height).max() ?? 0
        var x = Canvas.margin
        var captionHeight: CGFloat = 0
        for (index, view) in views.enumerated() {
            view.setFrameOrigin(NSPoint(x: x, y: cursor + ((height - view.frame.height) / 2).rounded()))
            addSubview(view)
            var width = view.frame.width
            if index < captions.count {
                let caption = Label(captions[index], style: .caption, tone: .tertiary)
                let size = caption.fittingSize
                caption.frame = NSRect(
                    x: x - 2,
                    y: cursor + height + 6,
                    width: size.width,
                    height: size.height
                )
                addSubview(caption)
                width = max(width, size.width - 4)
                captionHeight = size.height + 6
            }
            x += width + gap
        }
        cursor += height + captionHeight + below
    }

    /// Places a view at an explicit position without moving the cursor.
    func place(_ view: NSView, x: CGFloat, y: CGFloat) {
        if view.frame.size == .zero { view.setFrameSize(view.fittingSize) }
        view.setFrameOrigin(NSPoint(x: x, y: y))
        addSubview(view)
    }

    func probe(
        _ name: String,
        _ view: NSView,
        at offset: NSPoint,
        measuresSize: Bool = true,
        expect: @escaping (Theme) -> RGBA
    ) {
        probes.append(
            Probe(name: name, view: view, offset: offset, expected: expect, measuresSize: measuresSize)
        )
    }
}
