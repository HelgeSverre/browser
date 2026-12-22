import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import Web
import WebRTC

/// Coordinates a fresh system picker request. ScreenCaptureKit owns one picker
/// for the process. The broker therefore rejects a competing request and keeps
/// a cancelled picker in a draining state until ScreenCaptureKit acknowledges
/// it, so an old result cannot be delivered to a later document.
final class BrowserDisplayCapture: @unchecked Sendable {
    typealias Completion = @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void

    private enum RequestStage: Equatable {
        case starting
        case active
    }

    private struct Request {
        let id: UUID
        let origin: String
        let completion: Completion
        var stage: RequestStage
    }

    private let lock = NSLock()
    private let permissions: TabPermissions
    private var request: Request?
    private var sources: [ObjectIdentifier: BrowserDisplayCaptureSource] = [:]
    private var sharedLabel: String?

    init(permissions: TabPermissions) { self.permissions = permissions }

    /// The name of the surface being shared, as the macOS picker reported it.
    var shared: String? { lock.withLock { sources.isEmpty ? nil : sharedLabel } }

    /// Ends every shared surface. A picker that is still open stays open.
    func stopSources() {
        let live = lock.withLock { Array(sources.values) }
        for source in live { source.stop() }
    }

    func requestDisplayCapture(origin: String, completion: @escaping Completion) {
        let id = UUID()
        let accepted = lock.withLock { () -> Bool in
            guard request == nil else { return false }
            request = Request(id: id, origin: origin, completion: completion, stage: .starting)
            return true
        }
        guard accepted else {
            completion(.failure(ScriptDisplayCaptureError.unavailable))
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.isStarting(id) else {
                return
            }
            let started = BrowserDisplayPickerBroker.shared.begin(
                id: id,
                completion: { [weak self] result in
                    self?.complete(id: id, result: result)
                }
            )
            guard started else {
                self.complete(id: id, result: .failure(ScriptDisplayCaptureError.unavailable))
                return
            }
            // Cancellation can race the main-actor picker setup. If it won
            // that race, tear the picker down instead of retaining its grant.
            if !self.activate(id) {
                BrowserDisplayPickerBroker.shared.cancel(id: id)
            }
        }
    }

    /// Navigation cancels an active picker request. It does not permanently
    /// disable later requests from this tab.
    func cancelAll() {
        let (request, sources) = lock.withLock { () -> (Request?, [BrowserDisplayCaptureSource]) in
            defer { self.request = nil }
            return (self.request, Array(self.sources.values))
        }
        // Each source leaves the table through its end handler, which also reports the end.
        for source in sources { source.stop() }
        guard let request else { return }
        request.completion(.failure(ScriptDisplayCaptureError.cancelled))
        if request.stage == .active {
            Task { @MainActor in BrowserDisplayPickerBroker.shared.cancel(id: request.id) }
        }
    }

    private func isStarting(_ id: UUID) -> Bool {
        lock.withLock { request?.id == id && request?.stage == .starting }
    }

    /// Returns false when navigation cancelled while the global picker was
    /// being installed. The caller must then discard that picker request.
    private func activate(_ id: UUID) -> Bool {
        lock.withLock {
            guard request?.id == id, request?.stage == .starting else { return false }
            request?.stage = .active
            return true
        }
    }

    private func complete(id: UUID, result: Result<ScriptDisplayCaptureResult, any Error>) {
        // Removing the request under the same lock as cancelAll means
        // exactly one path owns the completion.
        let request: Request? = lock.withLock {
            guard let request, request.id == id else { return nil }
            self.request = nil
            if case .success(let capture) = result,
                let source = capture.source as? BrowserDisplayCaptureSource
            {
                sources[ObjectIdentifier(source)] = source
                sharedLabel = capture.label
            }
            return request
        }

        guard let request else { return }
        if case .success(let capture) = result,
            let source = capture.source as? BrowserDisplayCaptureSource
        {
            let origin = request.origin
            permissions.began(.screen, origin: origin)
            _ = source.addEndHandler { [weak self, weak source] in
                guard let source else { return }
                self?.remove(source, origin: origin)
            }
        }
        request.completion(result)
    }

    private func remove(_ source: BrowserDisplayCaptureSource, origin: String) {
        guard lock.withLock({ sources.removeValue(forKey: ObjectIdentifier(source)) }) != nil else { return }
        permissions.ended(.screen, origin: origin)
    }
}

/// The ScreenCaptureKit picker has process-wide state. Delegate callbacks may
/// arrive on arbitrary threads, so they hop to the main actor before touching
/// that state.
private final class BrowserDisplayPickerBroker: NSObject, SCContentSharingPickerObserver, @unchecked Sendable
{
    static let shared = BrowserDisplayPickerBroker()

    private struct Request {
        let id: UUID
        let completion: BrowserDisplayCapture.Completion
    }

    private var request: Request?
    private var drainingCancelledPicker = false
    private var observing = false

    @MainActor
    func begin(id: UUID, completion: @escaping BrowserDisplayCapture.Completion) -> Bool {
        guard request == nil, !drainingCancelledPicker else { return false }
        request = Request(id: id, completion: completion)
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        observing = true
        picker.isActive = true
        picker.present()
        return true
    }

