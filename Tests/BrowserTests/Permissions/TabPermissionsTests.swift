import Automation
import Foundation
import Profile
import Synchronization
import Testing
import Web

@testable import Browser

/// Collects the answers a request receives, from whichever thread delivers them.
private final class Answers: Sendable {
    private let received = Mutex<[TabPermissions.State]>([])
    var all: [TabPermissions.State] { received.withLock { $0 } }
    func record(_ state: TabPermissions.State) { received.withLock { $0.append(state) } }
}

@MainActor @Suite struct TabPermissionsTests {
    let profile = UserProfile()
    let site = "https://example.test"
    let other = "https://other.example"

    private func service() -> TabPermissions { TabPermissions(remembered: profile.permissions) }

    /// Asks and waits until the request is in the queue.
    private func ask(
        _ permissions: TabPermissions,
        _ capabilities: [SiteCapability],
        origin: String? = nil,
        hasActivation: Bool = true
    ) async -> Answers {
        let answers = Answers()
        let waiting = permissions.pending.count
        permissions.request(capabilities, origin: origin ?? site, hasActivation: hasActivation) {
            answers.record($0)
        }
        await eventually { permissions.pending.count > waiting || !answers.all.isEmpty }
        return answers
    }

    @Test func midiRequestsShareAnswersOnlyWithinTheSameOriginsAndStrength() async throws {
        let permissions = service()
        let ordinary = await ask(permissions, [.midi])
        let exclusive = await ask(permissions, [.midiSysex])
        let frame = Answers()
        permissions.requestPermission(
            .init(name: "midi", site: site, origin: other, sysex: true, hasTransientActivation: true)
        ) { frame.record($0) }
        await eventually { permissions.pending.count == 3 }
        try #require(permissions.pending.count == 3)
        permissions.answer(permissions.pending[0], allow: true, remember: false)
        #expect(ordinary.all == [.granted])
        #expect(exclusive.all.isEmpty && frame.all.isEmpty)
        permissions.dismiss(try #require(permissions.pending.first))
        #expect(exclusive.all == [.prompt])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: true)
        #expect(frame.all == [.granted])
        #expect(permissions.state(of: .midi, origin: site, embeddedOrigin: other) == .granted)
        #expect(permissions.state(of: .midiSysex, origin: site) == .prompt)
        #expect(permissions.state(of: .midi, origin: other) == .prompt)
        #expect(permissions.state(of: .midi, origin: "https://else.test", embeddedOrigin: other) == .prompt)

        let upgrade = await ask(permissions, [.midiSysex])
        let stale = try #require(permissions.pending.first)
        permissions.navigationBegan()
        permissions.committed(origin: other)
        permissions.answer(stale, allow: true, remember: true)
        #expect(upgrade.all == [.prompt])
        #expect(permissions.state(of: .midi, origin: site) == .prompt)
        let second = service()
        #expect(second.state(of: .midiSysex, origin: site, embeddedOrigin: other) == .granted)
        let changes = Mutex(0)
        let token = second.addPermissionObserver { changes.withLock { $0 += 1 } }
        defer { second.removePermissionObserver(token) }
        permissions.set(nil, for: .midi, origin: site, embeddedOrigin: other)
        #expect(changes.withLock { $0 } > 0)
        #expect(second.state(of: .midiSysex, origin: site, embeddedOrigin: other) == .prompt)
    }

    @Test func midiDecisionsSettleRelatedPromptsAndKeepAutomationOutOfTheProfile() async throws {
        let client = AutomationPermissions()
        let tab = TabPermissions(remembered: profile.permissions, automation: client)
        let ordinary = await ask(tab, [.midi])
        let strong = await ask(tab, [.midiSysex])
        tab.answer(try #require(tab.pending.last), allow: true, remember: false)
        #expect(ordinary.all == [.granted] && strong.all == [.granted])
        #expect(tab.pending.isEmpty)
        let otherTab = service()
        otherTab.set(.block, for: .midi, origin: site)
        #expect(tab.state(of: .midiSysex, origin: site) == .denied)
        otherTab.set(nil, for: .midi, origin: site)
        #expect(tab.state(of: .midiSysex, origin: site) == .prompt)
        let waiting = await ask(tab, [.midiSysex])
        let normal = await ask(tab, [.midi])
        tab.answer(try #require(tab.pending.last), allow: false, remember: true)
        #expect(waiting.all == [.denied] && normal.all == [.denied])
        profile.permissions.forget(site: site)
        let next = await ask(tab, [.midiSysex])
        client.set(.init("midi", origin: site, sysex: true), to: .granted)
        tab.automationChanged()
        #expect(next.all == [.granted])
        #expect(tab.state(of: .midi, origin: site) == .granted)
        client.set(.init("midi", origin: site, sysex: true), to: .prompt)
        tab.automationChanged()
        #expect(tab.state(of: .midiSysex, origin: site) == .prompt)
        let dismissed = await ask(tab, [.midiSysex])
        #expect(dismissed.all == [.prompt] && tab.pending.isEmpty)
        #expect(profile.permissions.value.entries.isEmpty)
        otherTab.set(.block, for: .midi, origin: site)
        client.reset()
        #expect(tab.state(of: .midiSysex, origin: site) == .denied)
    }

    @Test func anAnswerForOneVisitEndsWhenTheTabLeavesTheOrigin() async throws {
        let permissions = service()
        #expect(permissions.state(of: .location, origin: site) == .prompt)
        let answers = await ask(permissions, [.location])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        #expect(answers.all == [.granted])
        #expect(permissions.state(of: .location, origin: site) == .granted)
        #expect(permissions.state(of: .location, origin: other) == .prompt)
        #expect(permissions.standing(of: .location, origin: site) == .allowedThisVisit)
        #expect(profile.permissions.value.entries.isEmpty)

        permissions.committed(origin: site)
        #expect(permissions.state(of: .location, origin: site) == .granted)
        permissions.committed(origin: other)
        #expect(permissions.state(of: .location, origin: site) == .prompt)
    }

    @Test func aRememberedAnswerAppliesToEveryTabWithoutAPrompt() async throws {
        let first = service()
        _ = await ask(first, [.camera, .microphone])
        first.answer(try #require(first.pending.first), allow: true, remember: true)
        #expect(profile.permissions.value.answer(for: .camera, site: site) == .allow)
        #expect(profile.permissions.value.answer(for: .microphone, site: site) == .allow)
        #expect(first.standing(of: .camera, origin: site) == .allowed)

        let second = service()
        #expect(second.state(of: .camera, origin: site) == .granted)
        let answers = await ask(second, [.camera, .microphone])
        #expect(answers.all == [.granted])
        #expect(second.pending.isEmpty)

        profile.permissions.forget(site: site)
        #expect(second.state(of: .camera, origin: site) == .prompt)
        #expect(first.state(of: .camera, origin: site) == .prompt, "A remembered answer is not kept twice.")
    }

    @Test func aRefusalIsImmediateAndShownWhileDismissingRecordsNothing() async throws {
        let permissions = service()
        profile.permissions.remember(.block, for: .location, site: site)
        let refused = await ask(permissions, [.location])
        #expect(refused.all == [.denied])
        #expect(permissions.pending.isEmpty)
        #expect(permissions.refused(for: site) == [.location])

        let dismissed = await ask(permissions, [.clipboardRead])
        permissions.dismiss(try #require(permissions.pending.first))
        #expect(dismissed.all == [.prompt])
        #expect(permissions.state(of: .clipboardRead, origin: site) == .prompt)

        // One refused capability refuses the whole request.
        let mixed = await ask(permissions, [.location, .clipboardRead])
        #expect(mixed.all == [.denied])

        profile.permissions.setFallback(.block, for: .notifications)
        #expect(permissions.state(of: .notifications, origin: other) == .denied)
    }

    @Test func aNotificationRequestWithoutAClickIsQuietAndItsAnswerIsAlwaysRemembered() async throws {
        let permissions = service()
        _ = await ask(permissions, [.notifications], hasActivation: false)
        let quiet = try #require(permissions.pending.first)
        #expect(quiet.isQuiet)
        permissions.answer(quiet, allow: false, remember: false)
        #expect(profile.permissions.value.answer(for: .notifications, site: site) == .block)

        _ = await ask(permissions, [.notifications], origin: other)
        #expect(permissions.pending.first?.isQuiet == false)
    }

    @Test func aClickTurnsAQuietRequestIntoAPrompt() async throws {
        let permissions = service()
        let quiet = await ask(permissions, [.notifications], hasActivation: false)
        let clicked = Answers()
        permissions.request([.notifications], origin: site, hasActivation: true) { clicked.record($0) }
        await eventually { permissions.pending.first?.isQuiet == false }
        #expect(permissions.pending.map(\.isQuiet) == [false])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        #expect(quiet.all == [.granted])
        #expect(clicked.all == [.granted])
    }

    @Test func anAnswerHoldsForTheVisitWhenTheProfileCannotBeWritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = UserProfile(location: .directory(directory))
        let locked = UserProfile(location: .directory(directory))
        try #require(!owner.permissions.isReadOnly && locked.permissions.isReadOnly)
        let permissions = TabPermissions(remembered: locked.permissions)
        for (capability, allow) in [(SiteCapability.camera, true), (.notifications, false)] {
            _ = await ask(permissions, [capability])
            permissions.answer(try #require(permissions.pending.first), allow: allow, remember: true)
            #expect(permissions.state(of: capability, origin: site) == (allow ? .granted : .denied))
        }
        permissions.set(.block, for: .camera, origin: site)
        #expect(permissions.standing(of: .camera, origin: site) == .blockedThisVisit)
        permissions.committed(origin: other)
        #expect(permissions.state(of: .camera, origin: site) == .prompt)
    }

    @Test func anOpaqueOriginIsRefusedWithoutAPrompt() async throws {
        let client = AutomationPermissions()
        let permissions = TabPermissions(remembered: profile.permissions, automation: client)
        let refused = await ask(permissions, [.location], origin: "null")
        #expect(refused.all == [.denied])
        let picked = Mutex<[Int?]>([])
        permissions.choose(.soundOutput, from: ["Built-in"], selected: 0, origin: "null") { index in
            picked.withLock { $0.append(index) }
        }
        #expect(picked.withLock { $0 } == [nil])
        #expect(permissions.pending.isEmpty)
        client.set("geolocation", to: .granted, origin: nil)
        #expect(permissions.state(of: .location, origin: "null") == .granted)
    }

    @Test func anAnswerAlsoSettlesTheOtherRequestsItDecides() async throws {
        let permissions = service()
        let both = await ask(permissions, [.camera, .microphone])
        let camera = await ask(permissions, [.camera])
        let location = await ask(permissions, [.location])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        #expect(both.all == [.granted])
        #expect(camera.all == [.granted])
        #expect(location.all.isEmpty)
        #expect(permissions.pending.map(\.capabilities) == [[.location]])
    }

    /// The next document may ask for the same thing, and from the same site.
    @Test(arguments: [
        ("https://other.example", SiteCapability.clipboardRead), ("https://example.test", .location),
    ])
    func repeatedRequestsShareOnePromptAndANavigationRefusesWhatTheOldDocumentAsked(
        next: String,
        capability: SiteCapability
    ) async throws {
        let permissions = service()
        let first = await ask(permissions, [.location])
        let second = Answers()
        permissions.request([.location], origin: site, hasActivation: true) { second.record($0) }
        await eventually { false }
        #expect(permissions.pending.count == 1)

        permissions.navigationBegan()
        let late = await ask(permissions, [capability], origin: next)
        permissions.committed(origin: next)
        #expect(first.all == [.prompt])
        #expect(second.all == [.prompt])
        #expect(permissions.pending.map(\.capabilities) == [[capability]])
        #expect(late.all.isEmpty)

        // This request reaches the main actor after its document is gone.
        let overtaken = Answers()
        permissions.request([.microphone], origin: next, hasActivation: true) { overtaken.record($0) }
        permissions.navigationBegan()
        permissions.committed(origin: next)
        await eventually { !overtaken.all.isEmpty }
        #expect(overtaken.all == [.prompt])
        #expect(late.all == [.prompt])
        #expect(permissions.pending.isEmpty)
    }

    @Test func aClosedTabRefusesWhatWaits() async throws {
        let permissions = service()
        let late = await ask(permissions, [.clipboardRead])
        permissions.reset()
        #expect(late.all == [.prompt])
        #expect(permissions.pending.isEmpty)
    }

    @Test func anAutomationClientAnswersInPlaceOfTheUserAndEndsAWaitingRequest() async throws {
        let client = AutomationPermissions()
        let permissions = TabPermissions(remembered: profile.permissions, automation: client)
        profile.permissions.remember(.block, for: .location, site: site)
        client.set("geolocation", to: .granted, origin: site + "/")
        #expect(permissions.state(of: .location, origin: site) == .granted)
        #expect(permissions.state(of: .location, origin: other) == .prompt)

        let waiting = await ask(permissions, [.clipboardRead, .notifications])
        client.set("clipboard-read", to: .granted, origin: nil)
        permissions.automationChanged()
        #expect(waiting.all.isEmpty, "Notifications are still unanswered.")
        client.set("notifications", to: .denied, origin: nil)
        permissions.automationChanged()
        #expect(waiting.all == [.denied])
        #expect(permissions.pending.isEmpty)

        client.reset()
        #expect(permissions.state(of: .location, origin: site) == .denied, "The remembered answer is back.")
        #expect(profile.permissions.value.entries.count == 1, "A client's answers are never stored.")
    }

    @Test func captureIsListedWhileItRunsAndAVisitAnswerEndsWithIt() async throws {
        let permissions = service()
        _ = await ask(permissions, [.camera])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        permissions.began(.camera, origin: site)
        permissions.began(.camera, origin: site)
        permissions.began(.screen, origin: site)
        #expect(permissions.live.map(\.capability) == [.camera, .screen])

        permissions.ended(.camera, origin: site)
        #expect(permissions.state(of: .camera, origin: site) == .granted)
        permissions.ended(.camera, origin: site)
        permissions.ended(.screen, origin: site)
        #expect(permissions.live.isEmpty)
        #expect(permissions.state(of: .camera, origin: site) == .prompt)
    }

    @Test func aChoiceIsAskedEveryTimeAndTheSitePanelEditsTheRememberedAnswer() async throws {
        let permissions = service()
        let picked = Mutex<[Int?]>([])
        for _ in 0..<2 {
            permissions.choose(.soundOutput, from: ["Built-in", "Headphones"], selected: 0, origin: site) {
                index in picked.withLock { $0.append(index) }
            }
        }
        await eventually { permissions.pending.count == 2 }
        permissions.choose(1, for: permissions.pending[0])
        permissions.dismiss(permissions.pending[0])
        #expect(picked.withLock { $0 } == [1, nil])

        permissions.set(.block, for: .microphone, origin: site)
        #expect(permissions.standing(of: .microphone, origin: site) == .blocked)
        #expect(profile.permissions.value.answer(for: .microphone, site: site) == .block)
        permissions.set(nil, for: .microphone, origin: site)
        #expect(permissions.standing(of: .microphone, origin: site) == .ask)
        #expect(profile.permissions.value.entries.isEmpty)
    }

    @Test func permissionObserversFireOnPromptPanelSettingsAndVisitEndWithoutClobberingOnChange()
        async throws
    {
        let permissions = service()
        let uiChanges = Mutex(0)
        let observerChanges = Mutex(0)
        permissions.onChange = { uiChanges.withLock { $0 += 1 } }
        let token = permissions.addPermissionObserver { observerChanges.withLock { $0 += 1 } }

        func resetCounts() {
            uiChanges.withLock { $0 = 0 }
            observerChanges.withLock { $0 = 0 }
        }

        // Prompt answer
        _ = await ask(permissions, [.location])
        resetCounts()
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        #expect(observerChanges.withLock { $0 } >= 1)
        #expect(uiChanges.withLock { $0 } >= 1)

        // Site panel edit
        resetCounts()
        permissions.set(.block, for: .clipboardRead, origin: site)
        #expect(observerChanges.withLock { $0 } >= 1)
        #expect(uiChanges.withLock { $0 } >= 1)

        // Settings / ledger edit
        resetCounts()
        profile.permissions.remember(.allow, for: .notifications, site: site)
        #expect(observerChanges.withLock { $0 } >= 1)
        #expect(uiChanges.withLock { $0 } >= 1)

        // Visit-scoped camera capture ending
        _ = await ask(permissions, [.camera])
        permissions.answer(try #require(permissions.pending.first), allow: true, remember: false)
        permissions.began(.camera, origin: site)
        resetCounts()
        permissions.ended(.camera, origin: site)
        #expect(observerChanges.withLock { $0 } == 1)

        // Withdraw
        permissions.withdraw([.location], origin: site)
        #expect(observerChanges.withLock { $0 } == 2)

        // Leaving origin ends visit-scoped answers
        permissions.committed(origin: other)
        #expect(observerChanges.withLock { $0 } == 3)

        // Detaching stops further observer calls
        permissions.removePermissionObserver(token)
        permissions.set(nil, for: .clipboardRead, origin: site)
        #expect(observerChanges.withLock { $0 } == 3)
    }
}
