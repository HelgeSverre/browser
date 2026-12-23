import AppKit

/// Making this application the one that opens web addresses.
extension Browser: NSMenuItemValidation {
    private static let webSchemes = ["http", "https"]

    /// The menu item shows the outcome, whether the user confirms or declines.
    @objc func setAsDefaultBrowser(_ sender: Any?) {
        Task { await LinkHandler.system.makeDefault(for: Self.webSchemes) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleJavaScriptFromAppleEvents(_:)) {
            item.state = profile.settings.value.allowsJavaScriptFromAppleEvents ? .on : .off
        }
        guard item.action == #selector(setAsDefaultBrowser(_:)) else { return true }
        let isDefault = LinkHandler.system.isDefault(for: Self.webSchemes)
        item.state = isDefault ? .on : .off
        return !isDefault && LinkHandler.system.isAvailable
    }
}
