import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    func installAudio(on object: JSObject, node: Node) {
        let element = AudioElement(node)
        object.defineHostFunction("play") { [weak self] _ in
            guard let self else { return .undefined }
            return try audio.play(element, in: self)
        }
        object.defineHostFunction("pause") { [weak self] _ in
            guard let self else { return .undefined }
            try audio.pause(element, in: self)
            return .undefined
        }
        object.defineAccessor("paused", getter: { .boolean(element.paused) })
        object.defineAccessor("ended", getter: { .boolean(element.ended) })
        object.defineAccessor(
            "muted",
            getter: { .boolean(element.muted) },
            setter: { [weak self] value in
                element.muted = value.isTruthy
                self?.audio.applyMute(to: element)
            }
        )
        object.defineAccessor(
            "src",
            getter: { [weak self] in
                guard let path = node["src"], let base = self?.location.url else { return .string("") }
                return .string(URL(string: path, relativeTo: base)?.absoluteString ?? path)
            },
            setter: { [weak self] value in
                node.setAttribute("src", value: value.description)
                self?.needsLayout = true
            }
        )
        for type in ["play", "playing", "pause", "ended", "error"] {
            installEventHandler("on" + type, on: object, target: node, type: type)
        }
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
