import Testing

@testable import Browser

@Suite("Native microphone voice processing")
struct BrowserAudioVoiceProcessingTests {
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
