import CoreGraphics
import DOM
import Layout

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
        return VideoControlsViewState(
            paused: element.paused,
            muted: element.muted,
            currentTime: element.currentTime,
            duration: element.duration,
            bufferedTime: element.buffered.last?.upperBound ?? 0,
            canEnterFullscreen: fullscreenAvailable,
            isFullscreen: bridge?.document.fullscreenElement === node,
            showControls: showControls,
            captions: captions
        )
    }

    func controlAction(for node: Node, key: String, in bridge: ScriptBridge) -> VideoControlAction? {
        guard let state = controlsState(for: node, in: bridge) else { return nil }
        let translated: String =
            switch key {
            case "Space": " "
            case "KeyM": "m"
            case "KeyF": "f"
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
        case .enterFullscreen:
            guard try toggleFullscreen(for: node, in: bridge) else { return false }
        }
        return true
    }
}

extension Page {
    /// Connect the native painted control surface to the document executor.
    /// The closures calculate a fresh control geometry from the current layout,
    /// so an image metadata reflow cannot leave stale pointer targets behind.
    func installVideoControls(_ bridge: ScriptBridge) {
        interaction.videoControlAction = { [weak self, weak bridge] node, point in
            guard let self, let bridge,
                let state = bridge.video.controlsState(for: node, in: bridge),
                let box = self.clientGeometry?.box(for: node), let rect = box.layoutRects.first,
                let action = VideoControlsGeometry(content: rect, state: state)?
                    .action(at: box.layoutPoint(point))
            else { return false }
            return try bridge.video.performControl(action, for: node, in: bridge)
        }
        interaction.videoControlKey = { [weak bridge] node, details in
            guard !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey,
                let bridge, let action = bridge.video.controlAction(for: node, key: details.code, in: bridge)
            else { return false }
            return try bridge.video.performControl(action, for: node, in: bridge)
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
