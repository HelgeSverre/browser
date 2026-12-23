import Foundation
import Testing
import Web

@testable import Browser

@MainActor @Suite struct BrowserMediaControlsTests {
    private final class Display: SystemMediaControls {
        var title: String?
        var isPlaying = false
        var perform: (@MainActor (ScriptMediaSessionAction) -> Void)?

        func show(_ state: ScriptMediaSessionState?, isPlaying: Bool) {
            title = state?.title
            self.isPlaying = isPlaying
        }
    }

    private final class Tab: @unchecked Sendable {
        let document = UUID()
        var received: [ScriptMediaSessionAction.Kind] = []
        var id: ObjectIdentifier { ObjectIdentifier(self) }

        @MainActor func show(
            _ title: String,
            _ playback: ScriptMediaSessionState.Playback = .none,
            in controls: BrowserMediaControls
        ) {
            var state = ScriptMediaSessionState()
            state.title = title
            state.playback = playback
            state.actions = [.play, .pause]
            controls.update(state, for: document, in: id) { [weak self] in self?.received.append($0.kind) }
        }
    }

    @Test func controlsFollowTheTabThatStartedLast() {
        let display = Display()
        let controls = BrowserMediaControls(system: display)
        let (first, second) = (Tab(), Tab())

        // Metadata alone does not claim the controls.
        first.show("first", in: controls)
        #expect(display.title == nil)
        controls.setAudible(true, for: first.id)
        #expect(display.title == "first" && display.isPlaying)

        second.show("second", .playing, in: controls)
        #expect(display.title == "second")
        display.perform?(.init(.pause))
        display.perform?(.init(.nextTrack))
        #expect(second.received == [.pause] && first.received.isEmpty)

        // Another tab that still plays takes over from one that paused.
        second.show("second", .paused, in: controls)
        #expect(display.title == "first" && display.isPlaying)
        controls.setAudible(false, for: first.id)
        #expect(display.title == "second" && !display.isPlaying)

        controls.update(nil, for: second.document, in: second.id) { _ in }
        #expect(display.title == "first" && !display.isPlaying)
        controls.update(nil, for: first.document, in: first.id) { _ in }
        #expect(display.title == nil)
    }
}
