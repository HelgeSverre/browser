import AppKit
import Interface

/// The Network tool of one window: it follows the requests of the tab in front and records them
/// for a tab from the first time the tool is shown for it until the panel is closed, so a tab whose
/// requests nobody looks at pays nothing.
@MainActor
final class NetworkToolController {
    private struct Recorded {
        weak var tab: BrowserTab?
    }

    let model = NetworkModel()
    let view: NetworkToolView
    /// The tabs this window has turned recording on for.
    private var recorded: [Recorded] = []
    private weak var tab: BrowserTab?

    /// Whether the tool is in front in an open panel.
    var isShowing = false {
        didSet { if isShowing != oldValue { record() } }
    }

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
        record()
    }

    /// Start recording for the tab in front while the tool shows.
    private func record() {
        guard isShowing, let tab, let feed = tab.network else { return }
        recorded.removeAll { $0.tab == nil || $0.tab === tab }
        recorded.append(Recorded(tab: tab))
        if !feed.recording.get() { feed.recording.set(true) }
    }

    /// Stop recording for every tab. The panel calls this when it closes.
    func stopRecording() {
        for entry in recorded { entry.tab?.networkFeed.recording.set(false) }
        recorded = []
    }

    func clear() { model.clear() }

    /// Stop listening and recording. The window calls this as it closes.
    func close() {
        stopRecording()
        tab = nil
        model.attach(nil)
    }
}
