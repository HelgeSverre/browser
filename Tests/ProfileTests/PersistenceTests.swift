import Darwin
import Foundation
import Testing

@testable import Profile

/// A value at version 3, stored as a bare string at version 1 and as `{"text": …}` at version 2.
struct Note: Codable, Equatable, Sendable {
    var text: String
    var pinned: Bool
}

let noteMigrations: [Migration] = [
    { data in
        try JSONEncoder().encode(["text": JSONDecoder().decode(String.self, from: data)])
    },
    { data in
        let text = try JSONDecoder().decode([String: String].self, from: data)["text"] ?? ""
        return try JSONEncoder().encode(Note(text: text, pinned: false))
    },
]

@MainActor @Suite final class PersistenceTests {
    let directory = makeTemporaryDirectory()
    let scheduler = ManualWriteScheduler()

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func historyKeepsAllPageVisitsInCommitOrder() throws {
        let history = UserProfile().history
        history.record(url: URL(string: "about:start")!, title: "Start")
        history.record(url: URL(string: "https://name:pass@example.test/")!, title: "Private")
        history.record(url: URL(string: "gopher://name@example.test/")!, title: "Private")
        #expect(history.value.visits.isEmpty)
        history.record(url: URL(string: "gopher://example.test/1/docs")!, title: "Menu", at: day)
        history.record(url: URL(string: "gemini://example.test/docs")!, title: "Page", at: day)
        history.record(url: URL(string: "sftp://example.test/docs/")!, title: "Files", at: day)
        history.record(url: URL(string: "file:///tmp/notes.html")!, title: "Local", at: day)
        let titles = (1...1_010).map { "Visit \($0)" }
        for title in titles {
            history.record(url: page("read"), title: title, at: day)
        }
        let saved = try JSONEncoder().encode(history.value)
        let restored = try JSONDecoder().decode(BrowsingHistory.self, from: saved)
        #expect(restored.visits.map(\.title) == titles.reversed() + ["Local", "Files", "Page", "Menu"])
    }

    @Test func historyIsReadOnlyUnderALockAndClearingCannotBeUndoneByAQueuedWrite() throws {
        let profile = launch()
        let history = profile.history
        history.record(url: page("one"), title: "One", at: day)
        profile.flush()
        let other = launch().history
        #expect(other.isReadOnly)
        other.record(url: page("two"), title: "Two")
        other.clearHistory()
        #expect(other.value.visits == [.init(time: day, title: "One", url: page("one"))])

        history.record(url: page("three"), title: "Three")
        let late = scheduler.takePending()
        history.clearHistory()
        for write in late { write() }
        #expect(history.value.visits.isEmpty)
        #expect(try stored(BrowsingHistory.self, in: "history.json").visits.isEmpty)
        #expect(!exists("history.json.bak"))
    }

    @Test func clearingHistoryCannotBeUndoneByBackupRecovery() throws {
        do {
            let profile = launch()
            profile.history.record(url: page("one"), title: "One", at: day)
            profile.flush()
        }
        try FileManager.default.moveItem(at: url("history.json"), to: url("history.json.bak"))
        #expect(launch().history.value.visits.isEmpty)
        try put("invalid", at: "history.json")
        let history = launch().history
        #expect(history.value.visits.isEmpty)
        #expect(history.failure == .corrupt)
        #expect(exists("history.json"))
    }

