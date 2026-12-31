import AppKit
import CoreGraphics
import CoreText
import Foundation
import Graphics

/// A part of the native control bar that takes the pointer or keyboard focus.
package enum VideoControlPart: Sendable, Equatable, CaseIterable {
    case play
    case scrubber
    case mute
    case volume
    case captions
    case fullscreen
}

/// State supplied by the media owner while a native control surface is shown.
/// It deliberately contains values only, so layout and painting never retain a
/// player or call into a document while compositing a frame.
package struct VideoControlsViewState: Sendable, Equatable {
    package var paused: Bool
    package var muted: Bool
    package var currentTime: Double
    package var duration: Double
    package var bufferedTime: Double
    package var canEnterFullscreen: Bool
    package var isFullscreen: Bool
    package var showControls: Bool
    package var captions: [String]
    package var volume: Double
    /// False while the bar is hidden during playback without pointer movement.
    package var barVisible: Bool
    /// How much of the bar shows while it fades in or out: 0 is hidden, 1 is whole.
    package var barOpacity: Double
    /// The waiting ring's rotation, in turns from 0 up to 1.
    package var waitingTurn: Double
    package var hovered: VideoControlPart?
    package var pressed: VideoControlPart?
    package var focused: VideoControlPart?
    /// The media time under the pointer while it is over the scrubber or drags it.
    package var pointerTime: Double?
    package var volumeOpen: Bool
    package var hasCaptionTracks: Bool
    package var captionsShowing: Bool
    /// Playback was asked for and the element has no data to show yet.
    package var waiting: Bool
    /// False until the first playback or seek, while the poster shows.
    package var started: Bool
    package var ended: Bool
    /// An audio element: the bar is the whole element, on a surface of its own.
    package var audio: Bool

    package init(
        paused: Bool,
        muted: Bool,
        currentTime: Double,
        duration: Double,
        bufferedTime: Double = 0,
        canEnterFullscreen: Bool = false,
        isFullscreen: Bool = false,
        showControls: Bool = true,
        captions: [String] = [],
        volume: Double = 1,
        barVisible: Bool = true,
        barOpacity: Double? = nil,
        waitingTurn: Double = 0,
        hovered: VideoControlPart? = nil,
        pressed: VideoControlPart? = nil,
        focused: VideoControlPart? = nil,
        pointerTime: Double? = nil,
        volumeOpen: Bool = false,
        hasCaptionTracks: Bool = false,
        captionsShowing: Bool = false,
        waiting: Bool = false,
        started: Bool = true,
        ended: Bool = false,
        audio: Bool = false
    ) {
        self.paused = paused
        self.muted = muted
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedTime = bufferedTime
        self.canEnterFullscreen = canEnterFullscreen
        self.isFullscreen = isFullscreen
        self.showControls = showControls
        self.captions = captions
        self.volume = volume
        self.barVisible = barVisible
        self.barOpacity = barOpacity ?? (barVisible ? 1 : 0)
        self.waitingTurn = waitingTurn
        self.hovered = hovered
        self.pressed = pressed
        self.focused = focused
        self.pointerTime = pointerTime
        self.volumeOpen = volumeOpen
        self.hasCaptionTracks = hasCaptionTracks
        self.captionsShowing = captionsShowing
        self.waiting = waiting
        self.started = started
        self.ended = ended
        self.audio = audio
    }

    package static let unavailable = Self(
        paused: true,
        muted: false,
        currentTime: 0,
        duration: .nan
    )

    package var seekable: Bool { duration.isFinite && duration > 0 }
    /// A source without an end, such as a stream, has no scrubber and no times.
    package var live: Bool { duration == .infinity }
    package var playedFraction: Double {
        guard seekable else { return 0 }
        return min(1, max(0, currentTime / duration))
    }
    package var bufferedFraction: Double {
        guard seekable else { return 0 }
        return min(1, max(0, bufferedTime / duration))
    }

    package func action(forKey key: String) -> VideoControlAction? {
        switch key {
        case " ", "Spacebar": return .togglePlayback
        case "m", "M": return .toggleMute
        case "f", "F": return canEnterFullscreen ? .enterFullscreen : nil
        case "c", "C": return hasCaptionTracks ? .toggleCaptions : nil
        case "ArrowLeft" where seekable:
            return .seek(max(0, currentTime - 5))
        case "ArrowRight" where seekable:
            return .seek(min(duration, currentTime + 5))
        case "Home" where seekable: return .seek(0)
        case "End" where seekable: return .seek(duration)
        case "ArrowUp": return .setVolume(min(1, volume + 0.05))
        case "ArrowDown": return .setVolume(max(0, volume - 0.05))
        default: return nil
        }
    }
}

