import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import Web
import WebRTC

/// Presents the system's choice of a window or screen. Tests put their own in its place.
protocol DisplaySurfacePicker: AnyObject, Sendable {
    /// Opens the picker for request `id`. Returns false when it cannot open now. `completion` runs
    /// once, on any thread, unless the request is cancelled first.
    /// `audio` is asked when the user has picked: it tells whether the computer's sound goes along.
    @MainActor func begin(
        id: UUID,
        audio: @escaping @MainActor @Sendable () -> DisplayAudio?,
        completion: @escaping BrowserDisplayCapture.Completion
    ) -> Bool
    @MainActor func cancel(id: UUID)
    /// Opens the picker so the user can swap what `source` shares, without the page asking again.
    /// Returns false when it cannot open now. The source tells its surface handler when it shows
    /// something else.
    @MainActor func change(_ source: any SharedSurfaceSource) -> Bool
}

/// The sound the computer plays, shared along with a window or screen.
struct DisplayAudio: Sendable, Equatable {
    /// Leaves out what this browser plays, as the page asked.
    var excludesBrowser = false
}

/// A capture source that can say what the user picked.
protocol SharedSurfaceSource: ScriptMediaCaptureSource {
    var surface: SharedSurface { get }
    /// Sets the handler that runs, on any thread, after the source came to show another surface.
    func onSurfaceChange(_ handler: @escaping @Sendable () -> Void)
}

/// Coordinates a fresh system picker request. ScreenCaptureKit owns one picker
/// for the process, so the broker rejects a competing request.
///
/// The picker is the only place the user consents. The tab's permission service shows the request
/// while it waits, so the window can name the site and offer to cancel. When macOS refuses the
/// browser, the page keeps waiting until the user tries again or cancels.
final class BrowserDisplayCapture: @unchecked Sendable {
    typealias Completion = @Sendable (Result<ScriptDisplayCaptureResult, any Error>) -> Void

    private enum RequestStage: Equatable {
        case starting
        case active
        /// macOS refused. No picker is open.
        case withheld
    }

    private struct Request {
        let id: UUID
        let site: String
        let options: ScriptDisplayCaptureOptions
        let completion: Completion
        var stage: RequestStage
    }

    private let lock = NSLock()
    private let permissions: TabPermissions
    private let picker: any DisplaySurfacePicker
    private var request: Request?
    /// The shared surfaces, in the order sharing started.
    private var sources: [(id: UUID, source: any SharedSurfaceSource)] = []

    init(permissions: TabPermissions, picker: any DisplaySurfacePicker = BrowserDisplayPickerBroker.shared) {
        self.permissions = permissions
        self.picker = picker
    }

    /// What is being shared, in the order sharing started.
    var shared: [SharedSurface] { lock.withLock { sources.map(\.source.surface) } }

    /// Whether the user can swap what is shared: one surface, and no request waiting for the picker.
    var canChangeShared: Bool { lock.withLock { sources.count == 1 && request == nil } }

    /// Opens the picker for the surface being shared. The page keeps its track: when the user picks
    /// something else the track shows that, and when they cancel it shows what it did.
    @MainActor func changeShared() {
        let source = lock.withLock { sources.count == 1 && request == nil ? sources[0].source : nil }
        guard let source else { return }
        _ = picker.change(source)
    }

    /// Ends every shared surface. A picker that is still open stays open.
    func stopSources() {
        let live = lock.withLock { sources.map(\.source) }
        for source in live { source.stop() }
    }

    func requestDisplayCapture(
        site: String,
        options: ScriptDisplayCaptureOptions = ScriptDisplayCaptureOptions(),
        completion: @escaping Completion
    ) {
        let id = UUID()
        let accepted = lock.withLock { () -> Bool in
            guard request == nil else { return false }
            request = Request(id: id, site: site, options: options, completion: completion, stage: .starting)
            return true
        }
        guard accepted else {
            completion(.failure(ScriptDisplayCaptureError.unavailable))
            return
        }
        present(id, site: site, options: options)
    }

    /// Opens the picker for a request that is starting, and shows the request in the window.
    private func present(_ id: UUID, site: String, options: ScriptDisplayCaptureOptions) {
        Task { @MainActor [weak self] in
            guard let self, self.isStarting(id) else {
                return
            }
            self.permissions.choosingSurface(id, origin: site, offersAudio: options.audio) {
                [weak self] action in
                switch action {
                case .cancel: self?.cancel(id)
                case .retry: self?.retry(id)
                }
            }
            let started = self.picker.begin(
                id: id,
                // Sound goes along only when the page asked and the user turned it on in the window.
                audio: { [permissions] in
                    options.audio && permissions.surfaceSharesAudio(id)
                        ? DisplayAudio(excludesBrowser: options.excludesOwnAudio) : nil
                },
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
                self.picker.cancel(id: id)
            }
        }
    }

