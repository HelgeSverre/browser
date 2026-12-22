import AppKit
import Layout

/// A tab as scripts see it. Cocoa makes a new one whenever a script names the tab.
@MainActor
@objc(ScriptTab)
final class ScriptTab: NSObject {
    let tab: BrowserTab

    init(_ tab: BrowserTab) {
        self.tab = tab
        super.init()
    }

    var window: BrowserWindow? { tab.host as? BrowserWindow }

    override nonisolated var objectSpecifier: NSScriptObjectSpecifier? {
        onMainThread {
            guard let window = window?.window, let container = window.objectSpecifier,
                let description = container.keyClassDescription
            else { return nil }
            return NSUniqueIDSpecifier(
                containerClassDescription: description,
                containerSpecifier: container,
                key: "scriptTabs",
                uniqueID: uniqueID
            )
        }
    }

    @objc var uniqueID: String { tab.id.raw.uuidString }
    @objc var title: String { tab.committedTitle }
    @objc var isLoading: Bool { tab.load == .loading }
    @objc var index: Int { (window?.strip.tabs.firstIndex { $0.id == tab.id } ?? -1) + 1 }

    /// The address of the page shown, or the one being opened while nothing has been shown yet.
    @objc var address: String {
        get { tab.current?.absoluteString ?? tab.addressText }
        set {
            do { try open(newValue) } catch {
                (error as? ScriptFailure)?.report()
            }
        }
    }

    /// Open what the address field would accept, without its search.
    func open(_ address: String) throws {
        switch AddressInput.resolve(address, searchTemplate: nil) {
        case .internal(let page): tab.show(page)
        case .web(let url), .search(let url): tab.open(url)
        case .invalid:
            throw ScriptFailure("“\(address)” is not an address Browser can open.", number: errAECoercionFail)
        }
    }

    @objc var isPinned: Bool {
        get { window?.strip.isPinned(tab.id) == true }
        set { if newValue != isPinned { window?.run(.pin, on: tab) } }
    }

    @objc var zoom: Int {
        get { tab.viewport.zoom.percent }
        set {
            guard BrowserWindow.zoomRange.contains(newValue) else {
                let (lowest, highest) = (
                    BrowserWindow.zoomRange.lowerBound, BrowserWindow.zoomRange.upperBound
                )
                ScriptFailure("Zoom goes from \(lowest) to \(highest) percent.", number: errAECoercionFail)
                    .report()
                return
            }
            tab.viewport.zoom = PageZoom(percent: newValue)
        }
    }

    @objc func handleCloseScriptCommand(_ command: NSCloseCommand) -> Any? {
        tab.close()
        return nil
    }

    /// Wait until the tab shows the page it is opening. A tab restored from the last session loads
    /// when it is first needed.
    func loaded() async throws {
        tab.loadRestored()
        while let loading = tab.loading, tab.load == .loading {
            await loading.value
            // A script in the page can start another navigation while this one ends.
            if tab.loading == loading { break }
        }
        if case .failed(let message) = tab.load { throw ScriptFailure(message) }
    }
}