/// The semantic native action selected by a pointer target. The Web target
/// translates these actions into HTML media algorithms on its document queue.
package enum VideoControlAction: Sendable, Equatable {
    case togglePlayback
    case seek(Double)
    case toggleMute
    case enterFullscreen
    case setVolume(Double)
    case toggleCaptions
}

/// Geometry shared by the native-control painter and the document input path.
/// Keeping the calculation here prevents a snapped visual track from seeking at
/// a different position than the pointer target.
package struct VideoControlsGeometry: Sendable, Equatable {
    package let content: CGRect
    package let state: VideoControlsViewState
    package let bar: CGRect
    package let playButton: CGRect
    package private(set) var muteButton: CGRect?
    package private(set) var fullscreenButton: CGRect?
    package private(set) var captionsButton: CGRect?
    package private(set) var currentLabel: CGRect?
    package private(set) var durationLabel: CGRect?
    /// The painted scrubber track. Its pointer target is the full bar height.
    package private(set) var track: CGRect?
    package private(set) var volumeTrack: CGRect?
    package private(set) var liveBadge: CGRect?

    package static let barHeight: CGFloat = 44
    static let buttonSide: CGFloat = 32
    static let gap: CGFloat = 2
    static let trackMargin: CGFloat = 8
    /// A shorter scrubber cannot be aimed at, so it leaves before the buttons do.
    static let minimumTrack: CGFloat = 64
    static let volumeWidth: CGFloat = 56
    static let labelPadding: CGFloat = 4

    package init?(content: CGRect, state: VideoControlsViewState) {
        guard content.width >= Self.buttonSide, content.height >= Self.barHeight else { return nil }
        self.content = content
        self.state = state
        // Full screen has room to keep the bar off the display's edges.
        let lifted = state.isFullscreen && content.height >= Self.barHeight * 3
        let inset: CGFloat = lifted ? 20 : 8
        let bar = CGRect(
            x: content.minX,
            y: content.maxY - Self.barHeight - (lifted ? 12 : 0),
            width: content.width,
            height: Self.barHeight
        )
        self.bar = bar
        let buttonY = bar.midY - Self.buttonSide / 2

        let currentWidth = ceil(measuredWidth(clockText(state.currentTime))) + Self.labelPadding * 2
        let durationWidth = ceil(measuredWidth(clockText(state.duration))) + Self.labelPadding * 2
        // Parts leave in this order as the element narrows.
        var parts: [(part: Slot, width: CGFloat)] = []
        if state.hasCaptionTracks { parts.append((.captions, Self.buttonSide)) }
        if state.seekable {
            parts.append((.duration, durationWidth))
            parts.append((.current, currentWidth))
            parts.append((.scrubber, Self.minimumTrack + Self.trackMargin * 2))
        } else if state.live {
            parts.append((.live, ceil(measuredWidth("LIVE", font: badgeFont)) + 12 + 6))
        }
        parts.append((.mute, Self.buttonSide))
        if state.canEnterFullscreen { parts.append((.fullscreen, Self.buttonSide)) }
        let available = content.width - inset * 2
        func needed() -> CGFloat {
            parts.reduce(Self.buttonSide) { $0 + $1.width + Self.gap }
        }
        while !parts.isEmpty, needed() > available { parts.removeFirst() }
        // While the slider is open the times step aside for it, before the scrubber gets shorter.
        let sliderRoom = Self.volumeWidth + 12 + Self.gap
        if state.volumeOpen, parts.contains(where: { $0.part == .mute }) {
            while needed() + sliderRoom > available,
                let label = parts.firstIndex(where: { $0.part == .duration || $0.part == .current })
            {
                parts.remove(at: label)
            }
        }
        let kept = Set(parts.map(\.part))

        guard !kept.isEmpty else {
            playButton = CGRect(
                x: content.midX - Self.buttonSide / 2,
                y: buttonY,
                width: Self.buttonSide,
                height: Self.buttonSide
            )
            return
        }
        playButton = CGRect(x: bar.minX + inset, y: buttonY, width: Self.buttonSide, height: Self.buttonSide)
        var leading = playButton.maxX + Self.gap
        var trailing = bar.maxX - inset
        func takeTrailing(_ width: CGFloat) -> CGRect {
            trailing -= width
            defer { trailing -= Self.gap }
            return CGRect(x: trailing, y: buttonY, width: width, height: Self.buttonSide)
        }
        if kept.contains(.live) {
            let width = parts.first { $0.part == .live }!.width - 6
            liveBadge = CGRect(x: leading + 6, y: bar.midY - 9, width: width, height: 18)
            leading = liveBadge!.maxX + Self.gap
        }
        if kept.contains(.current) {
            currentLabel = CGRect(x: leading, y: bar.minY, width: currentWidth, height: bar.height)
            leading += currentWidth + Self.gap
        }
        if kept.contains(.fullscreen) { fullscreenButton = takeTrailing(Self.buttonSide) }
        if kept.contains(.captions) { captionsButton = takeTrailing(Self.buttonSide) }
        if kept.contains(.mute) { muteButton = takeTrailing(Self.buttonSide) }
        // The slider opens on the leading side of Mute, so the button stays under the pointer
        // that opened it, and only where the scrubber keeps its minimum length.
        let sliderSpan = Self.volumeWidth + 12 + Self.gap
        let durationSpan = kept.contains(.duration) ? durationWidth + Self.gap : 0
        let scrubberFloor = kept.contains(.scrubber) ? Self.minimumTrack + Self.trackMargin * 2 : 0
        if state.volumeOpen, muteButton != nil,
            trailing - leading - durationSpan - sliderSpan >= scrubberFloor
        {
            let slot = takeTrailing(Self.volumeWidth + 12)
            volumeTrack = CGRect(x: slot.minX + 6, y: bar.midY - 2, width: Self.volumeWidth, height: 4)
        }
        if kept.contains(.duration) {
            let slot = takeTrailing(durationWidth)
            durationLabel = CGRect(x: slot.minX, y: bar.minY, width: durationWidth, height: bar.height)
        }
        if kept.contains(.scrubber) {
            let start = leading + Self.trackMargin
            let end = trailing + Self.gap - Self.trackMargin
            let height: CGFloat = state.hovered == .scrubber || state.pressed == .scrubber ? 6 : 4
            track = CGRect(x: start, y: bar.midY - height / 2, width: max(0, end - start), height: height)
        }
    }

    private enum Slot: Hashable { case captions, duration, current, scrubber, live, mute, fullscreen }

    /// The part whose pointer target contains a point. A target is as tall as the bar.
    package func part(at point: CGPoint) -> VideoControlPart? {
        guard bar.contains(point) else { return nil }
        func inColumn(_ rect: CGRect?, margin: CGFloat = 0) -> Bool {
            guard let rect else { return false }
            return point.x >= rect.minX - margin && point.x < rect.maxX + margin
        }
        if inColumn(playButton) { return .play }
        if inColumn(muteButton) { return .mute }
        if inColumn(fullscreenButton) { return .fullscreen }
        if inColumn(captionsButton) { return .captions }
        if inColumn(volumeTrack, margin: 6) { return .volume }
        if let track, track.width > 0, inColumn(track, margin: 4) { return .scrubber }
        return nil
    }

    /// The media time a horizontal position on the scrubber stands for.
    package func time(atX x: CGFloat) -> Double? {
        guard let track, track.width > 0, state.seekable else { return nil }
        return min(1, max(0, (x - track.minX) / track.width)) * state.duration
    }

    package func volume(atX x: CGFloat) -> Double? {
        guard let volumeTrack else { return nil }
        return min(1, max(0, (x - volumeTrack.minX) / volumeTrack.width))
    }

    /// What a click does. The picture above the bar is one large play button.
    package func action(at point: CGPoint) -> VideoControlAction? {
        guard content.contains(point) else { return nil }
        guard state.barVisible, bar.contains(point) else { return .togglePlayback }
        switch part(at: point) {
        case .play: return .togglePlayback
        case .mute: return .toggleMute
        case .fullscreen: return .enterFullscreen
        case .captions: return .toggleCaptions
        case .scrubber: return time(atX: point.x).map { .seek($0) }
        case .volume: return volume(atX: point.x).map { .setVolume($0) }
        case nil: return nil
        }
    }

    package func action(forKey key: String) -> VideoControlAction? {
        state.action(forKey: key)
    }

    /// The parts that take keyboard focus, in the order Tab visits them.
    package var focusOrder: [VideoControlPart] {
        var order: [VideoControlPart] = [.play]
        if track != nil { order.append(.scrubber) }
        if muteButton != nil { order.append(.mute) }
        if captionsButton != nil { order.append(.captions) }
        if fullscreenButton != nil { order.append(.fullscreen) }
        return order
    }

    package var playLabel: String { state.ended ? "Replay" : state.paused ? "Play" : "Pause" }

    package var accessibilityControls: [(label: String, rect: CGRect)] {
        var controls = [(playLabel, playButton)]
        if let track { controls.append(("Seek", track.insetBy(dx: 0, dy: -8))) }
        if let muteButton { controls.append((state.muted ? "Unmute" : "Mute", muteButton)) }
        if let captionsButton {
            controls.append((state.captionsShowing ? "Hide captions" : "Show captions", captionsButton))
        }
        if let fullscreenButton {
            controls.append((state.isFullscreen ? "Exit fullscreen" : "Enter fullscreen", fullscreenButton))
        }
        return controls
    }
}

