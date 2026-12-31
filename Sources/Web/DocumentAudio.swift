import DOM
import Foundation
import JavaScript
import Networking

/// Element state lives with the JS wrapper, even after its player is released.
final class AudioElement {
    let node: Node
    var muted: Bool { didSet { if muted != oldValue { syncPseudoState() } } }
    /// Shell-only route identifier. It is never reflected as a DOM attribute.
    var outputRoutingID: String?
    var ended = false { didSet { if ended != oldValue { syncPseudoState() } } }
    var paused = true { didSet { if paused != oldValue { syncPseudoState() } } }
    var buffering = false { didSet { if buffering != oldValue { syncPseudoState() } } }
    var stalled = false { didSet { if stalled != oldValue { syncPseudoState() } } }
    var volumeLocked = false { didSet { if volumeLocked != oldValue { syncPseudoState() } } }
    var errorCode: Int?
    var errorMessage = ""

    init(_ node: Node) {
        self.node = node
        muted = node["muted"] != nil
        syncPseudoState()
    }

    func syncPseudoState() {
        var state: MediaPlaybackPseudoState = []
        if !paused && !ended {
            state.insert(.playing)
            if buffering { state.insert(.buffering) }
        } else {
            state.insert(.paused)
        }
        if stalled { state.insert(.stalled) }
        if muted { state.insert(.muted) }
        if volumeLocked { state.insert(.volumeLocked) }
        node.mediaPlaybackState = state
    }

    var source: String {
        node["src"] ?? node.children.first { $0.tag == "source" && $0["src"] != nil }?["src"] ?? ""
    }
}

/// Only the document executor touches nodes and promises. Loads and
/// device callbacks post plain messages tagged with a unique playback ID.
final class DocumentAudio {
    typealias OutputFactory = (Data, @escaping @Sendable (Bool) -> Void) throws -> any AudioOutput

    private final class Track {
        let id: Int
        let element: AudioElement
        let source: String
        var promises: [JSHostPromise] = []
        var load: Task<Void, Never>?
        var player: (any AudioOutput)?
        var pendingStart: Int?

        init(id: Int, element: AudioElement) {
            self.id = id
            self.element = element
            source = element.source
        }

        func stop() {
            load?.cancel()
            player?.stop()
        }
    }

    private enum Event: Sendable {
        case play, pause
        case loaded(Data?)
        case started(Int, Bool)
        case finished(Bool)
    }

