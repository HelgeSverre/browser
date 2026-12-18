import AppKit
import Interface

/// The Network tool of the developer panel: a filter bar, the requests of the tab in front, their
/// totals, and a pane about the selected one.
@MainActor
final class NetworkToolView: KitView {
    typealias KindFilter = NetworkList.KindFilter

    static let barHeight: CGFloat = 34
    static let barPadding = Space.x8
    static let barGap = Space.x6
    /// The filter field never gets narrower than this; what follows it moves under it first.
    static let minimumFilterWidth: CGFloat = 120
    /// How wide the list is beside the pane, and the least the pane needs. In a tool too narrow
    /// for both, as in a panel docked at the side, the pane takes the list's place.
    static let listWidth: CGFloat = 280
    private static let minimumDetailWidth: CGFloat = 320
    private static let emptyGap = Space.x6
    private static let emptyActionGap = Space.x14
    private static let emptyWidth: CGFloat = 340
    private static let emptyPadding = Space.x24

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
        super.init(frame: .zero)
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
        let matches = NetworkList.matching(requests, kind: kind, text: filter.text)
        shown = matches.shown
        kinds.options = KindFilter.allCases.map {
            PillOption($0.title, count: "\(matches.counts[$0, default: 0])", showsCount: false)
        }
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

    override var isFlipped: Bool { true }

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
