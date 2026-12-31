import CoreGraphics
import DOM
import JavaScript
import Layout

/// What the pointer and the keyboard last did to one element's native control bar.
struct VideoControlsInteraction {
    var hovered: VideoControlPart?
    var pressed: VideoControlPart?
    var focused: VideoControlPart?
    /// The scrubber or the volume slider, while the pointer drags it.
    var dragging: VideoControlPart?
    var pointerTime: Double?
    /// The last pointer movement or key press over the element. The bar hides
    /// this long after it while the element plays.
    var lastActivity: ContinuousClock.Instant?
    var hasStarted = false
    /// Whether the bar is meant to show, once that has been decided, and the fade toward it.
    var barShown: Bool?
    var barFadeFrom = 1.0
    var barChanged: ContinuousClock.Instant?
    var waitingSince: ContinuousClock.Instant?
    /// The slider stays open this long after the pointer leaves Mute and the slider.
    var volumeHeldUntil: ContinuousClock.Instant?
    /// When the bar next looks different without any input: a fade frame, the
    /// end of a delay, a step of the waiting ring.
    var wake: ContinuousClock.Instant?

    static let idleDelay = Duration.milliseconds(2_500)
    static let fade = Duration.milliseconds(150)
    static let waitingDelay = Duration.milliseconds(250)
    static let volumeGrace = Duration.milliseconds(400)
    static let frame = Duration.milliseconds(16)
}

/// A step of the pointer over an element with native controls.
enum VideoControlPointer: Equatable {
    case hover
    case down
    case drag
    case up
    case leave
}

extension Node {
    /// A video or audio element that the browser draws a control bar for.
    var hasNativeVideoControls: Bool {
        namespace == .html && (tag == "video" || tag == "audio") && self["controls"] != nil
    }
}

/// What the control bar reads from a media element and changes on it.
protocol MediaControlsElement: AnyObject {
    var node: Node { get }
    var controls: VideoControlsInteraction { get set }
    var paused: Bool { get }
    var ended: Bool { get }
    var muted: Bool { get set }
    var volume: Double { get set }
    var currentTime: Double { get }
    var duration: Double { get }
    var buffered: [ClosedRange<Double>] { get }
    /// Playback was asked for and has no data to go on with.
    var starved: Bool { get }
}

extension VideoElement: MediaControlsElement {
    var starved: Bool { !paused && !ended && readyState < 3 }
}

extension AudioElement: MediaControlsElement {
    var starved: Bool { !paused && !ended && buffering }
}

/// The coordinator of one kind of media element. The bar asks it for the same
/// operations script reaches through the element's methods.
protocol MediaControlsOwner: AnyObject {
    associatedtype Element: MediaControlsElement
    static var controlsTag: String { get }
    func element(for node: Node) -> Element
    func play(_ element: Element, in bridge: ScriptBridge) throws -> JSValue
    func pause(_ element: Element, in bridge: ScriptBridge) throws
    func seek(_ element: Element, to time: Double, in bridge: ScriptBridge) throws
    func applyVolume(_ element: Element, in bridge: ScriptBridge) throws
    /// Called when an element's bar is about to show, for what the bar needs ahead of playback.
    func prepareControls(_ element: Element, in bridge: ScriptBridge)
}

extension DocumentVideo: MediaControlsOwner {
    static let controlsTag = "video"
    /// A video loads its metadata by its own preload rules.
    func prepareControls(_ element: VideoElement, in bridge: ScriptBridge) {}
}

extension DocumentAudio: MediaControlsOwner {
    static let controlsTag = "audio"
    func prepareControls(_ element: AudioElement, in bridge: ScriptBridge) { preload(element, in: bridge) }
}

extension MediaControlsOwner {
    private var isAudio: Bool { Self.controlsTag == "audio" }

