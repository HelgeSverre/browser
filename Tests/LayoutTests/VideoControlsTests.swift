import CoreGraphics
import CoreText
import Graphics
import Layout
import Testing

@Suite("Native video controls")
struct VideoControlsTests {
    private let state = VideoControlsViewState(
        paused: true,
        muted: false,
        currentTime: 20,
        duration: 100,
        bufferedTime: 60,
        canEnterFullscreen: true
    )
    private let content = CGRect(x: 10, y: 20, width: 480, height: 270)

    private func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private func texts(_ commands: [DrawCommand]) -> [String] {
        commands.compactMap { command in
            if case .text(let text, _, _, _, _) = command { return text }
            return nil
        }
    }

    private func images(_ commands: [DrawCommand]) -> [(image: CGImage, rect: CGRect)] {
        commands.compactMap { command in
            if case .image(let image, let rect, _) = command { return (image, rect) }
            return nil
        }
    }

    private func fills(_ commands: [DrawCommand]) -> [(rect: CGRect, color: Color)] {
        commands.compactMap { command in
            if case .fill(let rect, let color, _) = command { return (rect, color) }
            return nil
        }
    }

    @Test func mapsVisibleTargetsToMediaActions() throws {
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(geometry.action(at: center(geometry.playButton)) == .togglePlayback)
        #expect(geometry.action(at: center(try #require(geometry.muteButton))) == .toggleMute)
        #expect(geometry.action(at: center(try #require(geometry.fullscreenButton))) == .enterFullscreen)
        let track = try #require(geometry.track)
        // The target is as tall as the bar, so a point above the thin track still seeks.
        let position = CGPoint(x: track.minX + track.width * 0.7, y: geometry.bar.minY + 2)
        guard case .seek(let seconds) = geometry.action(at: position) else {
            Issue.record("A click on the progress bar should seek")
            return
        }
        #expect(abs(seconds - 70) < 0.000_001)
        // The picture above the bar is one large play button; outside the element nothing is.
        #expect(geometry.action(at: CGPoint(x: content.midX, y: content.minY + 40)) == .togglePlayback)
        #expect(geometry.action(at: CGPoint(x: 5, y: 5)) == nil)
    }

    @Test func keyboardAndAccessibilityUseTheSameAvailableActions() throws {
        var state = state
        state.volume = 0.5
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(geometry.action(forKey: " ") == .togglePlayback)
        #expect(geometry.action(forKey: "m") == .toggleMute)
        #expect(geometry.action(forKey: "f") == .enterFullscreen)
        #expect(geometry.action(forKey: "ArrowRight") == .seek(25))
        #expect(geometry.action(forKey: "Home") == .seek(0))
        #expect(geometry.action(forKey: "End") == .seek(100))
        #expect(geometry.action(forKey: "ArrowUp") == .setVolume(0.55))
        #expect(geometry.action(forKey: "ArrowDown") == .setVolume(0.45))
        #expect(geometry.action(forKey: "c") == nil)
        #expect(
            geometry.accessibilityControls.map(\.label) == ["Play", "Seek", "Mute", "Enter fullscreen"]
        )
        #expect(geometry.focusOrder == [.play, .scrubber, .mute, .fullscreen])

