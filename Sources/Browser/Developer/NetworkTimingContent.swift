import AppKit
import Interface

/// The start and the whole of a request, its parts as bars, and a sentence about them.
@MainActor
final class NetworkTimingContent: KitView, HeightForWidth {
    static let paddingX = Space.x14
    static let paddingY = Space.x12
    static let gap = Space.x6
    private static let headingBottom = Space.x4
    private static let noteTop = Space.x8

    let started = Label(style: .label)
    let total = Label(style: .label)
    let phases = PhaseBars(label: "Parts of the request")
    let note = WrappedLabel(style: .label)

    init() {
        super.init(frame: .zero)
        total.fontOverride = PhaseBarsStyle.numberFont
        started.setAccessibilityIdentifier("network-timing-start")
        total.setAccessibilityIdentifier("network-timing-total")
        phases.setAccessibilityIdentifier("network-timing-phases")
        note.setAccessibilityIdentifier("network-timing-note")
        for view in [started, total, phases, note] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }

    func show(_ request: NetworkRequest) {
        started.text = NetworkDetail.timingStart(of: request)
        total.text = NetworkDetail.timingTotal(of: request)
        total.isHidden = total.text.isEmpty
        phases.phases = NetworkDetail.phases(for: request)
        phases.isHidden = phases.phases.isEmpty
        note.text = NetworkDetail.timingNote(for: request)
        (superview as? ScrollPane)?.contentChanged()
        needsLayout = true
    }

    /// The parts assistive technology meets, in reading order.
    var parts: [NSView] { [started, total, phases, note].filter { !$0.isHidden } }

    private var headingHeight: CGFloat { CodeText.lineHeight + Self.headingBottom }

    private func noteHeight(in width: CGFloat) -> CGFloat {
        note.size(forWidth: max(0, width - 2 * Self.paddingX) + 2 * Label.inset).height
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let bars = phases.isHidden ? 0 : Self.gap + phases.height(forWidth: width)
        return 2 * Self.paddingY + headingHeight + bars + Self.gap + Self.noteTop + noteHeight(in: width)
    }

    override func layout() {
        super.layout()
        let inner = max(0, bounds.width - 2 * Self.paddingX)
        var y = Self.paddingY
        // The whole is at the trailing edge; the start gives way to it.
        let totalWidth = total.isHidden ? 0 : min(total.textWidth, inner)
        func place(_ label: Label, x: CGFloat, width: CGFloat) {
            let size = label.fittingSize
            label.frame = NSRect(
                x: x - Label.inset,
                y: y + ((CodeText.lineHeight - size.height) / 2).rounded(.down),
                width: width + 2 * Label.inset,
                height: size.height
            )
        }
        place(total, x: Self.paddingX + inner - totalWidth, width: totalWidth)
        place(
            started,
            x: Self.paddingX,
            width: max(0, min(started.textWidth, inner - totalWidth - (totalWidth > 0 ? Space.x12 : 0)))
        )
        y += headingHeight
        if !phases.isHidden {
            let height = phases.height(forWidth: inner)
            phases.frame = NSRect(x: Self.paddingX, y: y + Self.gap, width: inner, height: height)
            y += Self.gap + height
        }
        note.frame = NSRect(
            x: Self.paddingX - Label.inset,
            y: y + Self.gap + Self.noteTop,
            width: inner + 2 * Label.inset,
            height: noteHeight(in: bounds.width)
        )
    }

    override var isFlipped: Bool { true }

    override func refresh() {
        let palette = interfaceTheme.palette
        started.ink = palette.text2
        total.ink = palette.text
        note.ink = palette.text2
    }
}