    @MainActor
    func cancel(id: UUID) {
        guard let request, request.id == id else { return }
        self.request = nil
        drainingCancelledPicker = true
        request.completion(.failure(ScriptDisplayCaptureError.cancelled))
        SCContentSharingPicker.shared.isActive = false
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        _ = picker
        _ = stream
        Task { @MainActor [weak self] in
            self?.complete(.failure(ScriptDisplayCaptureError.cancelled))
        }
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        _ = picker
        _ = stream
        Task { @MainActor [weak self] in
            self?.didUpdate(with: filter)
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        _ = error
        Task { @MainActor [weak self] in
            self?.complete(.failure(ScriptDisplayCaptureError.unavailable))
        }
    }

    @MainActor
    private func didUpdate(with filter: SCContentFilter) {
        guard let request else {
            finishPickerCycle()
            return
        }
        self.request = nil
        finishPickerCycle()
        let source = BrowserDisplayCaptureSource(filter: filter)
        source.start { result in
            request.completion(
                result.map {
                    ScriptDisplayCaptureResult(label: "Screen", source: source)
                }
            )
        }
    }

    @MainActor
    private func complete(_ result: Result<ScriptDisplayCaptureResult, any Error>) {
        guard let request else {
            finishPickerCycle()
            return
        }
        self.request = nil
        finishPickerCycle()
        request.completion(result)
    }

    @MainActor
    private func finishPickerCycle() {
        let picker = SCContentSharingPicker.shared
        picker.isActive = false
        if observing {
            picker.remove(self)
            observing = false
        }
        drainingCancelledPicker = false
    }
}

/// A ScreenCaptureKit stream exposed as raw frames for the existing WebRTC
/// sender pipeline. It owns the system stream and never performs selection.
final class BrowserDisplayCaptureSource: NSObject, ScriptMediaRawFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private let outputQueue = DispatchQueue(label: "Browser.DisplayCapture.Output")
    private var stream: SCStream!
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var endedHandlers: [UUID: @Sendable () -> Void] = [:]
    private var stopped = false
    private var currentSettings: ScriptVideoSettings?

    init(filter: SCContentFilter) {
        super.init()
        stream = SCStream(filter: filter, configuration: Self.configuration(), delegate: self)
    }

    /// The web API result is video-only until system-audio capture has its own
    /// consent and MediaStream wiring. BGRA is consumed directly by the RTC
    /// video pipeline without an additional pixel-format conversion.
    static func configuration() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        return configuration
    }

    var videoSettings: ScriptVideoSettings? { lock.withLock { currentSettings } }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock {
            if !stopped { handlers[identifier] = handler }
        }
        return identifier
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
    }

    func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let identifier = UUID()
        let installed = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            endedHandlers[identifier] = handler
            return true
        }
        if !installed { handler() }
        return installed ? identifier : nil
    }

    func removeEndHandler(_ identifier: UUID) {
        _ = lock.withLock { endedHandlers.removeValue(forKey: identifier) }
    }

    func start(
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void
    ) {
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
        } catch {
            completion(.failure(ScriptDisplayCaptureError.unavailable))
            return
        }
        stream.startCapture { [weak self] error in
            guard let self else { return }
            if error == nil, !self.lock.withLock({ self.stopped }) {
                completion(.success(()))
            } else {
                self.finish()
                completion(.failure(ScriptDisplayCaptureError.unavailable))
            }
        }
    }

    func stop() {
        guard let handlers = end() else { return }
        stream.stopCapture { [weak self] _ in self?.finish() }
        handlers.forEach { $0() }
    }

    private func finish() {
        end()?.forEach { $0() }
    }

    private func end() -> [@Sendable () -> Void]? {
        let result = lock.withLock { () -> (Bool, [@Sendable () -> Void]) in
            guard !stopped else { return (false, []) }
            stopped = true
            self.handlers.removeAll()
            defer { endedHandlers.removeAll() }
            return (true, Array(endedHandlers.values))
        }
        return result.0 ? result.1 : nil
    }

    private func receive(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
            let timestamp = try? RTCMediaTime(cmTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        else { return }
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let frameRate: Double
        if duration.isValid, duration.seconds > 0 {
            frameRate = 1 / duration.seconds
        } else {
            frameRate = 0
        }
        let frame = RTCTrackRawFrame.video(
            RTCVideoFrame(
                pixelBuffer: pixelBuffer,
                timestamp: timestamp,
                duration: duration.isValid ? try? RTCMediaTime(cmTime: duration) : nil
            )
        )
        let handlers = lock.withLock { () -> [(RTCTrackRawFrame) -> Void] in
            guard !stopped else { return [] }
            currentSettings = ScriptVideoSettings(
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer),
                frameRate: frameRate
            )
            return Array(self.handlers.values)
        }
        for handler in handlers { handler(frame) }
    }
}

extension BrowserDisplayCaptureSource: SCStreamOutput {
    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        _ = stream
        guard type == .screen else { return }
        receive(sampleBuffer)
    }
}

extension BrowserDisplayCaptureSource: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = stream
        _ = error
        finish()
    }
}
