import AVFoundation
import AppKit
import CoreMedia
import Foundation
import Web
import WebRTC

/// The tab's bridge between the Media Capture API and macOS devices. The tab's
/// permission service decides whether a site may capture; macOS then decides
/// whether the browser may use the device at all.
final class BrowserMediaCapture: @unchecked Sendable, ScriptMediaCaptureProvider, ScriptDisplayCaptureProvider
{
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

    private let display: BrowserDisplayCapture
    private let audioOutput: BrowserAudioOutput
    private let permissions: TabPermissions
    private let lock = NSLock()
    private var sources: [UUID: (kind: ScriptMediaCaptureKind, name: String, source: NativeCaptureSource)] =
        [:]
    private var inputIDs: [ScriptMediaRequester: [String: String]] = [:]

    @MainActor init(permissions: TabPermissions) {
        self.permissions = permissions
        display = BrowserDisplayCapture(permissions: permissions)
        audioOutput = BrowserAudioOutput(permissions: permissions)
    }

    func requestDisplayCapture(
        site: String,
        options: ScriptDisplayCaptureOptions,
        completion: @escaping @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void
    ) {
        display.requestDisplayCapture(site: site, options: options, completion: completion)
    }

    func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
        switch permissions.state(of: Self.capability(for: kind), origin: requester.site) {
        case .granted: Self.systemAuthorization(for: kind) == .authorized ? "granted" : "prompt"
        case .denied: "denied"
        case .prompt: "prompt"
        }
    }

    private func inputID(for device: AVCaptureDevice, requester: ScriptMediaRequester) -> String {
        let key = device.uniqueID
        return lock.withLock {
            if let id = inputIDs[requester]?[key] { return id }
            let id = UUID().uuidString
            inputIDs[requester, default: [:]][key] = id
            return id
        }
    }

    func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
        -> [ScriptMediaDevice]
    {
        kinds.flatMap { kind in
            devices(for: kind).map { device in
                // Linked inputs share a physical device. Their group key stays
                // internal and the document assigns its own opaque identifier.
                let group = device.linkedDevices.reduce(device.uniqueID) { min($0, $1.uniqueID) }
                return ScriptMediaDevice(
                    kind: kind,
                    deviceID: inputID(for: device, requester: requester),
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
        requester: ScriptMediaRequester,
        completion: @escaping (Bool) -> Void
    ) {
        let completion = PermissionCompletion(completion)
        // getUserMedia does not need a click, so the request counts as one the user can see.
        permissions.request(Self.capabilities(for: kinds), origin: requester.site, hasActivation: true) {
            [weak self] state in
            guard let self, state == .granted else {
                completion.call(false)
                return
            }
            // macOS asks about the browser only after the user allowed the site.
            self.requestSystemAuthorization(for: kinds, site: requester.site, completion: completion)
        }
    }

    static func capability(for kind: ScriptMediaCaptureKind) -> SiteCapability {
        kind == .audio ? .microphone : .camera
    }

    private static func capabilities(for kinds: Set<ScriptMediaCaptureKind>) -> [SiteCapability] {
        ScriptMediaCaptureKind.allCases.reversed().filter(kinds.contains).map(capability)
    }

    func startCapture(
        for kinds: Set<ScriptMediaCaptureKind>,
        requester: ScriptMediaRequester,
        selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
    ) throws -> [(
        kind: ScriptMediaCaptureKind, deviceID: String, label: String, source: (any ScriptMediaCaptureSource)?
    )] {
        guard kinds.allSatisfy({ permissionState(for: $0, requester: requester) == "granted" }) else {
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
                        inputID(for: $0, requester: requester) == selection.deviceID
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
                    self?.sourceStopped(identifier, kind: kind, site: requester.site)
                }
                created.append((identifier, kind, device, source))
            }
        } catch {
            for entry in created { entry.source.stop() }
            throw error
        }
        lock.withLock {
            for entry in created {
                sources[entry.identifier] = (entry.kind, entry.device.localizedName, entry.source)
            }
        }
        for entry in created { permissions.began(Self.capability(for: entry.kind), origin: requester.site) }
        return created.map {
            ($0.kind, inputID(for: $0.device, requester: requester), $0.device.localizedName, $0.source)
        }
    }

    /// Ends every source, picker and granted output of the tab. The tab calls this when its
    /// document goes away or it leaves the site.
    func revokeAll() {
        display.cancelAll()
        audioOutput.revokeAll()
        let live = lock.withLock { () -> [NativeCaptureSource] in
            let live = sources.values.map(\.source)
            inputIDs.removeAll()
            return live
        }
        for source in live { source.stop() }
    }

    /// The windows and screens being shared.
    var sharedSurfaces: [SharedSurface] { display.shared }

    /// Whether the user can swap what is shared from the site panel.
    var canChangeShared: Bool { display.canChangeShared }

    /// Opens the macOS picker for the surface being shared.
    @MainActor func changeShared() { display.changeShared() }

    /// The sound that goes to and from the page of `site`: the microphone it records, and the outputs
    /// the user chose for it.
    func sound(for site: String?) -> PermissionCopy.Sound {
        let microphones = lock.withLock { sources.values.filter { $0.kind == .audio }.map(\.name) }
        return PermissionCopy.Sound(
            microphone: microphones.sorted().first,
            outputs: site.map(audioOutput.chosenOutputs) ?? []
        )
    }

    /// The tab committed a document of `site`. Outputs granted to other sites end.
    func left(keeping site: String?) {
        audioOutput.revoke(keeping: site)
    }

    /// Ends the running sources of `capabilities`, as the site panel's Stop button asks.
    func stop(_ capabilities: Set<SiteCapability>) {
        if capabilities.contains(.screen) { display.stopSources() }
        let live = lock.withLock {
            sources.values.filter { capabilities.contains(Self.capability(for: $0.kind)) }.map(\.source)
        }
        for source in live { source.stop() }
    }

    private func sourceStopped(_ identifier: UUID, kind: ScriptMediaCaptureKind, site: String) {
        guard lock.withLock({ sources.removeValue(forKey: identifier) }) != nil else { return }
        permissions.ended(Self.capability(for: kind), origin: site)
    }

    private func requestSystemAuthorization(
        for kinds: Set<ScriptMediaCaptureKind>,
        site: String,
        completion: PermissionCompletion
    ) {
        let unresolved = kinds.filter { Self.systemAuthorization(for: $0) == .notDetermined }
        let settle: @Sendable (Bool) -> Void = { [permissions] granted in
            // The site keeps no answer for a device macOS withholds from the browser.
            if !granted { permissions.withdraw(Self.capabilities(for: kinds), origin: site) }
            completion.call(granted)
        }
        guard !unresolved.isEmpty else {
            settle(kinds.allSatisfy { Self.systemAuthorization(for: $0) == .authorized })
            return
        }
        let group = DispatchGroup()
        let result = PermissionResult()
        for kind in unresolved {
            group.enter()
            AVCaptureDevice.requestAccess(for: Self.mediaType(for: kind)) { access in
                result.combine(access)
                group.leave()
            }
        }
        group.notify(queue: .main) {
            settle(result.value && kinds.allSatisfy { Self.systemAuthorization(for: $0) == .authorized })
        }
    }

    /// The inputs of `kind`, with the one the user picked in a prompt first, so a request that
    /// names no device gets it.
    private func devices(for kind: ScriptMediaCaptureKind) -> [AVCaptureDevice] {
        Self.prioritize(
            permissions.preferredDevice(for: Self.capability(for: kind)),
            in: Self.connectedDevices(for: kind)
        )
    }

    private static func prioritize(_ id: String?, in devices: [AVCaptureDevice]) -> [AVCaptureDevice] {
        guard let id, let index = devices.firstIndex(where: { $0.uniqueID == id }), index != 0
        else { return devices }
        return [devices[index]] + devices[..<index] + devices[(index + 1)...]
    }

    static func connectedDevices(for kind: ScriptMediaCaptureKind) -> [AVCaptureDevice] {
        switch kind {
        case .audio:
            // Discovery order can put a virtual input ahead of the system microphone.
            let inputs = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices
            return prioritize(AVCaptureDevice.default(for: .audio)?.uniqueID, in: inputs)
        case .video:
            return AVCaptureDevice.DiscoverySession(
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

    static func systemAuthorization(for kind: ScriptMediaCaptureKind) -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: mediaType(for: kind))
    }

    private static func mediaType(for kind: ScriptMediaCaptureKind) -> AVMediaType {
        kind == .audio ? .audio : .video
    }
}

extension BrowserMediaCapture: ScriptAudioOutputProvider {
    func audioOutputs(for requester: ScriptMediaRequester) -> [ScriptAudioOutputDevice] {
        audioOutput.audioOutputs(for: requester)
    }

    func requestAudioOutput(
        for requester: ScriptMediaRequester,
        requestedDeviceID: String?,
        completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
    ) {
        audioOutput.requestAudioOutput(
            for: requester,
            requestedDeviceID: requestedDeviceID,
            completion: completion
        )
    }

    func routeAudioOutput(deviceID: String, requester: ScriptMediaRequester) throws -> String {
        try audioOutput.routeAudioOutput(deviceID: deviceID, requester: requester)
    }

    func revokeAudioOutputs(for requester: ScriptMediaRequester) { audioOutput.revokeAll() }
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
            do { try startVoiceInput(settings) } catch {
                throw ScriptMediaCaptureError.audioProcessingUnavailable
            }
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
