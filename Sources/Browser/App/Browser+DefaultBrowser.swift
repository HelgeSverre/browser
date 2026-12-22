import AppKit

/// Making this application the one that opens web addresses.
extension Browser: NSMenuItemValidation {
    /// Whether macOS sends addresses with `scheme` to this application. Launch Services remembers an
    /// identifier, so another copy of the same bundle counts.
    private static func opensAddresses(with scheme: String) -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier, let address = URL(string: scheme + "://"),
            let handler = NSWorkspace.shared.urlForApplication(toOpen: address)
        else { return false }
        return Bundle(url: handler)?.bundleIdentifier == identifier
    }

    private static var isDefaultBrowser: Bool {
        opensAddresses(with: "http") && opensAddresses(with: "https")
    }

    /// macOS asks the user to confirm and keeps the old browser when they decline, which it reports
    /// as an error. The menu item shows the outcome either way.
    @objc func setAsDefaultBrowser(_ sender: Any?) {
        Task {
            // Confirming one scheme can settle both, and a second request would ask again.
            for scheme in ["http", "https"] where !Self.opensAddresses(with: scheme) {
                do {
                    try await NSWorkspace.shared.setDefaultApplication(
                        at: Bundle.main.bundleURL,
                        toOpenURLsWithScheme: scheme
                    )
                } catch { return }
            }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleJavaScriptFromAppleEvents(_:)) {
            item.state = profile.settings.value.allowsJavaScriptFromAppleEvents ? .on : .off
        }
        guard item.action == #selector(setAsDefaultBrowser(_:)) else { return true }
        let isDefault = Self.isDefaultBrowser
        item.state = isDefault ? .on : .off
        return !isDefault && Bundle.main.bundleIdentifier != nil
    }
}
