import Foundation

/// The user's preferences.
///
/// Every key is optional in the file. A missing or unreadable value takes its default and leaves the other
/// keys alone, so a file from an older or a newer build still loads.
public struct Settings: Codable, Sendable, Equatable {
    public enum ColorMode: String, Codable, Sendable {
        case light, dark, system
    }

    public enum BookmarksPosition: String, Codable, Sendable {
        case top, side, bottom, hidden
    }

    /// The edge of the page the developer panel sits at.
    public enum DeveloperPanelDock: String, Codable, Sendable {
        case bottom, side
    }

    /// The same six hues as the interface kit and tab groups; the browser maps between them.
    public enum Accent: String, Codable, Sendable, CaseIterable {
        case blue, orange, green, purple, pink, teal
    }

    /// What the browser tells websites it is.
    public enum UserAgent: String, Codable, Sendable, CaseIterable {
        case browser, chrome, firefox, safari, custom
    }

    public var colorMode = ColorMode.system
    public var accent = Accent.blue
    public var bookmarksPosition = BookmarksPosition.hidden
    public var showsFullAddress = true, compactTabs = false, showsGroupLabels = true
    public var newTabOpensInSameGroup = true
    public var sidePanelWidth = 236.0
    public var developerPanelIsOpen = false
    public var developerPanelDock = DeveloperPanelDock.bottom
    /// The panel's height while it is docked at the bottom, and its width while it is at the side.
    public var developerPanelHeight = 400.0, developerPanelWidth = 480.0
    /// Whether scripts of other applications may run JavaScript in pages.
    public var allowsJavaScriptFromAppleEvents = false
    /// The default search address template used for typed queries that are not URLs.
    public static let defaultSearchTemplate = "https://search.brave.com/search?q=%s"

    /// A search address for typed text that is not a URL; `nil` turns the search fallback off.
    public var searchTemplate: String? = defaultSearchTemplate
    public var userAgent = UserAgent.browser
    /// What `UserAgent.custom` sends.
    public var customUserAgent = ""
    /// The `host` or `host:port` that fetches Gemini pages. Nil connects to each server.
    public var geminiProxy: String?
    /// A custom absolute directory. Nil uses the system Downloads directory.
    public var downloadFolder: String?

    public var downloadDirectory: URL {
        if let downloadFolder, downloadFolder.hasPrefix("/"), !downloadFolder.contains("\0") {
            return URL(fileURLWithPath: downloadFolder, isDirectory: true)
        }
        return .downloadsDirectory
    }

    private enum CodingKeys: String, CodingKey {
        case colorMode, accent, bookmarksPosition, showsFullAddress, compactTabs, showsGroupLabels
        case newTabOpensInSameGroup, sidePanelWidth, downloadFolder, developerPanelIsOpen
        case developerPanelDock, developerPanelHeight, developerPanelWidth, searchTemplate
        case allowsJavaScriptFromAppleEvents, userAgent, customUserAgent, geminiProxy
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, or fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let defaults = Settings()
        colorMode = value(.colorMode, or: defaults.colorMode)
        accent = value(.accent, or: defaults.accent)
        bookmarksPosition = value(.bookmarksPosition, or: defaults.bookmarksPosition)
        showsFullAddress = value(.showsFullAddress, or: defaults.showsFullAddress)
        compactTabs = value(.compactTabs, or: defaults.compactTabs)
        showsGroupLabels = value(.showsGroupLabels, or: defaults.showsGroupLabels)
        newTabOpensInSameGroup = value(.newTabOpensInSameGroup, or: defaults.newTabOpensInSameGroup)
        sidePanelWidth = value(.sidePanelWidth, or: defaults.sidePanelWidth)
        downloadFolder = try? container.decodeIfPresent(String.self, forKey: .downloadFolder)
        geminiProxy = try? container.decodeIfPresent(String.self, forKey: .geminiProxy)
        developerPanelIsOpen = value(.developerPanelIsOpen, or: defaults.developerPanelIsOpen)
        developerPanelDock = value(.developerPanelDock, or: defaults.developerPanelDock)
        developerPanelHeight = value(.developerPanelHeight, or: defaults.developerPanelHeight)
        developerPanelWidth = value(.developerPanelWidth, or: defaults.developerPanelWidth)
        allowsJavaScriptFromAppleEvents = value(
            .allowsJavaScriptFromAppleEvents,
            or: defaults.allowsJavaScriptFromAppleEvents
        )
        userAgent = value(.userAgent, or: defaults.userAgent)
        customUserAgent = value(.customUserAgent, or: defaults.customUserAgent)
        if !container.contains(.searchTemplate) {
            searchTemplate = defaults.searchTemplate
        } else if (try? container.decodeNil(forKey: .searchTemplate)) == true {
            searchTemplate = nil
        } else {
            searchTemplate =
                (try? container.decode(String.self, forKey: .searchTemplate)) ?? defaults.searchTemplate
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(colorMode, forKey: .colorMode)
        try container.encode(accent, forKey: .accent)
        try container.encode(bookmarksPosition, forKey: .bookmarksPosition)
        try container.encode(showsFullAddress, forKey: .showsFullAddress)
        try container.encode(compactTabs, forKey: .compactTabs)
        try container.encode(showsGroupLabels, forKey: .showsGroupLabels)
        try container.encode(newTabOpensInSameGroup, forKey: .newTabOpensInSameGroup)
        try container.encode(sidePanelWidth, forKey: .sidePanelWidth)
        try container.encodeIfPresent(downloadFolder, forKey: .downloadFolder)
        try container.encodeIfPresent(geminiProxy, forKey: .geminiProxy)
        try container.encode(developerPanelIsOpen, forKey: .developerPanelIsOpen)
        try container.encode(developerPanelDock, forKey: .developerPanelDock)
        try container.encode(developerPanelHeight, forKey: .developerPanelHeight)
        try container.encode(developerPanelWidth, forKey: .developerPanelWidth)
        try container.encode(allowsJavaScriptFromAppleEvents, forKey: .allowsJavaScriptFromAppleEvents)
        try container.encode(userAgent, forKey: .userAgent)
        try container.encode(customUserAgent, forKey: .customUserAgent)
        try container.encode(searchTemplate, forKey: .searchTemplate)
    }
}
