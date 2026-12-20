import AVFAudio
import CoreAudio
import Foundation

protocol AudioOutput: AnyObject {
    var playing: Bool { get }
    var muted: Bool { get set }
    /// A nil route asks the system to choose the default output device.
    func setOutputDevice(_ routingID: String?) throws
    func play() -> Bool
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
final class SystemAudioOutput: NSObject, AudioOutput, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    private let finished: @Sendable (Bool) -> Void

    init(data: Data, finished: @escaping @Sendable (Bool) -> Void) throws {
        let player = try AVAudioPlayer(data: data)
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

    func setOutputDevice(_ routingID: String?) throws {
        player.currentDevice = routingID
        guard routingID == nil || player.currentDevice == routingID else {
            throw ScriptAudioOutputError.notReadable
        }
    }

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