/// Produces the control bar in CSS pixel coordinates. Its caller owns clipping
/// to the video's content box. `scale` is the number of device pixels per CSS
/// pixel, so glyphs are rasterized at the size they are shown. An audio element
/// is drawn in `ink`, the element's text colour, on a surface that contrasts with it.
package func videoControlsCommands(
    content: CGRect,
    state: VideoControlsViewState,
    scale: Double = 1,
    ink: Color = Color(1, 1, 1, 1)
) -> [DrawCommand] {
    var result: [DrawCommand] = []
    let white = Color(1, 1, 1, 1)
    let foreground = state.audio ? Color(ink.x, ink.y, ink.z, 1) : white
    func tint(_ alpha: Float) -> Color { Color(foreground.x, foreground.y, foreground.z, alpha) }
    // A bar that is fading out is still painted, and no longer takes clicks.
    let geometry =
        state.showControls && (state.barVisible || state.barOpacity > 0)
        ? VideoControlsGeometry(content: content, state: state) : nil
    if let geometry {
        let barStart = result.count
        defer {
            if state.barOpacity < 1 {
                result.isolate(GroupEffects(opacity: max(0, state.barOpacity)), from: barStart)
            }
        }
        let bar = geometry.bar
        if state.audio {
            // Light text means a dark page, so the surface is dark as well.
            let light = 0.2126 * foreground.x + 0.7152 * foreground.y + 0.0722 * foreground.z > 0.5
            let surface = light ? Color(0.169, 0.176, 0.2, 1) : white
            let edge = light ? Color(0.239, 0.251, 0.282, 1) : Color(0.812, 0.824, 0.847, 1)
            result.append(.fill(content, surface, radius: 10))
            result.append(.stroke(content, edge, width: 1, radius: 10))
        } else {
            // A scrim keeps white glyphs readable over any picture without covering it.
            let scrimHeight = min(content.height, content.maxY - bar.minY + 52)
            if let scrim = Gradient(
                origin: .zero,
                direction: SIMD2(0, 1),
                repeating: false,
                stops: [
                    (0, Color(0, 0, 0, 0)),
                    (scrimHeight * 0.54, Color(0, 0, 0, 0.3)),
                    (scrimHeight, Color(0, 0, 0, 0.66)),
                ]
            ) {
                result.append(
                    .gradient(
                        scrim,
                        CGRect(
                            x: content.minX,
                            y: content.maxY - scrimHeight,
                            width: content.width,
                            height: scrimHeight
                        )
                    )
                )
            }
        }
        func button(_ rect: CGRect, _ part: VideoControlPart, _ glyph: ControlGlyph) {
            if state.pressed == part {
                result.append(.fill(rect, tint(state.audio ? 0.16 : 0.28), radius: 8))
            } else if state.hovered == part {
                result.append(.fill(rect, tint(state.audio ? 0.1 : 0.18), radius: 8))
            }
            appendGlyph(glyph, centeredIn: rect, side: 20, scale: scale, ink: foreground, to: &result)
            if state.focused == part {
                result.append(.stroke(rect.insetBy(dx: -2, dy: -2), focusRing, width: 2, radius: 10))
            }
        }
        button(geometry.playButton, .play, state.ended ? .replay : state.paused ? .play : .pause)
        if let label = geometry.currentLabel {
            appendLabel(clockText(state.currentTime), in: label, color: foreground, to: &result)
        }
        if let badge = geometry.liveBadge {
            result.append(.fill(badge, tint(0.2), radius: 5))
            result.append(
                .text(
                    "LIVE",
                    badgeFont,
                    foreground,
                    origin: CGPoint(x: badge.minX + 6, y: baseline(in: badge, font: badgeFont)),
                    spacing: .init()
                )
            )
        }
        if let track = geometry.track {
            let radius = track.height / 2
            func range(_ fraction: Double) -> CGRect {
                CGRect(x: track.minX, y: track.minY, width: track.width * fraction, height: track.height)
            }
            result.append(.fill(track, tint(state.audio ? 0.2 : 0.3), radius: radius))
            result.append(
                .fill(range(state.bufferedFraction), tint(state.audio ? 0.22 : 0.34), radius: radius)
            )
            result.append(.fill(range(state.playedFraction), foreground, radius: radius))
            let active = state.hovered == .scrubber || state.pressed == .scrubber
            if active || state.focused == .scrubber {
                let center = CGPoint(x: track.minX + track.width * state.playedFraction, y: track.midY)
                let thumb = CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)
                result.append(.fill(thumb, foreground, radius: 6))
                if state.focused == .scrubber {
                    result.append(.stroke(thumb.insetBy(dx: -2, dy: -2), focusRing, width: 2, radius: 8))
                }
            }
            if active, !state.audio, let time = state.pointerTime, state.seekable {
                // The bubble follows the pointer and stays inside the element.
                let text = clockText(time)
                let width = ceil(measuredWidth(text, font: bubbleFont)) + 14
                let x = track.minX + track.width * min(1, max(0, time / state.duration)) - width / 2
                let bubble = CGRect(
                    x: min(max(content.minX + 4, x), content.maxX - 4 - width),
                    y: bar.minY - 16,
                    width: width,
                    height: 22
                )
                result.append(.fill(bubble, Color(0.07, 0.075, 0.086, 0.92), radius: 6))
                result.append(
                    .text(
                        text,
                        bubbleFont,
                        foreground,
                        origin: CGPoint(x: bubble.minX + 7, y: baseline(in: bubble, font: bubbleFont)),
                        spacing: .init()
                    )
                )
            }
        }
        if let label = geometry.durationLabel {
            appendLabel(clockText(state.duration), in: label, color: foreground, to: &result)
        }
        if let mute = geometry.muteButton {
            button(
                mute,
                .mute,
                state.muted || state.volume == 0 ? .muted : state.volume < 0.5 ? .volumeLow : .volume
            )
        }
        if let slider = geometry.volumeTrack {
            let level = state.muted ? 0 : min(1, max(0, state.volume))
            result.append(.fill(slider, tint(state.audio ? 0.2 : 0.3), radius: 2))
            result.append(
                .fill(
                    CGRect(
                        x: slider.minX,
                        y: slider.minY,
                        width: slider.width * level,
                        height: slider.height
                    ),
                    foreground,
                    radius: 2
                )
            )
            let thumb = CGRect(
                x: slider.minX + slider.width * level - 5,
                y: slider.midY - 5,
                width: 10,
                height: 10
            )
            result.append(.fill(thumb, foreground, radius: 5))
            if state.focused == .volume {
                result.append(.stroke(thumb.insetBy(dx: -2, dy: -2), focusRing, width: 2, radius: 7))
            }
        }
        if let captions = geometry.captionsButton {
            button(captions, .captions, .captions)
            if state.captionsShowing {
                result.append(
                    .fill(
                        CGRect(
                            x: captions.minX + 9,
                            y: captions.maxY - 4,
                            width: captions.width - 18,
                            height: 2
                        ),
                        foreground,
                        radius: 1
                    )
                )
            }
        }
        if let fullscreen = geometry.fullscreenButton {
            button(fullscreen, .fullscreen, state.isFullscreen ? .exitFullscreen : .enterFullscreen)
        }
        let room = bar.minY - content.minY
        if state.audio {
            // The element is the bar: nothing is drawn above it.
        } else if state.waiting, room >= 56 {
            appendGlyph(
                .waiting,
                centeredIn: CGRect(x: content.midX, y: content.minY + room / 2, width: 0, height: 0),
                side: 48,
                scale: scale,
                step: Int(state.waitingTurn * Double(ControlGlyph.waitingSteps)),
                to: &result
            )
        } else if !state.started, state.paused, content.width >= 160, content.height >= 120 {
            let circle = CGRect(x: content.midX - 32, y: content.midY - 32, width: 64, height: 64)
            result.append(.fill(circle, Color(0.07, 0.075, 0.086, 0.62), radius: 32))
            appendGlyph(.play, centeredIn: circle, side: 30, scale: scale, to: &result)
        }
    }
    if !state.captions.isEmpty, content.width >= 32, content.height >= 20 {
        let fontSize = max(11, min(18, (content.height * 0.05).rounded()))
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let lineHeight = fontSize * 1.35
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let bottomAnchor =
            (state.barVisible ? geometry : nil).map { $0.bar.minY - 8 } ?? (content.maxY - 12)
        let lines = state.captions.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false) }
            .map(String.init)
            .filter { !$0.isEmpty }
        for (offset, text) in lines.reversed().enumerated() {
            let width = min(content.width - 16, measuredWidth(text, font: font))
            let boxWidth = min(content.width - 8, width + padX * 2)
            let boxHeight = lineHeight + padY
            let boxY = bottomAnchor - CGFloat(offset + 1) * boxHeight - CGFloat(offset) * 2
            guard boxY >= content.minY else { break }
            let boxX = content.midX - boxWidth / 2
            result.append(
                .fill(
                    CGRect(x: boxX, y: boxY, width: boxWidth, height: boxHeight),
                    Color(0, 0, 0, 0.78),
                    radius: 3
                )
            )
            result.append(
                .text(
                    text,
                    font,
                    foreground,
                    origin: CGPoint(x: boxX + padX, y: boxY + fontSize + (boxHeight - fontSize) / 2 - 2),
                    spacing: .init()
                )
            )
        }
    }
    return result
}

