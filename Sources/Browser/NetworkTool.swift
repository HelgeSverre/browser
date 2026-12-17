import AppKit
import Interface
import Workspace

/// A layer-backed shell view that sets its colours in `refresh()` and again when the theme changes.
@MainActor
class ThemedView: NSView, ThemeFollowing {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { refresh() }
    func refresh() {}
    func themeDidChange() { needsDisplay = true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
}

/// Places items of one height in lines from the leading edge, starting a new line when the next
/// item does not fit.
enum FlowLayout {
    /// Where each item goes in a line `width` wide, and the height of all the lines.
    static func frames(
        widths: [CGFloat],
        in width: CGFloat,
        itemHeight: CGFloat,
        gap: CGFloat,
        lineGap: CGFloat
    ) -> (frames: [CGRect], height: CGFloat) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        for item in widths {
            if x > 0, x + item > width {
                x = 0
                y += itemHeight + lineGap
            }
            frames.append(CGRect(x: x, y: y, width: item, height: itemHeight))
            x += item + gap
        }
        return (frames, widths.isEmpty ? 0 : y + itemHeight)
    }
}

/// The foot of the request list: how many requests, how much they carried and how long the page took.
/// To assistive technology it is one text.
@MainActor
final class NetworkTotalsView: ThemedView {
    static let paddingX = Space.x12
    static let paddingY: CGFloat = 5
    static let gap = Space.x16
    static let lineGap = Space.x4
    static let text = TextStyle.caption

    var totals = NetworkList.Totals(parts: []) {
        didSet { if totals != oldValue { rebuild() } }
    }

    private var labels: [Label] = []
    private let rule = PaletteFill { $0.border }

    override init() {
        super.init()
        addSubview(rule)
    }

    required init?(coder: NSCoder) { nil }

    private func rebuild() {
        for label in labels { label.removeFromSuperview() }
        labels = totals.parts.map { part in
            let label = Label(part.text, style: Self.text)
            label.setAccessibilityElement(false)
            addSubview(label)
            return label
        }
        needsLayout = true
        needsDisplay = true
    }

    private var lineHeight: CGFloat { ceil(Self.text.lineHeight) }

    private func flow(in width: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        FlowLayout.frames(
            widths: labels.map(\.textWidth),
            in: max(0, width - 2 * Self.paddingX),
            itemHeight: lineHeight,
            gap: Self.gap,
            lineGap: Self.lineGap
        )
    }

    /// The height of the foot at a width: its rule, its lines and the space around them.
    func height(forWidth width: CGFloat) -> CGFloat {
        1 + 2 * Self.paddingY + max(lineHeight, flow(in: width).height)
    }

