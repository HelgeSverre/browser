import AppKit

/// A stretch of a message's text in one colour. The text is shown exactly as given: nothing in it
/// is read as markup, as a link or as formatting.
public struct LogRun: Hashable, Sendable {
    public enum Tone: Sendable, CaseIterable {
        case primary, secondary, tertiary, string, number, keyword, error
    }

    public var text: String
    /// Nil takes the colour of the row the run is in.
    public var tone: Tone?

    public init(_ text: String, _ tone: Tone? = nil) {
        self.text = text
        self.tone = tone
    }
}

/// A line under a message: a frame of a stack, or a property of a value.
public struct LogLine: Hashable {
    public var runs: [LogRun]
    /// How many steps the line is set in beyond the first, as for a property of a property.
    public var depth: Int
    /// Set for a line that can be pressed, which the list then reports with this.
    public var id: AnyHashable?
    /// What the line is called in the action assistive technology is offered for pressing it.
    public var name: String?

    public init(_ runs: [LogRun], depth: Int = 0, id: AnyHashable? = nil, name: String? = nil) {
        self.runs = runs
        self.depth = depth
        self.id = id
        self.name = name
    }

    public var text: String { runs.map(\.text).joined() }
}

/// Whether the lines under a message show.
public enum LogDisclosure: Sendable, CaseIterable {
    case closed, open
}

/// One row of a `LogList`.
public struct LogEntry: Hashable {
    public enum Kind: Sendable, CaseIterable {
        /// Output with no mark.
        case plain
        case info, warning, error
        /// What the user typed, and what came back for it.
        case input, result

        /// The name of the kind as assistive technology reads it.
        public var name: String {
            switch self {
            case .plain: "Log"
            case .info: "Info"
            case .warning: "Warning"
            case .error: "Error"
            case .input: "Input"
            case .result: "Result"
            }
        }
    }

    public var id: AnyHashable
    /// The name by which automation finds the row.
    public var identifier: String?
    public var kind: Kind
    /// Replaces the kind's name for assistive technology, for a level the kinds do not tell apart.
    public var kindName: String?
    /// A short name of where the message came from, drawn in a chip before the text.
    public var chip: String?
    public var runs: [LogRun]
    /// How many times the message came in a row. More than one shows a badge after the text.
    public var count: Int
    /// The place in the source, drawn at the trailing edge.
    public var trailing: String?
    /// Lines under the text, such as a stack, that the row shows while it is open.
    public var lines: [LogLine]
    /// Nil leaves opening and closing to the list, which shows `lines` while the row is open. When
    /// set, the owner decides: the row shows this mark and whatever lines it is given, and a press
    /// is reported through `LogList.onToggle`.
    public var disclosure: LogDisclosure?

    public init(
        id: AnyHashable,
        identifier: String? = nil,
        kind: Kind = .plain,
        kindName: String? = nil,
        chip: String? = nil,
        runs: [LogRun],
        count: Int = 1,
        trailing: String? = nil,
        lines: [LogLine] = [],
        disclosure: LogDisclosure? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.kind = kind
        self.kindName = kindName
        self.chip = chip
        self.runs = runs
        self.count = count
        self.trailing = trailing
        self.lines = lines
        self.disclosure = disclosure
    }

    public var text: String { runs.map(\.text).joined() }

    /// What assistive technology reads for the row: its kind, where it came from, its text, how
    /// often it repeated and its place in the source.
    public var spokenLabel: String {
        let repeated = count > 1 ? "\(count) times" : nil
        return [kindName ?? kind.name, chip, text, repeated, trailing].compactMap { $0 }
            .joined(separator: ", ")
    }
}

public struct LogRowAppearance: Hashable, Sendable {
    /// The tint of the whole row, drawn over the list's fill.
    public let fill: RGBA
    public let ink: RGBA
    public let icon: Icon?
    public let iconInk: RGBA
    public let chipInk, chipOutline, badgeFill, badgeInk, trailing, rule: RGBA
}

