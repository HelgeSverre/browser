import AppKit
import Interface
import Workspace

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
