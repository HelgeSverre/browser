import Foundation
import Testing

@testable import Profile

@Suite struct SettingsTests {
    @Test func missingKeysTakeTheirDefaults() throws {
        var expected = Settings()
        expected.accent = .green
        expected.sidePanelWidth = 300
        #expect(try decode(Settings.self, #"{"accent": "green", "sidePanelWidth": 300}"#) == expected)
        #expect(try decode(Settings.self, "{}") == Settings())
    }

    @Test func anUnreadableValueFallsBackForItsKeyOnly() throws {
        let json = #"{"colorMode": "sepia", "compactTabs": "yes", "showsGroupLabels": false, "future": 1}"#
        var expected = Settings()
        expected.showsGroupLabels = false
        #expect(try decode(Settings.self, json) == expected)
    }

    @Test func aFileWithoutTheDeveloperPanelOpensWithItClosedAtTheBottom() throws {
        let old = try decode(Settings.self, #"{"bookmarksPosition": "side", "sidePanelWidth": 300}"#)
        #expect(!old.developerPanelIsOpen)
        #expect(old.developerPanelDock == .bottom)
        #expect(old.developerPanelHeight == 400 && old.developerPanelWidth == 480)
        // A value of the wrong kind is repaired alone; the readable ones beside it are kept.
        let json =
            #"{"developerPanelIsOpen": true, "developerPanelDock": "top", "developerPanelHeight": "tall", "developerPanelWidth": 512}"#
        var expected = Settings()
        expected.developerPanelIsOpen = true
        expected.developerPanelWidth = 512
        #expect(try decode(Settings.self, json) == expected)
    }

    @Test func everyKeyRoundTrips() throws {
        var settings = Settings()
        settings.colorMode = .dark
        settings.accent = .teal
        settings.bookmarksPosition = .bottom
        settings.showsFullAddress = false
        settings.compactTabs = true
        settings.showsGroupLabels = false
        settings.newTabOpensInSameGroup = false
        settings.sidePanelWidth = 310.5
        settings.downloadFolder = FileManager.default.temporaryDirectory.path
        settings.developerPanelIsOpen = true
        settings.developerPanelDock = .side
        settings.developerPanelHeight = 222.5
        settings.developerPanelWidth = 505
        settings.allowsJavaScriptFromAppleEvents = true
        settings.userAgent = .custom
        settings.customUserAgent = "Example/1.0"
        settings.geminiProxy = "proxy.test"
        settings.searchTemplate = "https://example.org/search?q=%s"
        let data = try ProfileFiles.encoder().encode(settings)
        #expect(try ProfileFiles.decoder().decode(Settings.self, from: data) == settings)

        // Explicitly disabling search persists across save and reload instead of reverting to default.
        settings.searchTemplate = nil
        let disabled = try ProfileFiles.encoder().encode(settings)
        #expect(try ProfileFiles.decoder().decode(Settings.self, from: disabled).searchTemplate == nil)
    }

    @Test func keysAreWrittenInSortedOrder() throws {
        let text = String(decoding: try ProfileFiles.encode(Settings(), version: 1), as: UTF8.self)
        let keys = text.matches(of: /"(\w+)"\s*:/).map { String($0.output.1) }
            .filter { $0 != "value" && $0 != "version" }
        #expect(keys.count == 16)
        #expect(keys == keys.sorted())
    }

    @Test func tilesArePinnedFavoritesInOrderUpToTheLimit() {
        let favorites = Favorites(
            pinned: ["a", "b", "c"].map { Favorite(title: $0.uppercased(), url: page($0)) }
        )
        #expect(favorites.tiles(limit: 2).map(\.title) == ["A", "B"])
        #expect(favorites.tiles(limit: 8).map(\.title) == ["A", "B", "C"])
        #expect(favorites.tiles(limit: -1).isEmpty)
    }

    @Test func favoritesDecodeWithoutTheirKeyAndRoundTrip() throws {
        #expect(try decode(Favorites.self, "{}") == Favorites())
        let favorites = Favorites(pinned: [Favorite(title: "Docs", url: page("docs"))])
        let data = try ProfileFiles.encoder().encode(favorites)
        #expect(try ProfileFiles.decoder().decode(Favorites.self, from: data) == favorites)
    }

    @Test func defaultSearchPresetsContainValidTemplatesAndMatchSavedAddresses() {
        let presets = SearchPreset.defaults
        #expect(!presets.isEmpty)
        #expect(presets.first?.template == Settings.defaultSearchTemplate)
        #expect(Set(presets.map(\.name)).count == presets.count)
        #expect(Set(presets.map(\.template)).count == presets.count)
        for preset in presets {
            #expect(preset.template.hasPrefix("https://"))
            #expect(preset.template.contains("%s"))
        }
        #expect(SearchPreset.matchIndex(for: Settings.defaultSearchTemplate) == 0)
        #expect(SearchPreset.matchIndex(for: presets.last?.template) == presets.count - 1)
        #expect(SearchPreset.matchIndex(for: "https://search.example/?q=%s") == nil)
        #expect(SearchPreset.matchIndex(for: nil) == nil)
    }
}