// MARK: Text

private let focusRing = Color(0.486, 0.612, 1, 1)
private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium) as CTFont
private let bubbleFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium) as CTFont
private let badgeFont = NSFont.systemFont(ofSize: 11, weight: .semibold) as CTFont

private func measuredWidth(_ text: String, font: CTFont = labelFont) -> CGFloat {
    let attributed = CFAttributedStringCreate(
        nil,
        text as CFString,
        [kCTFontAttributeName: font] as CFDictionary
    )!
    return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil))
}

/// The baseline that centres capital letters and digits in a rectangle.
private func baseline(in rect: CGRect, font: CTFont) -> CGFloat {
    rect.midY + CTFontGetCapHeight(font) / 2
}

private func appendLabel(_ text: String, in rect: CGRect, color: Color, to commands: inout [DrawCommand]) {
    commands.append(
        .text(
            text,
            labelFont,
            color,
            origin: CGPoint(
                x: rect.minX + VideoControlsGeometry.labelPadding,
                y: baseline(in: rect, font: labelFont)
            ),
            spacing: .init()
        )
    )
}

private func clockText(_ seconds: Double) -> String {
    guard seconds >= 0, let value = Int(exactly: seconds.rounded(.down)) else { return "--:--" }
    let hours = value / 3_600
    let minutes = value / 60 % 60
    let remainder = value % 60
    if hours > 0 {
        return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", remainder))"
    }
    return "\(value / 60):\(String(format: "%02d", remainder))"
}