    private var inbox = DocumentInbox<(id: Int, event: Event)>()
    private var liveInbox = DocumentInbox<Void>()
    private var tracks: [Int: Track] = [:]
    private var liveOutputs: [ObjectIdentifier: any DocumentLiveAudioOutput] = [:]
    private let elements = NSMapTable<Node, AudioElement>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )
    private var nextID = 0
    private var observer: (@Sendable (Bool, Bool) -> Void)?
    /// The embedding document retains each attached child page. Keep the same
    /// relationship here so tab audio state can include every live descendant.
    /// `close()` and frame replacement detach the relationship before a child
    /// can outlive its browsing context.
    private var descendants: [ObjectIdentifier: DocumentAudio] = [:]
    private weak var ancestor: DocumentAudio?
    private(set) var playing = false
    private(set) var muted = false
    weak var video: DocumentVideo?
    var activated = false
    var makeOutput: OutputFactory = SystemAudioOutput.init
    var makeWebAudioOutput: (@escaping @Sendable () -> Void) -> any DocumentWebAudioOutput = RemoteAudioOutput
        .init
    var nextDeadline: ContinuousClock.Instant? {
        switch (inbox.nextDeadline, liveInbox.nextDeadline) {
        case (let left?, let right?): min(left, right)
        case (let deadline?, nil), (nil, let deadline?): deadline
        case (nil, nil): nil
        }
    }

    /// The wrapper and a borrowed HTMLMediaElement method share one player.
    func element(for node: Node) -> AudioElement {
        if let existing = elements.object(forKey: node) { return existing }
        let element = AudioElement(node)
        elements.setObject(element, forKey: node)
        return element
    }

    func visitActiveNodes(_ visit: (Node) -> Void) {
        for track in tracks.values { visit(track.element.node) }
    }

    func observe(_ changed: @escaping @Sendable (Bool, Bool) -> Void) {
        observer = changed
        changed(playing, muted)
    }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation) -> Bool {
        inbox.observe { wake.yield() }
        liveInbox.observe { wake.yield() }
        return tracks.values.contains { $0.load != nil || !$0.element.paused }
            || liveOutputs.values.contains { $0.playing }
    }

    func toggleMute() {
        // A tab owns one mute switch. A call originating in an embedded
        // document therefore changes its tree root rather than creating a
        // second, independently muted tab state.
        if let ancestor {
            ancestor.toggleMute()
            return
        }
        setTabMuted(!muted)
    }

    /// A loading frame can already play, but the tab cannot mute it or show
    /// that it plays. Keep it silent until `attachDescendant` applies the
    /// tab's own mute state.
    func muteUntilAttached() { setTabMuted(true) }

    /// Add a committed child document to this document's tab-audio tree.
    func attachDescendant(_ audio: DocumentAudio) {
        guard audio !== self else { return }
        audio.ancestor?.detachDescendant(audio)
        descendants[ObjectIdentifier(audio)] = audio
        audio.ancestor = self
        audio.setTabMuted(muted)
        updatePlaying()
    }

    func detachDescendant(_ audio: DocumentAudio) {
        guard descendants.removeValue(forKey: ObjectIdentifier(audio)) != nil else { return }
        if audio.ancestor === self { audio.ancestor = nil }
        updatePlaying()
    }

    /// Apply tab mute from an ancestor. This deliberately retains the element
    /// mute flag, so unmuting a tab never unmutes a media element itself.
    func setTabMuted(_ muted: Bool) {
        let changed = self.muted != muted
        self.muted = muted
        for track in tracks.values { track.player?.setMuted(muted || track.element.muted) }
        for output in liveOutputs.values { output.muted = muted }
        video?.setTabMuted(muted)
        for descendant in descendants.values { descendant.setTabMuted(muted) }
        if changed {
            observer?(playing, muted)
            ancestor?.descendantStateDidChange()
        }
    }

    func attachLiveOutput(_ output: any DocumentLiveAudioOutput) {
        output.muted = muted
        liveOutputs[ObjectIdentifier(output)] = output
    }

    func resetForStream(_ element: AudioElement, in context: JSContext) throws {
        if let track = track(for: element) {
            tracks.removeValue(forKey: track.id)
            track.stop()
            try reject(track, in: context)
        }
        element.paused = true
        element.ended = false
        element.buffering = false
        element.errorCode = nil
        updatePlaying()
    }

    func makeWebAudioLiveOutput() -> any DocumentWebAudioOutput {
        let inbox = liveInbox
        let output = makeWebAudioOutput { inbox.post((), at: .now) }
        attachLiveOutput(output)
        return output
    }

    func detachLiveOutput(_ output: any DocumentLiveAudioOutput) {
        liveOutputs.removeValue(forKey: ObjectIdentifier(output))
        output.stop()
        updatePlaying()
    }

    func applyMute(to element: AudioElement) {
        track(for: element)?.player?.setMuted(muted || element.muted)
        updatePlaying()
    }

    /// Route an element's resource playback. The caller has already checked
    /// that the opaque web device ID is user-permitted for this document.
    func setOutputRoutingID(_ routingID: String?, for element: AudioElement) throws {
        if let player = track(for: element)?.player {
            try player.setOutputDevice(routingID)
        }
        element.outputRoutingID = routingID
    }

    func updatePlaying() {
        let active =
            video?.hasAudibleTrack == true
            || tracks.values.contains {
                $0.player != nil && !$0.element.paused && !$0.element.buffering && !$0.element.muted
            } || descendants.values.contains { $0.playing }
            || liveOutputs.values.contains { $0.playing }
        guard active != playing else { return }
        playing = active
        observer?(playing, muted)
        ancestor?.descendantStateDidChange()
    }

    private func descendantStateDidChange() { updatePlaying() }

    private func track(for element: AudioElement) -> Track? {
        tracks.values.first { $0.element === element }
    }

    private func reserve(_ element: AudioElement) -> Track {
        if let existing = track(for: element) { return existing }
        nextID &+= 1
        let track = Track(id: nextID, element: element)
        tracks[track.id] = track
        return track
    }

    func play(_ element: AudioElement, in bridge: ScriptBridge) throws -> JSValue {
        let promise = try bridge.context.makePromise()
        guard activated else {
            try bridge.context.reject(
                promise,
                because: JSHostException("NotAllowedError", "User input required")
            )
            return promise.value
        }
        try reconcile(in: bridge.context)
        let track = reserve(element)
        if !element.paused {
            if track.promises.isEmpty {
                try bridge.context.resolve(promise, with: .undefined)
            } else {
                track.promises.append(promise)
            }
            return promise.value
        }
        element.paused = false
        element.ended = false
        element.buffering = true
        element.errorCode = nil
        element.errorMessage = ""
        track.promises.append(promise)
        inbox.post((track.id, .play), at: bridge.timers.now())
        return promise.value
    }

    func pause(_ element: AudioElement, in bridge: ScriptBridge) throws {
        guard !element.paused, let track = track(for: element) else { return }
        element.paused = true
        element.buffering = false
        track.pendingStart = nil
        track.player?.pause()
        updatePlaying()
        try reject(track, in: bridge.context)
        inbox.post((track.id, .pause), at: bridge.timers.now())
    }

    private func reject(_ track: Track, in context: JSContext) throws {
        let pending = track.promises
        track.promises.removeAll()
        for promise in pending {
            try context.reject(promise, because: JSHostException("AbortError", "Playback interrupted"))
        }
    }

    func reconcile(in context: JSContext) throws {
        for (id, track) in tracks where track.source != track.element.source {
            tracks.removeValue(forKey: id)
            track.stop()
            track.element.paused = true
            track.element.ended = false
            track.element.buffering = false
            try reject(track, in: context)
        }
        updatePlaying()
    }

    func deliver(in bridge: ScriptBridge, session: BrowserSession) throws {
        var stateChanged = false
        while liveInbox.take(before: nil) != nil { stateChanged = true }
        if stateChanged { updatePlaying() }
        guard let (id, event) = inbox.take(before: nil)?.message, let track = tracks[id] else { return }
        let element = track.element
        let now = bridge.timers.now
        switch event {
        case .pause:
            try element.node.dispatchEvent(DOMEvent(type: "pause"))
            return
        case .play:
            try element.node.dispatchEvent(DOMEvent(type: "play"))
            guard !element.paused, !track.promises.isEmpty, track.load == nil else { return }
            if track.player == nil {
                let source = track.source
                let resources = Resources(
                    base: bridge.location.url,
                    session: session,
                    network: bridge.policy.network
                )
                let policy = bridge.policy.audioPolicy
                track.load = Task { [inbox] in
                    let data = try? await resources.audio(source, policy: policy)
                    guard !Task.isCancelled else { return }
                    inbox.post((id, .loaded(data)), at: now())
                }
                return
            }
        case .loaded(let data):
            track.load = nil
            guard !element.paused else { return }
            if let data {
                track.player = try? makeOutput(data) { [inbox] success in
                    inbox.post((id, .finished(success)), at: now())
                }
                if let player = track.player {
                    do {
                        try player.setOutputDevice(element.outputRoutingID)
                    } catch {
                        track.player = nil
                    }
                }
            }
        case .started(let request, let success):
            guard track.pendingStart == request else { return }
            track.pendingStart = nil
            guard success else {
                try finish(track, success: false, in: bridge.context)
                return
            }
            element.buffering = false
            let pending = track.promises
            track.promises.removeAll()
            updatePlaying()
            try element.node.dispatchEvent(DOMEvent(type: "playing"))
            for promise in pending { try bridge.context.resolve(promise, with: .undefined) }
            return
        case .finished(let success):
            // The player reports start before completion. While paused or
            // waiting for a restart, a completion belongs to the old play.
            guard !element.paused, !element.buffering else { return }
            try finish(track, success: success, in: bridge.context)
            return
        }
        guard let player = track.player else {
            try finish(track, success: false, in: bridge.context)
            return
        }
        // A pause followed by another play can reuse this track while its
        // first device start is still outstanding.
        guard track.pendingStart == nil else { return }
        nextID &+= 1
        let request = nextID
        track.pendingStart = request
        player.setMuted(muted || element.muted)
        player.play { [inbox] success in
            inbox.post((id, .started(request, success)), at: now())
        }
    }

    private func finish(_ track: Track, success: Bool, in context: JSContext) throws {
        tracks.removeValue(forKey: track.id)
        track.stop()
        let element = track.element
        element.paused = true
        element.ended = success
        element.buffering = false
        updatePlaying()
        if success {
            element.errorCode = nil
            element.errorMessage = ""
            try element.node.dispatchEvent(DOMEvent(type: "pause"))
            try element.node.dispatchEvent(DOMEvent(type: "ended"))
        } else {
            element.errorCode = 4
            element.errorMessage = "Audio unavailable"
            try element.node.dispatchEvent(DOMEvent(type: "error"))
            for promise in track.promises {
                try context.reject(
                    promise,
                    because: JSHostException("NotSupportedError", "Audio unavailable")
                )
            }
        }
    }

    func close() {
        ancestor?.detachDescendant(self)
        for descendant in descendants.values where descendant.ancestor === self {
            descendant.ancestor = nil
        }
        descendants.removeAll()
        for track in tracks.values { track.stop() }
        for output in liveOutputs.values { output.stop() }
        tracks.removeAll()
        liveOutputs.removeAll()
        inbox = DocumentInbox()
        liveInbox = DocumentInbox()
        let changed = playing || muted
        playing = false
        muted = false
        if changed { observer?(false, false) }
        observer = nil
    }
}
