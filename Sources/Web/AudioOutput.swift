import AVFAudio
import CoreAudio
import Foundation

protocol AudioOutput: AnyObject {
    func setMuted(_ muted: Bool)
    /// A nil route asks the system to choose the default output device.
    func setOutputDevice(_ routingID: String?) throws
    func play(started: @escaping @Sendable (Bool) -> Void)
    func pause()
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
/// the output device may wait for an I/O cycle even on the default route.
final class SystemAudioOutput: NSObject, AudioOutput, AVAudioPlayerDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "Browser.Media.AudioPlayer")
    private let player: AVAudioPlayer
    private let finished: @Sendable (Bool) -> Void

    init(data: Data, finished: @escaping @Sendable (Bool) -> Void) throws {
        let player = try AVAudioPlayer(data: data)
        self.player = player
        self.finished = finished
        super.init()
        player.delegate = self
    }

    func setMuted(_ muted: Bool) {
        queue.async { [self] in player.volume = muted ? 0 : 1 }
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
        queue.async { [self] in started(player.play()) }
    }

    func pause() {
        queue.async { [self] in player.pause() }
    }

    func stop() {
        queue.async { [self] in
            player.delegate = nil
            player.stop()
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