// MARK: Glyphs

/// A control glyph on a 24 × 24 grid: a filled outline, stroked lines, or both.
/// The display list has rectangles only, so each glyph is drawn once per size
/// with antialiasing and painted as an image.
package enum ControlGlyph: Sendable, Hashable, CaseIterable {
    case play, pause, replay, volume, volumeLow, muted, captions, enterFullscreen, exitFullscreen, waiting

    private static let speaker =
        "M3.8 9.6h3l4.3-3.5a.75.75 0 0 1 1.2.6v10.6a.75.75 0 0 1-1.2.6l-4.3-3.5h-3a.8.8 0 0 1-.8-.8v-3.2a.8.8 0 0 1 .8-.8z"

    var paths: (fill: String?, stroke: String?) {
        switch self {
        case .play:
            ("M7 5.3v13.4a1 1 0 0 0 1.5.86l11-6.7a1 1 0 0 0 0-1.72l-11-6.7A1 1 0 0 0 7 5.3z", nil)
        case .pause:
            (
                "M7.2 5h2.6a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H7.2a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1z"
                    + "M14.2 5h2.6a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1h-2.6a1 1 0 0 1-1-1V6a1 1 0 0 1 1-1z",
                nil
            )
        case .replay: (nil, "M5.2 12a6.8 6.8 0 1 0 2.2-5M5 4.6v3.6h3.6")
        case .volume: (Self.speaker, "M15.6 9.3a3.8 3.8 0 0 1 0 5.4M18.2 6.8a7.3 7.3 0 0 1 0 10.4")
        case .volumeLow: (Self.speaker, "M15.6 9.3a3.8 3.8 0 0 1 0 5.4")
        case .muted: (Self.speaker, "M16.2 9.6l4.8 4.8M21 9.6l-4.8 4.8")
        case .captions:
            (
                nil,
                "M4.5 6h15a1.5 1.5 0 0 1 1.5 1.5v9a1.5 1.5 0 0 1-1.5 1.5h-15A1.5 1.5 0 0 1 3 16.5v-9A1.5 1.5 0 0 1 4.5 6z"
                    + "M7 14h3.5M13.5 14H17"
            )
        case .enterFullscreen:
            (
                nil,
                "M4.5 9V5.5a1 1 0 0 1 1-1H9M15 4.5h3.5a1 1 0 0 1 1 1V9"
                    + "M19.5 15v3.5a1 1 0 0 1-1 1H15M9 19.5H5.5a1 1 0 0 1-1-1V15"
            )
        case .exitFullscreen:
            (
                nil,
                "M9 4.5V8a1 1 0 0 1-1 1H4.5M19.5 9H16a1 1 0 0 1-1-1V4.5"
                    + "M15 19.5V16a1 1 0 0 1 1-1h3.5M4.5 15H8a1 1 0 0 1 1 1v3.5"
            )
        case .waiting: (nil, nil)
        }
    }

    /// The waiting ring turns in this many steps a second.
    package static let waitingSteps = 24

    /// The glyph in white on a clear ground, `pixels` wide and tall. `step` turns the
    /// waiting ring; the other glyphs have one drawing.
    package func image(pixels: Int, step: Int = 0, ink: Color = Color(1, 1, 1, 1)) -> CGImage? {
        guard pixels > 0 else { return nil }
        let step = self == .waiting ? ((step % Self.waitingSteps) + Self.waitingSteps) % Self.waitingSteps : 0
        return ControlGlyphCache.shared.image(for: self, pixels: pixels, step: step, ink: ink)
    }

    fileprivate func draw(pixels: Int, step: Int, ink: Color) -> CGImage? {
        let (red, green, blue) = (CGFloat(ink.x), CGFloat(ink.y), CGFloat(ink.z))
        guard
            let context = CGContext(
                data: nil,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        // Path data has its origin at the top left, as the display list does.
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: CGFloat(pixels) / 24, y: -CGFloat(pixels) / 24)
        context.setShouldAntialias(true)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        if self == .waiting {
            // A ring with one bright quarter, drawn at 48 px: a 3 px stroke is 1.5 units.
            context.translateBy(x: 12, y: 12)
            context.rotate(by: 2 * .pi * CGFloat(step) / CGFloat(Self.waitingSteps))
            context.translateBy(x: -12, y: -12)
            context.setLineWidth(1.5)
            context.setStrokeColor(red: red, green: green, blue: blue, alpha: 0.28)
            context.strokeEllipse(in: CGRect(x: 2.5, y: 2.5, width: 19, height: 19))
            context.setStrokeColor(red: red, green: green, blue: blue, alpha: 1)
            context.addArc(
                center: CGPoint(x: 12, y: 12),
                radius: 9.5,
                startAngle: -.pi / 2,
                endAngle: 0,
                clockwise: false
            )
            context.strokePath()
            return context.makeImage()
        }
        let paths = paths
        if let fill = paths.fill.flatMap(svgPathData) {
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.addPath(fill)
            context.fillPath()
        }
        if let stroke = paths.stroke.flatMap(svgPathData) {
            context.setStrokeColor(red: red, green: green, blue: blue, alpha: 1)
            context.setLineWidth(1.75)
            context.addPath(stroke)
            context.strokePath()
        }
        return context.makeImage()
    }
}