    /// A value snapshot for Layout. Calling this creates the element state when
    /// controls are visible before preload or source selection begins.
    func controlsState(for node: Node, in bridge: ScriptBridge? = nil) -> VideoControlsViewState? {
        guard node.namespace == .html, node.tag == Self.controlsTag else { return nil }
        let showControls = node["controls"] != nil
        let captions = isAudio ? [] : bridge?.textTracks.activeCaptionLines(for: node) ?? []
        guard showControls || !captions.isEmpty else { return nil }
        let element = element(for: node)
        if showControls, let bridge { prepareControls(element, in: bridge) }
        let fullscreenAvailable =
            !isAudio
            && (bridge.map {
                node.root(composed: true) === $0.document && $0.fullscreen.isAvailable(in: $0)
            } ?? true)
        if element.controls.focused != nil, bridge?.video.controlsFocus?(node) == false {
            element.controls.focused = nil
        }
        let currentTime = element.currentTime
        if !element.paused || currentTime > 0 { element.controls.hasStarted = true }
        let now = bridge?.timers.now() ?? ContinuousClock.now
        let reduceMotion = bridge?.video.controlsReduceMotion?() ?? false
        var interaction = element.controls
        var wake: ContinuousClock.Instant?
        func wakeBy(_ instant: ContinuousClock.Instant) { wake = min(wake ?? instant, instant) }

        // The bar shows while there is a reason to; pointer and key activity is one for a while.
        let held =
            element.paused || element.ended || interaction.dragging != nil
            || interaction.focused != nil || interaction.hovered != nil
        let idleAt = interaction.lastActivity.map { $0 + VideoControlsInteraction.idleDelay }
        let active = idleAt.map { now < $0 } ?? false
        // An audio element is nothing but its bar, so the bar stays.
        let shown = isAudio || held || active
        if !held, active, let idleAt { wakeBy(idleAt) }
        func opacity() -> Double {
            let target = interaction.barShown == true ? 1.0 : 0.0
            guard let changed = interaction.barChanged else { return target }
            let progress = min(1, (now - changed) / VideoControlsInteraction.fade)
            return interaction.barFadeFrom + (target - interaction.barFadeFrom) * progress
        }
        if interaction.barShown == nil {
            interaction.barShown = shown
        } else if interaction.barShown != shown {
            // A fade starts from what shows now, so a reversal does not jump.
            let current = opacity()
            interaction.barShown = shown
            interaction.barFadeFrom = current
            interaction.barChanged = reduceMotion ? nil : now
        }
        let barOpacity = opacity()
        if let changed = interaction.barChanged {
            if now - changed >= VideoControlsInteraction.fade {
                interaction.barChanged = nil
            } else {
                wakeBy(now + VideoControlsInteraction.frame)
            }
        }

        // The ring appears after a short wait, so a quick seek does not flash it.
        let starved = element.starved
        if !starved {
            interaction.waitingSince = nil
        } else if interaction.waitingSince == nil {
            interaction.waitingSince = now
        }
        var waiting = false
        var waitingTurn = 0.0
        if let since = interaction.waitingSince {
            let ringAt = since + VideoControlsInteraction.waitingDelay
            waiting = now >= ringAt
            if !waiting {
                wakeBy(ringAt)
            } else if !reduceMotion {
                let seconds = (now - ringAt) / Duration.seconds(1)
                waitingTurn = seconds - seconds.rounded(.down)
                wakeBy(now + VideoControlsInteraction.frame * 2)
            }
        }

        let volumeParts: [VideoControlPart?] = [.mute, .volume]
        var volumeOpen =
            interaction.dragging == .volume || volumeParts.contains(interaction.hovered)
            || volumeParts.contains(interaction.focused)
        if let until = interaction.volumeHeldUntil {
            if now < until {
                volumeOpen = true
                wakeBy(until)
            } else {
                interaction.volumeHeldUntil = nil
            }
        }
        // An audio bar has no frames arriving to repaint it, so it asks for its clock itself.
        if isAudio, showControls, !element.paused { wakeBy(now + .milliseconds(250)) }
        interaction.wake = wake
        element.controls = interaction

        let tracks =
            (isAudio ? nil : bridge?.textTracks.captionTracks(for: node)) ?? (
                available: false, showing: false
            )
        return VideoControlsViewState(
            paused: element.paused,
            muted: element.muted,
            currentTime: currentTime,
            duration: element.duration,
            bufferedTime: element.buffered.last?.upperBound ?? 0,
            canEnterFullscreen: fullscreenAvailable,
            isFullscreen: bridge?.document.fullscreenElement === node,
            showControls: showControls,
            captions: captions,
            volume: element.volume,
            barVisible: shown,
            barOpacity: barOpacity,
            waitingTurn: waitingTurn,
            hovered: interaction.hovered,
            pressed: interaction.pressed,
            focused: interaction.focused,
            pointerTime: interaction.pointerTime,
            volumeOpen: volumeOpen,
            hasCaptionTracks: tracks.available,
            captionsShowing: tracks.showing,
            waiting: waiting,
            started: element.controls.hasStarted,
            ended: element.ended,
            audio: isAudio
        )
    }

