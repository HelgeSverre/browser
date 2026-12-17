import AVFAudio
import Foundation

protocol AudioOutput: AnyObject {
    var playing: Bool { get }
    var muted: Bool { get set }
    func play() -> Bool
    func pause()
    func stop()
}

/// Decode only in-memory files already fetched and checked by the document.
/// AVAudioPlayer streams the decoded samples, without allocating a buffer
/// containing the entire uncompressed recording.
final class SystemAudioOutput: NSObject, AudioOutput, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    private let finished: @Sendable (Bool) -> Void

    init(data: Data, finished: @escaping @Sendable (Bool) -> Void) throws {
        let player = try AVAudioPlayer(data: data)
        guard (1...2).contains(player.numberOfChannels),
            player.duration > 0, player.duration <= 1_800,
            (8_000...96_000).contains(player.format.sampleRate)
        else { throw URLError(.cannotDecodeContentData) }
        self.player = player
        self.finished = finished
        super.init()
        player.delegate = self
    }

    var muted: Bool {
        get { player.volume == 0 }
        set { player.volume = newValue ? 0 : 1 }
    }

    var playing: Bool { player.isPlaying }
    func play() -> Bool { player.play() }
    func pause() { player.pause() }

    func stop() {
        player.delegate = nil
        player.stop()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(flag)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finished(false)
    }
}