    override func layout() {
        super.layout()
        rule.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        for (label, frame) in zip(labels, flow(in: bounds.width).frames) {
            let size = label.fittingSize
            label.frame = NSRect(
                x: Self.paddingX + frame.minX - Label.inset,
                y: 1 + Self.paddingY + frame.minY + ((frame.height - size.height) / 2).rounded(.down),
                width: min(size.width, max(0, bounds.width - Self.paddingX - frame.minX)),
                height: size.height
            )
        }
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        for (label, part) in zip(labels, totals.parts) {
            label.ink =
                switch part.tone {
                case .plain: palette.text2
                case .error: palette.error
                case .warning: palette.warning
                }
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Totals" }
    override func accessibilityValue() -> Any? { totals.text }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// The start and the whole of a request, its parts as bars, and a sentence about them.
@MainActor
final class NetworkTimingContent: ThemedView, HeightForWidth {
    static let paddingX = Space.x14
    static let paddingY = Space.x12
    static let gap = Space.x6
    static let headingBottom = Space.x4
    static let noteTop = Space.x8

    let started = Label(style: .label)
    let total = Label(style: .label)
    let phases = PhaseBars(label: "Parts of the request")
    let note = WrappedLabel(style: .label)

    override init() {
        super.init()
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

    override func refresh() {
        let palette = interfaceTheme.palette
        started.ink = palette.text2
        total.ink = palette.text
        note.ink = palette.text2
    }
}

/// The pane beside the request list: a close button, the tabs, and what the tab in front says
/// about the selected request.
@MainActor
final class NetworkDetailView: ThemedView {
    typealias Tab = NetworkDetail.Tab

    static let barHeight: CGFloat = 32
    static let barPadding = Space.x6
    static let barGap = Space.x2
    static let summaryPaddingX = Space.x14
    static let summaryPaddingY = Space.x6
    static let summaryGap = Space.x12
    static let notePadding = Space.x24
    static let noteWidth: CGFloat = 340

    let close = IconButton(.close, label: "Close Details", size: .field, shortcut: "esc")
    let tabs = PillBar(Tab.allCases.map { PillOption($0.title) }, label: "Request details", size: .detail)
    let headers = KeyValueList(label: "Headers")
    let type = Label(style: .caption)
    let size = Label(style: .caption)
    let truncated = Label("Truncated", style: .caption)
    let format = PillBar([PillOption("Formatted"), PillOption("Raw")], label: "Format", size: .mini)
    let body = CodeView(label: "Response body")
    let note = WrappedLabel(style: .compact, alignment: .center)
    let timing = NetworkTimingContent()

    private let headersPane: ScrollPane
    private let bodyPane: ScrollPane
    private let timingPane: ScrollPane
    private let barRule = PaletteFill { $0.rule }
    private let summaryRule = PaletteFill { $0.rule }

    private(set) var tab = Tab.headers
    /// Whether a body that can be set out is shown as it came.
    private(set) var showsRaw = false
    private(set) var response: NetworkDetail.Response?

    override init() {
        headersPane = ScrollPane(headers)
        bodyPane = ScrollPane(body)
        timingPane = ScrollPane(timing)
        super.init()
        setAccessibilityIdentifier("network-detail")
        close.setAccessibilityIdentifier("network-detail-close")
        tabs.setAccessibilityIdentifier("network-detail-tabs")
        headers.setAccessibilityIdentifier("network-headers")
        type.setAccessibilityIdentifier("network-response-type")
        size.setAccessibilityIdentifier("network-response-size")
        truncated.setAccessibilityIdentifier("network-response-truncated")
        format.setAccessibilityIdentifier("network-response-format")
        body.setAccessibilityIdentifier("network-response-body")
        note.setAccessibilityIdentifier("network-response-note")
        tabs.onChange = { [weak self] index in
            self?.tab = Tab(rawValue: index) ?? .headers
            self?.arrange()
        }
        format.onChange = { [weak self] index in
            self?.showsRaw = index == 1
            self?.writeBody()
        }
        for view in [
            close, tabs, barRule, headersPane, type, size, truncated, format, summaryRule, bodyPane, note,
            timingPane,
        ] as [NSView] {
            addSubview(view)
        }
        arrange()
    }

    required init?(coder: NSCoder) { nil }

    /// Show a request with what came back for it.
    func show(_ request: NetworkRequest, body: NetworkRequest.Body?) {
        headers.groups = NetworkDetail.headerGroups(for: request)
        headersPane.contentChanged()
        let response = NetworkDetail.response(for: request, body: body)
        if response != self.response {
            self.response = response
            type.text = response.type
            size.text = response.size
            note.stringValue = response.note ?? ""
            writeBody()
        }
        timing.show(request)
        timingPane.contentChanged()
        arrange()
    }

    /// Start again at the Headers tab, for another request.
    func reset() {
        tab = .headers
        tabs.selectedIndex = 0
        showsRaw = false
        format.selectedIndex = 0
        response = nil
        for pane in [headersPane, bodyPane, timingPane] { pane.scrollOffset = 0 }
    }

    private func writeBody() {
        guard let response else { return }
        body.lines = (showsRaw ? nil : response.formatted) ?? response.raw ?? []
        bodyPane.contentChanged()
    }

    /// Show the parts of the tab in front and hide the others.
    private func arrange() {
        let showsResponse = tab == .response
        headersPane.isHidden = tab != .headers
        timingPane.isHidden = tab != .timing
        for view in [type, size, summaryRule] as [NSView] { view.isHidden = !showsResponse }
        truncated.isHidden = !showsResponse || response?.truncated != true
        format.isHidden = !showsResponse || response?.formatted == nil
        bodyPane.isHidden = !showsResponse || response?.raw == nil
        note.isHidden = !showsResponse || response?.note == nil
        needsLayout = true
    }

    private var summaryHeight: CGFloat { 2 * Self.summaryPaddingY + PillBar.Size.mini.height + 1 }

    override func layout() {
        super.layout()
        let item = Height.barItem
        let itemY = ((Self.barHeight - 1 - item) / 2).rounded()
        close.frame = NSRect(x: Self.barPadding, y: itemY, width: item, height: item)
        let pills = tabs.intrinsicContentSize
        tabs.frame = NSRect(x: close.frame.maxX + Self.barGap, y: itemY, width: pills.width, height: item)
        barRule.frame = NSRect(x: 0, y: Self.barHeight - 1, width: bounds.width, height: 1)
        let content = NSRect(
            x: 0,
            y: Self.barHeight,
            width: bounds.width,
            height: max(0, bounds.height - Self.barHeight)
        )
        headersPane.frame = content
        timingPane.frame = content

        // The line over the body: the type and the size, and the switch at the trailing edge.
        let line = PillBar.Size.mini.height
        let top = content.minY + Self.summaryPaddingY
        let switchWidth = format.isHidden ? 0 : format.intrinsicContentSize.width
        format.frame = NSRect(
            x: bounds.width - Self.summaryPaddingX - switchWidth,
            y: top,
            width: switchWidth,
            height: line
        )
        var x = Self.summaryPaddingX
        let end = bounds.width - Self.summaryPaddingX - (switchWidth > 0 ? switchWidth + Self.summaryGap : 0)
        for label in [type, size, truncated] where !label.isHidden {
            let fitting = label.fittingSize
            let width = max(0, min(label.textWidth, end - x))
            label.frame = NSRect(
                x: x - Label.inset,
                y: top + ((line - fitting.height) / 2).rounded(.down),
                width: width + 2 * Label.inset,
                height: fitting.height
            )
            x += width + Self.summaryGap
        }
        summaryRule.frame = NSRect(x: 0, y: content.minY + summaryHeight - 1, width: bounds.width, height: 1)
        let under = NSRect(
            x: 0,
            y: content.minY + summaryHeight,
            width: bounds.width,
            height: max(0, content.height - summaryHeight)
        )
        bodyPane.frame = under
        let noteWidth = min(Self.noteWidth, max(0, bounds.width - 2 * Self.notePadding))
        let noteSize = note.size(forWidth: noteWidth + 2 * Label.inset)
        note.frame = NSRect(
            x: ((bounds.width - noteWidth) / 2).rounded() - Label.inset,
            y: under.minY + max(0, ((under.height - noteSize.height) / 2).rounded()),
            width: noteWidth + 2 * Label.inset,
            height: noteSize.height
        )
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        type.ink = palette.text2
        size.ink = palette.text2
        truncated.ink = palette.warning
        note.ink = palette.text2
    }

    // A press on the pane's empty space stays here: passed on, it would drag the window.
    override func mouseDown(with event: NSEvent) {}

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Request details" }

    override func accessibilityChildren() -> [Any]? {
        let shown: [NSView] =
            switch tab {
            case .headers: [headers]
            case .response: [type, size, truncated, format, body, note].filter { !$0.isHidden }
            case .timing: timing.parts
            }
        // A label is met as its text, not as the view around it.
        return NSAccessibility.unignoredChildren(from: [close, tabs] + shown)
    }
}

/// The Network tool of the developer panel: a filter bar, the requests of the tab in front, their
/// totals, and a pane about the selected one.
@MainActor
final class NetworkToolView: ThemedView {
    typealias KindFilter = NetworkList.KindFilter

    static let barHeight: CGFloat = 34
    static let barPadding = Space.x8
    static let barGap = Space.x6
    /// The filter field never gets narrower than this; what follows it moves under it first.
    static let minimumFilterWidth: CGFloat = 120
    /// How wide the list is beside the pane, and the least the pane needs. In a tool too narrow
    /// for both, as in a panel docked at the side, the pane takes the list's place.
    static let listWidth: CGFloat = 280
    static let minimumDetailWidth: CGFloat = 320
    static let emptyGap = Space.x6
    static let emptyActionGap = Space.x14
    static let emptyWidth: CGFloat = 340
    static let emptyPadding = Space.x24

    static let emptyTitle = "No requests recorded"
    static let emptyMessage =
        "Requests are recorded while this panel is open. Reload the page to see everything it loads."
    static let noMatchTitle = "No requests match the filter"

    let model: NetworkModel
    let filter = CompactField(.filter, placeholder: "Filter by address", label: "Filter requests")
    let kinds = PillBar(KindFilter.allCases.map { PillOption($0.title) }, label: "Kinds", size: .filter)
    let preserve = CompactCheckbox("Keep on navigation")
    let skipCache = CompactCheckbox("Skip the cache")
    let table = DataTable(columns: NetworkList.columns, label: "Requests")
    let totals = NetworkTotalsView()
    let detail = NetworkDetailView()
    let emptyHeading = Label(NetworkToolView.emptyTitle, style: .body)
    let emptyText = WrappedLabel(style: .compact, alignment: .center)
    let reloadPage = Button("Reload page", kind: .secondary, size: .medium)
    private let barRule = PaletteFill { $0.rule }
    private let detailEdge = PaletteFill { $0.border }

    private(set) var kind = KindFilter.all
    /// The requests shown, after the kind and the address filter.
    private(set) var shown: [NetworkRequest] = []
    /// The request the pane is about. It is kept by id while the feed still has the request.
    private(set) var selectedID: UInt64?
    /// The feed the selection was made in. Another feed counts its requests from the start again.
    private var selectionFeed: ObjectIdentifier?
    /// Called for the button of the empty list.
    var onReloadPage: () -> Void = {}
    /// The address of the page in front. It tells which host is the page's own when the request
    /// for its document was not recorded, as when the tool opens on a page that has loaded.
    var pageAddress: () -> String? = { nil }

    init(model: NetworkModel) {
        self.model = model
        super.init()
        setAccessibilityIdentifier("network-tool")
        filter.setAccessibilityIdentifier("network-filter")
        kinds.setAccessibilityIdentifier("network-kinds")
        preserve.setAccessibilityIdentifier("network-preserve")
        skipCache.setAccessibilityIdentifier("network-skip-cache")
        table.setAccessibilityIdentifier("network-requests")
        totals.setAccessibilityIdentifier("network-totals")
        emptyHeading.setAccessibilityIdentifier("network-empty-title")
        emptyText.setAccessibilityIdentifier("network-empty-message")
        reloadPage.setAccessibilityIdentifier("network-reload")
        emptyHeading.fontOverride = LogListStyle.emptyTitleFont
        emptyText.text = Self.emptyMessage
        table.emptyTitle = Self.noMatchTitle
        filter.onChange = { [weak self] _ in self?.reload() }
        kinds.onChange = { [weak self] index in
            self?.kind = KindFilter(rawValue: index) ?? .all
            self?.reload()
        }
        preserve.onChange = { [weak self] isOn in self?.model.preserveLog = isOn }
        skipCache.onChange = { [weak self] isOn in self?.model.disableCache = isOn }
        table.onSelect = { [weak self] id in self?.select(id.base as? UInt64) }
        detail.close.onPress = { [weak self] in self?.select(nil) }
        reloadPage.onPress = { [weak self] in self?.onReloadPage() }
        for view in [
            filter, kinds, preserve, skipCache, barRule, table, totals, detailEdge, detail, emptyHeading,
            emptyText, reloadPage,
        ] as [NSView] {
            addSubview(view)
        }
        reload()
    }

    required init?(coder: NSCoder) { nil }

    /// The request the pane is about.
    var selected: NetworkRequest? { selectedID.flatMap { id in model.requests.first { $0.id == id } } }

    /// Whether there is nothing to list, so the tool says how to record something.
    var isEmpty: Bool { model.requests.isEmpty }

    /// Open the pane about a request, or close it with nil.
    func select(_ id: UInt64?) {
        guard id != selectedID else { return }
        selectedID = id
        selectionFeed = model.feed?.identity
        detail.reset()
        reload()
        if id == nil, detail.close.window?.firstResponder === detail.close {
            window?.makeFirstResponder(table)
        }
    }

    /// Show the model's requests through the filters, the totals and the selected request.
    func reload() {
        let requests = model.requests
        // The selection lasts as long as its request does, in the feed it was made in.
        let feed = model.feed?.identity
        if let selectedID, feed != selectionFeed || !requests.contains(where: { $0.id == selectedID }) {
            self.selectedID = nil
            detail.reset()
        }
        shown = NetworkList.matching(requests, kind: kind, text: filter.text)
        let hosts = NetworkList.documentHosts(of: requests)
        let pageHost = pageAddress().flatMap(NetworkFormat.host)
        let span = NetworkList.span(of: requests)
        let nameOnly = selectedID != nil
        table.columns = nameOnly ? [TableColumn("Name")] : NetworkList.columns
        table.rows = shown.map {
            NetworkList.row(
                for: $0,
                documentHost: hosts[$0.navigationID] ?? pageHost,
                span: span,
                nameOnly: nameOnly
            )
        }
        table.selectedID = selectedID.map { AnyHashable($0) }
        totals.totals = NetworkList.totals(of: shown, all: requests.count, load: model.milestones.load)
        let hasFeed = model.feed != nil
        preserve.isChecked = model.preserveLog
        skipCache.isChecked = model.disableCache
        preserve.isEnabled = hasFeed
        skipCache.isEnabled = hasFeed
        reloadPage.isEnabled = hasFeed
        if let selected { detail.show(selected, body: model.body(for: selected)) }
        let empty = isEmpty
        for view in [emptyHeading, emptyText, reloadPage] as [NSView] { view.isHidden = !empty }
        table.isHidden = empty
        totals.isHidden = empty
        detail.isHidden = empty || selectedID == nil
        detailEdge.isHidden = detail.isHidden
        needsLayout = true
    }

    /// Give the keyboard to the filter.
    func focus() { filter.focus() }

    /// Escape closes the pane about the selected request.
    override func cancelOperation(_ sender: Any?) {
        if selectedID != nil { select(nil) } else { super.cancelOperation(sender) }
    }

    // A press on the tool's empty space stays here: passed on, it would drag the window.
    override func mouseDown(with event: NSEvent) {}

    // MARK: Layout

    /// Where the items of the filter bar go, and where the bar ends. The field takes what its line
    /// has left; what does not fit beside it goes on lines of its own.
    static func barFrames(widths: [CGFloat], in width: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        let item = CompactFieldStyle.height
        let inset = ((barHeight - item) / 2).rounded()
        let inner = max(0, width - 2 * barPadding)
        var flow = FlowLayout.frames(
            widths: [minimumFilterWidth] + widths,
            in: inner,
            itemHeight: item,
            gap: barGap,
            lineGap: Space.x4
        )
        // The field stretches to what the items beside it leave.
        let beside = flow.frames.dropFirst().filter { $0.minY == 0 }
        let taken = beside.reduce(0) { $0 + $1.width + barGap }
        let field = max(0, inner - taken)
        flow.frames[0].size.width = field
        for index in flow.frames.indices.dropFirst() where flow.frames[index].minY == 0 {
            flow.frames[index].origin.x += field - minimumFilterWidth
        }
        return (flow.frames.map { $0.offsetBy(dx: barPadding, dy: inset) }, flow.height + 2 * inset)
    }

    /// How wide the list is in a tool `width` wide while the pane shows: its narrow width, or
    /// nothing when the pane would not have the room it needs beside it.
    static func listWidth(in width: CGFloat) -> CGFloat {
        width - listWidth - 1 >= minimumDetailWidth ? listWidth : 0
    }

    override func layout() {
        super.layout()
        let items: [NSView] = [kinds, preserve, skipCache]
        let bar = Self.barFrames(widths: items.map(\.intrinsicContentSize.width), in: bounds.width)
        for (view, frame) in zip([filter] + items, bar.frames) { view.frame = frame }
        let top = max(Self.barHeight, bar.height)
        barRule.frame = NSRect(x: 0, y: top - 1, width: bounds.width, height: 1)
        let rest = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        if isEmpty {
            layoutEmptyState(in: rest)
            return
        }
        let listWidth = detail.isHidden ? rest.width : Self.listWidth(in: rest.width)
        let foot = min(totals.height(forWidth: listWidth), rest.height)
        totals.frame = NSRect(x: 0, y: rest.maxY - foot, width: listWidth, height: foot)
        table.frame = NSRect(x: 0, y: rest.minY, width: listWidth, height: rest.height - foot)
        // The pane has an edge only where the list is beside it.
        let edge: CGFloat = listWidth > 0 && !detail.isHidden ? 1 : 0
        detailEdge.frame = NSRect(x: listWidth, y: rest.minY, width: edge, height: rest.height)
        detail.frame = NSRect(
            x: listWidth + edge,
            y: rest.minY,
            width: max(0, rest.width - listWidth - edge),
            height: rest.height
        )
    }

    private func layoutEmptyState(in rest: NSRect) {
        let width = min(Self.emptyWidth, max(0, rest.width - 2 * Self.emptyPadding))
        let heading = emptyHeading.fittingSize
        let text = emptyText.size(forWidth: width + 2 * Label.inset)
        let button = reloadPage.intrinsicContentSize
        let height = heading.height + Self.emptyGap + text.height + Self.emptyActionGap + button.height
        var y = rest.minY + max(0, ((rest.height - height) / 2).rounded())
        let headingWidth = min(heading.width, rest.width)
        emptyHeading.frame = NSRect(
            x: ((rest.width - headingWidth) / 2).rounded(),
            y: y,
            width: headingWidth,
            height: heading.height
        )
        y += heading.height + Self.emptyGap
        emptyText.frame = NSRect(
            x: ((rest.width - width) / 2).rounded() - Label.inset,
            y: y,
            width: width + 2 * Label.inset,
            height: text.height
        )
        y += text.height + Self.emptyActionGap
        reloadPage.frame = NSRect(
            x: ((rest.width - button.width) / 2).rounded(),
            y: y,
            width: button.width,
            height: button.height
        )
    }

    override func refresh() {
        let palette = interfaceTheme.palette
        emptyHeading.ink = palette.text
        emptyText.ink = palette.text2
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Network" }

    override func accessibilityChildren() -> [Any]? {
        let bar: [NSView] = [filter, kinds, preserve, skipCache]
        let rest: [NSView] =
            if isEmpty {
                [emptyHeading, emptyText, reloadPage]
            } else {
                [table, totals] + (detail.isHidden ? [] : [detail])
            }
        // The filter is met as its field and a label as its text, not as the views around them.
        return NSAccessibility.unignoredChildren(from: bar + rest)
    }
}

/// The Network tool follows the tab in front. A tab starts recording when inspected and
/// keeps recording in the background until it returns to a native page, leaves this
/// window or the panel closes.
@MainActor
final class NetworkToolController {
    let model = NetworkModel()
    let view: NetworkToolView
    private var recorded: [TabID: NetworkFeed] = [:]
    private weak var tab: BrowserTab?

    /// The user chose Network in an open panel, even when a native page hides it.
    var isChosen = false {
        didSet { if isChosen, !oldValue, let tab { updateRecording(for: tab) } }
    }

    var isShowing: Bool { isChosen && isAvailable }

    init() {
        view = NetworkToolView(model: model)
        model.onChange = { [weak self] in self?.view.reload() }
        view.pageAddress = { [weak self] in self?.tab?.current?.absoluteString }
    }

    /// Whether the tab in front has requests to show: a web page has, a page the shell draws has not.
    var isAvailable: Bool { model.feed != nil }

    /// Follow the requests of the tab in front, or none when there is no tab.
    func follow(_ tab: BrowserTab?) {
        self.tab = tab
        model.attach(tab?.network)
        if let tab { updateRecording(for: tab) }
    }

    /// Start before the first request, while the native page still occupies the tab.
    /// A failed or cancelled load can leave it there even after a tab switch.
    func updateRecording(for tab: BrowserTab) {
        if tab.page != nil, tab.load != .loading {
            stopRecording(for: tab)
            return
        }
        guard self.tab === tab, isChosen else { return }
        let feed = tab.networkFeed
        if let previous = recorded.updateValue(feed, forKey: tab.id), previous.identity != feed.identity {
            previous.recording.set(false)
        }
        if !feed.recording.get() { feed.recording.set(true) }
    }

    private func stopRecording(for tab: BrowserTab) {
        recorded.removeValue(forKey: tab.id)?.recording.set(false)
    }

    /// A receiving window decides independently whether to record this tab.
    func detach(_ tab: BrowserTab) {
        stopRecording(for: tab)
        if self.tab === tab { follow(nil) }
    }

    /// Stop recording for every tab. The panel calls this when it closes.
    func stopRecording() {
        for feed in recorded.values { feed.recording.set(false) }
        recorded.removeAll()
    }

    func clear() { model.clear() }

    /// Stop listening and recording. The window calls this as it closes.
    func close() {
        stopRecording()
        tab = nil
        model.attach(nil)
    }
}