    /// Whether the pointer is hidden over an element: its bar hid while it plays.
    func hidesCursor(over node: Node) -> Bool {
        guard node.hasNativeVideoControls, node.tag == Self.controlsTag else { return false }
        let element = element(for: node)
        return !element.paused && element.controls.barShown == false
    }

    /// The control geometry at the element's current layout size.
    private func controlsGeometry(
        for node: Node,
        in rect: CGRect,
        bridge: ScriptBridge
    ) -> VideoControlsGeometry? {
        guard node["controls"] != nil, let state = controlsState(for: node, in: bridge) else { return nil }
        return VideoControlsGeometry(content: rect, state: state)
    }

    /// Follows the pointer over the bar: hover, press, drag and release. `point` is
    /// in the coordinates of `rect`, the element's content box. A press that begins a
    /// drag of the scrubber or the volume slider returns true, and the document then
    /// sends every later movement here until the release.
    @discardableResult
    func controlPointer(
        _ phase: VideoControlPointer,
        at point: CGPoint,
        for node: Node,
        in rect: CGRect,
        bridge: ScriptBridge
    ) throws -> Bool {
        guard node.namespace == .html, node.tag == Self.controlsTag, node["controls"] != nil else {
            return false
        }
        let element = element(for: node)
        let before = element.controls
        let now = bridge.timers.now()
        // A movement after the bar hid brings it back.
        let wasIdle = before.lastActivity.map { now - $0 >= VideoControlsInteraction.idleDelay } ?? true
        defer { if wasIdle || !sameLook(before, element.controls) { bridge.needsPaint = true } }
        defer {
            let slider: [VideoControlPart?] = [.mute, .volume]
            if slider.contains(before.hovered), !slider.contains(element.controls.hovered) {
                element.controls.volumeHeldUntil = now + VideoControlsInteraction.volumeGrace
            }
        }
        if phase == .leave {
            element.controls.hovered = nil
            element.controls.pressed = nil
            if element.controls.dragging == nil { element.controls.pointerTime = nil }
            return false
        }
        element.controls.lastActivity = now
        // The bar may have been hidden until this movement, so lay it out as shown.
        guard let geometry = controlsGeometry(for: node, in: rect, bridge: bridge) else { return false }
        if let dragging = element.controls.dragging {
            if dragging == .scrubber, let time = geometry.time(atX: point.x) {
                element.controls.pointerTime = time
                try seek(element, to: time, in: bridge)
            } else if dragging == .volume, let volume = geometry.volume(atX: point.x) {
                try performControl(.setVolume(volume), for: node, in: bridge)
            }
            if phase == .up {
                element.controls.dragging = nil
                element.controls.pressed = nil
                element.controls.hovered = geometry.part(at: point)
                if element.controls.hovered != .scrubber { element.controls.pointerTime = nil }
            }
            return true
        }
        let part = geometry.part(at: point)
        element.controls.hovered = part
        element.controls.pointerTime = part == .scrubber ? geometry.time(atX: point.x) : nil
        switch phase {
        case .down:
            element.controls.pressed = part
            // A press moves keyboard focus out of the bar's parts.
            element.controls.focused = nil
            if part == .scrubber, let time = geometry.time(atX: point.x) {
                element.controls.dragging = .scrubber
                try seek(element, to: time, in: bridge)
                return true
            }
            if part == .volume, let volume = geometry.volume(atX: point.x) {
                element.controls.dragging = .volume
                try performControl(.setVolume(volume), for: node, in: bridge)
                return true
            }
        case .up:
            element.controls.pressed = nil
        case .hover, .drag, .leave:
            break
        }
        return false
    }

