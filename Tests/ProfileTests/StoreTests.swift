import Foundation
import Testing

@testable import Profile

@MainActor @Suite struct StoreTests {
    @Test func updateNotifiesObserversWithTheOldAndNewValue() {
        let profile = UserProfile()
        let log = Log<[Settings.Accent]>()
        let observation = profile.settings.observe { old, new in
            log.entries.append([old.accent, new.accent])
        }
        profile.settings.update { $0.accent = .green }
        profile.settings.update { $0.accent = .green }
        profile.settings.update { $0.accent = .teal }
        #expect(log.entries == [[.blue, .green], [.green, .teal]])
        #expect(profile.settings.value.accent == .teal)
        observation.cancel()
    }

    @Test func anObserverStopsWhenCancelledOrReleased() {
        let profile = UserProfile()
        let log = Log<String>()
        let cancelled = profile.settings.observe { _, _ in log.entries.append("cancelled") }
        var released: Observation? = profile.settings.observe { _, _ in log.entries.append("released") }
        profile.settings.update { $0.compactTabs = true }
        #expect(released != nil)
        cancelled.cancel()
        released = nil
        profile.settings.update { $0.compactTabs = false }
        #expect(log.entries == ["cancelled", "released"])
    }

    @Test func aThrowingUpdateChangesNothing() {
        struct Refusal: Error {}
        let profile = UserProfile()
        let log = Log<Settings>()
        let observation = profile.settings.observe { _, new in log.entries.append(new) }
        #expect(throws: Refusal.self) {
            try profile.settings.update { settings in
                settings.accent = .pink
                throw Refusal()
            }
        }
        #expect(profile.settings.value == Settings())
        #expect(log.entries.isEmpty)
        observation.cancel()
    }

    @Test func aMemoryProfileNeverSchedulesOrWrites() {
        let scheduler = ManualWriteScheduler()
        let profile = UserProfile(location: .memory, scheduler: scheduler)
        profile.settings.update { $0.accent = .green }
        profile.store("notes", default: [String]()).update { $0.append("note") }
        profile.flush()
        #expect(profile.location == .memory)
        #expect(profile.files == nil)
        #expect(scheduler.pendingCount == 0)
        #expect(profile.settings.failure == nil)
    }

    @Test func storesAreSharedByName() {
        let profile = UserProfile()
        let notes = profile.store("notes", default: [String]())
        notes.update { $0.append("note") }
        let again = profile.store("notes", default: [String]())
        #expect(again === notes)
        #expect(again.value == ["note"])
    }
}
