import AVFoundation
import AppKit
import CoreMedia
import Foundation
import Web
import WebRTC

/// A per-tab, per-origin gate between the Media Capture API and macOS devices.
/// Grants last only while a capture source remains live. Stopping every track,
/// or navigating the tab, revokes the tab's grant and stops its hardware input.
final class BrowserMediaCapture: @unchecked Sendable, ScriptMediaCaptureProvider, ScriptDisplayCaptureProvider
{
    private enum Decision { case prompt, granted, denied }

    private final class PermissionResult: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = true

        func combine(_ value: Bool) { lock.withLock { allowed = allowed && value } }
        var value: Bool { lock.withLock { allowed } }
    }

    /// AppKit owns the prompt callback on the main actor, while the script
    /// realm owns the original closure. A decision is delivered at most once.
    private final class PermissionCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var callback: ((Bool) -> Void)?

        init(_ callback: @escaping (Bool) -> Void) { self.callback = callback }

        func call(_ value: Bool) {
            let callback = lock.withLock { () -> ((Bool) -> Void)? in
                defer { self.callback = nil }
                return self.callback
            }
            callback?(value)
        }
    }

    private let display = BrowserDisplayCapture()
    private let audioOutput: BrowserAudioOutput
    private weak var tab: BrowserTab?
    private let lock = NSLock()
    private var decisions: [String: [ScriptMediaCaptureKind: Decision]] = [:]
    private var activeCaptures: [String: [ScriptMediaCaptureKind: Int]] = [:]
    private var sources: [UUID: NativeCaptureSource] = [:]
    private var inputIDs: [String: [String: String]] = [:]

    @MainActor init(tab: BrowserTab) {
        self.tab = tab
        audioOutput = BrowserAudioOutput(tab: tab)
    }

    func requestDisplayCapture(
        origin: String,
        completion: @escaping @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void
    ) {
        display.requestDisplayCapture(origin: origin, completion: completion)
    }

    func permissionState(for kind: ScriptMediaCaptureKind, origin: String) -> String {
        let decision = lock.withLock { decisions[origin]?[kind] ?? .prompt }
        return switch decision {
        case .granted where systemAuthorization(for: kind) == .authorized: "granted"
        case .denied: "denied"
        case .prompt, .granted: "prompt"
        }
    }

    private func inputID(for device: AVCaptureDevice, origin: String) -> String {
        let key = device.uniqueID
        return lock.withLock {
            if let id = inputIDs[origin]?[key] { return id }
            let id = UUID().uuidString
            inputIDs[origin, default: [:]][key] = id
            return id
        }
    }

    func devices(for kinds: Set<ScriptMediaCaptureKind>, origin: String) throws -> [ScriptMediaDevice] {
        kinds.flatMap { kind in
            devices(for: kind).map { device in
                // Linked inputs share a physical device. Their group key stays
                // internal and the document assigns its own opaque identifier.
                let group = device.linkedDevices.reduce(device.uniqueID) { min($0, $1.uniqueID) }
                return ScriptMediaDevice(
                    kind: kind,
                    deviceID: inputID(for: device, origin: origin),
                    groupID: group,
                    label: device.localizedName,
                    videoModes: kind == .video ? videoModes(for: device) : [],
                    facingMode: kind == .video ? facingMode(for: device) : nil,
                    audioModes: kind == .audio ? BrowserAudioInput(uid: device.uniqueID).modes : []
                )
            }
        }
    }

    func requestPermission(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        completion: @escaping (Bool) -> Void
    ) {
        let completion = PermissionCompletion(completion)
        Task { @MainActor [weak self] in
            guard let self else {
                completion.call(false)
                return
            }
            self.presentPermissionRequest(for: kinds, origin: origin, completion: completion)
        }
    }

    @MainActor
    private func presentPermissionRequest(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        completion: PermissionCompletion
    ) {
        let window = (tab?.host as? BrowserWindow)?.window
        guard let window else {
            completion.call(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Allow \(origin) to use your \(inputNames(for: kinds))?"
        alert.informativeText = "This tab can use these inputs until you stop sharing or leave the page."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don’t Allow")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else {
                self?.record(.denied, for: kinds, origin: origin)
                completion.call(false)
                return
            }
            self.requestSystemAuthorization(for: kinds, origin: origin, completion: completion)
        }
    }

    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )] {
        guard kinds.allSatisfy({ permissionState(for: $0, origin: origin) == "granted" }) else {
            throw ScriptMediaCaptureError.notAllowed
        }
        var created:
            [(
                identifier: UUID, kind: ScriptMediaCaptureKind, device: AVCaptureDevice,
                source: NativeCaptureSource
            )] = []
        do {
            for kind in kinds {
                guard let selection = selections[kind],
                    let device = devices(for: kind).first(where: {
                        inputID(for: $0, origin: origin) == selection.deviceID
                    })
                else {
                    throw ScriptMediaCaptureError.notFound
                }
                let identifier = UUID()
                let source = try NativeCaptureSource(
                    device: device,
                    kind: kind,
                    videoSettings: selection.video,
                    audioSettings: selection.audio
                ) { [weak self] in
                    self?.sourceStopped(identifier, kind: kind, origin: origin)
                }
                created.append((identifier, kind, device, source))
            }
        } catch {
            for entry in created { entry.source.stop() }
            throw error
        }
        lock.withLock {
            for entry in created {
                sources[entry.identifier] = entry.source
                activeCaptures[origin, default: [:]][entry.kind, default: 0] += 1
            }
        }
        return created.map {
            ($0.kind, inputID(for: $0.device, origin: origin), $0.device.localizedName, $0.source)
        }
    }

    /// Ends any active source and forgets the tab-local decisions. The tab calls
    /// this before a document is replaced so a later origin always asks again.
    func revokeAll() {
        display.cancelAll()
        audioOutput.revokeAll()
        let live = lock.withLock { () -> [NativeCaptureSource] in
            let live = Array(sources.values)
            sources.removeAll()
            decisions.removeAll()
            inputIDs.removeAll()
            activeCaptures.removeAll()
            return live
        }
        for source in live { source.stop() }
    }

    private func sourceStopped(_ identifier: UUID, kind: ScriptMediaCaptureKind, origin: String) {
        lock.withLock {
            guard sources.removeValue(forKey: identifier) != nil,
                var active = activeCaptures[origin], let count = active[kind]
            else { return }
            if count == 1 {
                active.removeValue(forKey: kind)
                decisions[origin]?[kind] = .prompt
            } else {
                active[kind] = count - 1
            }
            if active.isEmpty {
                activeCaptures.removeValue(forKey: origin)
            } else {
                activeCaptures[origin] = active
            }
        }
    }

    private func record(_ decision: Decision, for kinds: Set<ScriptMediaCaptureKind>, origin: String) {
        lock.withLock {
            for kind in kinds { decisions[origin, default: [:]][kind] = decision }
        }
    }

    private func requestSystemAuthorization(
        for kinds: Set<ScriptMediaCaptureKind>,
        origin: String,
        completion: PermissionCompletion
    ) {
        let unresolved = kinds.filter { systemAuthorization(for: $0) == .notDetermined }
        guard !unresolved.isEmpty else {
            let granted = kinds.allSatisfy { systemAuthorization(for: $0) == .authorized }
            record(granted ? .granted : .denied, for: kinds, origin: origin)
            completion.call(granted)
            return
        }
        let group = DispatchGroup()
        let result = PermissionResult()
        for kind in unresolved {
            group.enter()
            AVCaptureDevice.requestAccess(for: mediaType(for: kind)) { access in
                result.combine(access)
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let granted =
                result.value && kinds.allSatisfy { self.systemAuthorization(for: $0) == .authorized }
            self.record(granted ? .granted : .denied, for: kinds, origin: origin)
            completion.call(granted)
        }
    }

    private func devices(for kind: ScriptMediaCaptureKind) -> [AVCaptureDevice] {
        switch kind {
        case .audio:
            AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices
        case .video:
            AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external],
                mediaType: .video,
                position: .unspecified
            ).devices
        }
    }

    private func facingMode(for device: AVCaptureDevice) -> ScriptFacingMode? {
        switch device.position {
        case .front: .user
        case .back: .environment
        default: nil
        }
    }

    private func videoModes(for device: AVCaptureDevice) -> [ScriptVideoMode] {
        var modes: [ScriptVideoMode] = []
        var seen = Set<ScriptVideoMode>()
        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dimensions.width > 0, dimensions.height > 0 else { continue }
            for rate in format.videoSupportedFrameRateRanges {
                let lower = rate.minFrameRate
                let upper = rate.maxFrameRate
                guard lower.isFinite, upper.isFinite, lower > 0, upper >= lower else { continue }
                let mode = ScriptVideoMode(
                    width: Int(dimensions.width),
                    height: Int(dimensions.height),
                    frameRates: lower...upper
                )
                if seen.insert(mode).inserted {
                    modes.append(mode)
                }
            }
        }
        return modes
    }

    private func systemAuthorization(for kind: ScriptMediaCaptureKind) -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: mediaType(for: kind))
    }

    private func mediaType(for kind: ScriptMediaCaptureKind) -> AVMediaType {
        kind == .audio ? .audio : .video
    }

    private func inputNames(for kinds: Set<ScriptMediaCaptureKind>) -> String {
        switch (kinds.contains(.audio), kinds.contains(.video)) {
        case (true, true): "microphone and camera"
        case (true, false): "microphone"
        case (false, true): "camera"
        case (false, false): "media inputs"
        }
    }
}