    private func sameLook(_ a: VideoControlsInteraction, _ b: VideoControlsInteraction) -> Bool {
        a.hovered == b.hovered && a.pressed == b.pressed && a.focused == b.focused
            && a.dragging == b.dragging && a.pointerTime == b.pointerTime
    }

    /// A key pressed while the element has focus. Tab walks the parts of the bar
    /// before focus leaves the element; Space and Enter press the focused part.
    func controlKey(
        _ details: KeyboardEventDetails,
        for node: Node,
        in rect: CGRect?,
        bridge: ScriptBridge
    ) throws -> Bool {
        guard controlsState(for: node, in: bridge) != nil, node["controls"] != nil else { return false }
        let element = element(for: node)
        element.controls.lastActivity = bridge.timers.now()
        bridge.needsPaint = true
        if details.code == "Tab" {
            guard let rect, let geometry = controlsGeometry(for: node, in: rect, bridge: bridge) else {
                return false
            }
            let order = details.modifiers.shiftKey ? geometry.focusOrder.reversed() : geometry.focusOrder
            let next: VideoControlPart?
            if let current = element.controls.focused, let index = order.firstIndex(of: current) {
                next = index + 1 < order.count ? order[index + 1] : nil
            } else {
                // Focus arrives on the element itself; going back from there leaves it.
                next = details.modifiers.shiftKey ? nil : order.first
            }
            element.controls.focused = next
            return next != nil
        }
        if ["Space", "Enter", "NumpadEnter"].contains(details.code), let focused = element.controls.focused {
            let action: VideoControlAction =
                switch focused {
                case .play, .scrubber: .togglePlayback
                case .mute, .volume: .toggleMute
                case .captions: .toggleCaptions
                case .fullscreen: .enterFullscreen
                }
            return try performControl(action, for: node, in: bridge)
        }
        guard let action = controlAction(for: node, key: details.code, in: bridge) else { return false }
        return try performControl(action, for: node, in: bridge)
    }

    func controlAction(for node: Node, key: String, in bridge: ScriptBridge) -> VideoControlAction? {
        guard let state = controlsState(for: node, in: bridge) else { return nil }
        let translated: String =
            switch key {
            case "Space": " "
            case "KeyM": "m"
            case "KeyF": "f"
            case "KeyC": "c"
            default: key
            }
        return state.action(forKey: translated)
    }

    /// Native media controls invoke the same HTML media operations as the
    /// script-visible methods. The document input path has already dispatched
    /// the associated pointer or keyboard event and supplied user activation.
    @discardableResult
    func performControl(_ action: VideoControlAction, for node: Node, in bridge: ScriptBridge) throws -> Bool
    {
        guard controlsState(for: node, in: bridge) != nil else { return false }
        let element = element(for: node)
        switch action {
        case .togglePlayback:
            if element.paused {
                _ = try play(element, in: bridge)
            } else {
                try pause(element, in: bridge)
            }
        case .seek(let seconds):
            try seek(element, to: seconds, in: bridge)
        case .toggleMute:
            element.muted.toggle()
            try applyVolume(element, in: bridge)
        case .setVolume(let volume):
            let volume = min(1, max(0, volume))
            guard volume != element.volume || element.muted else { return true }
            element.volume = volume
            // Moving the level is a request to hear it.
            if volume > 0 { element.muted = false }
            try applyVolume(element, in: bridge)
        case .toggleCaptions:
            try bridge.textTracks.toggleCaptions(for: node, in: bridge)
        case .enterFullscreen:
            guard try bridge.video.toggleFullscreen(for: node, in: bridge) else { return false }
        }
        bridge.needsPaint = true
        return true
    }
}

