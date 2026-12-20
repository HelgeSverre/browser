import CoreGraphics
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

    @Test func mapsVisibleTargetsToMediaActions() throws {
        let geometry = try #require(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 240, height: 135), state: state)
        )
        #expect(
            geometry.action(at: CGPoint(x: geometry.playButton.midX, y: geometry.playButton.midY))
                == .togglePlayback
        )
        #expect(
            geometry.action(at: CGPoint(x: geometry.muteButton.midX, y: geometry.muteButton.midY))
                == .toggleMute
        )
        let fullscreen = try #require(geometry.fullscreenButton)
        #expect(geometry.action(at: CGPoint(x: fullscreen.midX, y: fullscreen.midY)) == .enterFullscreen)
        #expect(
            geometry.action(
                at: CGPoint(x: geometry.track.minX + geometry.track.width * 0.7, y: geometry.track.midY)
            ) == .seek(70)
        )
        #expect(geometry.action(at: CGPoint(x: 5, y: 5)) == nil)
    }

    @Test func keyboardAndAccessibilityUseTheSameAvailableActions() throws {
        let geometry = try #require(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 240, height: 135), state: state)
        )
        #expect(geometry.action(forKey: " ") == .togglePlayback)
        #expect(geometry.action(forKey: "m") == .toggleMute)
        #expect(geometry.action(forKey: "ArrowRight") == .seek(25))
        #expect(geometry.accessibilityControls.map(\.label) == ["Play", "Mute", "Seek", "Enter fullscreen"])
    }

    @Test func omitsSeekAndFullscreenWhenTheyCannotRun() throws {
        let unavailable = VideoControlsViewState.unavailable
        let geometry = try #require(
            VideoControlsGeometry(content: CGRect(x: 0, y: 0, width: 240, height: 135), state: unavailable)
        )
        #expect(geometry.action(forKey: "ArrowRight") == nil)
        #expect(geometry.fullscreenButton == nil)
        #expect(geometry.accessibilityControls.map(\.label) == ["Play", "Mute"])
    }

    @Test func paintingTracksTheVisibleControlState() {
        let commands = videoControlsCommands(
            content: CGRect(x: 0, y: 0, width: 240, height: 135),
            state: state
        )
        let labels = commands.compactMap { command -> String? in
            if case .text(let text, _, _, _, _) = command { return text }
            return nil
        }
        #expect(labels == ["▶", "●", "⛶"])
        #expect(commands.count == 7)
    }
}
