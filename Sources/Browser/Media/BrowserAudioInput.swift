import AVFoundation
import CoreAudio
import Web

/// AVFoundation identifies the selected input by UID. Core Audio uses the
/// corresponding object ID for the input clock and the voice processing unit.
struct BrowserAudioInput {
    let deviceID: AudioDeviceID?
    let latency: Double?

    init(uid: String) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        let status = withUnsafePointer(to: uid as CFString) { key in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                key,
                &size,
                &id
            )
        }
        guard status == noErr, id != kAudioObjectUnknown else {
            deviceID = nil
            latency = nil
            return
        }
        deviceID = id
        latency = Self.inputLatency(device: id)
    }

    /// The device buffer runs at the hardware sample rate, before conversion
    /// to the PCM format the capture source delivers to its consumers.
    private static func inputLatency(device: AudioDeviceID) -> Double? {
        func property<T: Numeric & BitwiseCopyable>(
            _ selector: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        ) -> T? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            var value: T = 0
            var size = UInt32(MemoryLayout<T>.size)
            let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
            return result == noErr && size == MemoryLayout<T>.size ? value : nil
        }
        guard let rate: Float64 = property(kAudioDevicePropertyNominalSampleRate),
            rate.isFinite, rate > 0,
            let frames: UInt32 = property(kAudioDevicePropertyBufferFrameSize), frames > 0
        else { return nil }
        let hardware: UInt32 =
            property(kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeInput) ?? 0
        let safety: UInt32 =
            property(kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeInput) ?? 0
        return (Double(frames) + Double(hardware) + Double(safety)) / rate
    }

    var modes: [ScriptAudioSettings] {
        Self.modes(
            latency: latency,
            supportsProcessing: deviceID != nil,
            voiceIsolation: AVCaptureDevice.activeMicrophoneMode == .voiceIsolation
        )
    }

    static func modes(latency: Double?, supportsProcessing: Bool, voiceIsolation: Bool)
        -> [ScriptAudioSettings]
    {
        // System Voice Isolation is a user-controlled input property. Match
        // its actual value without changing the system-wide microphone mode.
        func mode(processed: Bool, gain: Bool) -> ScriptAudioSettings {
            ScriptAudioSettings(
                sampleRate: 48_000,
                sampleSize: 16,
                channelCount: 1,
                latency: latency,
                echoCancellation: processed,
                autoGainControl: gain,
                noiseSuppression: processed || voiceIsolation,
                voiceIsolation: voiceIsolation
            )
        }
        var result = [mode(processed: false, gain: false)]
        if supportsProcessing {
            result.append(mode(processed: true, gain: true))
            result.append(mode(processed: true, gain: false))
        }
        return result
    }
}
