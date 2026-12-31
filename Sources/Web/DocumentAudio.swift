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
    var seeking = false { didSet { if seeking != oldValue { syncPseudoState() } } }
    var volumeLocked = false { didSet { if volumeLocked != oldValue { syncPseudoState() } } }
    var volume = 1.0
    var playbackRate = 1.0
    /// NaN until an output has opened the file.
    var duration = Double.nan
    /// The target of a seek that the output has not confirmed yet.
    var pendingSeek: Double?
    /// Pointer and keyboard state of the native control bar.
    var controls = VideoControlsInteraction()
    /// The source whose file was asked for ahead of playback.
    var preloadedSource: String?
    /// The position while no output exists, such as before playback and after the end.
    var restingTime = 0.0
    /// Owned by the document's track, which releases it when playback ends.
    var player: (any AudioOutput)?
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
        if seeking { state.insert(.seeking) }
        if stalled { state.insert(.stalled) }
        if muted { state.insert(.muted) }
        if volumeLocked { state.insert(.volumeLocked) }
        node.mediaPlaybackState = state
    }

    var currentTime: Double { pendingSeek ?? player?.currentTime ?? restingTime }

    /// An output holds its whole file, so everything it can play is buffered.
    var buffered: [ClosedRange<Double>] {
        player != nil && duration.isFinite && duration > 0 ? [0...duration] : []
    }

    /// A seek without an output only moves the resting position, so every
    /// position of a known duration can be reached.
    var seekable: [ClosedRange<Double>] {
        duration.isFinite && duration > 0 ? [0...duration] : []
    }

    /// A replaced source starts again without a duration or a position.
    func resetTimeline() {
        seeking = false
        pendingSeek = nil
        restingTime = 0
        duration = .nan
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
        var player: (any AudioOutput)? {
            get { element.player }
            set { element.player = newValue }
        }
        var pendingStart: Int?
        var pendingSeek: Int?
        var timeUpdate: ContinuousClock.Instant?

        init(id: Int, element: AudioElement) {
            self.id = id
            self.element = element
            source = element.source
        }

        /// The element keeps the position its output had reached.
        func stop() {
            load?.cancel()
            timeUpdate = nil
            guard let player else { return }
            element.restingTime = element.currentTime
            element.pendingSeek = nil
            element.seeking = false
            player.stop()
            self.player = nil
        }
    }

    private enum Event: Sendable {
        case play, pause
        /// Fetch and open the file ahead of playback, to learn its length.
        case preload
        case loaded(Data?)
        case started(Int, Bool)
        case seeked(Int)
        case finished(Bool)
        /// An event for the element in `eventTargets` under the message's ID.
        case dispatch(String)
    }

    /// Script hears of the playback position this often while audio plays,
    /// the same interval as for video.
    private static let timeUpdateInterval = Duration.milliseconds(250)

    private var inbox = DocumentInbox<(id: Int, event: Event)>()
    private var liveInbox = DocumentInbox<Void>()
    private var tracks: [Int: Track] = [:]
    /// An element can receive an event while it has no track, such as a
    /// volume change before playback. The element stays here until delivery.
    private var eventTargets: [Int: AudioElement] = [:]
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
        var deadline = inbox.nextDeadline
        if let event = liveInbox.nextDeadline { deadline = min(deadline ?? event, event) }
        for track in tracks.values {
            if let update = track.timeUpdate { deadline = min(deadline ?? update, update) }
        }
        for case let element as AudioElement in elements.objectEnumerator()?.allObjects ?? [] {
            if let wake = element.controls.wake { deadline = min(deadline ?? wake, wake) }
        }
        return deadline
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
        for element in eventTargets.values { visit(element.node) }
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
        // The volume of each element stays as it is, for script to read and
        // for the output to return to.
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
        element.resetTimeline()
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

    /// Call after changing `element.volume` or `element.muted`.
    func applyVolume(_ element: AudioElement, in bridge: ScriptBridge) {
        if let player = element.player {
            player.setMuted(muted || element.muted)
            player.setVolume(element.volume)
        }
        updatePlaying()
        post("volumechange", to: element, in: bridge)
    }

    /// Call after changing `element.playbackRate`.
    func applyRate(_ element: AudioElement, in bridge: ScriptBridge) {
        element.player?.setPlaybackRate(element.playbackRate)
        post("ratechange", to: element, in: bridge)
    }

    /// Moves playback to a time in seconds, limited to the known duration.
    /// An element without an output takes the position at once and starts
    /// its next playback there.
    func seek(_ element: AudioElement, to time: Double, in bridge: ScriptBridge) throws {
        try reconcile(in: bridge.context)
        let target = max(0, element.duration.isFinite ? min(time, element.duration) : time)
        element.ended = false
        post("seeking", to: element, in: bridge)
        guard let track = track(for: element), let player = track.player else {
            element.restingTime = target
            post("timeupdate", to: element, in: bridge)
            post("seeked", to: element, in: bridge)
            return
        }
        element.pendingSeek = target
        element.seeking = true
        nextID &+= 1
        let request = nextID
        track.pendingSeek = request
        let id = track.id
        let now = bridge.timers.now
        player.seek(to: target) { [inbox] in
            inbox.post((id, .seeked(request)), at: now())
        }
    }

    private func post(_ type: String, to element: AudioElement, in bridge: ScriptBridge) {
        nextID &+= 1
        eventTargets[nextID] = element
        inbox.post((nextID, .dispatch(type)), at: bridge.timers.now())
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
                    && $0.element.volume > 0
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
        // Playback that reached the end starts again from the beginning.
        if element.ended { try seek(element, to: 0, in: bridge) }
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
        track.timeUpdate = nil
        track.player?.pause()
        updatePlaying()
        try reject(track, in: bridge.context)
        post("timeupdate", to: element, in: bridge)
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
            track.element.resetTimeline()
            try reject(track, in: context)
        }
        updatePlaying()
    }

    func deliver(in bridge: ScriptBridge, session: BrowserSession) throws {
        // A control bar repaints when it asked to, and with every event that may change what it shows.
        let bars = (elements.objectEnumerator()?.allObjects ?? []).compactMap { $0 as? AudioElement }
            .filter { $0.node["controls"] != nil }
        let instant = bridge.timers.now()
        for element in bars {
            guard let due = element.controls.wake, due <= instant else { continue }
            element.controls.wake = nil
            bridge.needsPaint = true
        }
        if !bars.isEmpty, inbox.nextDeadline.map({ $0 <= instant }) == true { bridge.needsPaint = true }
        var stateChanged = false
        while liveInbox.take(before: nil) != nil { stateChanged = true }
        if stateChanged { updatePlaying() }
        let now = bridge.timers.now
        guard let (id, event) = inbox.take(before: nil)?.message else {
            try dispatchTimeUpdate(at: now())
            return
        }
        if case .dispatch(let type) = event {
            try eventTargets.removeValue(forKey: id)?.node.dispatchEvent(DOMEvent(type: type))
            return
        }
        guard let track = tracks[id] else { return }
        let element = track.element
        switch event {
        case .dispatch:
            return
        case .pause:
            try element.node.dispatchEvent(DOMEvent(type: "pause"))
            return
        case .play:
            try element.node.dispatchEvent(DOMEvent(type: "play"))
            guard !element.paused, !track.promises.isEmpty, track.load == nil else { return }
            if track.player == nil {
                load(track, in: bridge, session: session)
                return
            }
        case .preload:
            if track.player == nil, track.load == nil { load(track, in: bridge, session: session) }
            return
        case .loaded(let data):
            track.load = nil
            if let data, track.player == nil {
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
                if let player = track.player { open(player, for: element, in: bridge) }
            }
            // A file fetched ahead of playback waits, opened, for the first play.
            guard !element.paused else { return }
        case .started(let request, let success):
            guard track.pendingStart == request else { return }
            track.pendingStart = nil
            guard success else {
                try finish(track, success: false, in: bridge.context)
                return
            }
            element.buffering = false
            track.timeUpdate = now() + Self.timeUpdateInterval
            let pending = track.promises
            track.promises.removeAll()
            updatePlaying()
            try element.node.dispatchEvent(DOMEvent(type: "playing"))
            for promise in pending { try bridge.context.resolve(promise, with: .undefined) }
            return
        case .seeked(let request):
            // Only the latest of several seeks ends the seeking state.
            guard track.pendingSeek == request else { return }
            track.pendingSeek = nil
            element.pendingSeek = nil
            element.seeking = false
            post("timeupdate", to: element, in: bridge)
            post("seeked", to: element, in: bridge)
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

    /// Hand a new output the element's settings and learn the file's length.
    private func load(_ track: Track, in bridge: ScriptBridge, session: BrowserSession) {
        let id = track.id
        let source = track.source
        let now = bridge.timers.now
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
    }

    /// Fetches an element's file before it plays, so a control bar can show its length and
    /// a scrubber. Asked once per source; `preload="none"` keeps the file unfetched.
    func preload(_ element: AudioElement, in bridge: ScriptBridge) {
        let source = element.source
        guard !source.isEmpty, element.preloadedSource != source, element.node["preload"] != "none"
        else { return }
        element.preloadedSource = source
        guard element.paused, track(for: element)?.player == nil else { return }
        let track = reserve(element)
        guard track.load == nil else { return }
        inbox.post((track.id, .preload), at: bridge.timers.now())
    }

    private func open(_ player: any AudioOutput, for element: AudioElement, in bridge: ScriptBridge) {
        player.setVolume(element.volume)
        player.setPlaybackRate(element.playbackRate)
        let duration = player.duration
        if duration.isFinite, element.duration != duration {
            element.duration = duration
            post("durationchange", to: element, in: bridge)
            post("loadedmetadata", to: element, in: bridge)
        }
        let start =
            element.duration.isFinite ? min(element.restingTime, element.duration) : element.restingTime
        if start > 0 { player.seek(to: start) {} }
    }

    private func dispatchTimeUpdate(at now: ContinuousClock.Instant) throws {
        for track in tracks.values {
            guard let due = track.timeUpdate, due <= now else { continue }
            track.timeUpdate = now + Self.timeUpdateInterval
            try track.element.node.dispatchEvent(DOMEvent(type: "timeupdate"))
            return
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
            // The output is gone; the element stays at the end of its file.
            if element.duration.isFinite { element.restingTime = element.duration }
            try element.node.dispatchEvent(DOMEvent(type: "timeupdate"))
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
        eventTargets.removeAll()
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
