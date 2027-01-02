import Foundation
import Testing

@testable import Profile

@MainActor @Suite final class SitePermissionsTests {
    let directory = makeTemporaryDirectory()
    let scheduler = ManualWriteScheduler()
    let site = "https://example.org"

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func launch() -> UserProfile {
        UserProfile(location: .directory(directory), scheduler: scheduler)
    }

    private var file: URL { directory.appending(path: "permissions.json") }

    @Test func anAnswerIsKeptPerSiteAndCapabilityAndSurvivesARelaunch() throws {
        var profile: UserProfile? = launch()
        let permissions = try #require(profile).permissions
        permissions.remember(.allow, for: .camera, site: site)
        permissions.remember(.block, for: .notifications, site: "https://news.example")
        permissions.setFallback(.block, for: .location)
        #expect(permissions.value.answer(for: .camera, site: site) == .allow)
        #expect(permissions.value.answer(for: .microphone, site: site) == nil)
        #expect(permissions.value.answer(for: .camera, site: "https://example.org:8443") == nil)
        profile?.flush()
        profile = nil

        let restored = launch().permissions.value
        #expect(
            restored.entries == [
                .init(site: site, capability: .camera, answer: .allow),
                .init(site: "https://news.example", capability: .notifications, answer: .block),
            ]
        )
        #expect(restored.fallback(for: .location) == .block)
        #expect(restored.fallback(for: .camera) == .ask)
    }

    @Test(arguments: [
        "null", "about:blank", "file:///tmp/page.html", "https://name:pass@example.org",
        "https://example.org/path", "",
    ])
    func onlyAWebOriginCanBeRemembered(site: String) {
        let permissions = UserProfile().permissions
        permissions.remember(.allow, for: .microphone, site: site)
        #expect(permissions.value.entries.isEmpty)
    }

    @Test func ordinaryAndSystemExclusiveAnswersSurviveIndependently() throws {
        let loaded = try decode(
            SitePermissions.self,
            """
            {"sites":{"https://example.org":{"midi":"allow","midi-sysex":"block"}}}
            """
        )
        #expect(loaded.entries.map { $0.capability.rawValue } == ["midi", "midi-sysex"])
        #expect(loaded.entries.map(\.answer) == [.allow, .block])
    }

    @Test func aDelegatedGrantIsScopedToBothOriginsAndCannotOutliveRevocation() throws {
        let frame = "https://frame.test"
        do {
            let profile = launch()
            profile.permissions.remember(.allow, for: .midiSysex, site: site, embeddedOrigin: frame)
            profile.permissions.remember(.allow, for: .midi, site: site)
            profile.permissions.remember(.allow, for: .midiSysex, site: site, embeddedOrigin: "null")
            profile.flush()
        }
        let reloaded = launch()
        let saved = reloaded.permissions
        try #require(!saved.isReadOnly)
        #expect(saved.value.entries.count == 2)
        #expect(saved.value.answer(for: .midiSysex, site: site, embeddedOrigin: frame) == .allow)
        #expect(saved.value.answer(for: .midiSysex, site: site) == nil)
        #expect(saved.value.answer(for: .midiSysex, site: frame) == nil)
        saved.remember(.block, for: .midi, site: site, embeddedOrigin: frame)
        saved.forget(.midi, site: site, embeddedOrigin: frame)
        #expect(saved.value.entries == [.init(site: site, capability: .midi, answer: .allow)])
        saved.remember(.allow, for: .midiSysex, site: site, embeddedOrigin: frame)
        saved.forget(site: site)
        #expect(saved.value.entries.isEmpty)
    }

    @Test func forgettingIsWrittenAtOnceAndLeavesNoBackup() throws {
        let profile = launch()
        let permissions = profile.permissions
        permissions.remember(.allow, for: .camera, site: site)
        permissions.remember(.allow, for: .microphone, site: site)
        profile.flush()

        permissions.forget(.camera, site: site)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("camera") == false)
        permissions.forget(site: site)
        #expect(permissions.value.entries.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("example.org") == false)
        #expect(FileManager.default.fileExists(atPath: file.path + ".bak") == false)
    }

    @Test func aMemoryProfileRemembersWithoutWritingAndAFileFromAnotherBuildStillLoads() throws {
        let memory = UserProfile().permissions
        memory.remember(.block, for: .location, site: site)
        #expect(memory.value.answer(for: .location, site: site) == .block)
        #expect(FileManager.default.fileExists(atPath: file.path) == false)

        let loaded = try decode(
            SitePermissions.self,
            """
            {"sites": {"https://example.org": {"camera": "allow", "teleport": "allow", "location": "maybe"},
                       "null": {"camera": "allow"}},
             "fallbacks": {"notifications": "block", "camera": "sometimes"}}
            """
        )
        #expect(loaded.entries == [.init(site: site, capability: .camera, answer: .allow)])
        #expect(loaded.fallback(for: .notifications) == .block)
        #expect(loaded.fallback(for: .camera) == .ask)
    }
}
