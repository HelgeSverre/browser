#if DEBUG
    import CoreVideo
    import Foundation
    import Networking
    import Web
    import WebRTC

    /// Synthetic inputs for repeatable localhost WebRTC smoke checks. This type is
    /// only compiled in debug builds and BrowserTab only selects it when the caller
    /// opts in through `BROWSER_TEST_MEDIA=1`.
    final class BrowserTestMediaCapture: @unchecked Sendable, ScriptMediaCaptureProvider,
        ScriptDisplayCaptureProvider
    {
        static var isEnabled: Bool {
            ProcessInfo.processInfo.environment["BROWSER_TEST_MEDIA"] == "1"
        }

        private static let videoModes = [ScriptVideoMode(width: 640, height: 480, frameRates: 30...30)]
        private static let audioMode = ScriptAudioSettings(
            sampleRate: 48_000,
            sampleSize: 16,
            channelCount: 1,
            latency: 0.01,
            echoCancellation: false,
            autoGainControl: false,
            noiseSuppression: false,
            voiceIsolation: false
        )

        private let lock = NSLock()
        private let enabled: Bool
        private let microphoneSamples: [Int16]
        private var sources: [UUID: TestMediaCaptureSource] = [:]

        /// `testing` is only used by the Browser test target. BrowserTab always
        /// relies on the process-level opt-in above.
        init(testing: Bool = false, samples: [Int16] = []) {
            enabled = Self.isEnabled || testing
            if testing {
                microphoneSamples = samples
            } else if enabled, let path = ProcessInfo.processInfo.environment["BROWSER_TEST_MICROPHONE_PCM"],
                let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)), bytes.count.isMultiple(of: 2)
            {
                // Loop a mono 48 kHz, signed little-endian 16-bit recording instead of the tone.
                microphoneSamples = bytes.withUnsafeBytes { raw in
                    stride(from: 0, to: raw.count, by: 2).map {
                        Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: Int16.self))
                    }
                }
            } else {
                microphoneSamples = []
            }
        }

        func permissionState(for kind: ScriptMediaCaptureKind, requester: ScriptMediaRequester) -> String {
            enabled && Self.isLoopback(requester.site) ? "granted" : "denied"
        }

        func devices(for kinds: Set<ScriptMediaCaptureKind>, requester: ScriptMediaRequester) throws
            -> [ScriptMediaDevice]
        {
            guard enabled, Self.isLoopback(requester.site) else { throw ScriptMediaCaptureError.notAllowed }
            return kinds.flatMap { kind in
                switch kind {
                case .video:
                    [
                        ScriptMediaDevice(
                            kind: .video,
                            deviceID: "test-video-user",
                            groupID: "test-media-user",
                            label: "Test Video 1",
                            videoModes: Self.videoModes,
                            facingMode: .user
                        ),
                        ScriptMediaDevice(
                            kind: .video,
                            deviceID: "test-video-environment",
                            groupID: "test-media-environment",
                            label: "Test Video 2",
                            videoModes: Self.videoModes,
                            facingMode: .environment
                        ),
                    ]
                case .audio:
                    [
                        ScriptMediaDevice(
                            kind: .audio,
                            deviceID: "test-audio-one",
                            groupID: "test-media-user",
                            label: "Test Audio 1",
                            audioModes: [Self.audioMode]
                        ),
                        ScriptMediaDevice(
                            kind: .audio,
                            deviceID: "test-audio-two",
                            groupID: "test-media-environment",
                            label: "Test Audio 2",
                            audioModes: [Self.audioMode]
                        ),
                    ]
                }
            }
        }

        func requestPermission(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            completion: @escaping (Bool) -> Void
        ) {
            completion(enabled && Self.isLoopback(requester.site))
        }

        func startCapture(
            for kinds: Set<ScriptMediaCaptureKind>,
            requester: ScriptMediaRequester,
            selections: [ScriptMediaCaptureKind: ScriptCaptureSelection]
        ) throws -> [(
            kind: ScriptMediaCaptureKind, deviceID: String, label: String,
            source: (any ScriptMediaCaptureSource)?
        )] {
            guard enabled, Self.isLoopback(requester.site) else { throw ScriptMediaCaptureError.notAllowed }
            let available = try devices(for: kinds, requester: requester)
            return try kinds.sorted { $0.rawValue < $1.rawValue }.map { kind in
                guard let selection = selections[kind],
                    let device = available.first(where: {
                        $0.kind == kind && $0.deviceID == selection.deviceID
                    })
                else { throw ScriptMediaCaptureError.notFound }
                let source = makeSource(
                    kind: kind,
                    variant: device.deviceID.hasSuffix("two") || device.facingMode == .environment ? 1 : 0,
                    videoSettings: selection.video ?? Self.videoModes[0].settings,
                    audioSettings: selection.audio ?? Self.audioMode
                )
                return (kind, device.deviceID, device.label, source)
            }
        }

        /// A fresh generated surface per request. Never read the actual desktop in test mode.
        func requestDisplayCapture(
            site: String,
            options: ScriptDisplayCaptureOptions,
            completion: @escaping @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void
        ) {
            guard enabled, Self.isLoopback(site) else {
                completion(.failure(ScriptDisplayCaptureError.denied))
                return
            }
            let source = makeSource(
                kind: .video,
                variant: 1,
                videoSettings: Self.videoModes[0].settings,
                audioSettings: nil
            )
            completion(.success(ScriptDisplayCaptureResult(label: "Test display", source: source)))
        }

        private func makeSource(
            kind: ScriptMediaCaptureKind,
            variant: Int,
            videoSettings: ScriptVideoSettings?,
            audioSettings: ScriptAudioSettings?
        ) -> TestMediaCaptureSource {
            let identifier = UUID()
            let source = TestMediaCaptureSource(
                kind: kind,
                variant: variant,
                videoSettings: videoSettings,
                audioSettings: audioSettings,
                microphoneSamples: microphoneSamples,
                stopped: { [weak self] in self?.removeSource(identifier) }
            )
            lock.withLock { sources[identifier] = source }
            return source
        }

        func revokeAll() {
            let live = lock.withLock { () -> [TestMediaCaptureSource] in
                defer { sources.removeAll() }
                return Array(sources.values)
            }
            for source in live { source.stop() }
        }

        private func removeSource(_ identifier: UUID) {
            _ = lock.withLock { sources.removeValue(forKey: identifier) }
        }

        private static func isLoopback(_ origin: String) -> Bool {
            guard let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
                scheme == "http" || scheme == "https"
            else { return false }
            return url.isLoopbackAddress || url.host?.lowercased() == "localhost"
        }
    }

    extension ScriptVideoMode {
        fileprivate var settings: ScriptVideoSettings {
            ScriptVideoSettings(width: width, height: height, frameRate: frameRates.upperBound)
        }
    }

    /// Emits deterministic, visibly changing video and low-level audio data on one
    /// serial queue. It has no connection to an AVFoundation input device.
    private final class TestMediaCaptureSource: ScriptMediaRawFrameSource, @unchecked Sendable {
        private let kind: ScriptMediaCaptureKind
        private let variant: Int
        private let microphoneSamples: [Int16]
        private let stopped: @Sendable () -> Void
        private let lock = NSLock()
        private let queue: DispatchQueue
        private var timer: DispatchSourceTimer?
        private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
        private var sequence: UInt64 = 0
        private var didStop = false
        private var currentVideoSettings: ScriptVideoSettings?
        private var currentAudioSettings: ScriptAudioSettings?

        init(
            kind: ScriptMediaCaptureKind,
            variant: Int,
            videoSettings: ScriptVideoSettings?,
            audioSettings: ScriptAudioSettings?,
            microphoneSamples: [Int16],
            stopped: @escaping @Sendable () -> Void
        ) {
            self.kind = kind
            self.variant = variant
            self.microphoneSamples = microphoneSamples
            self.stopped = stopped
            currentVideoSettings = videoSettings
            currentAudioSettings = audioSettings
            queue = DispatchQueue(label: "Browser.TestMediaCapture.\(kind.rawValue).\(UUID().uuidString)")
        }

        var videoSettings: ScriptVideoSettings? { lock.withLock { currentVideoSettings } }
        var audioSettings: ScriptAudioSettings? { lock.withLock { currentAudioSettings } }

        func configureVideo(_ settings: ScriptVideoSettings) throws {
            guard kind == .video else { throw ScriptMediaCaptureError.notReadable }
            lock.withLock { currentVideoSettings = settings }
        }

        func configureAudio(_ settings: ScriptAudioSettings) throws {
            guard kind == .audio else { throw ScriptMediaCaptureError.notReadable }
            lock.withLock { currentAudioSettings = settings }
        }

        func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
            let identifier = UUID()
            let shouldStart = lock.withLock { () -> Bool in
                guard !didStop else { return false }
                handlers[identifier] = handler
                return timer == nil
            }
            if shouldStart { startTimer() }
            return identifier
        }

        func removeRawFrameHandler(_ identifier: UUID) {
            let shouldStop = lock.withLock { () -> Bool in
                _ = handlers.removeValue(forKey: identifier)
                return handlers.isEmpty
            }
            if shouldStop { stopTimer() }
        }

        func stop() {
            let callback = lock.withLock { () -> Bool in
                guard !didStop else { return false }
                didStop = true
                handlers.removeAll()
                return true
            }
            stopTimer()
            if callback { stopped() }
        }

        private func startTimer() {
            queue.async { [weak self] in
                guard let self else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                let interval: DispatchTimeInterval =
                    self.kind == .video ? .milliseconds(33) : .milliseconds(10)
                timer.schedule(deadline: .now(), repeating: interval)
                timer.setEventHandler { [weak self] in self?.emit() }
                self.lock.withLock {
                    guard !self.didStop, !self.handlers.isEmpty, self.timer == nil else {
                        timer.cancel()
                        return
                    }
                    self.timer = timer
                    timer.resume()
                }
            }
        }

        private func stopTimer() {
            let timer = lock.withLock { () -> DispatchSourceTimer? in
                defer { self.timer = nil }
                return timer
            }
            timer?.setEventHandler {}
            timer?.cancel()
        }

        private func emit() {
            let snapshot = lock.withLock {
                () -> (
                    handlers: [(RTCTrackRawFrame) -> Void], sequence: UInt64, video: ScriptVideoSettings?,
                    audio: ScriptAudioSettings?
                )? in
                guard !didStop, !handlers.isEmpty else { return nil }
                defer { sequence &+= 1 }
                return (Array(handlers.values), sequence, currentVideoSettings, currentAudioSettings)
            }
            guard let snapshot else { return }
            let frame: RTCTrackRawFrame?
            switch kind {
            case .video:
                frame = makeVideoFrame(settings: snapshot.video, sequence: snapshot.sequence)
            case .audio:
                frame = makeAudioFrame(settings: snapshot.audio, sequence: snapshot.sequence)
            }
            guard let frame else { return }
            for handler in snapshot.handlers { handler(frame) }
        }

        private func makeVideoFrame(settings: ScriptVideoSettings?, sequence: UInt64) -> RTCTrackRawFrame? {
            guard let settings, settings.width > 0, settings.height > 0 else { return nil }
            var createdBuffer: CVPixelBuffer?
            guard
                CVPixelBufferCreate(
                    nil,
                    settings.width,
                    settings.height,
                    kCVPixelFormatType_32BGRA,
                    nil,
                    &createdBuffer
                ) == kCVReturnSuccess,
                let pixelBuffer = createdBuffer,
                CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
                let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self)
            else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let shift = Int(sequence % UInt64(max(settings.width, 1)))
            for y in 0..<settings.height {
                for x in 0..<settings.width {
                    let pixel = base.advanced(by: y * stride + x * 4)
                    let bar = (x + shift) % settings.width < settings.width / 8
                    pixel[0] = variant == 0 ? 40 : 180
                    pixel[1] = bar ? 220 : 45
                    pixel[2] = variant == 0 ? 190 : 50
                    pixel[3] = 255
                }
            }
            let ticks = Int64(sequence) * 3_000
            guard let timestamp = try? RTCMediaTime(value: ticks, timescale: 90_000) else { return nil }
            return .video(RTCVideoFrame(pixelBuffer: pixelBuffer, timestamp: timestamp))
        }

        private func makeAudioFrame(settings: ScriptAudioSettings?, sequence: UInt64) -> RTCTrackRawFrame? {
            guard let settings, let sampleRate = Int(exactly: settings.sampleRate), sampleRate > 0,
                settings.channelCount > 0
            else { return nil }
            let frames = max(1, sampleRate / 100)
            let frequency = variant == 0 ? 220.0 : 330.0
            let start = sequence * UInt64(frames)
            var samples = [Int16]()
            samples.reserveCapacity(frames * settings.channelCount)
            for frame in 0..<frames {
                let index = start + UInt64(frame)
                let value: Int16
                if microphoneSamples.isEmpty {
                    value = Int16(
                        (sin(2 * .pi * frequency * Double(index) / Double(sampleRate)) * 768).rounded()
                    )
                } else {
                    value = microphoneSamples[Int(index % UInt64(microphoneSamples.count))]
                }
                for _ in 0..<settings.channelCount { samples.append(value) }
            }
            guard
                let pcm = try? RTCPCMFrame(
                    samples: samples,
                    sampleRate: sampleRate,
                    channelCount: settings.channelCount
                )
            else { return nil }
            return .audio(pcm, timestamp: UInt32(truncatingIfNeeded: sequence * UInt64(frames)))
        }
    }
#endif