        state.hasCaptionTracks = true
        let captioned = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(captioned.action(forKey: "c") == .toggleCaptions)
        #expect(captioned.action(at: center(try #require(captioned.captionsButton))) == .toggleCaptions)
        #expect(captioned.focusOrder == [.play, .scrubber, .mute, .captions, .fullscreen])
    }

    @Test func omitsSeekAndFullscreenWhenTheyCannotRun() throws {
        let geometry = try #require(VideoControlsGeometry(content: content, state: .unavailable))
        #expect(geometry.action(forKey: "ArrowRight") == nil)
        #expect(geometry.fullscreenButton == nil)
        #expect(geometry.track == nil)
        #expect(geometry.accessibilityControls.map(\.label) == ["Play", "Mute"])
    }

    @Test func partsLeaveInAFixedOrderAsTheElementNarrows() throws {
        var state = state
        state.hasCaptionTracks = true
        enum Part: Hashable { case captions, duration, current, scrubber, mute, fullscreen }
        var gone: [Part] = []
        for width in stride(from: 480, through: 32, by: -2) {
            let geometry = try #require(
                VideoControlsGeometry(
                    content: CGRect(x: 0, y: 0, width: CGFloat(width), height: 120),
                    state: state
                )
            )
            let present: [(Part, Bool)] = [
                (.captions, geometry.captionsButton != nil), (.duration, geometry.durationLabel != nil),
                (.current, geometry.currentLabel != nil), (.scrubber, geometry.track != nil),
                (.mute, geometry.muteButton != nil), (.fullscreen, geometry.fullscreenButton != nil),
            ]
            for (part, shown) in present {
                if !shown, !gone.contains(part) { gone.append(part) }
                // A part that left at a wider size never returns at a narrower one.
                if shown { #expect(!gone.contains(part), "\(part) returned at \(width) px") }
            }
            // Everything that is shown fits inside the element, and the scrubber stays usable.
            #expect(geometry.playButton.minX >= 0 && geometry.playButton.maxX <= CGFloat(width))
            if let track = geometry.track { #expect(track.width >= 64) }
        }
        #expect(gone == [.captions, .duration, .current, .scrubber, .mute, .fullscreen])
        let smallest = try #require(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 40, height: 44), state: state)
        )
        #expect(smallest.playButton.midX == 20)
        #expect(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 200, height: 40), state: state) == nil
        )
    }

    @Test func paintedProgressAndSeekTargetAgree() throws {
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        let track = try #require(geometry.track)
        let commands = videoControlsCommands(content: content, state: state)
        let white = Color(1, 1, 1, 1)
        let played = try #require(
            fills(commands).first {
                $0.rect.minX == track.minX && $0.rect.midY == track.midY && $0.color == white
            }
        )
        // Seeking to the painted end of the played range lands on the current time.
        let seconds = try #require(geometry.time(atX: played.rect.maxX))
        #expect(abs(seconds - state.currentTime) < 0.000_001)
        #expect(texts(commands) == ["0:20", "1:40"])
    }

    @Test func timeLabelsAreSizedFromTheirMeasuredText() throws {
        var state = state
        state.currentTime = 3_725
        state.duration = 7_325
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        let commands = videoControlsCommands(content: content, state: state)
        var measured: [String: (width: CGFloat, originX: CGFloat)] = [:]
        for case .text(let text, let font, _, let origin, _) in commands {
            let attributed = CFAttributedStringCreate(
                nil,
                text as CFString,
                [kCTFontAttributeName: font] as CFDictionary
            )!
            let line = CTLineCreateWithAttributedString(attributed)
            measured[text] = (CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), origin.x)
        }
        let current = try #require(geometry.currentLabel)
        let duration = try #require(geometry.durationLabel)
        let shownCurrent = try #require(measured["1:02:05"])
        let shownDuration = try #require(measured["2:02:05"])
        #expect(current.width == ceil(shownCurrent.width) + 8)
        #expect(duration.width == ceil(shownDuration.width) + 8)
        #expect(shownCurrent.originX == current.minX + 4)
        #expect(shownDuration.originX == duration.minX + 4)
    }

    @Test(arguments: [1.0, 2.0, 2.5])
    func glyphsArePaintedAsImagesAtDeviceSize(scale: Double) throws {
        var state = state
        state.muted = true
        let commands = videoControlsCommands(content: content, state: state, scale: scale)
        let glyphs = images(commands)
        // Play, the muted speaker and full screen.
        #expect(glyphs.count == 3)
        for glyph in glyphs {
            #expect(glyph.rect.size == CGSize(width: 20, height: 20))
            #expect(glyph.image.width == Int((20 * scale).rounded(.up)))
        }
        // State shows in the shape of a glyph: nothing in the bar is tinted.
        for fill in fills(commands) {
            #expect(fill.color.x == fill.color.y && fill.color.y == fill.color.z)
        }
    }

    @Test(arguments: ControlGlyph.allCases)
    func glyphEdgesAreAntialiased(glyph: ControlGlyph) throws {
        for pixels in [20, 40] {
            let image = try #require(glyph.image(pixels: pixels))
            var bytes = [UInt8](repeating: 0, count: pixels * pixels * 4)
            let context = try #require(
                CGContext(
                    data: &bytes,
                    width: pixels,
                    height: pixels,
                    bitsPerComponent: 8,
                    bytesPerRow: pixels * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
            let alphas = stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] }
            #expect(alphas.contains { $0 >= 200 }, "\(glyph) has solid ink")
            #expect(alphas.contains { $0 > 0 && $0 < 255 }, "\(glyph) has partly covered edge pixels")
            #expect(alphas[0] == 0, "\(glyph) leaves its corner clear")
        }
        #expect(glyph.image(pixels: 20) === glyph.image(pixels: 20))
    }

    @Test func playGlyphPointsRightAndIsUpright() throws {
        let pixels = 48
        let image = try #require(ControlGlyph.play.image(pixels: pixels))
        var bytes = [UInt8](repeating: 0, count: pixels * pixels * 4)
        let context = try #require(
            CGContext(
                data: &bytes,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: pixels * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * pixels + x) * 4 + 3] }
        // Ink per column narrows from the flat left side to the tip on the right.
        func ink(column x: Int) -> Int { (0..<pixels).count { alpha(x, $0) > 127 } }
        #expect(ink(column: 16) > ink(column: 28))
        #expect(ink(column: 28) > ink(column: 38))
        #expect(ink(column: 44) == 0)
        // The triangle is symmetric about the horizontal middle.
        func ink(rows: Range<Int>) -> Int {
            rows.reduce(0) { sum, y in sum + (0..<pixels).count { alpha($0, y) > 127 } }
        }
        let top = ink(rows: 0..<pixels / 2)
        let bottom = ink(rows: pixels / 2..<pixels)
        #expect(abs(top - bottom) <= pixels)
    }

    @Test func hiddenBarLeavesOnlyCaptionsLowerOnThePicture() throws {
        var state = state
        state.paused = false
        state.barVisible = false
        state.barOpacity = 0
        #expect(videoControlsCommands(content: content, state: state).isEmpty)
        // A click on the hidden bar's place is a click on the picture.
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(geometry.action(at: center(try #require(geometry.muteButton))) == .togglePlayback)

        state.captions = ["A line"]
        let hidden = try #require(fills(videoControlsCommands(content: content, state: state)).first)
        state.barVisible = true
        state.barOpacity = 1
        let shown = try #require(
            fills(videoControlsCommands(content: content, state: state)).first {
                $0.color.w > 0.7 && $0.color.x == 0
            }
        )
        #expect(hidden.rect.maxY == content.maxY - 12)
        #expect(shown.rect.maxY == geometry.bar.minY - 8)
    }

    @Test func fadingBarIsPaintedAsOneTranslucentLayerThatTakesNoClicks() throws {
        var state = state
        state.paused = false
        state.barVisible = false
        state.barOpacity = 0.5
        let commands = videoControlsCommands(content: content, state: state)
        #expect(commands.count == 1)
        guard case .group(_, let effects, let children) = try #require(commands.first) else {
            Issue.record("A fading bar should be one group")
            return
        }
        #expect(effects.opacity == 0.5)
        #expect(images(children).count == 3)
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(geometry.action(at: center(try #require(geometry.muteButton))) == .togglePlayback)
        // Captions already sit where they belong once the bar is gone.
        state.captions = ["A line"]
        let caption = try #require(fills(videoControlsCommands(content: content, state: state)).first)
        #expect(caption.rect.maxY == content.maxY - 12)
    }

    @Test func waitingRingTurnsInStepsAndComesBackAround() throws {
        let ring = ControlGlyph.waiting
        let start = try #require(ring.image(pixels: 48, step: 0))
        let quarter = try #require(ring.image(pixels: 48, step: ControlGlyph.waitingSteps / 4))
        #expect(start !== quarter)
        #expect(start.dataProvider?.data != quarter.dataProvider?.data)
        #expect(ring.image(pixels: 48, step: ControlGlyph.waitingSteps) === start)
        // Other glyphs have one drawing whatever the step.
        #expect(ControlGlyph.play.image(pixels: 20, step: 5) === ControlGlyph.play.image(pixels: 20))

        var state = state
        state.paused = false
        state.waiting = true
        let still = images(videoControlsCommands(content: content, state: state)).first {
            $0.rect.width == 48
        }
        state.waitingTurn = 0.5
        let turned = images(videoControlsCommands(content: content, state: state)).first {
            $0.rect.width == 48
        }
        #expect(try #require(still).image !== (try #require(turned)).image)
    }

    @Test func audioBarIsDrawnInTheTextColourOnASurfaceThatContrasts() throws {
        var state = state
        state.audio = true
        state.canEnterFullscreen = false
        state.hovered = .scrubber
        state.pointerTime = 42
        let bar = CGRect(x: 0, y: 0, width: 300, height: 44)
        let ink = Color(0.1, 0.11, 0.12, 1)
        let commands = videoControlsCommands(content: bar, state: state, ink: ink)
        // The surface is the whole element, light under dark text, and there is no scrim.
        let surface = try #require(fills(commands).first)
        #expect(surface.rect == bar && surface.color == Color(1, 1, 1, 1))
        #expect(!commands.contains { if case .gradient = $0 { true } else { false } })
        // Nothing is drawn outside the element: no time bubble above the bar.
        #expect(texts(commands) == ["0:20", "1:40"])
        for case .text(_, _, let color, _, _) in commands { #expect(color == ink) }
        for fill in fills(commands) { #expect(bar.contains(fill.rect)) }
        // Glyphs are inked too, and a full screen button has no place here.
        let glyphs = images(commands)
        #expect(glyphs.count == 2)
        #expect(glyphs[0].image === ControlGlyph.play.image(pixels: 20, ink: ink))
        #expect(glyphs[0].image !== ControlGlyph.play.image(pixels: 20))

        let light = Color(0.93, 0.93, 0.94, 1)
        let dark = try #require(fills(videoControlsCommands(content: bar, state: state, ink: light)).first)
        #expect(dark.color.x < 0.3)
        // A video ignores the ink: its glyphs stay white over the picture.
        state.audio = false
        let video = images(videoControlsCommands(content: content, state: state, ink: ink))
        #expect(video.first?.image === ControlGlyph.play.image(pixels: 20))
    }

    @Test func scrubberGrowsAndNamesTheTimeUnderThePointer() throws {
        var state = state
        let resting = try #require(VideoControlsGeometry(content: content, state: state)?.track)
        state.hovered = .scrubber
        state.pointerTime = 42
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        let track = try #require(geometry.track)
        #expect(resting.height == 4)
        #expect(track.height == 6)
        #expect(track.midY == resting.midY)
        let commands = videoControlsCommands(content: content, state: state)
        #expect(texts(commands) == ["0:20", "0:42", "1:40"])
        // The thumb sits on the played end of the track.
        #expect(
            fills(commands).contains {
                $0.rect.size == CGSize(width: 12, height: 12)
                    && abs($0.rect.midX - (track.minX + track.width * 0.2)) < 0.000_001
            }
        )
        // Near the edge the bubble stays inside the element.
        state.pointerTime = 0
        let bubble = try #require(
            fills(videoControlsCommands(content: content, state: state)).first { $0.rect.height == 22 }
        )
        #expect(bubble.rect.minX >= content.minX)
    }

    @Test func volumeSliderOpensBesideMuteAndSetsTheLevel() throws {
        var state = state
        #expect(VideoControlsGeometry(content: content, state: state)?.volumeTrack == nil)
        state.volumeOpen = true
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        let slider = try #require(geometry.volumeTrack)
        let mute = try #require(geometry.muteButton)
        // Mute stays where the pointer found it; the slider opens on its leading side.
        #expect(
            mute == (try #require(VideoControlsGeometry(content: content, state: self.state)?.muteButton))
        )
        #expect(slider.maxX <= mute.minX)
        let point = CGPoint(x: slider.minX + slider.width * 0.25, y: geometry.bar.midY)
        #expect(geometry.part(at: point) == .volume)
        #expect(geometry.action(at: point) == .setVolume(0.25))
        // Where both do not fit, the times step aside and the scrubber keeps its length.
        var closed = state
        closed.volumeOpen = false
        let bar = CGRect(x: 0, y: 0, width: 300, height: 44)
        let resting = try #require(VideoControlsGeometry(content: bar, state: closed))
        #expect(resting.currentLabel != nil && resting.durationLabel != nil && resting.volumeTrack == nil)
        let opened = try #require(VideoControlsGeometry(content: bar, state: state))
        #expect(opened.volumeTrack != nil && opened.durationLabel == nil)
        #expect(try #require(opened.track).width >= 64)
        #expect(opened.muteButton == resting.muteButton)
        // With no room even then, the slider stays closed and the scrubber stays.
        let narrow = try #require(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 210, height: 120), state: state)
        )
        #expect(narrow.volumeTrack == nil && narrow.track != nil)
    }

    @Test func centreMarksShowBeforeFirstPlayAndWhileWaiting() throws {
        var state = state
        state.started = false
        let circle = CGSize(width: 64, height: 64)
        #expect(
            fills(videoControlsCommands(content: content, state: state)).contains { $0.rect.size == circle }
        )
        let small = CGRect(x: 0, y: 0, width: 150, height: 100)
        #expect(
            !fills(videoControlsCommands(content: small, state: state)).contains { $0.rect.size == circle }
        )
        state.started = true
        #expect(
            !fills(videoControlsCommands(content: content, state: state)).contains { $0.rect.size == circle }
        )

        state.paused = false
        state.waiting = true
        let ring = try #require(
            images(videoControlsCommands(content: content, state: state)).first { $0.rect.width == 48 }
        )
        #expect(ring.rect.midX == content.midX)
    }

    @Test func liveSourceShowsABadgeInPlaceOfTheScrubber() throws {
        var state = state
        state.duration = .infinity
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        #expect(geometry.track == nil)
        #expect(geometry.currentLabel == nil)
        #expect(geometry.liveBadge != nil)
        #expect(texts(videoControlsCommands(content: content, state: state)) == ["LIVE"])
    }

    @Test func focusAndPressAreDrawnOnTheirPart() throws {
        var state = state
        let plain = videoControlsCommands(content: content, state: state)
        state.focused = .mute
        state.pressed = .play
        let geometry = try #require(VideoControlsGeometry(content: content, state: state))
        let commands = videoControlsCommands(content: content, state: state)
        let rings = commands.compactMap { command -> CGRect? in
            if case .stroke(let rect, _, _, _) = command { return rect }
            return nil
        }
        #expect(rings == [try #require(geometry.muteButton).insetBy(dx: -2, dy: -2)])
        #expect(fills(commands).contains { $0.rect == geometry.playButton })
        #expect(!fills(plain).contains { $0.rect == geometry.playButton })
    }

    @Test func fullscreenToggleKeepsItsExitControlAndShortcut() throws {
        var fullscreen = state
        fullscreen.isFullscreen = true
        let geometry = try #require(VideoControlsGeometry(content: content, state: fullscreen))
        #expect(geometry.action(forKey: "f") == .enterFullscreen)
        #expect(geometry.accessibilityControls.last?.label == "Exit fullscreen")
        // Full screen keeps the bar off the display's edges.
        #expect(geometry.bar.maxY == content.maxY - 12)
        #expect(geometry.playButton.minX == content.minX + 20)
    }
}
