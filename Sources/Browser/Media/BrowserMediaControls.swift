import AppKit
import MediaPlayer
import Web

/// The system's display of what plays, with its buttons and media keys.
@MainActor protocol SystemMediaControls: AnyObject {
    /// Nil clears the display.
    func show(_ state: ScriptMediaSessionState?, isPlaying: Bool)
    var perform: (@MainActor (ScriptMediaSessionAction) -> Void)? { get set }
}

/// Chooses the tab that the system's media controls describe and steer: the one
/// that started to play last, also after it has paused.
@MainActor final class BrowserMediaControls {
    static let shared = BrowserMediaControls(system: NowPlayingCenter())

    typealias TabID = ObjectIdentifier

    private struct Session {
        let document: UUID
        var state: ScriptMediaSessionState
        let perform: @Sendable (ScriptMediaSessionAction) -> Void
    }

    private struct Tab {
        /// One per document with a session, the latest to change last.
        var sessions: [Session] = []
        var isAudible = false

        var isPlaying: Bool {
            switch sessions.last?.state.playback {
            case .playing: true
            case .paused: false
            case .some(.none), nil: isAudible
            }
        }
    }

    private let system: any SystemMediaControls
    private var tabs: [TabID: Tab] = [:]
    /// Tabs that have played, the latest to start last.
    private var order: [TabID] = []
    private var isShowing = false

    init(system: any SystemMediaControls) {
        self.system = system
        system.perform = { [weak self] action in self?.perform(action) }
    }

    func update(
        _ state: ScriptMediaSessionState?,
        for document: UUID,
        in tab: TabID,
        perform: @escaping @Sendable (ScriptMediaSessionAction) -> Void
    ) {
        change(tab) { tab in
            tab.sessions.removeAll { $0.document == document }
            if let state {
                tab.sessions.append(Session(document: document, state: state, perform: perform))
            }
        }
    }

    func setAudible(_ isAudible: Bool, for tab: TabID) { change(tab) { $0.isAudible = isAudible } }

    private func change(_ id: TabID, _ body: (inout Tab) -> Void) {
        var tab = tabs[id] ?? Tab()
        let wasPlaying = tab.isPlaying
        body(&tab)
        if tab.isPlaying, !wasPlaying {
            order.removeAll { $0 == id }
            order.append(id)
        }
        if tab.sessions.isEmpty, !tab.isAudible {
            tabs[id] = nil
            order.removeAll { $0 == id }
        } else {
            tabs[id] = tab
        }
        refresh()
    }

    /// Only a page that uses media sessions appears.
    private var active: Tab? {
        let candidates = order.compactMap { tabs[$0] }.filter { !$0.sessions.isEmpty }
        return candidates.last(where: \.isPlaying) ?? candidates.last
    }

    private func refresh() {
        let active = active
        guard active != nil || isShowing else { return }
        isShowing = active != nil
        system.show(active?.sessions.last?.state, isPlaying: active?.isPlaying == true)
    }

    private func perform(_ action: ScriptMediaSessionAction) {
        guard let session = active?.sessions.last, session.state.actions.contains(action.kind) else { return }
        session.perform(action)
    }
}

extension BrowserMediaCapture: ScriptMediaSessionProvider {
    func updateMediaSession(
        _ state: ScriptMediaSessionState?,
        for document: UUID,
        perform: @escaping @Sendable (ScriptMediaSessionAction) -> Void
    ) {
        let tab = ObjectIdentifier(self)
        // The main queue keeps the order of the document's updates.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                BrowserMediaControls.shared.update(state, for: document, in: tab, perform: perform)
            }
        }
    }
}

/// macOS shows the state in Control Center and sends its commands and media keys.
@MainActor private final class NowPlayingCenter: SystemMediaControls {
    var perform: (@MainActor (ScriptMediaSessionAction) -> Void)?
    private var isPlaying = false
    private var hasTargets = false

    func show(_ state: ScriptMediaSessionState?, isPlaying: Bool) {
        self.isPlaying = isPlaying
        if !hasTargets {
            hasTargets = true
            addTargets()
        }
        enableCommands(for: state?.actions ?? [])
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = state.map { Self.info(for: $0, isPlaying: isPlaying) }
        center.playbackState = state == nil ? .stopped : isPlaying ? .playing : .paused
    }

    private static func info(for state: ScriptMediaSessionState, isPlaying: Bool) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: state.title,
            MPMediaItemPropertyArtist: state.artist,
            MPMediaItemPropertyAlbumTitle: state.album,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? state.position?.playbackRate ?? 1 : 0,
        ]
        if let artwork = state.artwork { info[MPMediaItemPropertyArtwork] = item(for: artwork) }
        if let position = state.position {
            let passed = isPlaying ? Date().timeIntervalSince(position.updated) * position.playbackRate : 0
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
                min(max(position.position + passed, 0), position.duration)
            if position.duration.isFinite {
                info[MPMediaItemPropertyPlaybackDuration] = position.duration
            } else {
                info[MPNowPlayingInfoPropertyIsLiveStream] = true
            }
        }
        return info
    }

    /// The system asks for the image on a queue of its own.
    private nonisolated static func item(for image: CGImage) -> MPMediaItemArtwork {
        let size = CGSize(width: image.width, height: image.height)
        return MPMediaItemArtwork(boundsSize: size) { NSImage(cgImage: image, size: $0) }
    }

    private func enableCommands(for actions: Set<ScriptMediaSessionAction.Kind>) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = actions.contains(.play)
        center.pauseCommand.isEnabled = actions.contains(.pause)
        center.togglePlayPauseCommand.isEnabled = actions.contains(isPlaying ? .pause : .play)
        center.stopCommand.isEnabled = actions.contains(.stop)
        center.nextTrackCommand.isEnabled = actions.contains(.nextTrack)
        center.previousTrackCommand.isEnabled = actions.contains(.previousTrack)
        center.skipForwardCommand.isEnabled = actions.contains(.seekForward)
        center.skipBackwardCommand.isEnabled = actions.contains(.seekBackward)
        center.changePlaybackPositionCommand.isEnabled = actions.contains(.seekTo)
    }

    private func addTargets() {
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        let kinds: [(MPRemoteCommand, ScriptMediaSessionAction.Kind?)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause), (center.togglePlayPauseCommand, nil),
            (center.stopCommand, .stop), (center.nextTrackCommand, .nextTrack),
            (center.previousTrackCommand, .previousTrack), (center.skipForwardCommand, .seekForward),
            (center.skipBackwardCommand, .seekBackward), (center.changePlaybackPositionCommand, .seekTo),
        ]
        for (command, kind) in kinds {
            command.addTarget { @Sendable [weak self] event in
                let offset = (event as? MPSkipIntervalCommandEvent)?.interval
                let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let kind = kind ?? (self.isPlaying ? .pause : .play)
                        self.perform?(ScriptMediaSessionAction(kind, seekOffset: offset, seekTime: time))
                    }
                }
                return .success
            }
        }
    }
}
