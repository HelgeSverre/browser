import CoreGraphics
import DOM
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

    static let idleDelay = Duration.milliseconds(2_500)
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
    /// A video element that the browser draws a control bar for.
    var hasNativeVideoControls: Bool { namespace == .html && tag == "video" && self["controls"] != nil }
}

extension DocumentVideo {
    /// A value snapshot for Layout. Calling this creates the element state when
    /// controls are visible before preload or source selection begins.
    func controlsState(for node: Node, in bridge: ScriptBridge? = nil) -> VideoControlsViewState? {
        guard node.namespace == .html, node.tag == "video" else { return nil }
        let showControls = node["controls"] != nil
        let captions = bridge?.textTracks.activeCaptionLines(for: node) ?? []
        guard showControls || !captions.isEmpty else { return nil }
        let element = element(for: node)
        let fullscreenAvailable =
            bridge.map {
                node.root(composed: true) === $0.document && $0.fullscreen.isAvailable(in: $0)
            } ?? true
        if element.controls.focused != nil, controlsFocus?(node) == false {
            element.controls.focused = nil
        }
        let interaction = element.controls
        let currentTime = element.currentTime
        if !element.paused || currentTime > 0 { element.controls.hasStarted = true }
        let now = bridge?.timers.now() ?? ContinuousClock.now
        let active = interaction.lastActivity.map { now - $0 < VideoControlsInteraction.idleDelay } ?? false
        let tracks = bridge?.textTracks.captionTracks(for: node) ?? (available: false, showing: false)
        let volumeParts: [VideoControlPart?] = [.mute, .volume]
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
            barVisible: element.paused || element.ended || interaction.dragging != nil
                || interaction.focused != nil || interaction.hovered != nil || active,
            hovered: interaction.hovered,
            pressed: interaction.pressed,
            focused: interaction.focused,
            pointerTime: interaction.pointerTime,
            volumeOpen: interaction.dragging == .volume || volumeParts.contains(interaction.hovered)
                || volumeParts.contains(interaction.focused),
            hasCaptionTracks: tracks.available,
            captionsShowing: tracks.showing,
            waiting: !element.paused && !element.ended && element.readyState < 3,
            started: element.controls.hasStarted,
            ended: element.ended
        )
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
        guard node.namespace == .html, node.tag == "video", node["controls"] != nil else { return false }
        let element = element(for: node)
        let before = element.controls
        let now = bridge.timers.now()
        // A movement after the bar hid brings it back.
        let wasIdle = before.lastActivity.map { now - $0 >= VideoControlsInteraction.idleDelay } ?? true
        defer { if wasIdle || !sameLook(before, element.controls) { bridge.needsPaint = true } }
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
            guard try toggleFullscreen(for: node, in: bridge) else { return false }
        }
        bridge.needsPaint = true
        return true
    }
}

extension Page {
    /// Connect the native painted control surface to the document executor.
    /// The closures calculate a fresh control geometry from the current layout,
    /// so an image metadata reflow cannot leave stale pointer targets behind.
    func installVideoControls(_ bridge: ScriptBridge) {
        bridge.video.controlsFocus = { [weak self] node in self?.interaction.focus.focused === node }
        interaction.videoControlAction = { [weak self, weak bridge] node, point in
            guard let self, let bridge,
                let state = bridge.video.controlsState(for: node, in: bridge),
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first,
                let action = VideoControlsGeometry(content: rect, state: state)?
                    .action(at: box.layoutPoint(point))
            else { return false }
            return try bridge.video.performControl(action, for: node, in: bridge)
        }
        interaction.videoControlPointer = { [weak self, weak bridge] node, phase, point in
            guard let self, let bridge,
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first
            else { return false }
            return try bridge.video.controlPointer(
                phase,
                at: box.layoutPoint(point),
                for: node,
                in: rect,
                bridge: bridge
            )
        }
        interaction.videoControlDoubleClick = { [weak self, weak bridge] node, point in
            guard let self, let bridge,
                let state = bridge.video.controlsState(for: node, in: bridge),
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first,
                let geometry = VideoControlsGeometry(content: rect, state: state),
                !geometry.bar.contains(box.layoutPoint(point))
            else { return false }
            return try bridge.video.performControl(.enterFullscreen, for: node, in: bridge)
        }
        interaction.videoControlKey = { [weak self, weak bridge] node, details in
            guard !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey,
                let bridge
            else { return false }
            let rect = self?.clientGeometry?.box(for: node)?.layoutRects.first
            return try bridge.video.controlKey(details, for: node, in: rect, bridge: bridge)
        }
        interaction.videoFullscreenAction = { [weak bridge] node in
            guard let bridge else { return false }
            return try bridge.video.toggleFullscreen(for: node, in: bridge)
        }
    }
}
