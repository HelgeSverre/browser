import AppKit
import Profile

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
