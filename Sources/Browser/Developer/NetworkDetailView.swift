import AppKit
import Interface

/// The pane beside the request list: a close button, the tabs, and what the tab in front says
/// about the selected request.
@MainActor
final class NetworkDetailView: KitView {
    typealias Tab = NetworkDetail.Tab

    static let barHeight: CGFloat = 32
    static let barPadding = Space.x6
    static let barGap = Space.x2
    private static let summaryPaddingX = Space.x14
    private static let summaryPaddingY = Space.x6
    private static let summaryGap = Space.x12
    private static let notePadding = Space.x24
    private static let noteWidth: CGFloat = 340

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

    init() {
        headersPane = ScrollPane(headers)
        bodyPane = ScrollPane(body)
        timingPane = ScrollPane(timing)
        super.init(frame: .zero)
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

    override var isFlipped: Bool { true }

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