public enum LogListStyle {
    public static let leading = Space.x10
    public static let trailing = Space.x12
    public static let vertical: CGFloat = 3
    public static let gap = Space.x8
    public static let icon: CGFloat = 14
    /// How far the icon sits below the top of the first line.
    public static let iconTop = Space.x2
    public static let ruleHeight: CGFloat = 1
    /// How far the lines under a message are set in from its text.
    public static let lineIndent = Space.x16
    public static let tagHeight: CGFloat = 16
    public static let chipPadding: CGFloat = 5
    public static let chipRadius = Radius.glyph
    public static var chipFont: NSFont { NSFont.systemFont(ofSize: 10.5, weight: .semibold) }
    public static let badgePadding = Space.x4
    public static let badgeRadius: CGFloat = 8
    public static var badgeFont: NSFont { NSFont.systemFont(ofSize: 10.5, weight: .bold) }
    /// The marks before a row that has lines under it, closed and open.
    public static let closedMark = "▸ "
    public static let openMark = "▾ "
    /// The height of a row whose text takes one line, with the rule under it.
    public static let rowHeight = 2 * vertical + CodeText.lineHeight + ruleHeight
    public static let emptyPadding = Space.x24
    public static let emptyGap = Space.x6
    public static let emptyWidth: CGFloat = 340
    public static var emptyTitleFont: NSFont { NSFont.systemFont(ofSize: 13, weight: .semibold) }

    /// The fill of the list behind its rows.
    public static func fill(_ theme: Theme) -> RGBA { theme.palette.page }

    public static func resolve(_ kind: LogEntry.Kind, _ theme: Theme) -> LogRowAppearance {
        let palette = theme.palette
        let fill: RGBA
        let ink: RGBA
        let icon: Icon?
        let iconInk: RGBA
        switch kind {
        case .plain: (fill, ink, icon, iconInk) = (.clear, palette.text, nil, palette.text3)
        case .info: (fill, ink, icon, iconInk) = (.clear, palette.text, .infoMark, palette.text3)
        case .warning:
            (fill, ink, icon, iconInk) = (palette.warningRow, palette.warning, .warningMark, palette.warning)
        case .error: (fill, ink, icon, iconInk) = (palette.errorRow, palette.error, .errorMark, palette.error)
        case .input: (fill, ink, icon, iconInk) = (.clear, palette.text, .chevronRight, palette.accent)
        case .result: (fill, ink, icon, iconInk) = (.clear, palette.text, .chevronLeft, palette.text3)
        }
        return LogRowAppearance(
            fill: fill,
            ink: ink,
            icon: icon,
            iconInk: iconInk,
            chipInk: palette.text2,
            chipOutline: palette.border,
            badgeFill: palette.hover,
            badgeInk: palette.text2,
            trailing: palette.text3,
            rule: palette.rule
        )
    }

    /// The colour of a run in a row whose own colour is `ink`.
    public static func ink(of tone: LogRun.Tone?, in ink: RGBA, _ theme: Theme) -> RGBA {
        let palette = theme.palette
        return switch tone {
        case nil: ink
        case .primary: palette.text
        case .secondary: palette.text2
        case .tertiary: palette.text3
        case .string: palette.string
        case .number: palette.number
        case .keyword: palette.keyword
        case .error: palette.error
        }
    }
}

/// A scrolling list of messages, oldest first. While the user is at the end it keeps to the end as
/// messages arrive; once they scroll up it stays where they left it.
public final class LogList: KitView {
    public var entries: [LogEntry] {
        didSet { if entries != oldValue { rebuild() } }
    }

    /// The name of the list, read by assistive technology.
    public var label: String

    /// Shown in the middle of the list while it has no entries.
    public var emptyTitle = "" {
        didSet { updateEmptyState() }
    }

    public var emptyMessage = "" {
        didSet { updateEmptyState() }
    }

    /// Whether the list follows its end. It does from the start, stops when the user scrolls up and
    /// does again when they scroll back to the end.
    public private(set) var isPinnedToTail = true

    /// How far the rows are scrolled up, in points: zero shows the first row at the top. Setting it
    /// is a scroll by the user, so it decides whether the list follows its end.
    public var scrollOffset: CGFloat {
        get {
            layoutSubtreeIfNeeded()
            return offset
        }
        set {
            layoutSubtreeIfNeeded()
            offset = ListScrolling.clamp(newValue, content: contentHeight, viewport: bounds.height)
            isPinnedToTail = offset >= maximumOffset - 0.5
            // The next layout places the rows at the new offset and notes the row then at the top.
            anchor = nil
            needsLayout = true
        }
    }