extension BrowserMediaCapture: ScriptAudioOutputProvider {
    func audioOutputs(for origin: String) -> [ScriptAudioOutputDevice] {
        audioOutput.audioOutputs(for: origin)
    }

    func requestAudioOutput(
        for origin: String,
        requestedDeviceID: String?,
        completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
    ) {
        audioOutput.requestAudioOutput(
            for: origin,
            requestedDeviceID: requestedDeviceID,
            completion: completion
        )
    }

    func routeAudioOutput(deviceID: String, origin: String) throws -> String {
        try audioOutput.routeAudioOutput(deviceID: deviceID, origin: origin)
    }

    func revokeAudioOutputs(for origin: String) { audioOutput.revokeAll() }
}

/// Keep the device's rational endpoints. For instance, a duration of 1/30 s
/// rounded to nanoseconds can be shorter than the shortest supported duration.
enum BrowserMediaCaptureTiming {
    static func frameDuration(for frameRate: Double, minimum: CMTime, maximum: CMTime) -> CMTime? {
        guard frameRate.isFinite, frameRate > 0, minimum.isNumeric, maximum.isNumeric,
            minimum > .zero, maximum >= minimum
        else { return nil }
        let duration = CMTime(seconds: 1 / frameRate, preferredTimescale: 1_000_000_000)
        guard duration.isNumeric else { return nil }
        return min(max(duration, minimum), maximum)
    }
}

