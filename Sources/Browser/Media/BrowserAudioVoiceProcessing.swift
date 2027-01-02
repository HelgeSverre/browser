import AudioToolbox
import Foundation
import Web
import WebRTC

/// The controls offered by `AUVoiceProcessingIO` for a microphone uplink.
///
/// Apple's voice-processing unit applies acoustic echo cancellation and noise
/// suppression as one processing mode.  It does not offer independent switches
/// for them.  Automatic gain control remains separately configurable.  Keeping
/// that fact in this value prevents the web-facing layer from reporting a
/// combination that the native capture path cannot produce.
struct BrowserAudioVoiceProcessing: Equatable, Sendable {
    let echoCancellation: Bool
    let autoGainControl: Bool
    let noiseSuppression: Bool

    /// Returns nil only for combinations which macOS cannot represent.  A
    /// `nil` preference is resolved to the native default for the selected
    /// processing mode.
    init?(
        echoCancellation: Bool?,
        autoGainControl: Bool?,
        noiseSuppression: Bool?
    ) {
        // The Voice Processing I/O unit has one bypass setting for both echo
        // cancellation and noise suppression.  An explicit disagreement is an
        // unsatisfied capture configuration instead of a silently weakened one.
        guard
            echoCancellation == nil || noiseSuppression == nil
                || echoCancellation == noiseSuppression
        else { return nil }

        let enabled = echoCancellation ?? noiseSuppression ?? true
        self.echoCancellation = enabled
        self.noiseSuppression = enabled
        // AGC is on by default while voice processing is active.  When the
        // unit is bypassed there is no processed microphone uplink to control.
        self.autoGainControl = enabled && (autoGainControl ?? true)
    }

    var usesVoiceProcessing: Bool { echoCancellation }

    init?(settings: ScriptAudioSettings) {
        self.init(
            echoCancellation: settings.echoCancellation,
            autoGainControl: settings.autoGainControl,
            noiseSuppression: settings.noiseSuppression
        )
    }

    /// Configures a Voice Processing I/O audio unit before it is initialized.
    /// The caller owns device selection, stream format and callbacks.
    func apply(to unit: AudioUnit) throws {
        let previousBypass = try value(for: kAUVoiceIOProperty_BypassVoiceProcessing, on: unit)
        let previousGainControl = try value(
            for: kAUVoiceIOProperty_VoiceProcessingEnableAGC,
            on: unit
        )
        do {
            try set(
                kAUVoiceIOProperty_BypassVoiceProcessing,
                value: usesVoiceProcessing ? 0 : 1,
                on: unit
            )
            try set(
                kAUVoiceIOProperty_VoiceProcessingEnableAGC,
                value: autoGainControl ? 1 : 0,
                on: unit
            )

            let bypass = try value(for: kAUVoiceIOProperty_BypassVoiceProcessing, on: unit)
            let gainControl = try value(for: kAUVoiceIOProperty_VoiceProcessingEnableAGC, on: unit)
            guard bypass == (usesVoiceProcessing ? 0 : 1), gainControl == (autoGainControl ? 1 : 0) else {
                throw BrowserAudioVoiceProcessingError.unavailable
            }
        } catch {
            try? set(kAUVoiceIOProperty_BypassVoiceProcessing, value: previousBypass, on: unit)
            try? set(kAUVoiceIOProperty_VoiceProcessingEnableAGC, value: previousGainControl, on: unit)
            throw error
        }
    }

    private func set(_ property: AudioUnitPropertyID, value: UInt32, on unit: AudioUnit) throws {
        var value = value
        let status = AudioUnitSetProperty(
            unit,
            property,
            kAudioUnitScope_Global,
            0,
            &value,
            UInt32(MemoryLayout<UInt32>.size)
        )
        guard status == noErr else { throw BrowserAudioVoiceProcessingError.osStatus(status) }
    }

    private func value(for property: AudioUnitPropertyID, on unit: AudioUnit) throws -> UInt32 {
        var value: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(
            unit,
            property,
            kAudioUnitScope_Global,
            0,
            &value,
            &byteCount
        )
        guard status == noErr else { throw BrowserAudioVoiceProcessingError.osStatus(status) }
        guard byteCount == UInt32(MemoryLayout<UInt32>.size) else {
            throw BrowserAudioVoiceProcessingError.unavailable
        }
        return value
    }

