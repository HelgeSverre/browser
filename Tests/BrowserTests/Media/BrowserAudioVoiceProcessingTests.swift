import AVFoundation
import AudioToolbox
import Testing

@testable import Browser

@Suite("Native microphone voice processing")
struct BrowserAudioVoiceProcessingTests {
    @Test func microphoneChoicesStartWithTheSystemDefaultWhenAvailable() {
        let inputs = BrowserMediaCapture.connectedDevices(for: .audio)
        guard let mic = AVCaptureDevice.default(for: .audio), inputs.contains(mic) else { return }
        #expect(inputs.first == mic)
    }

    @Test func microphoneAndPlaybackShareAClockAndKeepSeparateRoutes() throws {
        // Inspect the routes without initializing the unit or opening either device.
        let unit = try BrowserVoiceInput.makeVoiceProcessingUnit()
        defer { AudioComponentInstanceDispose(unit) }
        func device(on bus: AudioUnitElement) throws -> AudioDeviceID {
            var id = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout.size(ofValue: id))
            let status = AudioUnitGetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                bus,
                &id,
                &size
            )
            try #require(status == noErr)
            return id
        }
        let speaker = try device(on: 0)
        let mic = try device(on: 1)
        guard mic != kAudioObjectUnknown else { return }
        let modes = BrowserAudioInput.modes(latency: nil, supportsProcessing: true, voiceIsolation: false)
        let settings = try #require(modes.first { $0.echoCancellation == true })
        let controls = try #require(BrowserAudioVoiceProcessing(settings: settings))
        try controls.configureInput(unit, deviceID: mic, settings: settings)
        #expect(try device(on: 0) == speaker)
        #expect(try device(on: 1) == mic)
        for (scope, bus) in [(kAudioUnitScope_Input, AudioUnitElement(0)), (kAudioUnitScope_Output, 1)] {
            var rate = 0.0
            var size = UInt32(MemoryLayout.size(ofValue: rate))
            let status = AudioUnitGetProperty(unit, kAudioUnitProperty_SampleRate, scope, bus, &rate, &size)
            try #require(status == noErr)
            #expect(rate == settings.sampleRate)
        }
    }

    @Test func advertisedProcessingModesMatchTheDeviceAndSystemMicrophoneMode() {
        let raw = BrowserAudioInput.modes(latency: nil, supportsProcessing: false, voiceIsolation: false)
        #expect(raw.allSatisfy { $0.latency == nil && $0.echoCancellation == false })
        let modes = BrowserAudioInput.modes(latency: 0.008, supportsProcessing: true, voiceIsolation: true)
        #expect(modes.allSatisfy { $0.voiceIsolation == true && $0.latency == 0.008 })
        let processed = modes.filter { $0.echoCancellation == true }
        #expect(Set(processed.compactMap(\.autoGainControl)) == [false, true])
        #expect(processed.allSatisfy { BrowserAudioVoiceProcessing(settings: $0) != nil })
    }

    @Test("echo cancellation and noise suppression select the same native mode")
    func coupledProcessingMode() throws {
        let controls = try #require(
            BrowserAudioVoiceProcessing(
                echoCancellation: true,
                autoGainControl: false,
                noiseSuppression: true
            )
        )
        #expect(controls.usesVoiceProcessing)
        #expect(controls.echoCancellation)
        #expect(controls.noiseSuppression)
        #expect(!controls.autoGainControl)
    }

    @Test("a native processing mode rejects separately requested echo and noise settings")
    func rejectsUnrepresentableProcessingModes() {
        #expect(
            BrowserAudioVoiceProcessing(
                echoCancellation: true,
                autoGainControl: nil,
                noiseSuppression: false
            ) == nil
        )
    }

    @Test("unspecified controls retain the platform's processed-microphone defaults")
    func selectsPlatformDefaults() throws {
        let controls = try #require(
            BrowserAudioVoiceProcessing(
                echoCancellation: nil,
                autoGainControl: nil,
                noiseSuppression: nil
            )
        )
        #expect(controls.echoCancellation)
        #expect(controls.noiseSuppression)
        #expect(controls.autoGainControl)
    }

    @Test("bypassed processing cannot retain automatic gain control")
    func bypassingProcessingDisablesGainControl() throws {
        let controls = try #require(
            BrowserAudioVoiceProcessing(
                echoCancellation: false,
                autoGainControl: true,
                noiseSuppression: false
            )
        )
        #expect(!controls.usesVoiceProcessing)
        #expect(!controls.autoGainControl)
    }
}