    /// The height every row needs at the list's width.
    public private(set) var contentHeight: CGFloat = 0

    private var maximumOffset: CGFloat {
        ListScrolling.maximumOffset(content: contentHeight, viewport: bounds.height)
    }

    /// Called for a press on a row whose owner decides its disclosure, with nil, and for a press on
    /// a line that has an id, with that id.
    public var onToggle: ((AnyHashable, AnyHashable?) -> Void)?

    private var rows: [Row] = []
    private var collapsed: Set<AnyHashable> = []
    private var offset: CGFloat = 0
    /// The first row in view and how far the view is scrolled into it, kept across changes.
    private var anchor: (id: AnyHashable, delta: CGFloat)?
    private var pressedID: AnyHashable?
    private let thumb = ListPanel.ScrollThumb()
    private let empty = NSView()
    private let emptyHeading = Label(style: .body)
    private let emptyText = WrappedLabel(style: .compact, alignment: .center)

    public init(_ entries: [LogEntry] = [], label: String) {
        self.entries = entries
        self.label = label
        super.init(frame: .zero)
        clipsToBounds = true
        emptyHeading.fontOverride = LogListStyle.emptyTitleFont
        emptyHeading.takesPointer = false
        for view in [emptyHeading, emptyText] as [NSView] {
            view.setAccessibilityElement(false)
            empty.addSubview(view)
        }
        empty.setAccessibilityElement(false)
        addSubview(empty)
        addSubview(thumb)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    // MARK: Rows

    private func rebuild() {
        var kept: [AnyHashable: Row] = [:]
        for row in rows { kept[row.entry.id] = row }
        rows = entries.map { entry in
            if let row = kept.removeValue(forKey: entry.id) {
                row.entry = entry
                return row
            }
            let row = Row(entry)
            addSubview(row, positioned: .below, relativeTo: thumb)
            return row
        }
        for row in kept.values { row.removeFromSuperview() }
        collapsed.formIntersection(entries.map(\.id))
        for row in rows { row.isOpen = !collapsed.contains(row.entry.id) }
        updateEmptyState()
        needsLayout = true
        needsDisplay = true
    }

    private func updateEmptyState() {
        emptyHeading.text = emptyTitle
        emptyText.text = emptyMessage
        empty.isHidden = !entries.isEmpty
        needsLayout = true
    }

    /// Whether a row with lines under it shows them. Rows start open.
    public func isExpanded(_ id: AnyHashable) -> Bool { !collapsed.contains(id) }

    /// Opens or closes a row whose disclosure the list keeps. Other rows are left alone.
    public func setExpanded(_ expanded: Bool, for id: AnyHashable) {
        guard let row = rows.first(where: { $0.entry.id == id }), !row.entry.lines.isEmpty,
            row.entry.disclosure == nil
        else { return }
        if expanded { collapsed.remove(id) } else { collapsed.insert(id) }
        row.isOpen = expanded
        needsLayout = true
    }

    /// Where a row is shown in the list's coordinates, which may lie outside its bounds.
    public func frame(ofEntry id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        return rows.first { $0.entry.id == id }?.frame
    }

    /// The appearance a row was last drawn with, for a test.
    public func appearance(ofEntry id: AnyHashable) -> LogRowAppearance? {
        rows.first { $0.entry.id == id }.map { LogListStyle.resolve($0.entry.kind, interfaceTheme) }
    }

    // MARK: Layout and scrolling

    public override func layout() {
        super.layout()
        let width = bounds.width
        var tops: [CGFloat] = []
        var total: CGFloat = 0
        for row in rows {
            tops.append(total)
            total += row.height(forWidth: width)
        }
        contentHeight = total
        if isPinnedToTail {
            offset = maximumOffset
        } else if let anchor, let index = rows.firstIndex(where: { $0.entry.id == anchor.id }) {
            offset = ListScrolling.clamp(tops[index] + anchor.delta, content: total, viewport: bounds.height)
        } else {
            offset = ListScrolling.clamp(offset, content: total, viewport: bounds.height)
        }
        for (row, top) in zip(rows, tops) {
            row.frame = NSRect(x: 0, y: top - offset, width: width, height: row.height(forWidth: width))
        }
        noteAnchor()
        layoutThumb()
        layoutEmptyState()
    }

    private func noteAnchor() {
        anchor = rows.first { $0.frame.maxY > 0 }.map { ($0.entry.id, -$0.frame.minY) }
    }

    private func layoutThumb() {
        guard
            let geometry = ListScrolling.thumb(
                offset: offset,
                content: contentHeight,
                viewport: bounds.height,
                track: bounds.height - 2 * ListPanelStyle.indicatorMargin,
                minimumLength: ListPanelStyle.indicatorMinimumLength
            )
        else {
            thumb.isHidden = true
            return
        }
        thumb.isHidden = false
        thumb.frame = NSRect(
            x: bounds.width - ListPanelStyle.indicatorMargin - ListPanelStyle.indicatorWidth,
            y: ListPanelStyle.indicatorMargin + geometry.top,
            width: ListPanelStyle.indicatorWidth,
            height: geometry.length
        )
    }

    private func layoutEmptyState() {
        guard !empty.isHidden else { return }
        let style = LogListStyle.self
        empty.frame = bounds
        let width = min(style.emptyWidth, max(0, bounds.width - 2 * style.emptyPadding))
        let heading = emptyHeading.fittingSize
        let text = emptyText.size(forWidth: width + 2 * Label.inset)
        let height = heading.height + style.emptyGap + text.height
        // The container is not flipped: the heading is above the text.
        let bottom = ((bounds.height - height) / 2).rounded()
        emptyText.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded() - Label.inset,
            y: bottom,
            width: width + 2 * Label.inset,
            height: text.height
        )
        let headingWidth = min(heading.width, max(0, bounds.width))
        emptyHeading.frame = NSRect(
            x: ((bounds.width - headingWidth) / 2).rounded(),
            y: bottom + text.height + style.emptyGap,
            width: headingWidth,
            height: heading.height
        )
    }

