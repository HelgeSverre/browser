import AppKit
import Networking

/// Making this application the one that opens web addresses, and separately Gopher, Gemini and file
/// server addresses.
extension Browser: NSMenuItemValidation {
    /// Whether macOS sends addresses with `scheme` to this application. Launch Services remembers an
    /// identifier, so another copy of the same bundle counts.
    private static func opensAddresses(with scheme: String) -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier, let address = URL(string: scheme + "://"),
            let handler = NSWorkspace.shared.urlForApplication(toOpen: address)
        else { return false }
        return Bundle(url: handler)?.bundleIdentifier == identifier
    }

    private static let fileServerSchemes = FileServerAddress.Service.allCases.map(\.rawValue)

    private static var isDefaultBrowser: Bool {
        opensAddresses(with: "http") && opensAddresses(with: "https")
    }

    /// macOS asks the user to confirm and keeps the old browser when they decline, which it reports
    /// as an error. The menu item shows the outcome either way.
    @objc func setAsDefaultBrowser(_ sender: Any?) {
        Self.requestAddresses(with: ["http", "https"])
    }

    /// Each of these is a choice of its own: another application may open those links for someone
    /// who browses the web here, and declining one leaves the others as they are.
    @objc func setAsDefaultGopherBrowser(_ sender: Any?) {
        Self.requestAddresses(with: ["gopher"])
    }

    @objc func setAsDefaultGeminiBrowser(_ sender: Any?) {
        Self.requestAddresses(with: ["gemini"])
    }

    @objc func setAsDefaultFileServerBrowser(_ sender: Any?) {
        Self.requestAddresses(with: Self.fileServerSchemes)
    }

    private static func requestAddresses(with schemes: [String]) {
        Task {
            // Confirming one scheme can settle others, and another request would ask again.
            for scheme in schemes where !opensAddresses(with: scheme) {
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
        let isDefault: Bool
        switch item.action {
        case #selector(setAsDefaultBrowser(_:)): isDefault = Self.isDefaultBrowser
        case #selector(setAsDefaultGopherBrowser(_:)): isDefault = Self.opensAddresses(with: "gopher")
        case #selector(setAsDefaultGeminiBrowser(_:)): isDefault = Self.opensAddresses(with: "gemini")
        case #selector(setAsDefaultFileServerBrowser(_:)):
            isDefault = Self.fileServerSchemes.allSatisfy { Self.opensAddresses(with: $0) }
        default: return true
        }
        item.state = isDefault ? .on : .off
        return !isDefault && Bundle.main.bundleIdentifier != nil
    }
}