    /// Navigation cancels an active picker request. It does not permanently
    /// disable later requests from this tab.
    func cancelAll() {
        let (request, sources) = lock.withLock { () -> (Request?, [any SharedSurfaceSource]) in
            defer { self.request = nil }
            return (self.request, self.sources.map(\.source))
        }
        // Each source leaves the table through its end handler, which also reports the end.
        for source in sources { source.stop() }
        if let request { end(request) }
    }

    /// The user cancelled the request in the window, or the tab dropped it.
    private func cancel(_ id: UUID) {
        let request = lock.withLock { () -> Request? in
            guard let request, request.id == id else { return nil }
            self.request = nil
            return request
        }
        if let request { end(request) }
    }

    /// Refuses a request that was taken out of `request`, and closes its picker.
    private func end(_ request: Request) {
        request.completion(.failure(ScriptDisplayCaptureError.cancelled))
        let closesPicker = request.stage == .active
        Task { @MainActor [picker, permissions] in
            if closesPicker { picker.cancel(id: request.id) }
            permissions.surfaceSettled(request.id)
        }
    }

    /// The user asked to try again after macOS refused. The choice is made afresh in the picker.
    private func retry(_ id: UUID) {
        let waiting = lock.withLock { () -> Request? in
            guard let request, request.id == id, request.stage == .withheld else { return nil }
            self.request?.stage = .starting
            return request
        }
        if let waiting { present(id, site: waiting.site, options: waiting.options) }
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
        var source: (id: UUID, source: any SharedSurfaceSource)?
        var withheld = false
        let request: Request? = lock.withLock {
            guard let request, request.id == id else { return nil }
            if case .failure(let error) = result, error as? ScriptDisplayCaptureError == .denied {
                // The page is not answered: the user may turn access on and try again.
                self.request?.stage = .withheld
                withheld = true
                return nil
            }
            self.request = nil
            if case .success(let capture) = result, let shared = capture.source as? any SharedSurfaceSource {
                let entry = (UUID(), shared)
                sources.append(entry)
                source = entry
            }
            return request
        }
        if withheld {
            Task { @MainActor [permissions] in permissions.surfaceWithheld(id) }
            return
        }

        guard let request else { return }
        // The request leaves the window before the capture shows there.
        Task { @MainActor [permissions] in permissions.surfaceSettled(id) }
        if let source {
            let site = request.site
            permissions.began(.screen, origin: site)
            // The user may swap what the source shows, from the site panel or from the system menu.
            source.source.onSurfaceChange { [permissions] in permissions.captureChanged() }
            let id = source.id
            _ = source.source.addEndHandler { [weak self] in
                self?.remove(id, site: site)
            }
        }
        request.completion(result)
    }

    private func remove(_ id: UUID, site: String) {
        let removed = lock.withLock { () -> Bool in
            guard let index = sources.firstIndex(where: { $0.id == id }) else { return false }
            sources.remove(at: index)
            return true
        }
        if removed { permissions.ended(.screen, origin: site) }
    }
}

/// The calls the broker makes on the system picker. Tests put their own in its place.
@MainActor protocol SystemSharingPicker: AnyObject {
    /// Makes the picker report to `observer` and opens it. Opening an open picker keeps it open.
    /// With a stream, the picker goes straight to choosing what that stream shows instead.
    func open(reportingTo observer: any SCContentSharingPickerObserver, changing stream: SCStream?)
    /// Stops the reports and takes the browser out of the system's sharing menu.
    func release(_ observer: any SCContentSharingPickerObserver)
}

@MainActor private final class MacSharingPicker: SystemSharingPicker {
    private var observing = false

    func open(reportingTo observer: any SCContentSharingPickerObserver, changing stream: SCStream?) {
        let picker = SCContentSharingPicker.shared
        if !observing {
            picker.add(observer)
            observing = true
        }
        picker.isActive = true
        // Without a content style the picker for a stream opens the system's sharing menu, where
        // choosing takes one more press.
        if let stream { picker.present(for: stream, using: .window) } else { picker.present() }
    }

