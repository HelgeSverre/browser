import AppKit

/// A scripted window. `NSWindow` answers for its title, bounds and state.
extension ChromeWindow {
    private var browserWindow: BrowserWindow? { windowController as? BrowserWindow }

    override nonisolated var objectSpecifier: NSScriptObjectSpecifier? {
        onMainThread {
            guard let application = NSApp.scriptDescription else { return nil }
            return NSUniqueIDSpecifier(
                containerClassDescription: application,
                containerSpecifier: nil,
                key: "scriptWindows",
                uniqueID: windowNumber
            )
        }
    }

    @objc var scriptTabs: [ScriptTab] {
        guard let browserWindow else { return [] }
        return browserWindow.strip.tabs.compactMap { browserWindow.tabs[$0.id] }.map(ScriptTab.init)
    }

    @objc var scriptActiveTab: ScriptTab? {
        get { browserWindow?.selectedTab.map(ScriptTab.init) }
        set {
            guard let browserWindow, let tab = newValue?.tab, tab.host === browserWindow else {
                ScriptFailure("That tab is not in this window.", number: errAENoSuchObject).report()
                return
            }
            browserWindow.select(tab)
        }
    }

    /// Counted from 1, and 0 without a selected tab.
    @objc var scriptActiveTabIndex: Int {
        get { scriptActiveTab?.index ?? 0 }
        set {
            let tabs = scriptTabs
            guard tabs.indices.contains(newValue - 1) else {
                ScriptFailure("There is no tab \(newValue).", number: errAEIllegalIndex).report()
                return
            }
            browserWindow?.select(tabs[newValue - 1].tab)
        }
    }

    /// The window's place among the browser windows from front to back, counted from 1.
    @objc var scriptIndex: Int {
        get { (browserWindow?.browser?.scriptWindows.firstIndex(of: self) ?? 0) + 1 }
        set {
            let others = (browserWindow?.browser?.scriptWindows ?? []).filter { $0 !== self }
            guard (1...others.count + 1).contains(newValue) else {
                ScriptFailure("There is no window \(newValue).", number: errAEIllegalIndex).report()
                return
            }
            if newValue == 1 {
                makeKeyAndOrderFront(nil)
            } else {
                order(.below, relativeTo: others[newValue - 2].windowNumber)
            }
        }
    }
}