    @Test func aSupersededWriteCannotPublishVisitsAfterAFailedClear() throws {
        let profile = launch()
        let history = profile.history
        history.record(url: page("one"), title: "One")
        let late = scheduler.takePending()
        try #require(!late.isEmpty)
        let file = url("history.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        history.clearHistory()
        try #require(history.failure == .write)
        try FileManager.default.removeItem(at: file)
        for write in late { write() }
        #expect(!exists("history.json"))
        #expect(history.failure == .write)
        profile.flush()
        #expect(history.failure == nil)
        #expect(try stored(BrowsingHistory.self, in: "history.json").visits.isEmpty)
    }

    // MARK: Writing

    @Test func threeUpdatesCoalesceIntoOneWrite() throws {
        let profile = launch()
        for width in [240.0, 250, 260] {
            profile.settings.update { $0.sidePanelWidth = width }
        }
        #expect(scheduler.pendingCount == 1)
        #expect(!exists("settings.json"))
        #expect(scheduler.runPending() == 1)
        #expect(try stored(Settings.self, in: "settings.json").sidePanelWidth == 260)
        #expect(!exists("settings.json.bak"))
    }

    @Test func aWriteQueuedBeforeFlushThatRunsAfterItIsDropped() throws {
        let profile = launch()
        profile.settings.update { $0.accent = .green }
        scheduler.runPending()
        profile.settings.update { $0.accent = .orange }
        let late = scheduler.takePending()
        profile.settings.update { $0.accent = .teal }
        profile.flush()
        for work in late {
            work()
        }
        #expect(late.count == 1)
        #expect(scheduler.runPending() == 0)
        #expect(try stored(Settings.self, in: "settings.json").accent == .teal)
        #expect(try stored(Settings.self, in: "settings.json.bak").accent == .green)
    }

    @Test func flushWritesOnlyUnsavedChanges() throws {
        let profile = launch()
        profile.flush()
        #expect(!exists("settings.json"))
        profile.settings.update { $0.compactTabs = true }
        profile.flush()
        #expect(try stored(Settings.self, in: "settings.json").compactTabs)
        #expect(scheduler.runPending() == 0)
        profile.flush()
        #expect(!exists("settings.json.bak"))
    }

    @Test func aFailedWriteKeepsTheChangeAndTheNextChangeRetries() async throws {
        let profile = launch()
        var reported = false
        profile.onWriteFailure = { reported = true }
        try setPermissions(0o555)
        profile.settings.update { $0.accent = .purple }
        scheduler.runPending()
        try setPermissions(0o755)
        #expect(profile.settings.failure == .write)
        #expect(profile.settings.value.accent == .purple)
        #expect(!exists("settings.json"))
        profile.settings.update { $0.compactTabs = true }
        scheduler.runPending()
        #expect(profile.settings.failure == nil)
        let saved = try stored(Settings.self, in: "settings.json")
        #expect(saved.accent == .purple)
        #expect(saved.compactTabs)
        // A retry on the same turn resolved the problem before the main queue could show a warning.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(!reported)
    }

    @Test(arguments: ["settings.json.tmp", "settings.json.bak", "settings.json"])
    func writingPreservesExistingDirectories(at path: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url(path), withIntermediateDirectories: true)
        let marker = path + "/kept"
        try put("keep", at: marker)
        if path != "settings.json" {
            try ProfileFiles.encode(Settings(), version: 1).write(to: url("settings.json"))
        }
        let profile = launch()
        profile.settings.update { $0.accent = .green }
        profile.flush()
        #expect(exists(marker))
        if path == "settings.json.tmp" {
            #expect(try stored(Settings.self, in: "settings.json").accent == .green)
        } else if path == "settings.json.bak" {
            #expect(profile.settings.failure == .write)
            #expect(try stored(Settings.self, in: "settings.json") == Settings())
        }
    }

