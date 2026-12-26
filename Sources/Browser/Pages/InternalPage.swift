import Foundation

/// A page the shell draws itself instead of loading a document. Each has an `about:` address that only
/// user-initiated navigation accepts; documents can never navigate to one.
enum InternalPage: Hashable, Sendable, CaseIterable {
    /// The settings sections the settings page shows, in navigation order.
    enum SettingsSection: String, Hashable, Sendable, CaseIterable {
        case appearance, tabs, bookmarks, search, privacy
        case adBlocker = "ad-blocker"
        case history, downloads, advanced

        var title: String {
            switch self {
            case .appearance: "Appearance"
            case .tabs: "Tabs"
            case .bookmarks: "Bookmarks"
            case .search: "Search"
            case .privacy: "Privacy"
            case .adBlocker: "Adblocker"
            case .history: "History"
            case .downloads: "Downloads"
            case .advanced: "Advanced"
            }
        }
    }

    /// What a new tab shows.
    case start
    case terminal
    case settings(SettingsSection)

    static var allCases: [InternalPage] {
        [.start, .terminal] + SettingsSection.allCases.map(InternalPage.settings)
    }

    /// Reads `about:start`, `about:terminal`, `about:settings` (the first section) and
    /// `about:settings/<section>`, ignoring case. Anything else, including a query or fragment, is not an
    /// internal page.
    ///
    /// The section is a path segment rather than a fragment because Foundation percent-encodes `#` in an
    /// `about:` URL, which would show as `%23` in the address field.
    init?(url: URL) {
        let address = url.absoluteString.lowercased()
        guard address.hasPrefix("about:") else { return nil }
        let segments = address.dropFirst("about:".count).split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        switch (segments.first, segments.count) {
        case ("start", 1):
            self = .start
        case ("terminal", 1):
            self = .terminal
        case ("settings", 1):
            self = .settings(.appearance)
        case ("settings", 2):
            guard let section = SettingsSection(rawValue: String(segments[1])) else { return nil }
            self = .settings(section)
        default:
            return nil
        }
    }

    var url: URL {
        switch self {
        case .start: URL(string: "about:start")!
        case .terminal: URL(string: "about:terminal")!
        case .settings(let section): URL(string: "about:settings/" + section.rawValue)!
        }
    }

    /// The tab title while the page is shown.
    var title: String {
        switch self {
        case .start: "New Tab"
        case .terminal: "Terminal"
        case .settings: "Settings"
        }
    }
}
