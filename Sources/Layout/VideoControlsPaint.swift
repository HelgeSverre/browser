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
    package var isFullscreen: Bool
    package var showControls: Bool
    package var captions: [String]

    package init(
        paused: Bool,
        muted: Bool,
        currentTime: Double,
        duration: Double,
        bufferedTime: Double = 0,
        canEnterFullscreen: Bool = false,
        isFullscreen: Bool = false,
        showControls: Bool = true,
        captions: [String] = []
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

    package func action(forKey key: String) -> VideoControlAction? {
        switch key {
        case " ", "Spacebar": return .togglePlayback
        case "m", "M": return .toggleMute
        case "f", "F": return canEnterFullscreen ? .enterFullscreen : nil
        case "ArrowLeft" where seekable:
            return .seek(max(0, currentTime - 5))
        case "ArrowRight" where seekable:
            return .seek(min(duration, currentTime + 5))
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
        guard state.canEnterFullscreen, content.width >= 110 else { return nil }
        return CGRect(
            x: bar.maxX - Self.inset - Self.buttonSide,
            y: playButton.minY,
            width: Self.buttonSide,
            height: Self.buttonSide
        )
    }

    package var timeLabel: CGRect? {
        guard state.seekable else { return nil }
        let timeWidth = CGFloat(timeText(current: state.currentTime, duration: state.duration).count) * 7
        let space = (fullscreenButton?.minX ?? bar.maxX - Self.inset) - muteButton.maxX
        guard space >= timeWidth + 44 else { return nil }
        return CGRect(
            x: muteButton.maxX + 4,
            y: bar.minY,
            width: timeWidth,
            height: bar.height
        )
    }

    package var track: CGRect {
        let end = fullscreenButton?.minX ?? (bar.maxX - Self.inset)
        let start = (timeLabel?.maxX ?? muteButton.maxX) + 8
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

    package func action(forKey key: String) -> VideoControlAction? {
        state.action(forKey: key)
    }

    package var accessibilityControls: [(label: String, rect: CGRect)] {
        var controls = [
            (state.paused ? "Play" : "Pause", playButton),
            (state.muted ? "Unmute" : "Mute", muteButton),
        ]
        if state.seekable { controls.append(("Seek", track.insetBy(dx: 0, dy: -8))) }
        if let fullscreenButton {
            controls.append((state.isFullscreen ? "Exit fullscreen" : "Enter fullscreen", fullscreenButton))
        }
        return controls
    }
}

/// Produces the conventional control bar in CSS pixel coordinates. Its caller
/// owns clipping to the video's content box.
package func videoControlsCommands(
    content: CGRect,
    state: VideoControlsViewState
) -> [DrawCommand] {
    var result: [DrawCommand] = []
    let foreground = Color(1, 1, 1, 1)
    let geometry = state.showControls ? VideoControlsGeometry(content: content, state: state) : nil
    if let geometry {
        let bar = geometry.bar
        result.append(contentsOf: [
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
        ])
        appendPlaybackSymbol(to: &result, in: geometry.playButton, paused: state.paused, color: foreground)
        appendSpeakerSymbol(to: &result, in: geometry.muteButton, muted: state.muted, color: foreground)
        if let button = geometry.fullscreenButton {
            appendFullscreenSymbol(to: &result, in: button, exiting: state.isFullscreen, color: foreground)
        }
        if let label = geometry.timeLabel {
            let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
            result.append(
                .text(
                    timeText(current: state.currentTime, duration: state.duration),
                    font,
                    foreground,
                    origin: CGPoint(x: label.minX, y: label.midY + 3.5),
                    spacing: .init()
                )
            )
        }
    }
    if !state.captions.isEmpty, content.width >= 32, content.height >= 20 {
        let fontSize = max(11, min(18, (content.height * 0.05).rounded()))
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let lineHeight = fontSize * 1.35
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let bottomAnchor = geometry.map { $0.bar.minY - 8 } ?? (content.maxY - 8)
        let lines = state.captions.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false) }
            .map(String.init)
            .filter { !$0.isEmpty }
        for (offset, text) in lines.reversed().enumerated() {
            let attr = CFAttributedStringCreate(
                nil,
                text as CFString,
                [kCTFontAttributeName: font] as CFDictionary
            )!
            let ctLine = CTLineCreateWithAttributedString(attr)
            let width = min(content.width - 16, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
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

private func appendPlaybackSymbol(
    to commands: inout [DrawCommand],
    in rect: CGRect,
    paused: Bool,
    color: Color
) {
    if paused {
        let x = rect.midX - 5
        let y = rect.midY - 7
        commands.append(.fill(CGRect(x: x, y: y, width: 4, height: 14), color, radius: 0))
        commands.append(.fill(CGRect(x: x + 4, y: y + 2, width: 3, height: 10), color, radius: 0))
        commands.append(.fill(CGRect(x: x + 7, y: y + 5, width: 3, height: 4), color, radius: 0))
    } else {
        commands.append(
            .fill(CGRect(x: rect.midX - 6, y: rect.midY - 7, width: 4, height: 14), color, radius: 1)
        )
        commands.append(
            .fill(CGRect(x: rect.midX + 2, y: rect.midY - 7, width: 4, height: 14), color, radius: 1)
        )
    }
}

private func appendSpeakerSymbol(
    to commands: inout [DrawCommand],
    in rect: CGRect,
    muted: Bool,
    color: Color
) {
    let x = rect.midX - 9
    let y = rect.midY
    commands.append(.fill(CGRect(x: x, y: y - 4, width: 4, height: 8), color, radius: 1))
    commands.append(.fill(CGRect(x: x + 4, y: y - 7, width: 3, height: 14), color, radius: 0))
    commands.append(.fill(CGRect(x: x + 7, y: y - 10, width: 3, height: 20), color, radius: 0))
    if muted {
        let slash = Color(0.96, 0.25, 0.25, 1)
        for step in 0..<6 {
            commands.append(
                .fill(
                    CGRect(x: x + 3 + CGFloat(step) * 2, y: y - 10 + CGFloat(step) * 3, width: 4, height: 3),
                    slash,
                    radius: 0
                )
            )
        }
    } else {
        commands.append(
            .stroke(CGRect(x: x + 10, y: y - 7, width: 5, height: 14), color, width: 1.5, radius: 4)
        )
    }
}

private func appendFullscreenSymbol(
    to commands: inout [DrawCommand],
    in rect: CGRect,
    exiting: Bool,
    color: Color
) {
    let inset: CGFloat = exiting ? 8 : 6
    let length: CGFloat = exiting ? 6 : 8
    let thickness: CGFloat = 2
    let left = rect.minX + inset
    let right = rect.maxX - inset
    let top = rect.minY + inset
    let bottom = rect.maxY - inset
    for (x, y, horizontal, vertical) in [
        (left, top, 1.0, 1.0), (right, top, -1.0, 1.0),
        (left, bottom, 1.0, -1.0), (right, bottom, -1.0, -1.0),
    ] {
        let horizontalX = horizontal > 0 ? x : x - length
        let verticalY = vertical > 0 ? y : y - length
        commands.append(
            .fill(CGRect(x: horizontalX, y: y, width: length, height: thickness), color, radius: 0)
        )
        commands.append(.fill(CGRect(x: x, y: verticalY, width: thickness, height: length), color, radius: 0))
    }
}

private func timeText(current: Double, duration: Double) -> String {
    "\(clockText(current)) / \(clockText(duration))"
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