    func release(_ observer: any SCContentSharingPickerObserver) {
        let picker = SCContentSharingPicker.shared
        picker.isActive = false
        if observing {
            picker.remove(observer)
            observing = false
        }
    }
}

/// The ScreenCaptureKit picker has process-wide state. Delegate callbacks may
/// arrive on arbitrary threads, so they hop to the main actor before touching
/// that state.
///
/// macOS has no call that closes its picker. When a request ends while the picker is open, as on a
/// reload, the picker is left open with nobody to answer. The broker keeps listening until the user
/// closes it, so the windows can say that it is still there, and a choice made in it shares nothing.
/// macOS was seen to close the picker without a report, so the user can also dismiss that notice.
///
/// While something is shared the broker keeps listening too: the user can swap what a stream shows
/// from the site panel or from the system's own sharing menu, and either way the new choice arrives
/// here and is applied to that stream.
final class BrowserDisplayPickerBroker: NSObject, SCContentSharingPickerObserver, DisplaySurfacePicker,
    @unchecked Sendable
{
    static let shared = BrowserDisplayPickerBroker()

    /// Posted on the main actor when `isLeftOpen` changes.
    static let leftOpenChanged = Notification.Name("BrowserDisplayPickerLeftOpenChanged")

    private struct Request {
        let id: UUID
        let audio: @MainActor @Sendable () -> DisplayAudio?
        let completion: BrowserDisplayCapture.Completion
    }

    private struct Live {
        weak var source: BrowserDisplayCaptureSource?
    }

    private var request: Request?
    /// The streams that share something now.
    private var live: [Live] = []
    private var system: (any SystemSharingPicker)?
    private var leftOpen = false

    /// Whether the picker is open with no page waiting for its answer.
    @MainActor var isLeftOpen: Bool { leftOpen }

    @MainActor
    init(system: any SystemSharingPicker) {
        self.system = system
        super.init()
    }

    private override init() { super.init() }

    @MainActor
    private var picker: any SystemSharingPicker {
        if let system { return system }
        let made = MacSharingPicker()
        system = made
        return made
    }

    /// Opens the picker for a request. A picker left open by an earlier request answers this one:
    /// the user asked to share again, and the window names the page that gets the choice.
    @MainActor
    func begin(
        id: UUID,
        audio: @escaping @MainActor @Sendable () -> DisplayAudio?,
        completion: @escaping BrowserDisplayCapture.Completion
    ) -> Bool {
        guard request == nil else { return false }
        request = Request(id: id, audio: audio, completion: completion)
        setLeftOpen(false)
        picker.open(reportingTo: self, changing: nil)
        return true
    }

    /// Opens the picker for a running share. What the user picks arrives as an update for that
    /// stream; closing the picker changes nothing.
    @MainActor
    func change(_ source: any SharedSurfaceSource) -> Bool {
        guard request == nil, let source = source as? BrowserDisplayCaptureSource else { return false }
        setLeftOpen(false)
        picker.open(reportingTo: self, changing: source.pickerStream)
        return true
    }

    /// Gives up the request and leaves the picker to the user.
    @MainActor
    func cancel(id: UUID) {
        guard let request, request.id == id else { return }
        self.request = nil
        request.completion(.failure(ScriptDisplayCaptureError.cancelled))
        setLeftOpen(true)
    }

    @MainActor
    private func setLeftOpen(_ value: Bool) {
        guard leftOpen != value else { return }
        leftOpen = value
        NotificationCenter.default.post(name: Self.leftOpenChanged, object: self)
    }

    /// Stops saying that the picker is left open. macOS does not always report that the picker
    /// closed, so the user can say it for themselves. A choice made later shares nothing.
    @MainActor
    func forgetLeftover() {
        guard request == nil, leftOpen else { return }
        finishPickerCycle()
    }

    /// The user closed the picker without choosing.
    @MainActor
    func pickerCancelled() { complete(.failure(ScriptDisplayCaptureError.cancelled)) }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        _ = picker
        _ = stream
        Task { @MainActor [weak self] in
            self?.pickerCancelled()
        }
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        _ = picker
        let changed = stream.map(ObjectIdentifier.init)
        Task { @MainActor [weak self] in
            self?.didUpdate(with: filter, for: changed)
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let failure = BrowserDisplayCaptureSource.failure(for: error)
        Task { @MainActor [weak self] in
            self?.complete(.failure(failure))
        }
    }

    @MainActor
    private func didUpdate(with filter: SCContentFilter, for stream: ObjectIdentifier?) {
        // A choice for a running stream changes what that stream shows. The page keeps its track.
        if let stream,
            let source = live.lazy.compactMap(\.source).first(where: {
                ObjectIdentifier($0.pickerStream) == stream
            })
        {
            setLeftOpen(false)
            source.show(filter)
            return
        }
        guard let request else {
            finishPickerCycle()
            return
        }
        self.request = nil
        let source = BrowserDisplayCaptureSource(filter: filter, audio: request.audio())
        live.append(Live(source: source))
        _ = source.addEndHandler { [weak self] in
            Task { @MainActor in self?.sourceEnded() }
        }
        finishPickerCycle()
        source.start { result in
            request.completion(
                result.map {
                    ScriptDisplayCaptureResult(label: "Screen", source: source, audio: source.sound)
                }
            )
        }
    }

    @MainActor
    private func sourceEnded() {
        live.removeAll { $0.source?.isLive != true }
        if request == nil, !leftOpen { finishPickerCycle() }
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

    /// The picker closed, with or without a choice. The broker goes on listening while a stream
    /// shares something, so a later change to it arrives.
    @MainActor
    private func finishPickerCycle() {
        live.removeAll { $0.source?.isLive != true }
        if live.isEmpty { picker.release(self) }
        setLeftOpen(false)
    }
}

/// A ScreenCaptureKit stream exposed as raw frames for the existing WebRTC
/// sender pipeline. It owns the system stream and never performs selection.
final class BrowserDisplayCaptureSource: NSObject, ScriptMediaRawFrameSource, SharedSurfaceSource,
    @unchecked Sendable
{
    /// The computer's sound, when it goes along. It ends with the stream.
    let sound: BrowserDisplayAudioSource?
    private var currentSurface: SharedSurface
    private var surfaceHandler: (@Sendable () -> Void)?
    var surface: SharedSurface { lock.withLock { currentSurface } }
    /// The stream the system picker changes when the user swaps what is shared.
    var pickerStream: SCStream { stream }
    private let lock = NSLock()
    private let outputQueue = DispatchQueue(label: "Browser.DisplayCapture.Output")
    private let audioQueue = DispatchQueue(label: "Browser.DisplayCapture.Audio")
    private var stream: SCStream!
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var endedHandlers: [UUID: @Sendable () -> Void] = [:]
    private var stopped = false
    private var currentSettings: ScriptVideoSettings?

    init(filter: SCContentFilter, audio: DisplayAudio? = nil) {
        sound = audio.map { _ in BrowserDisplayAudioSource() }
        var surface = Self.surface(of: filter)
        surface.sound = audio != nil
        currentSurface = surface
        super.init()
        stream = SCStream(filter: filter, configuration: Self.configuration(audio: audio), delegate: self)
    }

    /// Sound is captured only when the page asked for it and the user turned it on for this
    /// request. BGRA is consumed directly by the RTC video pipeline without an additional
    /// pixel-format conversion.
    static func configuration(audio: DisplayAudio? = nil) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.capturesAudio = audio != nil
        if let audio {
            configuration.excludesCurrentProcessAudio = audio.excludesBrowser
            configuration.sampleRate = Int(BrowserDisplayAudioSource.settings.sampleRate)
            configuration.channelCount = BrowserDisplayAudioSource.settings.channelCount
        }
        return configuration
    }

    /// What the user picked, for the window to show. Names are known from macOS 15.2.
    private static func surface(of filter: SCContentFilter) -> SharedSurface {
        func named(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
        switch filter.style {
        case .window:
            guard #available(macOS 15.2, *), let window = filter.includedWindows.first else {
                return SharedSurface(kind: .window)
            }
            return SharedSurface(
                kind: .window,
                name: named(window.title),
                owner: named(window.owningApplication?.applicationName)
            )
        case .display:
            return SharedSurface(kind: .screen)
        case .application:
            guard #available(macOS 15.2, *) else { return SharedSurface(kind: .application) }
            return SharedSurface(
                kind: .application,
                name: named(filter.includedApplications.first?.applicationName)
            )
        case .none:
            return SharedSurface(kind: .unknown)
        @unknown default:
            return SharedSurface(kind: .unknown)
        }
    }

    /// Tells a refusal by macOS, which the user can lift in System Settings, from other failures.
    static func failure(for error: (any Error)?) -> ScriptDisplayCaptureError {
        guard let error = error as NSError?, error.domain == SCStreamErrorDomain,
            error.code == SCStreamError.Code.userDeclined.rawValue
        else { return .unavailable }
        return .denied
    }

    /// Shows what `filter` selects from now on. The frames keep going to the same handlers, so the
    /// page's track stays live and its size follows the new surface.
    func show(_ filter: SCContentFilter) {
        stream.updateContentFilter(filter) { [weak self] error in
            guard let self, error == nil else { return }
            var surface = Self.surface(of: filter)
            surface.sound = self.sound != nil
            let handler = self.lock.withLock { () -> (@Sendable () -> Void)? in
                self.currentSurface = surface
                return self.surfaceHandler
            }
            handler?()
        }
    }

    func onSurfaceChange(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { surfaceHandler = handler }
    }

    /// Whether the stream still runs.
    var isLive: Bool { lock.withLock { !stopped } }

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
            if sound != nil {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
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
                completion(.failure(Self.failure(for: error)))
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
        sound?.end()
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
        switch type {
        case .screen: receive(sampleBuffer)
        case .audio: sound?.receive(sampleBuffer)
        default: break
        }
    }
}