/// Owns one live capture session. Raw samples are delivered only to the RTC
/// media bridge; they are neither recorded nor exposed to JavaScript.
private final class NativeCaptureSource: NSObject, ScriptMediaRawFrameSource,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable
{
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "Browser.MediaCapture")
    private let stopped: @Sendable () -> Void
    private let lock = NSLock()
    private let videoDevice: AVCaptureDevice?
    private var hasStopped = false
    private var frameHandlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var currentVideoSettings: ScriptVideoSettings?
    private let microphone: BrowserAudioInput?
    private var currentAudioSettings: ScriptAudioSettings?
    private var voiceInput: BrowserVoiceInput?

    init(
        device: AVCaptureDevice,
        kind: ScriptMediaCaptureKind,
        videoSettings requestedVideoSettings: ScriptVideoSettings?,
        audioSettings requestedAudioSettings: ScriptAudioSettings?,
        stopped: @escaping @Sendable () -> Void
    ) throws {
        self.stopped = stopped
        videoDevice = kind == .video ? device : nil
        microphone = kind == .audio ? BrowserAudioInput(uid: device.uniqueID) : nil
        currentAudioSettings = requestedAudioSettings
        super.init()
        do {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                throw ScriptMediaCaptureError.notReadable
            }
            session.addInput(input)
            switch kind {
            case .audio:
                guard let format = requestedAudioSettings else { throw ScriptMediaCaptureError.notReadable }
                let output = AVCaptureAudioDataOutput()
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVLinearPCMBitDepthKey: format.sampleSize,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                guard session.canAddOutput(output) else {
                    throw ScriptMediaCaptureError.notReadable
                }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
            case .video:
                let output = AVCaptureVideoDataOutput()
                // Backpressure belongs to the negotiated media pipeline. The
                // capture source does not silently discard valid input frames.
                output.alwaysDiscardsLateVideoFrames = false
                guard session.canAddOutput(output) else {
                    throw ScriptMediaCaptureError.notReadable
                }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
                if let requestedVideoSettings {
                    try configureVideo(requestedVideoSettings, on: device)
                }
            }
        }
        if let videoDevice { currentVideoSettings = activeVideoSettings(for: videoDevice) }
        if let settings = requestedAudioSettings, settings.echoCancellation == true {
            try startVoiceInput(settings)
        } else {
            queue.async { [weak self] in self?.session.startRunning() }
        }
    }

    var audioSettings: ScriptAudioSettings? {
        lock.withLock { currentAudioSettings }
    }

    // Switch on the capture queue. If the requested path cannot start, leave
    // the previous settings and source intact for this track and its clones.
    func configureAudio(_ settings: ScriptAudioSettings) throws {
        guard microphone != nil else { throw ScriptMediaCaptureError.notReadable }
        try queue.sync {
            guard !lock.withLock({ hasStopped }) else { throw ScriptMediaCaptureError.notReadable }
            if settings.echoCancellation == true {
                if let voiceInput {
                    do { try voiceInput.configure(settings) } catch {
                        throw ScriptMediaCaptureError.notReadable
                    }
                } else {
                    session.stopRunning()
                    do { try startVoiceInput(settings) } catch {
                        session.startRunning()
                        throw error
                    }
                }
            } else if let previous = voiceInput {
                previous.stop()
                session.startRunning()
                guard session.isRunning else {
                    try? previous.start()
                    throw ScriptMediaCaptureError.notReadable
                }
                voiceInput = nil
            }
            lock.withLock { currentAudioSettings = settings }
        }
    }

    private func startVoiceInput(_ settings: ScriptAudioSettings) throws {
        guard let id = microphone?.deviceID else { throw ScriptMediaCaptureError.notReadable }
        do {
            let input = try BrowserVoiceInput(deviceID: id, settings: settings) { [weak self] frame in
                self?.deliver(frame)
            }
            try input.start()
            voiceInput = input
        } catch {
            throw ScriptMediaCaptureError.notReadable
        }
    }

    var videoSettings: ScriptVideoSettings? {
        lock.withLock { currentVideoSettings }
    }

    func configureVideo(_ settings: ScriptVideoSettings) throws {
        guard let videoDevice else { throw ScriptMediaCaptureError.notReadable }
        try queue.sync {
            do {
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                try configureVideo(settings, on: videoDevice)
            }
            let applied = activeVideoSettings(for: videoDevice)
            lock.withLock { currentVideoSettings = applied }
        }
    }

    func stop() {
        lock.lock()
        let shouldStop = !hasStopped
        hasStopped = true
        frameHandlers.removeAll()
        lock.unlock()
        guard shouldStop else { return }
        queue.async { self.stopRunning() }
    }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock { frameHandlers[identifier] = handler }
        return identifier
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { frameHandlers.removeValue(forKey: identifier) }
    }

    private func stopRunning() {
        voiceInput?.stop()
        voiceInput = nil
        if session.isRunning { session.stopRunning() }
        stopped()
    }

    private func configureVideo(_ requested: ScriptVideoSettings, on device: AVCaptureDevice) throws {
        guard requested.width > 0, requested.height > 0,
            requested.frameRate.isFinite, requested.frameRate > 0,
            let format = device.formats.first(where: { format in
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return Int(dimensions.width) == requested.width
                    && Int(dimensions.height) == requested.height
                    && format.videoSupportedFrameRateRanges.contains(where: {
                        $0.minFrameRate <= requested.frameRate && requested.frameRate <= $0.maxFrameRate
                    })
            }),
            let rateRange = format.videoSupportedFrameRateRanges.first(where: {
                $0.minFrameRate <= requested.frameRate && requested.frameRate <= $0.maxFrameRate
            }),
            let duration = BrowserMediaCaptureTiming.frameDuration(
                for: requested.frameRate,
                minimum: rateRange.minFrameDuration,
                maximum: rateRange.maxFrameDuration
            )
        else {
            throw ScriptMediaCaptureError.notReadable
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let previousFormat = device.activeFormat
            let previousMinimumDuration = device.activeVideoMinFrameDuration
            let previousMaximumDuration = device.activeVideoMaxFrameDuration

            device.activeFormat = format
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            guard device.activeFormat == format,
                device.activeVideoMinFrameDuration == duration,
                device.activeVideoMaxFrameDuration == duration
            else {
                device.activeFormat = previousFormat
                device.activeVideoMinFrameDuration = previousMinimumDuration
                device.activeVideoMaxFrameDuration = previousMaximumDuration
                throw ScriptMediaCaptureError.notReadable
            }
        } catch let error as ScriptMediaCaptureError {
            throw error
        } catch {
            throw ScriptMediaCaptureError.notReadable
        }
    }

    private func activeVideoSettings(for device: AVCaptureDevice) -> ScriptVideoSettings? {
        let dimensions = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let duration = device.activeVideoMaxFrameDuration
        guard dimensions.width > 0, dimensions.height > 0, duration.isValid, duration.value > 0 else {
            return nil
        }
        let frameRate = CMTimeGetSeconds(duration)
        guard frameRate.isFinite, frameRate > 0 else { return nil }
        return ScriptVideoSettings(
            width: Int(dimensions.width),
            height: Int(dimensions.height),
            frameRate: 1 / frameRate
        )
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureAudioDataOutput {
            if voiceInput == nil { deliverAudio(sampleBuffer) }
        } else if output is AVCaptureVideoDataOutput {
            deliverVideo(sampleBuffer)
        }
    }

    private func deliverAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            stream.mFormatID == kAudioFormatLinearPCM,
            let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return }
        var length = 0
        var available = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard
            CMBlockBufferGetDataPointer(
                block,
                atOffset: 0,
                lengthAtOffsetOut: &length,
                totalLengthOut: &available,
                dataPointerOut: &pointer
            ) == kCMBlockBufferNoErr,
            let pointer,
            available.isMultiple(of: MemoryLayout<Int16>.size)
        else { return }
        let samples = Array(
            UnsafeBufferPointer(
                start: UnsafeRawPointer(pointer).assumingMemoryBound(to: Int16.self),
                count: available / MemoryLayout<Int16>.size
            )
        )
        guard
            let frame = try? RTCPCMFrame(
                samples: samples,
                sampleRate: Int(stream.mSampleRate.rounded()),
                channelCount: Int(stream.mChannelsPerFrame)
            )
        else { return }
        let timestamp = CMTimeConvertScale(
            CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            timescale: CMTimeScale(frame.sampleRate),
            method: .default
        )
        deliver(.audio(frame, timestamp: UInt32(truncatingIfNeeded: timestamp.value)))
    }

    private func deliverVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
            let timestamp = try? RTCMediaTime(cmTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        else { return }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let frame = RTCVideoFrame(
            pixelBuffer: pixelBuffer,
            timestamp: timestamp,
            duration: duration.isValid ? try? RTCMediaTime(cmTime: duration) : nil
        )
        deliver(.video(frame))
    }

    private func deliver(_ frame: RTCTrackRawFrame) {
        let handlers = lock.withLock { Array(frameHandlers.values) }
        for handler in handlers { handler(frame) }
    }
}
