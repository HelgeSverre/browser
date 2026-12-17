import AppKit
import Profile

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
