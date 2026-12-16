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
        searchTemplate = try? container.decodeIfPresent(String.self, forKey: .searchTemplate)
    }
}
