import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    private static let audioState = JSHostSlot("audio state")

    /// The document only knows its audio elements weakly. The wrapper keeps the
    /// playback state for as long as script can read it.
    func retainAudioState(of node: Node, on object: JSObject) {
        let state = JSObject()
        state.hostState = audio.element(for: node)
        Self.audioState[object] = .object(state)
    }
}

extension DocumentInput.Action {
    var activatesMedia: Bool {
        switch self {
        case .pointer(.down, _, _, let mouse), .pointer(.up, _, _, let mouse):
            mouse.button == 0
        case .key(let key, let down):
            (down || key.code == "Space") && key.key != "Escape"
                && !key.modifiers.metaKey && !key.modifiers.ctrlKey && !key.modifiers.altKey
        case .media(let command, _): command.isUserChoice
        default: false
        }
    }
}

extension Page {
    /// Playing sources with element audio enabled, independent of the tab mute switch.
    public var isPlayingAudio: Bool { audio.playing }
    public var isAudioMuted: Bool { audio.muted }
    public var isAudible: Bool { isPlayingAudio && !isAudioMuted }

    /// Report the current state immediately, then only changes, on the document executor.
    public func observeAudio(_ changed: @escaping @Sendable (_ playing: Bool, _ muted: Bool) -> Void) {
        audio.observe(changed)
    }

    public func toggleAudioMute() {
        audio.toggleMute()
    }
}