    @Test func eachStoreWritesAVersionedEnvelope() throws {
        let profile = launch()
        try profile.bookmarks.update { try $0.add(link("Docs"), to: $0.bar, at: nil) }
        profile.flush()
        let data = try Data(contentsOf: url("bookmarks.json"))
        let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(envelope.keys) == ["value", "version"])
        #expect(envelope["version"] as? Int == 1)
        #expect(String(decoding: data, as: UTF8.self).contains(#""2027-01-15T08:00:00Z""#))
    }

    @Test func equalValuesWriteIdenticalBytes() throws {
        let one = directory.appending(path: "one")
        let two = directory.appending(path: "two")
        let first = link("A")
        let second = link("B")
        let built = launch(one)
        let rebuilt = launch(two)
        try built.bookmarks.update { tree in
            try tree.add(first, to: tree.bar, at: nil)
            try tree.add(second, to: tree.bar, at: nil)
        }
        try rebuilt.bookmarks.update { tree in
            try tree.add(second, to: tree.bar, at: nil)
            try tree.add(first, to: tree.bar, at: 0)
        }
        built.settings.update { $0.accent = .green }
        rebuilt.settings.update { $0.compactTabs = true }
        rebuilt.settings.update { $0.accent = .green }
        rebuilt.settings.update { $0.compactTabs = false }
        built.flush()
        rebuilt.flush()
        for name in ["bookmarks.json", "settings.json"] {
            let written = try Data(contentsOf: one.appending(path: name))
            #expect(written == (try Data(contentsOf: two.appending(path: name))))
        }
    }

    @Test func valuesSurviveARelaunch() throws {
        let docs = page("docs")
        do {
            let profile = launch()
            try profile.bookmarks.update {
                try $0.add(Bookmark(title: "Docs", url: docs, added: day), to: $0.bar, at: nil)
            }
            profile.favorites.update { $0.pinned.append(Favorite(title: "Docs", url: docs)) }
            profile.settings.update { $0.colorMode = .dark }
            profile.flush()
        }
        let relaunched = launch()
        let tree = relaunched.bookmarks.value
        #expect(titles(tree, in: tree.bar) == ["Docs"])
        #expect(relaunched.favorites.value.pinned.map(\.url) == [docs])
        #expect(relaunched.settings.value.colorMode == .dark)
        #expect(relaunched.settings.failure == nil)
    }

    // MARK: Reading

    @Test func aCorruptFileIsSetAsideAndTheDefaultsLoad() throws {
        try put("not json", at: "settings.json")
        let profile = launch()
        #expect(profile.settings.value == Settings())
        #expect(profile.settings.failure == .corrupt)
        #expect(!exists("settings.json"))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        let aside = try #require(names.first { $0.hasPrefix("settings.corrupt-") && $0.hasSuffix(".json") })
        #expect(try String(contentsOf: url(aside), encoding: .utf8) == "not json")
        profile.settings.update { $0.accent = .pink }
        scheduler.runPending()
        #expect(try stored(Settings.self, in: "settings.json").accent == .pink)
    }

    @Test(arguments: [
        "",
        #"{"version": 1, "value": "#,
        #"{"version": 1, "value": ["not", "an", "object"]}"#,
        #"{"version": 0, "value": {}}"#,
        #"{"value": {}}"#,
        #"{"version": 1}"#,
    ])
    func aCorruptFileFallsBackToTheBackup(contents: String) throws {
        var saved = Settings()
        saved.accent = .green
        try put(contents, at: "settings.json")
        try ProfileFiles.encode(saved, version: 1).write(to: url("settings.json.bak"))
        do {
            let profile = launch()
            #expect(profile.settings.value == saved)
            #expect(profile.settings.failure == .corrupt)
            profile.flush()
        }
        let reopened = launch()
        #expect(reopened.settings.value == saved)
        #expect(reopened.settings.failure == nil)
        #expect(try stored(Settings.self, in: "settings.json.bak") == saved)
    }

    @Test(arguments: ["settings.json", "settings.json.bak"])
    func aFileFromANewerBuildLoadsReadOnlyAndIsNeverWritten(at path: String) throws {
        let newer = #"{"version": 2, "value": {"accent": "purple", "laterKey": true}}"#
        try put(newer, at: path)
        let profile = launch()
        #expect(profile.settings.value.accent == .purple)
        #expect(profile.settings.failure == .newerVersion)
        profile.settings.update { $0.accent = .teal }
        profile.flush()
        #expect(scheduler.runPending() == 0)
        #expect(profile.settings.value.accent == .teal)
        #expect(try String(contentsOf: url(path), encoding: .utf8) == newer)
        #expect(!exists(path == "settings.json" ? "settings.json.bak" : "settings.json"))
    }

    @Test func aNewerFileThatDoesNotDecodeIsKeptAndTheDefaultsLoad() throws {
        let newer = #"{"version": 3, "value": "reshaped"}"#
        try put(newer, at: "settings.json")
        let profile = launch()
        #expect(profile.settings.value == Settings())
        #expect(profile.settings.failure == .newerVersion)
        #expect(try String(contentsOf: url("settings.json"), encoding: .utf8) == newer)
    }

    @Test(arguments: [(1, #""hello""#), (2, #"{"text": "hello"}"#)])
    func anOlderFileMigratesOneVersionAtATime(version: Int, value: String) throws {
        try put(#"{"version": \#(version), "value": \#(value)}"#, at: "notes.json")
        let profile = launch()
        let notes = profile.store("notes", default: Note(text: "", pinned: true), migrations: noteMigrations)
        #expect(notes.value == Note(text: "hello", pinned: false))
        #expect(notes.failure == nil)
        notes.update { $0.pinned = true }
        profile.flush()
        let envelope =
            try JSONSerialization.jsonObject(with: Data(contentsOf: url("notes.json"))) as? [String: Any]
        #expect(envelope?["version"] as? Int == 3)
        #expect(try stored(Note.self, in: "notes.json") == Note(text: "hello", pinned: true))
    }

    // MARK: Locking

    @Test func aSecondOpenerOfTheProfileIsReadOnly() throws {
        let first = launch()
        first.settings.update { $0.accent = .green }
        first.flush()
        let second = launch()
        #expect(first.settings.failure == nil)
        #expect(second.settings.failure == .locked)
        #expect(second.settings.value.accent == .green)
        second.settings.update { $0.accent = .pink }
        second.flush()
        scheduler.runPending()
        #expect(try stored(Settings.self, in: "settings.json").accent == .green)
        withExtendedLifetime(first) {}
    }

    @Test func theLockBelongsToTheOpenDescriptorHoldingIt() throws {
        let held = try holdLock()
        #expect(ProfileFiles(directory: directory).isReadOnly)
        close(held)
        var owner: ProfileFiles? = ProfileFiles(directory: directory)
        #expect(owner?.isReadOnly == false)
        #expect(ProfileFiles(directory: directory).isReadOnly)
        owner = nil
        #expect(!ProfileFiles(directory: directory).isReadOnly)
    }

    @Test(arguments: [true, false])
    func aReadOnlyProfileLeavesACorruptFileInPlace(lockHeld: Bool) throws {
        try put("not json", at: "favorites.json")
        try put(#"{"version":1,"value":{"accent":"teal"}}"#, at: "settings.json.bak")
        let held = lockHeld ? try holdLock() : nil
        defer { if let held { close(held) } }
        if !lockHeld {
            try FileManager.default.createDirectory(
                at: url("profile.lock"),
                withIntermediateDirectories: false
            )
        }
        let profile = launch()
        #expect(profile.settings.value.accent == .teal)
        profile.settings.update { $0.accent = .green }
        profile.flush()
        #expect(!exists("settings.json"))
        #expect(profile.favorites.failure == .locked)
        #expect(profile.favorites.value == Favorites())
        #expect(try String(contentsOf: url("favorites.json"), encoding: .utf8) == "not json")
    }

    // MARK: Helpers

    private func launch(_ location: URL? = nil) -> UserProfile {
        UserProfile(location: .directory(location ?? directory), scheduler: scheduler)
    }

    private func url(_ name: String) -> URL {
        directory.appending(path: name)
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: url(name).path(percentEncoded: false))
    }

    private func stored<Value: Decodable>(_ type: Value.Type, in name: String) throws -> Value {
        try ProfileFiles.decoder().decode(Envelope<Value>.self, from: Data(contentsOf: url(name))).value
    }

    private func put(_ text: String, at name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url(name))
    }

    private func setPermissions(_ mode: Int) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: mode],
            ofItemAtPath: directory.path(percentEncoded: false)
        )
    }

    /// Locks the profile through a descriptor of its own, as another process would.
    private func holdLock() throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = Darwin.open(url("profile.lock").path(percentEncoded: false), O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        return descriptor
    }
}
