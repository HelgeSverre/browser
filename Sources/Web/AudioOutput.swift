import AVFAudio
import CoreAudio
import Foundation
import Synchronization

protocol AudioOutput: AnyObject {
    /// The length of the file in seconds, or NaN when the output cannot tell.
    var duration: Double { get }
    /// The playback position in seconds. The document reads it on every
    /// script access, so an output answers without waiting for its device.
    var currentTime: Double { get }
    /// Silences the output without changing the volume it returns to.
    func setMuted(_ muted: Bool)
    /// A volume between zero and one.
    func setVolume(_ volume: Double)
    func setPlaybackRate(_ rate: Double)
    /// A nil route asks the system to choose the default output device.
    func setOutputDevice(_ routingID: String?) throws
    func play(started: @escaping @Sendable (Bool) -> Void)
    func pause()
    /// Moves to a position in seconds, then reports that playback continues from it.
    func seek(to time: Double, completed: @escaping @Sendable () -> Void)
    func stop()
}

package enum AudioHardwareDeviceLookup {
    package static func deviceID(for uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var uid = uid as CFString
        let status = withUnsafePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                pointer,
                &size,
                &device
            )
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

}

enum AudioOutputDevice {
    static func route(_ uid: String?, on output: AVAudioOutputNode) throws {
        guard let uid else { return }
        guard var device = AudioHardwareDeviceLookup.deviceID(for: uid) else {
            throw ScriptAudioOutputError.notFound
        }
        guard let unit = output.audioUnit,
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &device,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            ) == noErr
        else { throw ScriptAudioOutputError.notReadable }
    }
}

/// Decode only in-memory files already fetched and checked by the document.
/// AVAudioPlayer streams the decoded samples, without allocating a buffer
/// containing the entire uncompressed recording.
/// After initialization only the serial queue touches the player. Starting
/// the output device may wait for an I/O cycle even on the default route, so
/// the document reads the position from a clock kept beside the player.
final class SystemAudioOutput: NSObject, AudioOutput, AVAudioPlayerDelegate, @unchecked Sendable {
    /// The last position read from the player, and when the device was
    /// running at that moment. `revision` counts the requests of the
    /// document, so a reading taken for an older request cannot replace the
    /// position a newer one asked for.
    private struct State {
        var time = 0.0
        var running: ContinuousClock.Instant?
        var rate = 1.0
        var revision = 0
        var muted = false
        var volume = 1.0

        func position(at now: ContinuousClock.Instant, limit: Double) -> Double {
            guard let running else { return time }
            return min(limit, time + (running.duration(to: now) / .seconds(1)) * rate)
        }
    }

    /// AVAudioPlayer plays between half and double speed.
    private static let rates = 0.5...2.0

    private let queue = DispatchQueue(label: "Browser.Media.AudioPlayer")
    private let player: AVAudioPlayer
    private let finished: @Sendable (Bool) -> Void
    private let state = Mutex(State())
    let duration: Double

    init(data: Data, finished: @escaping @Sendable (Bool) -> Void) throws {
        let player = try AVAudioPlayer(data: data)
        self.player = player
        self.finished = finished
        duration = player.duration
        super.init()
        player.enableRate = true
        player.delegate = self
    }

    var currentTime: Double {
        state.withLock { $0.position(at: .now, limit: duration) }
    }

    func setMuted(_ muted: Bool) {
        applyGain { $0.muted = muted }
    }

    func setVolume(_ volume: Double) {
        applyGain { $0.volume = volume }
    }

    private func applyGain(_ change: (inout State) -> Void) {
        let gain = state.withLock { state in
            change(&state)
            return state.muted ? 0 : Float(state.volume)
        }
        queue.async { [self] in player.volume = gain }
    }

    func setPlaybackRate(_ rate: Double) {
        let rate = min(max(rate, Self.rates.lowerBound), Self.rates.upperBound)
        let revision = request { state, now in
            state.time = state.position(at: now, limit: duration)
            if state.running != nil { state.running = now }
            state.rate = rate
        }
        queue.async { [self] in
            player.rate = Float(rate)
            readPlayer(for: revision)
        }
    }

    func setOutputDevice(_ routingID: String?) throws {
        try queue.sync {
            player.currentDevice = routingID
            guard routingID == nil || player.currentDevice == routingID else {
                throw ScriptAudioOutputError.notReadable
            }
        }
    }

    func play(started: @escaping @Sendable (Bool) -> Void) {
        let revision = state.withLock { $0.revision }
        queue.async { [self] in
            let success = player.play()
            readPlayer(for: revision)
            started(success)
        }
    }

    func pause() {
        let revision = request { state, now in
            state.time = state.position(at: now, limit: duration)
            state.running = nil
        }
        queue.async { [self] in
            player.pause()
            readPlayer(for: revision)
        }
    }

    func seek(to time: Double, completed: @escaping @Sendable () -> Void) {
        let revision = request { state, now in
            state.time = time
            if state.running != nil { state.running = now }
        }
        queue.async { [self] in
            player.currentTime = time
            readPlayer(for: revision)
            completed()
        }
    }

    func stop() {
        queue.async { [self] in
            player.delegate = nil
            player.stop()
        }
    }

    /// Record what the document asked for at once, so it reads that position
    /// back before the queue has reached the player.
    private func request(_ change: (inout State, ContinuousClock.Instant) -> Void) -> Int {
        state.withLock { state in
            change(&state, .now)
            state.revision &+= 1
            return state.revision
        }
    }

    /// Runs on the queue after the player has carried out a request.
    private func readPlayer(for revision: Int) {
        let time = player.currentTime
        let running = player.isPlaying
        let rate = Double(player.rate)
        state.withLock { state in
            guard state.revision == revision else { return }
            state.time = time
            state.running = running ? .now : nil
            state.rate = rate
        }
    }

    // Deliver even a very short clip's completion after its start result.
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        queue.async { [finished] in finished(flag) }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        queue.async { [finished] in finished(false) }
    }
}