extension DocumentVideo {
    /// Browser-owned media affordances use the same Fullscreen API path as
    /// script and native controls, but do not require the `controls` attribute.
    @discardableResult
    func toggleFullscreen(for node: Node, in bridge: ScriptBridge) throws -> Bool {
        guard node.namespace == .html, node.tag == "video",
            node.root(composed: true) === bridge.document,
            bridge.fullscreen.isAvailable(in: bridge)
        else { return false }
        if bridge.document.fullscreenElement === node {
            _ = try bridge.fullscreen.exit(in: bridge)
            return true
        }
        guard bridge.document.fullscreenElement == nil else { return false }
        _ = try bridge.fullscreen.request(node, in: bridge)
        return true
    }
}

extension Page {
    /// Connect the native painted control surface to the document executor.
    /// The closures calculate a fresh control geometry from the current layout,
    /// so an image metadata reflow cannot leave stale pointer targets behind.
    func installVideoControls(_ bridge: ScriptBridge) {
        func owner(of node: Node) -> any MediaControlsOwner {
            node.tag == "audio" ? bridge.audio : bridge.video
        }
        bridge.video.controlsFocus = { [weak self] node in self?.interaction.focus.focused === node }
        bridge.video.controlsReduceMotion = { [weak self] in self?.displayPreferences?.reducedMotion ?? false
        }
        interaction.videoControlAction = { [weak self, weak bridge] node, point in
            guard let self, let bridge,
                let state = owner(of: node).controlsState(for: node, in: bridge),
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first,
                let action = VideoControlsGeometry(content: rect, state: state)?
                    .action(at: box.layoutPoint(point))
            else { return false }
            return try owner(of: node).performControl(action, for: node, in: bridge)
        }
        interaction.videoControlPointer = { [weak self, weak bridge] node, phase, point in
            guard let self, let bridge,
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first
            else { return false }
            return try owner(of: node).controlPointer(
                phase,
                at: box.layoutPoint(point),
                for: node,
                in: rect,
                bridge: bridge
            )
        }
        interaction.videoControlDoubleClick = { [weak self, weak bridge] node, point in
            guard let self, let bridge,
                let state = owner(of: node).controlsState(for: node, in: bridge),
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first,
                let geometry = VideoControlsGeometry(content: rect, state: state),
                !geometry.bar.contains(box.layoutPoint(point))
            else { return false }
            return try owner(of: node).performControl(.enterFullscreen, for: node, in: bridge)
        }
        interaction.videoControlKey = { [weak self, weak bridge] node, details in
            guard !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey,
                let bridge
            else { return false }
            let rect = self?.clientGeometry?.box(for: node)?.layoutRects.first
            return try owner(of: node).controlKey(details, for: node, in: rect, bridge: bridge)
        }
        interaction.videoFullscreenAction = { [weak bridge] node in
            guard let bridge else { return false }
            return try bridge.video.toggleFullscreen(for: node, in: bridge)
        }
        interaction.contextMenuTarget = { [weak self, weak bridge] node, point in
            guard let bridge else { return nil }
            let document = bridge.document
            return bridge.contextMenuTarget(for: node) {
                self?.clientGeometry?.elements(at: point, in: document, retargetTo: document) ?? []
            }
        }
        interaction.mediaCommand = { [weak bridge] node, command in
            try bridge?.performMediaCommand(command, on: node)
        }
    }
}
