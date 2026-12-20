import CoreGraphics
import CoreText
import Foundation
import Graphics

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

    package init(
        paused: Bool,
        muted: Bool,
        currentTime: Double,
        duration: Double,
        bufferedTime: Double = 0,
        canEnterFullscreen: Bool = false
    ) {
        self.paused = paused
        self.muted = muted
        self.currentTime = currentTime
        self.duration = duration
        self.bufferedTime = bufferedTime
        self.canEnterFullscreen = canEnterFullscreen
    }

    package static let unavailable = Self(
        paused: true,
        muted: false,
        currentTime: 0,
        duration: .nan
    )

    package var seekable: Bool { duration.isFinite && duration > 0 }
    package var playedFraction: Double {
        guard seekable else { return 0 }
        return min(1, max(0, currentTime / duration))
    }
    package var bufferedFraction: Double {
        guard seekable else { return 0 }
        return min(1, max(0, bufferedTime / duration))
    }
}

/// The semantic native action selected by a pointer target. The Web target
/// translates these actions into HTML media algorithms on its document queue.
package enum VideoControlAction: Sendable, Equatable {
    case togglePlayback
    case seek(Double)
    case toggleMute
    case enterFullscreen
}

/// Geometry shared by the native-control painter and the document input path.
/// Keeping the calculation here prevents a snapped visual track from seeking at
/// a different position than the pointer target.
package struct VideoControlsGeometry: Sendable, Equatable {
    package let content: CGRect
    package let state: VideoControlsViewState

    private static let barHeight: CGFloat = 36
    private static let buttonSide: CGFloat = 28
    private static let inset: CGFloat = 6

    package init?(content: CGRect, state: VideoControlsViewState) {
        guard content.width >= 84, content.height >= Self.barHeight else { return nil }
        self.content = content
        self.state = state
    }

    package var bar: CGRect {
        CGRect(
            x: content.minX,
            y: content.maxY - Self.barHeight,
            width: content.width,
            height: Self.barHeight
        )
    }

    package var playButton: CGRect {
        CGRect(
            x: bar.minX + Self.inset,
            y: bar.midY - Self.buttonSide / 2,
            width: Self.buttonSide,
            height: Self.buttonSide
        )
    }

    package var muteButton: CGRect {
        CGRect(
            x: playButton.maxX + 2,
            y: playButton.minY,
            width: Self.buttonSide,
            height: Self.buttonSide
        )
    }

    package var fullscreenButton: CGRect? {
        guard state.canEnterFullscreen else { return nil }
        return CGRect(
            x: bar.maxX - Self.inset - Self.buttonSide,
            y: playButton.minY,
            width: Self.buttonSide,
            height: Self.buttonSide
        )
    }

    package var track: CGRect {
        let end = fullscreenButton?.minX ?? (bar.maxX - Self.inset)
        let start = muteButton.maxX + 8
        return CGRect(x: start, y: bar.midY - 2, width: max(0, end - start - 8), height: 4)
    }

    package func action(at point: CGPoint) -> VideoControlAction? {
        guard bar.contains(point) else { return nil }
        if playButton.contains(point) { return .togglePlayback }
        if muteButton.contains(point) { return .toggleMute }
        if fullscreenButton?.contains(point) == true { return .enterFullscreen }
        guard state.seekable, track.insetBy(dx: -4, dy: -8).contains(point), track.width > 0 else {
            return nil
        }
        let fraction = min(1, max(0, (point.x - track.minX) / track.width))
        return .seek(fraction * state.duration)
    }

    /// Space is the media-button activation key. Arrow keys leave custom
    /// player shortcuts untouched and only operate on a focused native video.
    package func action(forKey key: String) -> VideoControlAction? {
        switch key {
        case " ", "Spacebar": return .togglePlayback
        case "m", "M": return .toggleMute
        case "f", "F": return state.canEnterFullscreen ? .enterFullscreen : nil
        case "ArrowLeft" where state.seekable:
            return .seek(max(0, state.currentTime - 5))
        case "ArrowRight" where state.seekable:
            return .seek(min(state.duration, state.currentTime + 5))
        default: return nil
        }
    }

    package var accessibilityControls: [(label: String, rect: CGRect)] {
        var controls = [
            (state.paused ? "Play" : "Pause", playButton),
            (state.muted ? "Unmute" : "Mute", muteButton),
        ]
        if state.seekable { controls.append(("Seek", track.insetBy(dx: 0, dy: -8))) }
        if let fullscreenButton { controls.append(("Enter fullscreen", fullscreenButton)) }
        return controls
    }
}

/// Produces the conventional control bar in CSS pixel coordinates. Its caller
/// owns clipping to the video's content box.
package func videoControlsCommands(
    content: CGRect,
    state: VideoControlsViewState
) -> [DrawCommand] {
    guard let geometry = VideoControlsGeometry(content: content, state: state) else { return [] }
    let bar = geometry.bar
    let foreground = Color(1, 1, 1, 1)
    let commands: [DrawCommand] = [
        .fill(bar, Color(0, 0, 0, 0.72), radius: 0),
        .fill(geometry.track, Color(1, 1, 1, 0.35), radius: 2),
        .fill(
            CGRect(
                x: geometry.track.minX,
                y: geometry.track.minY,
                width: geometry.track.width * geometry.state.bufferedFraction,
                height: geometry.track.height
            ),
            Color(1, 1, 1, 0.55),
            radius: 2
        ),
        .fill(
            CGRect(
                x: geometry.track.minX,
                y: geometry.track.minY,
                width: geometry.track.width * geometry.state.playedFraction,
                height: geometry.track.height
            ),
            Color(0.91, 0.12, 0.15, 1),
            radius: 2
        ),
    ]
    var result = commands
    let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
    let play = state.paused ? "▶" : "Ⅱ"
    result.append(
        .text(play, font, foreground, origin: iconOrigin(play, in: geometry.playButton), spacing: .init())
    )
    let mute = state.muted ? "×" : "●"
    result.append(
        .text(mute, font, foreground, origin: iconOrigin(mute, in: geometry.muteButton), spacing: .init())
    )
    if let button = geometry.fullscreenButton {
        result.append(.text("⛶", font, foreground, origin: iconOrigin("⛶", in: button), spacing: .init()))
    }
    return result
}

private func iconOrigin(_ text: String, in rect: CGRect) -> CGPoint {
    // These glyphs are intentionally small enough that the approximate advance
    // stays centered across the system fonts used by the renderer.
    let width = CGFloat(text.count) * 8
    return CGPoint(x: rect.midX - width / 2, y: rect.midY + 5)
}
