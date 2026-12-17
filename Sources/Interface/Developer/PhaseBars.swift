import AppKit

/// One part of a stretch of time, drawn as a bar on a track that stands for the whole stretch.
public struct Phase: Hashable, Sendable {
    public enum Tone: Sendable, CaseIterable {
        /// A part with no meaning of its own, in a quiet colour.
        case neutral
        /// The accent, lighter: a wait.
        case light
        /// The accent: what the wait was for.
        case solid
    }

    public var label: String
    /// Where the part starts and how long it is, as shares of the track from 0 to 1.
    public var start, length: Double
    public var tone: Tone
    /// Text after the track, such as how long the part took.
    public var trailing: String
    /// A part that did not happen: it has no bar and its texts are quiet.
    public var isSkipped: Bool

    public init(
        _ label: String,
        start: Double,
        length: Double,
        tone: Tone = .neutral,
        trailing: String,
        isSkipped: Bool = false
    ) {
        self.label = label
        self.start = start
        self.length = length
        self.tone = tone
        self.trailing = trailing
        self.isSkipped = isSkipped
    }
}

public struct PhaseAppearance: Hashable, Sendable {
    public let ink, track, bar: RGBA
}

public enum PhaseBarsStyle {
    public static let labelWidth: CGFloat = 132
    public static let trailingWidth: CGFloat = 56
    public static let gap = Space.x12
    public static let rowHeight = CodeText.lineHeight
    public static let rowGap = Space.x6
    public static let trackHeight: CGFloat = 10
    public static let radius = Radius.dot
    public static let text = TextStyle.label
    /// The least share of the track a part that happened takes, so that the shortest still shows.
    public static let minimumLength = 0.02
    public static var numberFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: text.size, weight: text.weight)
    }

    public static func resolve(_ phase: Phase, _ theme: Theme) -> PhaseAppearance {
        let palette = theme.palette
        let bar: RGBA =
            switch phase.tone {
            case .neutral: palette.text3
            case .light: palette.accent.withAlpha(DataTableStyle.waitAlpha)
            case .solid: palette.accent
            }
        return PhaseAppearance(
            ink: phase.isSkipped ? palette.text3 : palette.text,
            track: palette.rule,
            bar: phase.isSkipped ? .clear : bar
        )
    }

    /// Where a part's bar goes on a track `width` wide: its start and its end, in whole points.
    /// A skipped part has no width.
    public static func bar(of phase: Phase, in width: CGFloat) -> Range<CGFloat> {
        let start = min(max(phase.start, 0), 1)
        guard !phase.isSkipped else {
            let x = (CGFloat(start) * width).rounded()
            return x..<x
        }
        let length = min(max(phase.length, minimumLength), 1)
        let from = (CGFloat(min(start, 1 - length)) * width).rounded()
        return from..<max(from, (CGFloat(min(start, 1 - length) + length) * width).rounded())
    }

    public static func height(forRows count: Int) -> CGFloat {
        CGFloat(count) * rowHeight + CGFloat(max(0, count - 1)) * rowGap
    }
}

/// The parts of a stretch of time, one under the other: a name, a bar on a track and a text.
/// To assistive technology it is a list of texts, each named by its part and holding its text.
public final class PhaseBars: KitView, HeightForWidth {
    public var phases: [Phase] {
        didSet { if phases != oldValue { rebuild() } }
    }

    /// The name of the list, read by assistive technology.
    public var label: String

    private var rows: [Row] = []

    public init(_ phases: [Phase] = [], label: String) {
        self.phases = phases
        self.label = label
        super.init(frame: .zero)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    private func rebuild() {
        for row in rows { row.removeFromSuperview() }
        rows = phases.indices.map { index in
            let row = Row(phases[index], index: index)
            addSubview(row)
            return row
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public func height(forWidth width: CGFloat) -> CGFloat { PhaseBarsStyle.height(forRows: rows.count) }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: PhaseBarsStyle.height(forRows: rows.count))
    }

    public override func layout() {
        super.layout()
        let style = PhaseBarsStyle.self
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(
                x: 0,
                y: CGFloat(index) * (style.rowHeight + style.rowGap),
                width: bounds.width,
                height: style.rowHeight
            )
        }
    }

    /// Where a part's track and bar are shown in the view's coordinates.
    public func frames(ofPhase index: Int) -> (track: NSRect, bar: NSRect)? {
        layoutSubtreeIfNeeded()
        guard rows.indices.contains(index) else { return nil }
        let row = rows[index]
        row.layoutSubtreeIfNeeded()
        return (convert(row.track.frame, from: row), convert(row.bar.frame, from: row.track))
    }

    public override func refresh() {
        let theme = interfaceTheme
        for row in rows { row.apply(PhaseBarsStyle.resolve(row.phase, theme)) }
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .list }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityChildren() -> [Any]? { rows }

    final class Row: NSView {
        let phase: Phase
        let index: Int
        let track = NSView()
        let bar = NSView()
        private let name = Label(style: PhaseBarsStyle.text)
        private let trailing = Label(style: PhaseBarsStyle.text)

        init(_ phase: Phase, index: Int) {
            self.phase = phase
            self.index = index
            super.init(frame: .zero)
            name.text = phase.label
            trailing.text = phase.trailing
            trailing.fontOverride = PhaseBarsStyle.numberFont
            for label in [name, trailing] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            for view in [track, bar] {
                view.wantsLayer = true
                view.layer?.cornerRadius = PhaseBarsStyle.radius
                view.setAccessibilityElement(false)
            }
            track.addSubview(bar)
            for view in [name, track, trailing] as [NSView] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = PhaseBarsStyle.self
            name.place(textX: 0, width: style.labelWidth, parentHeight: bounds.height)
            let trackX = style.labelWidth + style.gap
            let trackWidth = max(0, bounds.width - trackX - style.gap - style.trailingWidth)
            track.frame = NSRect(
                x: trackX,
                y: ((bounds.height - style.trackHeight) / 2).rounded(),
                width: trackWidth,
                height: style.trackHeight
            )
            let span = style.bar(of: phase, in: trackWidth)
            bar.frame = NSRect(
                x: span.lowerBound,
                y: 0,
                width: span.upperBound - span.lowerBound,
                height: style.trackHeight
            )
            // The text ends at the trailing edge.
            let width = min(trailing.textWidth, style.trailingWidth)
            trailing.place(textX: bounds.width - width, width: width, parentHeight: bounds.height)
        }

        func apply(_ appearance: PhaseAppearance) {
            name.ink = appearance.ink
            trailing.ink = appearance.ink
            track.layer?.backgroundColor = appearance.track.cgColor
            bar.layer?.backgroundColor = appearance.bar.cgColor
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityLabel() -> String? { phase.label }
        override func accessibilityValue() -> Any? { phase.trailing }
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "\(index)") ?? ""
        }
    }
}