    /// Whether the rows need more height than the list has, so that it scrolls.
    public var isScrollable: Bool {
        layoutSubtreeIfNeeded()
        return contentHeight > bounds.height
    }

    /// Scrolls to the end and follows it again.
    public func scrollToTail() {
        isPinnedToTail = true
        needsLayout = true
    }

    public override func scrollWheel(with event: NSEvent) {
        guard isScrollable else {
            super.scrollWheel(with: event)
            return
        }
        let delta =
            event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY : event.scrollingDeltaY * CodeText.lineHeight
        scrollOffset -= delta
    }

    // MARK: Pointer

    private func row(at point: NSPoint) -> Row? { rows.first { $0.frame.contains(point) } }

    // A press is kept here: passed on, it would reach the window's content and drag the window.
    public override func mouseDown(with event: NSEvent) {
        pressedID = row(at: convert(event.locationInWindow, from: nil))?.entry.id
    }

    public override func mouseUp(with event: NSEvent) {
        defer { pressedID = nil }
        let point = convert(event.locationInWindow, from: nil)
        guard let row = row(at: point), row.entry.id == pressedID else { return }
        press(row, line: row.line(at: convert(point, to: row)))
    }

    /// A press on a row, or on one of the lines under it.
    fileprivate func press(_ row: Row, line: LogLine? = nil) {
        let id = row.entry.id
        if let lineID = line?.id {
            onToggle?(id, lineID)
        } else if row.entry.disclosure != nil {
            onToggle?(id, nil)
        } else {
            setExpanded(!isExpanded(id), for: id)
        }
    }

    // MARK: Look

    public override func refresh() {
        let theme = interfaceTheme
        layer?.backgroundColor = LogListStyle.fill(theme).cgColor
        for row in rows { row.apply(LogListStyle.resolve(row.entry.kind, theme), theme) }
        thumb.apply(ListPanelStyle.indicator(theme))
        emptyHeading.ink = theme.palette.text
        emptyText.ink = theme.palette.text2
    }