/// Glyph bitmaps by size. A page shows a handful of sizes, one per device scale and zoom level.
private final class ControlGlyphCache: @unchecked Sendable {
    static let shared = ControlGlyphCache()
    private struct Key: Hashable {
        let glyph: ControlGlyph
        let pixels: Int
        let step: Int
        let ink: SIMD3<UInt8>
    }
    private let lock = NSLock()
    private var images: [Key: CGImage] = [:]

    func image(for glyph: ControlGlyph, pixels: Int, step: Int, ink: Color) -> CGImage? {
        let channels = SIMD3(ink.x, ink.y, ink.z).clamped(lowerBound: .zero, upperBound: .one) * 255
        let key = Key(
            glyph: glyph,
            pixels: pixels,
            step: step,
            ink: SIMD3<UInt8>(channels.rounded(.toNearestOrEven))
        )
        lock.lock()
        defer { lock.unlock() }
        if let image = images[key] { return image }
        let image = glyph.draw(pixels: pixels, step: step, ink: ink)
        images[key] = image
        return image
    }
}

private func appendGlyph(
    _ glyph: ControlGlyph,
    centeredIn rect: CGRect,
    side: CGFloat,
    scale: Double,
    step: Int = 0,
    ink: Color = Color(1, 1, 1, 1),
    to commands: inout [DrawCommand]
) {
    let pixels = Int((side * max(1, scale)).rounded(.up))
    guard let image = glyph.image(pixels: pixels, step: step, ink: ink) else { return }
    commands.append(
        .image(image, CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side))
    )
}