extension BrowserDisplayCaptureSource: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = stream
        _ = error
        finish()
    }
}

/// The sound the computer plays while a window or screen is shared, as raw frames for the RTC audio
/// pipeline. Stopping it stops this track alone: the picture goes on. It ends when the share ends.
final class BrowserDisplayAudioSource: ScriptMediaRawFrameSource, @unchecked Sendable {
    /// One channel of 16-bit samples, the form the RTC audio pipeline takes from a microphone.
    static let settings = ScriptAudioSettings(sampleRate: 48_000, sampleSize: 16, channelCount: 1)

    private let lock = NSLock()
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var endHandlers: [UUID: @Sendable () -> Void] = [:]
    private var ended = false

    var audioSettings: ScriptAudioSettings? { Self.settings }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock { if !ended { handlers[identifier] = handler } }
        return identifier
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
    }

    func addEndHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let identifier = UUID()
        let installed = lock.withLock { () -> Bool in
            guard !ended else { return false }
            endHandlers[identifier] = handler
            return true
        }
        if !installed { handler() }
        return installed ? identifier : nil
    }

    func removeEndHandler(_ token: UUID) {
        _ = lock.withLock { endHandlers.removeValue(forKey: token) }
    }

    func stop() { end() }

    func end() {
        let waiting = lock.withLock { () -> [@Sendable () -> Void] in
            guard !ended else { return [] }
            ended = true
            handlers.removeAll()
            defer { endHandlers.removeAll() }
            return Array(endHandlers.values)
        }
        for handler in waiting { handler() }
    }

    /// Turns one buffer from ScreenCaptureKit into a frame and hands it to the listeners.
    func receive(_ sampleBuffer: CMSampleBuffer) {
        let listeners = lock.withLock { Array(handlers.values) }
        guard !listeners.isEmpty, let samples = Self.monoSamples(from: sampleBuffer),
            let frame = try? RTCPCMFrame(
                samples: samples,
                sampleRate: Int(Self.settings.sampleRate),
                channelCount: Self.settings.channelCount
            )
        else { return }
        let time = CMTimeConvertScale(
            CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            timescale: CMTimeScale(frame.sampleRate),
            method: .default
        )
        let raw = RTCTrackRawFrame.audio(frame, timestamp: UInt32(truncatingIfNeeded: time.value))
        for listener in listeners { listener(raw) }
    }

    /// The buffer's samples as one channel of 16-bit values. ScreenCaptureKit delivers 32-bit floats,
    /// one buffer per channel or all channels in turn; the channels are averaged.
    static func monoSamples(from sampleBuffer: CMSampleBuffer) -> [Int16]? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0
        else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(format.mChannelsPerFrame)
        guard frames > 0 else { return [] }
        var mixed = [Float](repeating: 0, count: frames)
        let read: ()? = try? sampleBuffer.withAudioBufferList { list, _ in
            let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            for (index, buffer) in list.enumerated() {
                guard let data = buffer.mData else { continue }
                let values = data.assumingMemoryBound(to: Float.self)
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                if planar {
                    guard index < channels else { continue }
                    for frame in 0..<min(frames, count) { mixed[frame] += values[frame] }
                } else {
                    for frame in 0..<min(frames, count / channels) {
                        for channel in 0..<channels { mixed[frame] += values[frame * channels + channel] }
                    }
                }
            }
        }
        guard read != nil else { return nil }
        let scale = Float(Int16.max) / Float(channels)
        return mixed.map { Int16(max(-32768, min(32767, ($0 * scale).rounded()))) }
    }
}