    // MARK: Accessibility

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .list }
    public override func accessibilityLabel() -> String? { label }

    /// What the empty list says in place of rows.
    public override func accessibilityHelp() -> String? {
        entries.isEmpty ? [emptyTitle, emptyMessage].filter { !$0.isEmpty }.joined(separator: ". ") : nil
    }

    /// Every row from first to last, including rows scrolled out of view.
    public override func accessibilityChildren() -> [Any]? { rows }

    public override func accessibilityVisibleChildren() -> [Any]? {
        layoutSubtreeIfNeeded()
        return rows.filter { $0.frame.intersects(bounds) }
    }

    /// One message: its mark, chip, text, badge and place, and the lines under it while it is open.
    /// To assistive technology it is one piece of text.
    final class Row: NSView {
        var entry: LogEntry {
            didSet { if entry != oldValue { configure() } }
        }

        var isOpen = true {
            didSet { if isOpen != oldValue { configure() } }
        }

        private let glyph = IconView(.infoMark, side: LogListStyle.icon)
        private let chip = Tag(font: LogListStyle.chipFont, radius: LogListStyle.chipRadius)
        private let badge = Tag(font: LogListStyle.badgeFont, radius: LogListStyle.badgeRadius)
        private let text = RunsLabel(selectable: true)
        private let trailing = Label(style: .label)
        private let rule = NSView()
        private var lines: [RunsLabel] = []
        private var look: LogRowAppearance?
        private var theme: Theme?
        private var measured: (width: CGFloat, geometry: Geometry)?

        init(_ entry: LogEntry) {
            self.entry = entry
            super.init(frame: .zero)
            wantsLayer = true
            rule.wantsLayer = true
            trailing.fontOverride = CodeText.font
            trailing.isSelectable = true
            trailing.setAccessibilityElement(false)
            for view in [glyph, chip, text, badge, trailing, rule] as [NSView] { addSubview(view) }
            configure()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }
        // Only selectable labels and their field editor take pointer events.
        // A press elsewhere belongs to the list and toggles disclosure.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let hit = super.hitTest(point)
            if hit is NSText { return hit }
            guard let field = hit as? NSTextField, field.isSelectable else { return nil }
            return field
        }

        private var showsLines: Bool { !entry.lines.isEmpty && (entry.disclosure != nil || isOpen) }

        /// The mark before the text: the owner's, or the list's own for a row with lines.
        private var mark: LogDisclosure? {
            entry.disclosure ?? (entry.lines.isEmpty ? nil : isOpen ? .open : .closed)
        }

        /// The line under the message at a point in the row.
        func line(at point: NSPoint) -> LogLine? {
            guard showsLines, let frames = measured?.geometry.lines else { return nil }
            return zip(entry.lines, frames).first { $0.1.minY <= point.y && point.y < $0.1.maxY }?.0
        }

        private func configure() {
            chip.text = entry.chip ?? ""
            chip.isHidden = (entry.chip ?? "").isEmpty
            badge.text = "\(entry.count)"
            badge.isHidden = entry.count <= 1
            trailing.text = entry.trailing ?? ""
            trailing.isHidden = (entry.trailing ?? "").isEmpty
            // The mark belongs to the kind alone; only its colour follows the theme.
            let mark = LogListStyle.resolve(entry.kind, theme ?? interfaceTheme).icon
            glyph.isHidden = mark == nil
            if let mark { glyph.icon = mark }
            let wanted = showsLines ? entry.lines.count : 0
            while lines.count > wanted { lines.removeLast().removeFromSuperview() }
            while lines.count < wanted {
                let line = RunsLabel(selectable: true)
                addSubview(line)
                lines.append(line)
            }
            write()
            measured = nil
            needsLayout = true
        }

        /// Sets the text in the colours of the appearance last applied, or of the view's theme.
        private func write() {
            let theme = theme ?? interfaceTheme
            let appearance = look ?? LogListStyle.resolve(entry.kind, theme)
            func string(_ runs: [LogRun]) -> NSAttributedString {
                let result = NSMutableAttributedString()
                for run in runs {
                    let ink = LogListStyle.ink(of: run.tone, in: appearance.ink, theme)
                    result.append(
                        NSAttributedString(string: run.text, attributes: CodeText.attributes(ink: ink))
                    )
                }
                return result
            }
            var first = entry.runs
            if let mark {
                let glyph = mark == .open ? LogListStyle.openMark : LogListStyle.closedMark
                first.insert(LogRun(glyph, .tertiary), at: 0)
            }
            text.hasDisclosure = mark != nil
            text.attributedStringValue = string(first)
            if showsLines {
                for (label, line) in zip(lines, entry.lines) {
                    label.hasDisclosure = line.id != nil
                    label.attributedStringValue = string(line.runs)
                }
            }
        }

        func apply(_ appearance: LogRowAppearance, _ theme: Theme) {
            let changed = appearance != look || theme != self.theme
            look = appearance
            self.theme = theme
            layer?.backgroundColor = appearance.fill.cgColor
            rule.layer?.backgroundColor = appearance.rule.cgColor
            glyph.ink = appearance.iconInk
            chip.apply(fill: .clear, ink: appearance.chipInk, outline: appearance.chipOutline)
            badge.apply(fill: appearance.badgeFill, ink: appearance.badgeInk, outline: nil)
            trailing.ink = appearance.trailing
            if changed { write() }
        }

        struct Geometry {
            var chip, text, badge, trailing: NSRect
            var lines: [NSRect]
            var height: CGFloat
        }

        private func geometry(forWidth width: CGFloat) -> Geometry {
            if let measured, measured.width == width { return measured.geometry }
            let style = LogListStyle.self
            let top = style.vertical
            let contentX = style.leading + style.icon + style.gap
            // The place gives way first when the row is narrow.
            let placeWidth = trailing.isHidden ? 0 : min(trailing.textWidth, (width * 0.4).rounded(.down))
            let contentEnd = width - style.trailing - (placeWidth > 0 ? placeWidth + style.gap : 0)
            let tagY = top + ((CodeText.lineHeight - style.tagHeight) / 2).rounded()
            var x = contentX
            var chipFrame = NSRect.zero
            if !chip.isHidden {
                chipFrame = NSRect(
                    x: x,
                    y: tagY,
                    width: chip.textWidth + 2 * style.chipPadding,
                    height: style.tagHeight
                )
                x = chipFrame.maxX + style.gap
            }
            let badgeWidth =
                badge.isHidden ? 0 : max(style.tagHeight, badge.textWidth + 2 * style.badgePadding)
            let available = max(0, contentEnd - x - (badgeWidth > 0 ? badgeWidth + style.gap : 0))
            let textHeight = text.height(forTextWidth: available)
            let textFrame = NSRect(
                x: x - Label.inset,
                y: top,
                width: available + 2 * Label.inset,
                height: textHeight
            )
            let badgeFrame = NSRect(
                x: x + min(text.textWidth, available) + style.gap,
                y: tagY,
                width: badgeWidth,
                height: style.tagHeight
            )
            var y = top + textHeight
            let lineFrames = zip(lines, entry.lines).map { label, line in
                let lineX = contentX + style.lineIndent * CGFloat(line.depth + 1)
                let lineWidth = max(0, contentEnd - lineX)
                let height = label.height(forTextWidth: lineWidth)
                defer { y += height }
                return NSRect(
                    x: lineX - Label.inset,
                    y: y,
                    width: lineWidth + 2 * Label.inset,
                    height: height
                )
            }
            let placeHeight = trailing.fittingSize.height
            let geometry = Geometry(
                chip: chipFrame,
                text: textFrame,
                badge: badgeFrame,
                trailing: NSRect(
                    x: width - style.trailing - placeWidth - Label.inset,
                    y: top + ((CodeText.lineHeight - placeHeight) / 2).rounded(),
                    width: placeWidth + 2 * Label.inset,
                    height: placeHeight
                ),
                lines: lineFrames,
                height: y + style.vertical + style.ruleHeight
            )
            measured = (width, geometry)
            return geometry
        }

        func height(forWidth width: CGFloat) -> CGFloat { geometry(forWidth: width).height }

        override func layout() {
            super.layout()
            let style = LogListStyle.self
            let geometry = geometry(forWidth: bounds.width)
            glyph.frame = NSRect(
                x: style.leading,
                y: style.vertical + style.iconTop,
                width: style.icon,
                height: style.icon
            )
            chip.frame = geometry.chip
            text.frame = geometry.text
            badge.frame = geometry.badge
            trailing.frame = geometry.trailing
            for (line, frame) in zip(lines, geometry.lines) { line.frame = frame }
            rule.frame = NSRect(
                x: 0,
                y: bounds.height - style.ruleHeight,
                width: bounds.width,
                height: style.ruleHeight
            )
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityLabel() -> String? { entry.spokenLabel }
        override func accessibilityIdentifier() -> String { entry.identifier ?? "" }
        override func accessibilityChildren() -> [Any]? { [] }

        /// The text, with the lines under it whether or not they show.
        override func accessibilityValue() -> Any? {
            ([entry.text] + entry.lines.map(\.text)).joined(separator: "\n")
        }

        override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
            if selector == #selector(isAccessibilityExpanded)
                || selector == #selector(accessibilityPerformPress)
            {
                return mark != nil
            }
            return super.isAccessibilitySelectorAllowed(selector)
        }

        override func isAccessibilityExpanded() -> Bool { mark == .open }

        /// Opens or closes the lines under the message.
        override func accessibilityPerformPress() -> Bool {
            guard mark != nil, let list = superview as? LogList else { return false }
            list.press(self)
            return true
        }

        /// One action for each line under the message that can itself be pressed.
        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            guard showsLines else { return nil }
            let actions = entry.lines.filter { $0.id != nil }.map { line in
                NSAccessibilityCustomAction(name: "Toggle \(line.name ?? line.text)") { [weak self] in
                    guard let self, let list = superview as? LogList else { return false }
                    list.press(self, line: line)
                    return true
                }
            }
            return actions.isEmpty ? nil : actions
        }
    }

    /// A chip or a badge: a short text in a small rounded box.
    private final class Tag: NSView {
        private let label = Label(style: .caption)

        var text: String {
            get { label.text }
            set { label.text = newValue }
        }

        var textWidth: CGFloat { label.textWidth }
        private let radius: CGFloat

        init(font: NSFont, radius: CGFloat) {
            self.radius = radius
            super.init(frame: .zero)
            wantsLayer = true
            label.fontOverride = font
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layout() {
            super.layout()
            label.place(textX: 0, width: bounds.width, parentHeight: bounds.height, centered: true)
        }

        func apply(fill: RGBA, ink: RGBA, outline: RGBA?) {
            layer?.backgroundColor = fill.cgColor
            layer?.cornerRadius = radius
            layer?.borderWidth = outline == nil ? 0 : 1
            layer?.borderColor = outline?.cgColor
            label.ink = ink
        }
    }
}

/// Wrapped code in several colours. Its owner speaks for it to assistive technology.
final class RunsLabel: NSTextField {
    var hasDisclosure = false

    init(selectable: Bool = false) {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = selectable
        isBezeled = false
        isBordered = false
        drawsBackground = false
        allowsEditingTextAttributes = false
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        cell?.lineBreakMode = .byWordWrapping
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isSelectable else { return nil }
        if hasDisclosure, point.y < frame.minY + CodeText.lineHeight {
            let mark = LogListStyle.openMark as NSString
            let width = mark.size(withAttributes: [.font: CodeText.font]).width
            if point.x < frame.minX + Label.inset + width { return nil }
        }
        return super.hitTest(point)
    }

    /// The width of the text on one line.
    var textWidth: CGFloat { ceil(attributedStringValue.size().width) }

    /// The height of the text wrapped to a width, in whole lines and never less than one.
    func height(forTextWidth width: CGFloat) -> CGFloat {
        let bounds = NSRect(x: 0, y: 0, width: max(0, width) + 2 * Label.inset, height: 100_000)
        let height = cell?.cellSize(forBounds: bounds).height ?? 0
        let lines = max(1, (height / CodeText.lineHeight).rounded())
        return lines * CodeText.lineHeight
    }
}
