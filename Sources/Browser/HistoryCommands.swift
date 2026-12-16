import AppKit
import Profile

extension BrowserWindow {
    static let historyCommands = [
        MenuCommand(menu: .history, title: "History", action: #selector(showHistory(_:)), key: "y"),
        MenuCommand(
            menu: .history,
            title: "Clear History…",
            action: #selector(clearHistory(_:)),
            isEnabled: { $0.history.canClear }
        ),
    ]

    @objc func showHistory(_ sender: Any?) { showSettings(section: .history) }

    @objc func clearHistory(_ sender: Any?) {
        if let window { history.askToClear(in: window) }
    }

    @objc func openVisit(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { selectedTab?.open(url) }
    }
}

/// Visits belong to the profile. Each window presents its own confirmation sheet.
@MainActor
final class HistoryController {
    let store: Store<BrowsingHistory>
    var canClear: Bool { !store.isReadOnly && !store.value.visits.isEmpty }

    init(store: Store<BrowsingHistory>) { self.store = store }

    var confirm: (NSWindow, @escaping @MainActor (Bool) -> Void) -> Void = { window, answer in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear browsing history?"
        alert.informativeText =
            "This removes all saved visits from this profile. Open tabs and bookmarks are kept."
        alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn) }
    }

    func askToClear(in window: NSWindow) {
        guard canClear else { return }
        confirm(window) { [store] confirmed in
            if confirmed { store.clearHistory() }
        }
    }
}

/// Populate the menu at opening time, never for key equivalent lookups.
@MainActor
final class HistoryMenu: NSObject, NSMenuDelegate {
    static let shared = HistoryMenu()

    func menuNeedsUpdate(_ menu: NSMenu) {
        let properties = menu.propertiesToUpdate
        guard
            properties.contains(.propertyItemTitle)
                || properties.contains(.propertyItemAccessibilityDescription)
        else {
            return
        }
        let front = (NSApp.mainWindow ?? NSApp.keyWindow)?.windowController as? BrowserWindow
        fill(menu, from: front)
    }

    func fill(_ menu: NSMenu, from window: BrowserWindow?) {
        while menu.numberOfItems > BrowserWindow.historyCommands.count {
            menu.removeItem(at: menu.numberOfItems - 1)
        }
        guard let window, !window.history.store.value.visits.isEmpty else { return }
        menu.addItem(.separator())
        for (index, visit) in window.history.store.value.visits.prefix(12).enumerated() {
            let item = menu.addItem(
                withTitle: visit.title.isEmpty ? visit.url.absoluteString : visit.title,
                action: #selector(BrowserWindow.openVisit(_:)),
                keyEquivalent: ""
            )
            let identifier = "history-visit-\(index + 1)"
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.setAccessibilityIdentifier(identifier)
            item.target = window
            item.representedObject = visit.url
            item.toolTip = "\(visit.url.absoluteString)\n\(visit.time.formatted())"
            item.setAccessibilityHelp(item.toolTip)
        }
    }
}