    /// Produces the integer PCM format described by a selected web capture
    /// configuration. The Voice Processing I/O unit converts supported device
    /// input formats to this output format before invoking the input callback.
    static func pcmFormat(for settings: ScriptAudioSettings) throws -> AudioStreamBasicDescription {
        guard
            settings.sampleRate.isFinite,
            settings.sampleRate > 0,
            settings.sampleSize == 16,
            settings.channelCount > 0
        else { throw BrowserAudioVoiceProcessingError.unavailable }

        let bytesPerSample = UInt32(MemoryLayout<Int16>.size)
        let channelCount = UInt32(settings.channelCount)
        return AudioStreamBasicDescription(
            mSampleRate: settings.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerSample * channelCount,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerSample * channelCount,
            mChannelsPerFrame: channelCount,
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    /// Selects a Core Audio device and makes Voice Processing I/O provide PCM
    /// on its input bus. Callers install their input callback and initialize
    /// the audio unit after this returns.
    func configureInput(
        _ unit: AudioUnit,
        deviceID: AudioDeviceID,
        settings: ScriptAudioSettings
    ) throws {
        guard deviceID != kAudioObjectUnknown else {
            throw BrowserAudioVoiceProcessingError.unavailable
        }
        var inputEnabled: UInt32 = 1
        try check(
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_EnableIO,
                kAudioUnitScope_Input,
                1,
                &inputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            )
        )
        // Voice Processing I/O has separate devices for playback (bus 0) and capture (bus 1).
        var deviceID = deviceID
        try check(
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                1,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        )
        var format = try Self.pcmFormat(for: settings)
        try check(
            AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                1,
                &format,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            )
        )
        // The echo reference and microphone must run at the same client rate.
        // Keep the playback device's channel layout and sample format.
        var rate = format.mSampleRate
        try check(
            AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_SampleRate,
                kAudioUnitScope_Input,
                0,
                &rate,
                UInt32(MemoryLayout<Float64>.size)
            )
        )
        try apply(to: unit)
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw BrowserAudioVoiceProcessingError.osStatus(status) }
    }
}

enum BrowserAudioVoiceProcessingError: Error, Equatable {
    case unavailable
    case osStatus(OSStatus)
}

/// A selected microphone input whose samples come from macOS Voice Processing
/// I/O. It owns the audio-unit lifetime so raw AVCapture audio is never mixed
/// with processed frames for the same track.
final class BrowserVoiceInput: @unchecked Sendable {
    private final class BufferStorage {
        let maximumFrameCount: UInt32
        let bufferList: UnsafeMutablePointer<AudioBufferList>
        let samples: UnsafeMutablePointer<Int16>

