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

    public var colorMode = ColorMode.system
    public var accent = Accent.blue
    public var bookmarksPosition = BookmarksPosition.top
    public var showsFullAddress = true, compactTabs = false, showsGroupLabels = true
    public var newTabOpensInSameGroup = true
    public var sidePanelWidth = 236.0
    public var developerPanelIsOpen = false
    public var developerPanelDock = DeveloperPanelDock.bottom
    /// The panel's height while it is docked at the bottom, and its width while it is at the side.
    public var developerPanelHeight = 400.0, developerPanelWidth = 480.0
    /// A search address for typed text that is not a URL; `nil` turns the search fallback off.
    public var searchTemplate: String?
    /// A custom absolute directory. Nil uses the system Downloads directory.
    public var downloadFolder: String?

    public var downloadDirectory: URL {
        if let downloadFolder, downloadFolder.hasPrefix("/"), !downloadFolder.contains("\0") {
            return URL(fileURLWithPath: downloadFolder, isDirectory: true)
        }
        return .downloadsDirectory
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
        developerPanelIsOpen = value(.developerPanelIsOpen, or: defaults.developerPanelIsOpen)
        developerPanelDock = value(.developerPanelDock, or: defaults.developerPanelDock)
        developerPanelHeight = value(.developerPanelHeight, or: defaults.developerPanelHeight)
        developerPanelWidth = value(.developerPanelWidth, or: defaults.developerPanelWidth)
        searchTemplate = try? container.decodeIfPresent(String.self, forKey: .searchTemplate)
    }
}
