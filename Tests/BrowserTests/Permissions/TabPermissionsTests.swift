import Automation
import Foundation
import Profile
import Synchronization
import Testing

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

    @Test func repeatedRequestsShareOnePromptAndANavigationRefusesWhatTheOldDocumentAsked() async throws {
        let permissions = service()
        let first = await ask(permissions, [.location])
        let second = Answers()
        permissions.request([.location], origin: site, hasActivation: true) { second.record($0) }
        await eventually { false }
        #expect(permissions.pending.count == 1)

        permissions.navigationBegan()
        let late = await ask(permissions, [.clipboardRead], origin: other)
        permissions.committed(origin: other)
        #expect(first.all == [.prompt])
        #expect(second.all == [.prompt])
        #expect(permissions.pending.map(\.capabilities) == [[.clipboardRead]])
        #expect(late.all.isEmpty)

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
}