        init(unit: AudioUnit, channelCount: UInt32) throws {
            maximumFrameCount = try BrowserVoiceInput.maximumFrameCount(for: unit)
            let byteCount = try BrowserVoiceInput.byteCount(frames: maximumFrameCount, channels: channelCount)
            samples = UnsafeMutablePointer<Int16>.allocate(
                capacity: byteCount / MemoryLayout<Int16>.size
            )
            bufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            bufferList.initialize(
                to: AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: channelCount,
                        mDataByteSize: UInt32(byteCount),
                        mData: samples
                    )
                )
            )
        }

        deinit {
            bufferList.deinitialize(count: 1)
            bufferList.deallocate()
            samples.deallocate()
        }
    }

    private let lock = NSLock()
    private let sampleRate: Int
    private let channelCount: Int
    private let delivery: @Sendable (RTCTrackRawFrame) -> Void
    private var storage: BufferStorage?
    private let audioUnit: AudioUnit
    private var settings: ScriptAudioSettings
    private var isStarted = false
    private var nextTimestamp: UInt32 = 0

    init(
        deviceID: AudioDeviceID,
        settings: ScriptAudioSettings,
        deliver: @escaping @Sendable (RTCTrackRawFrame) -> Void
    ) throws {
        guard
            let controls = BrowserAudioVoiceProcessing(settings: settings),
            let sampleRate = Int(exactly: settings.sampleRate),
            sampleRate > 0,
            let channelCount = UInt32(exactly: settings.channelCount),
            channelCount > 0
        else { throw BrowserAudioVoiceProcessingError.unavailable }

        let unit = try Self.makeVoiceProcessingUnit()
        var ownsUnit = true
        defer {
            if ownsUnit { AudioComponentInstanceDispose(unit) }
        }
        try controls.configureInput(unit, deviceID: deviceID, settings: settings)

        self.sampleRate = sampleRate
        self.channelCount = Int(channelCount)
        self.delivery = deliver
        self.settings = settings
        audioUnit = unit
        ownsUnit = false
        try installInputCallback(on: unit)
    }

    deinit {
        stop()
        AudioComponentInstanceDispose(audioUnit)
    }

    func start() throws {
        let unit = try lock.withLock { () throws -> AudioUnit in
            guard !isStarted else { throw BrowserAudioVoiceProcessingError.unavailable }
            isStarted = true
            nextTimestamp = 0
            return audioUnit
        }
        do {
            try Self.check(AudioUnitInitialize(unit))
            // Initialization can increase MaximumFramesPerSlice. Size the buffer
            // for the negotiated slice before the first input callback.
            storage = try BufferStorage(unit: unit, channelCount: UInt32(channelCount))
            try Self.check(AudioOutputUnitStart(unit))
        } catch {
            AudioUnitUninitialize(unit)
            lock.withLock { isStarted = false }
            throw error
        }
    }

    func stop() {
        let unit = lock.withLock { () -> AudioUnit? in
            guard isStarted else { return nil }
            isStarted = false
            return audioUnit
        }
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
    }

    /// The native audio unit permits AGC changes while the input is running.
    /// Format and processing-mode changes require a replacement capture input,
    /// keeping the real-time buffer and its declared track settings coherent.
    func configure(_ settings: ScriptAudioSettings) throws {
        guard
            settings.sampleRate == self.settings.sampleRate,
            settings.sampleSize == self.settings.sampleSize,
            settings.channelCount == self.settings.channelCount,
            settings.latency == self.settings.latency,
            settings.echoCancellation == self.settings.echoCancellation,
            settings.noiseSuppression == self.settings.noiseSuppression,
            settings.voiceIsolation == self.settings.voiceIsolation,
            let controls = BrowserAudioVoiceProcessing(settings: settings)
        else { throw BrowserAudioVoiceProcessingError.unavailable }

        try controls.apply(to: audioUnit)
        lock.withLock { self.settings = settings }
    }

    static func makeVoiceProcessingUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_VoiceProcessingIO,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw BrowserAudioVoiceProcessingError.unavailable
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &unit))
        guard let unit else { throw BrowserAudioVoiceProcessingError.unavailable }
        return unit
    }

    private func installInputCallback(on unit: AudioUnit) throws {
        var callback = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try Self.check(
            AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global,
                0,
                &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
        )
    }

    private static let inputCallback: AURenderCallback = {
        reference,
        flags,
        timestamp,
        bus,
        frameCount,
        _ in
        let input = Unmanaged<BrowserVoiceInput>.fromOpaque(reference).takeUnretainedValue()
        return input.render(flags: flags, timestamp: timestamp, bus: bus, frameCount: frameCount)
    }

    private func render(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frameCount: UInt32
    ) -> OSStatus {
        // This capacity comes from the selected hardware device. A route
        // change is an error instead of silently truncating a capture buffer.
        guard let storage, frameCount <= storage.maximumFrameCount else {
            return kAudioUnitErr_TooManyFramesToProcess
        }
        let sampleCount = Int(frameCount) * channelCount
        storage.bufferList.pointee.mBuffers.mDataByteSize = UInt32(
            sampleCount * MemoryLayout<Int16>.size
        )
        let status = AudioUnitRender(
            audioUnit,
            flags,
            timestamp,
            bus,
            frameCount,
            storage.bufferList
        )
        guard status == noErr else { return status }
        let pcm: RTCPCMFrame
        do {
            pcm = try RTCPCMFrame(
                samples: Array(UnsafeBufferPointer(start: storage.samples, count: sampleCount)),
                sampleRate: sampleRate,
                channelCount: channelCount
            )
        } catch {
            return kAudio_ParamError
        }
        let timestampValue = timestamp.pointee.mSampleTime
        if timestamp.pointee.mFlags.contains(.sampleTimeValid),
            let sampleTime = Int64(exactly: timestampValue.rounded(.towardZero))
        {
            nextTimestamp = UInt32(truncatingIfNeeded: sampleTime)
        }
        delivery(.audio(pcm, timestamp: nextTimestamp))
        nextTimestamp &+= frameCount
        return noErr
    }

    private static func maximumFrameCount(for unit: AudioUnit) throws -> UInt32 {
        var count: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        try check(
            AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &count,
                &byteCount
            )
        )
        guard count > 0, byteCount == UInt32(MemoryLayout<UInt32>.size) else {
            throw BrowserAudioVoiceProcessingError.unavailable
        }
        return count
    }

    private static func byteCount(frames: UInt32, channels: UInt32) throws -> Int {
        let product = UInt64(frames) * UInt64(channels) * UInt64(MemoryLayout<Int16>.size)
        guard product <= UInt64(Int.max), product <= UInt64(UInt32.max) else {
            throw BrowserAudioVoiceProcessingError.unavailable
        }
        return Int(product)
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw BrowserAudioVoiceProcessingError.osStatus(status) }
    }
}
