import Testing

@testable import Web

@Suite("Audio media constraints")
struct MediaAudioConstraintTests {
    private struct Candidate {
        let settings: ScriptAudioSettings?
    }

    private let mono = ScriptAudioSettings(
        sampleRate: 48_000,
        sampleSize: 16,
        channelCount: 1,
        latency: 0.01,
        echoCancellation: true,
        autoGainControl: true,
        noiseSuppression: true,
        voiceIsolation: true
    )
    private let stereo = ScriptAudioSettings(
        sampleRate: 44_100,
        sampleSize: 16,
        channelCount: 2,
        latency: 0.02,
        echoCancellation: false,
        autoGainControl: false,
        noiseSuppression: false,
        voiceIsolation: false
    )

    @Test func requiredAudioFormatFiltersConfigurationsAsOneUnit() throws {
        let constraints = AudioMediaConstraintSet(
            sampleRate: .init(exact: 48_000, ideal: nil, min: nil, max: nil, bare: false),
            channelCount: .init(exact: 1, ideal: nil, min: nil, max: nil, bare: false)
        )
        var candidates = [Candidate(settings: mono), Candidate(settings: stereo)]

        try constraints.filter(&candidates, advanced: false, settings: \.settings)

        #expect(candidates.map(\.settings) == [mono])
    }

    @Test func idealAudioFormatContributesFitnessWithoutRejectingAConfiguration() throws {
        let constraints = AudioMediaConstraintSet(
            sampleRate: .init(exact: nil, ideal: 48_000, min: nil, max: nil, bare: false)
        )
        var candidates = [Candidate(settings: mono), Candidate(settings: stereo)]

        try constraints.filter(&candidates, advanced: false, settings: \.settings)

        #expect(candidates.count == 2)
        #expect(constraints.distance(to: mono) < constraints.distance(to: stereo))
        #expect(constraints.distance(to: stereo) < constraints.distance(to: nil))
    }

    @Test func bareAdvancedLatencyBecomesARequiredConstraint() throws {
        let constraints = AudioMediaConstraintSet(
            latency: .init(exact: nil, ideal: 0.01, min: nil, max: nil, bare: true)
        )
        var candidates = [Candidate(settings: mono), Candidate(settings: stereo)]

        try constraints.filter(&candidates, advanced: true, settings: \.settings)

        #expect(candidates.map(\.settings) == [mono])
    }

    @Test func unsupportedEchoCancellationStringModeRejectsAnExactConstraint() {
        let constraints = AudioMediaConstraintSet(
            echoCancellation: .init(exact: .string("remote-only"), ideal: nil, bare: false)
        )
        var candidates = [Candidate(settings: mono), Candidate(settings: stereo)]

        #expect(throws: UnsatisfiedConstraint.self) {
            try constraints.filter(&candidates, advanced: false, settings: \.settings)
        }
    }

    @Test func requiredVoiceIsolationIgnoresFalseNoiseSuppressionConstraint() throws {
        let constraints = AudioMediaConstraintSet(
            noiseSuppression: .init(exact: false, ideal: nil, bare: false),
            voiceIsolation: .init(exact: true, ideal: nil, bare: false)
        )
        var candidates = [Candidate(settings: mono)]

        try constraints.filter(&candidates, advanced: false, settings: \.settings)

        #expect(candidates.map(\.settings) == [mono])
    }
}
