import DOM
import Foundation
import JavaScript
import Synchronization
import WebRTC

/// The rendering graph behind one BaseAudioContext. Script edits it on the
/// document thread, and live rendering advances it under the same lock.
class ScriptAudioGraph: @unchecked Sendable {
    let identifier = UUID()
    let sampleRate: Double
    private let graphLock = NSLock()
    private var graph: AudioGraph

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        graph = AudioGraph(sampleRate: sampleRate)
    }

    /// The body must not release a node handle, whose teardown takes the lock.
    final func withGraph<Result>(_ body: (inout AudioGraph) throws -> Result) rethrows -> Result {
        try graphLock.withLock { try body(&graph) }
    }

    final var currentTime: Double {
        synchronize()
        return withGraph { $0.currentTime }
    }

    /// Bring a graph that nobody is rendering up to the present, before script
    /// reads or edits it. Must not be called from within `withGraph`.
    func synchronize() {}

    /// Stop rendering for good. Nothing is delivered afterwards.
    func close() {}
}

/// Keeps one graph node available to script. Dropping the handle lets the
/// graph discard the node as soon as nothing audible depends on it.
class ScriptAudioNode: @unchecked Sendable {
    let graph: ScriptAudioGraph
    let id: AudioGraph.NodeID

    init(
        _ processor: AudioGraph.Processor,
        in graph: ScriptAudioGraph,
        inputs: Int,
        channels: AudioGraph.Channels = .init(),
        params: [AudioGraph.Param] = []
    ) {
        self.graph = graph
        id = graph.withGraph { $0.add(processor, inputs: inputs, channels: channels, params: params) }
    }

    deinit { graph.withGraph { $0.release(id) } }

    final func connect(to node: ScriptAudioNode, output: Int = 0, input: Int = 0) {
        graph.withGraph { $0.connect(.init(node: id, index: output), to: node.id, input: input) }
    }
}

final class ScriptWebAudioOscillator: ScriptAudioNode, @unchecked Sendable {
    init(context: ScriptAudioGraph, waveform: AudioWaveform = .sine) {
        let nyquist = Float(context.sampleRate / 2)
        super.init(
            .oscillator(AudioOscillator(waveform: waveform)),
            in: context,
            inputs: 0,
            params: [
                .init(default: 440, range: -nyquist...nyquist, isCompound: true),
                .init(default: 0, range: -153_600...153_600, isCompound: true),
            ]
        )
    }

    func setPeriodicWave(_ wave: AudioPeriodicWave) {
        graph.withGraph { $0.setWaveform(.custom(wave), of: id) }
    }

    func start(at time: Double = 0) throws {
        try graph.withGraph { graph in
            guard !graph.isStarted(id) else {
                throw JSHostException("InvalidStateError", "The source has already started")
            }
            graph.start(id, at: time)
        }
    }
}

/// Web Audio 1.1 `AudioContextOptions.latencyHint` value.
enum AudioLatencyHint: Sendable, Equatable {
    case interactive
    case balanced
    case playback
    case seconds(Double)

    /// Computes processing latency (`baseLatency`, in seconds) for `sampleRate`.
    /// Quantized to whole render quanta (`AudioGraph.quantum` = 128 frames) and
    /// bounded to `[1 quantum, 1 second]` to match the audio subsystem's buffering range.
    func baseLatency(sampleRate: Double) -> Double {
        let quantum = Double(AudioGraph.quantum)
        let quantumDuration = quantum / sampleRate
        switch self {
        case .interactive:
            return (quantum * 2) / sampleRate
        case .balanced:
            return (quantum * 4) / sampleRate
        case .playback:
            return (quantum * 16) / sampleRate
        case .seconds(let requested):
            let maxQuanta = max(1, (sampleRate / quantum).rounded(.down))
            let requestedQuanta = (requested * sampleRate / quantum).rounded(.up)
            let quanta = min(max(1, requestedQuanta), maxQuanta)
            return quanta * quantumDuration
        }
    }
}

/// W3C Web Audio 1.1 §1.3 `AudioSinkType` enum.
enum AudioSinkType: String, Sendable, Equatable {
    case none
}

/// W3C Web Audio 1.1 §1.3 selected output sink for a live `AudioContext`.
enum AudioContextSink: Sendable, Equatable {
    case defaultOutput
    case device(id: String, routingID: String)
    case none

    var isNone: Bool {
        if case .none = self { return true }
        return false
    }

    var deviceID: String? {
        switch self {
        case .defaultOutput: ""
        case .device(let id, _): id
        case .none: nil
        }
    }

    var routingID: String? {
        if case .device(_, let routingID) = self { return routingID }
        return nil
    }
}

/// Correlated timestamps returned by `AudioContext.getOutputTimestamp()`.
struct AudioOutputTimestamp: Sendable, Equatable {
    let contextTime: Double
    let performanceTime: Double
}

/// The live graph of an AudioContext. Its default destination is mixed into a
/// document-owned speaker output after user activation. MediaStream destinations
/// being read are rendered in step with their stream.
///
/// Only a playing source, an effect that rings or a stream needs the timer. Without any,
/// time passes without any work until script looks at the graph.
///
/// The render cadence is ten milliseconds, which is the native frame duration
/// accepted by the RTP audio packetizer at the stream sample rate.
final class ScriptWebAudioContext: ScriptAudioGraph, @unchecked Sendable {
    /// The rate of every MediaStream destination, whatever the context rate is.
    static let sampleRate = 48_000
    static let framesPerRender = 480

    enum Change: Sendable {
        case state
        case ended([AudioGraph.NodeID])
    }

    private struct WeakDestination { weak var source: ScriptWebAudioDestinationSource? }

    private struct PendingOutput {
        let channelCount: Int
        var channels: [[Float]]
    }

    private let lock = NSLock()
    private let automaticallyRenders: Bool
    let latencyHint: AudioLatencyHint
    let baseLatency: Double
    let outputLatency: Double = 0
    private var currentSink: AudioContextSink
    private let performanceClock: PerformanceClock
    private var observer: (@Sendable (Change) -> Void)?
    private var destinations: [WeakDestination] = []
    private weak var documentAudio: DocumentAudio?
    private weak var speakerOutput: (any DocumentWebAudioOutput)?
    private var defaultDestination: AudioGraph.NodeID?
    private var mediaElements = NSHashTable<Node>.weakObjects()
    private var timer: DispatchSourceTimer?
    private var timestamp: UInt32 = 0
    private var isClosed = false
    private var isSuspended = false
    /// The context was allowed to start, with or without a stream consumer.
    private var isStarted = false
    /// Starting a silent context is permitted without a user gesture, but
    /// switching that context back to a speaker must not make it audible.
    private var speakerAuthorized = false
    private var hasStartedOutput = false
    private var lastOutputTimestamp = AudioOutputTimestamp(contextTime: 0, performanceTime: 0)
    private var reported = (isRunning: false, isBusy: false)
    /// Where a graph without an output consumer began to follow the clock. It
    /// stands still during system sleep, as an audio device does.
    private var anchor: (time: SuspendingClock.Instant, frame: Int)?
    /// Rendered samples per target, all `pendingCount` frames long.
    private var pending: [AudioGraph.NodeID: PendingOutput] = [:]
    private var pendingCount = 0
    /// Where the next stream frame falls within the pending samples.
    private var position = 0.0

    init(
        automaticallyRenders: Bool = true,
        sampleRate: Double = Double(ScriptWebAudioContext.sampleRate),
        latencyHint: AudioLatencyHint = .interactive,
        sink: AudioContextSink = .defaultOutput,
        performanceClock: PerformanceClock = PerformanceClock()
    ) {
        self.automaticallyRenders = automaticallyRenders
        self.latencyHint = latencyHint
        self.baseLatency = latencyHint.baseLatency(sampleRate: sampleRate)
        self.currentSink = sink
        self.performanceClock = performanceClock
        super.init(sampleRate: sampleRate)
    }

    deinit {
        timer?.setEventHandler {}
        timer?.cancel()
    }

    var sink: AudioContextSink { lock.withLock { currentSink } }

    func setSink(_ sink: AudioContextSink) throws {
        let previous = lock.withLock { currentSink }
        guard previous != sink else { return }
        if sink.isNone {
            let output = lock.withLock { () -> (any DocumentWebAudioOutput)? in
                currentSink = sink
                defer { speakerOutput = nil }
                return speakerOutput
            }
            if let output { documentAudio?.detachLiveOutput(output) }
        } else {
            let output = try makeSpeaker(for: sink)
            lock.withLock {
                currentSink = sink
                speakerOutput = output
            }
        }
        updateRendering()
    }

    /// Give the context's default destination its document-owned native
    /// output. It is attached before activation so tab mute applies from the
    /// first rendered frame, but cannot start the context by itself.
    func setDefaultDestination(_ destination: ScriptAudioNode, documentAudio: DocumentAudio) {
        let sink = lock.withLock { () -> AudioContextSink in
            self.documentAudio = documentAudio
            defaultDestination = destination.id
            return currentSink
        }
        guard !sink.isNone else { return }
        if let output = try? makeSpeaker(for: sink) {
            lock.withLock { speakerOutput = output }
        }
    }

    var currentState: String {
        lock.withLock { isClosed ? "closed" : isRunning ? "running" : "suspended" }
    }

    /// Something other than the passing of time can still reach script or a stream.
    var isBusy: Bool { lock.withLock { hasWork } }

    /// The timer runs. An idle context has none.
    var isRendering: Bool { lock.withLock { timer != nil } }

    /// Requires the lock.
    private var isRunning: Bool { !isClosed && !isSuspended && (isStarted || hasConsumer) }

    /// Requires the lock.
    private var hasConsumer: Bool { destinations.contains { $0.source?.hasHandlers == true } }

    /// A MediaStream consumer can render without user activation. The speaker
    /// is deliberately stricter, since attaching a stream or changing from a
    /// silent sink must not make sound without a gesture.
    private var hasSpeaker: Bool {
        isStarted && speakerAuthorized && !currentSink.isNone && defaultDestination != nil
            && speakerOutput != nil
    }

    /// Requires the lock.
    private var hasWork: Bool {
        isRunning && (hasConsumer || hasAudibleSpeakerTail || withGraph { $0.isSounding })
    }

    /// Requires the lock. A lone residual sample still needs a final output
    /// block when it is audible at a fractional context rate.
    private var hasAudibleSpeakerTail: Bool {
        guard hasSpeaker, let destination = defaultDestination, let pending = pending[destination] else {
            return false
        }
        return pending.channels.contains { samples in samples.contains { $0 != 0 } }
    }

    private func makeSpeaker(for sink: AudioContextSink) throws -> any DocumentWebAudioOutput {
        let (documentAudio, existing, destination) = lock.withLock {
            (documentAudio, speakerOutput, defaultDestination)
        }
        guard destination != nil else { throw ScriptAudioOutputError.notReadable }
        let output = existing ?? documentAudio?.makeWebAudioLiveOutput()
        guard let output else { throw ScriptAudioOutputError.notReadable }
        do {
            try output.setOutputDevice(sink.routingID)
            return output
        } catch {
            if existing == nil { documentAudio?.detachLiveOutput(output) }
            throw error
        }
    }

    /// Changes arrive on whichever thread caused them.
    func observe(_ observer: @escaping @Sendable (Change) -> Void) {
        lock.withLock { self.observer = observer }
    }

    func makeDestination() -> ScriptWebAudioDestinationSource {
        let destination = ScriptWebAudioDestinationSource(context: self)
        lock.withLock {
            destinations.removeAll { $0.source == nil }
            destinations.append(WeakDestination(source: destination))
        }
        return destination
    }

    func hasMediaElement(_ node: Node) -> Bool {
        lock.withLock { mediaElements.contains(node) }
    }

    func claimMediaElement(_ node: Node) -> Bool {
        lock.withLock {
            guard !mediaElements.contains(node) else { return false }
            mediaElements.add(node)
            return true
        }
    }

    /// The caller has checked that the context is allowed to start.
    func start(allowsSpeakerOutput: Bool = true) {
        lock.withLock {
            isStarted = true
            speakerAuthorized = speakerAuthorized || allowsSpeakerOutput
        }
        updateRendering()
    }

    func setSuspended(_ value: Bool) {
        let output = lock.withLock { () -> (any DocumentWebAudioOutput)? in
            isSuspended = value
            return value ? speakerOutput : nil
        }
        // Preserve frames already accepted by the device, but stop its native
        // graph once they drain. A later resume can configure it again.
        output?.finish()
        updateRendering()
    }

    override func close() {
        let output = lock.withLock {
            () -> ((any DocumentWebAudioOutput)?, [ScriptWebAudioDestinationSource]) in
            guard !isClosed else { return (nil, []) }
            isClosed = true
            let output = speakerOutput
            speakerOutput = nil
            defer { destinations = [] }
            return (output, destinations.compactMap(\.source))
        }
        output.1.forEach { $0.suspendOutput() }
        if let output = output.0 { documentAudio?.detachLiveOutput(output) }
        updateRendering()
    }

    func updateRendering() {
        let (stopped, notify) = lock.withLock { () -> (DispatchSourceTimer?, (@Sendable (Change) -> Void)?) in
            skipIdleTime()
            let current = (isRunning: isRunning, isBusy: hasWork)
            if current.isRunning {
                hasStartedOutput = true
            } else if reported.isRunning, !isClosed {
                lastOutputTimestamp = sampledTimestampLocked()
            }
            if !current.isRunning || hasConsumer || (hasSpeaker && current.isBusy) {
                anchor = nil
            } else if anchor == nil {
                anchor = (.now, withGraph { $0.frame })
                pending = [:]
                pendingCount = 0
                position = 0
            }
            var stopped: DispatchSourceTimer?
            if current.isBusy, automaticallyRenders, timer == nil {
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
                timer.schedule(deadline: .now(), repeating: .milliseconds(10))
                timer.setEventHandler { [weak self] in
                    self?.render(ticks: timer.data)
                }
                self.timer = timer
                timer.resume()
            } else if !current.isBusy {
                stopped = timer
                timer = nil
            }
            defer { reported = current }
            return (stopped, current == reported ? nil : observer)
        }
        stopped?.setEventHandler {}
        stopped?.cancel()
        notify?(.state)
    }

    override func synchronize() { lock.withLock { skipIdleTime() } }

    func outputTimestamp() -> AudioOutputTimestamp {
        lock.withLock {
            guard !isClosed, hasStartedOutput else {
                return AudioOutputTimestamp(contextTime: 0, performanceTime: 0)
            }
            if isRunning {
                skipIdleTime()
                lastOutputTimestamp = sampledTimestampLocked()
            }
            return lastOutputTimestamp
        }
    }

    /// Requires the lock.
    private func sampledTimestampLocked() -> AudioOutputTimestamp {
        let current = withGraph { $0.currentTime }
        let contextTime = max(lastOutputTimestamp.contextTime, max(0, current - outputLatency))
        let performanceTime = max(lastOutputTimestamp.performanceTime, performanceClock.currentTime)
        return AudioOutputTimestamp(contextTime: contextTime, performanceTime: performanceTime)
    }

    /// Requires the lock.
    private func skipIdleTime() {
        guard let anchor, timer == nil else { return }
        let target = frame(at: .now, from: anchor)
        withGraph { graph in
            if !graph.isSounding { graph.skip(to: target) }
        }
    }

    private func frame(
        at time: SuspendingClock.Instant,
        from anchor: (time: SuspendingClock.Instant, frame: Int)
    ) -> Int {
        anchor.frame + Int((time - anchor.time) / .seconds(1) * sampleRate)
    }

    /// Requires the lock. Returns the sources that finished.
    private func renderSilently() -> [AudioGraph.NodeID]? {
        guard !hasConsumer, !hasSpeaker, let anchor else { return nil }
        let now = SuspendingClock.now
        let target = frame(at: now, from: anchor)
        return withGraph { graph in
            // A graph too heavy to keep up falls behind, as it would on a
            // device. Catching up without a bound would hold the lock forever.
            let limit = min(target, graph.frame + Int(sampleRate / 20))
            var ended: [AudioGraph.NodeID] = []
            while graph.isSounding, graph.frame + AudioGraph.quantum <= limit { ended += graph.render() }
            if limit < target { self.anchor = (now, graph.frame) }
            return ended
        }
    }

    /// Dispatch may coalesce timer events while a processor is running.
    /// Each tick owes a stream consumer ten milliseconds with its own RTP
    /// timestamp. Silent graphs already use elapsed time and speakers pull
    /// from their own queue, so only catch up while a stream is being read.
    func render(ticks: UInt = 1) {
        for tick in 0..<ticks {
            if tick > 0, !lock.withLock({ isRunning && hasConsumer }) { return }
            renderBlock()
        }
    }

    private func renderBlock() {
        if let ended = lock.withLock({ renderSilently() }) {
            if !ended.isEmpty { lock.withLock { observer }?(.ended(ended)) }
            if !isBusy { updateRendering() }
            return
        }
        guard let work = lock.withLock({ renderFrames() }) else {
            updateRendering()
            return
        }
        for (source, samples) in work.output {
            guard
                let pcm = try? RTCPCMFrame(samples: samples, sampleRate: Self.sampleRate, channelCount: 1)
            else { continue }
            source.deliver(.audio(pcm, timestamp: work.timestamp))
        }
        if let speaker = work.speaker {
            speaker.output.enqueue(
                samples: speaker.samples,
                sampleRate: speaker.sampleRate,
                channelCount: speaker.channelCount
            )
        }
        if let speaker = work.speaker {
            let finishAfterEnqueue = work.finishesSpeaker || lock.withLock { isSuspended || isClosed }
            if finishAfterEnqueue { speaker.output.finish() }
        }
        if !work.ended.isEmpty { lock.withLock { observer }?(.ended(work.ended)) }
        if work.finishesSpeaker { updateRendering() }
    }

    private struct Work {
        var output: [(ScriptWebAudioDestinationSource, [Int16])]
        var speaker:
            (
                output: any DocumentWebAudioOutput, samples: [Float], sampleRate: Double, channelCount: Int
            )?
        var timestamp: UInt32
        var ended: [AudioGraph.NodeID]
        var finishesSpeaker: Bool
    }

    /// Requires the lock.
    private func renderFrames() -> Work? {
        guard !isClosed, !isSuspended, hasWork else { return nil }
        let sources = destinations.compactMap(\.source).filter(\.hasHandlers)
        let graphSounds = withGraph { $0.isSounding }
        let activeSpeaker: (any DocumentWebAudioOutput)? = hasSpeaker ? speakerOutput : nil
        let speaker: (any DocumentWebAudioOutput)? =
            graphSounds || hasAudibleSpeakerTail ? activeSpeaker : nil
        let speakerID = speaker.flatMap { _ in defaultDestination }
        guard !sources.isEmpty || speakerID != nil else { return nil }
        let targets =
            sources.map { (id: $0.id, channelCount: 1) }
            + (speakerID.map { [(id: $0, channelCount: 2)] } ?? [])
        let identifiers = Set(targets.map(\.id))
        let step = sampleRate / Double(Self.sampleRate)
        let end = position + Double(Self.framesPerRender) * step
        // Interpolating the last frame also reads the sample after it.
        let needed = max(Int((end - step).rounded(.up)) + 1, Int(end))
        pending = pending.filter { identifiers.contains($0.key) }
        for target in targets where pending[target.id] == nil {
            pending[target.id] = PendingOutput(
                channelCount: target.channelCount,
                channels: Array(
                    repeating: [Float](repeating: 0, count: pendingCount),
                    count: target.channelCount
                )
            )
        }
        var ended: [AudioGraph.NodeID] = []
        withGraph { graph in
            while pendingCount < needed {
                guard graph.isSounding || hasConsumer else {
                    for target in targets {
                        var output = pending[target.id]!
                        for channel in output.channels.indices {
                            output.channels[channel] += [Float](
                                repeating: 0,
                                count: needed - pendingCount
                            )
                        }
                        pending[target.id] = output
                    }
                    pendingCount = needed
                    break
                }
                ended += graph.render()
                for target in targets {
                    var bus = AudioBus(channelCount: target.channelCount)
                    bus.add(graph.output(of: target.id), interpretation: .speakers)
                    var output = pending[target.id]!
                    for channel in 0..<target.channelCount {
                        output.channels[channel] += bus.channel(channel)
                    }
                    pending[target.id] = output
                }
                pendingCount += AudioGraph.quantum
            }
        }
        func sample(_ samples: [Float], at frame: Int) -> Float {
            let place = position + Double(frame) * step
            let index = Int(place)
            let fraction = Float(place - Double(index))
            let first = samples[index]
            return fraction == 0 ? first : first + (samples[index + 1] - first) * fraction
        }

        let output = sources.map { source in
            let samples = pending[source.id]!.channels[0]
            return (
                source,
                (0..<Self.framesPerRender).map { frame -> Int16 in
                    let value = sample(samples, at: frame)
                    guard !value.isNaN else { return 0 }
                    return Int16(clamping: Int((min(max(value, -1), 1) * Float(Int16.max)).rounded()))
                }
            )
        }
        let speakerWork:
            (
                output: any DocumentWebAudioOutput, samples: [Float], sampleRate: Double, channelCount: Int
            )? = speaker.flatMap { output in
                guard let speakerID, let pending = pending[speakerID] else { return nil }
                var samples = [Float]()
                samples.reserveCapacity(Self.framesPerRender * pending.channelCount)
                for frame in 0..<Self.framesPerRender {
                    for channel in 0..<pending.channelCount {
                        samples.append(min(max(sample(pending.channels[channel], at: frame), -1), 1))
                    }
                }
                return (
                    output: output,
                    samples: samples,
                    sampleRate: Double(Self.sampleRate),
                    channelCount: pending.channelCount
                )
            }
        let consumed = Int(end)
        for id in identifiers {
            var output = pending[id]!
            for channel in output.channels.indices { output.channels[channel].removeFirst(consumed) }
            pending[id] = output
        }
        pendingCount -= consumed
        position = end - Double(consumed)
        let endedGraph = withGraph { !$0.isSounding }
        let hasAudibleSpeakerTail =
            speakerID.map { id in
                pending[id]?.channels.contains { samples in samples.contains { $0 != 0 } } == true
            } ?? false
        if speakerWork != nil, !hasConsumer, endedGraph, !hasAudibleSpeakerTail {
            pending = [:]
            pendingCount = 0
            position = 0
        }
        defer { timestamp &+= UInt32(Self.framesPerRender) }
        return Work(
            output: output,
            speaker: speakerWork,
            timestamp: timestamp,
            ended: ended,
            finishesSpeaker: speakerWork != nil && endedGraph && !hasAudibleSpeakerTail
        )
    }
}

/// Feeds a MediaStream track from a graph node. The track keeps the source,
/// and with it the context, for as long as it can still be read.
final class ScriptWebAudioDestinationSource: ScriptAudioNode, ScriptMediaRawFrameSource, @unchecked Sendable {
    private let context: ScriptWebAudioContext
    private let lock = NSLock()
    private var handlers: [UUID: (RTCTrackRawFrame) -> Void] = [:]
    private var outputSuspended = false
    private var stopped = false

    fileprivate init(context: ScriptWebAudioContext) {
        self.context = context
        super.init(.destination, in: context, inputs: 1, channels: .init(count: 2, mode: .explicit))
    }

    var audioSettings: ScriptAudioSettings? {
        .init(
            sampleRate: Double(ScriptWebAudioContext.sampleRate),
            sampleSize: Int(MemoryLayout<Int16>.size * 8),
            channelCount: 1,
            latency: Double(ScriptWebAudioContext.framesPerRender) / Double(ScriptWebAudioContext.sampleRate)
        )
    }

    var hasHandlers: Bool { lock.withLock { !handlers.isEmpty && !outputSuspended && !stopped } }

    func addRawFrameHandler(_ handler: @escaping (RTCTrackRawFrame) -> Void) -> UUID {
        let identifier = UUID()
        lock.withLock { handlers[identifier] = handler }
        context.updateRendering()
        return identifier
    }

    func removeRawFrameHandler(_ identifier: UUID) {
        _ = lock.withLock { handlers.removeValue(forKey: identifier) }
        context.updateRendering()
    }

    fileprivate func deliver(_ frame: RTCTrackRawFrame) {
        let handlers = lock.withLock { stopped || outputSuspended ? [] : Array(handlers.values) }
        handlers.forEach { $0(frame) }
    }

    fileprivate func suspendOutput() { lock.withLock { outputSuspended = true } }

    func stop() {
        let didStop = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            handlers.removeAll()
            return true
        }
        if didStop { context.updateRendering() }
    }
}

/// Lock-protected planar float queue bridging raw PCM callbacks into the audio render thread.
final class AudioPCMQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleRate = ScriptWebAudioContext.sampleRate
    private var channels: [[Float]] = []
    private var position = 0.0

    var hasSamples: Bool { lock.withLock { (channels.first?.count ?? 0) > 0 } }

    func enqueue(_ frame: RTCTrackRawFrame) {
        guard case .audio(let pcm, _) = frame, pcm.frameCount > 0 else { return }
        let frameCount = pcm.frameCount
        let channelCount = pcm.channelCount
        let rate = pcm.sampleRate
        lock.withLock {
            if channels.count != channelCount || sampleRate != rate {
                sampleRate = rate
                channels = Array(repeating: [], count: channelCount)
                position = 0
            }
            for ch in 0..<channelCount { channels[ch].reserveCapacity(channels[ch].count + frameCount) }
            for i in 0..<frameCount {
                let base = i * channelCount
                for ch in 0..<channelCount {
                    channels[ch].append(Float(pcm.samples[base + ch]) / 32768.0)
                }
            }
            // Cap buffered audio at one second so an undrained queue cannot grow without bound.
            let maxFrames = max(rate, AudioGraph.quantum * 8)
            let available = channels[0].count
            if available > maxFrames {
                let drop = available - maxFrames
                for ch in 0..<channelCount { channels[ch].removeFirst(drop) }
                position = max(0, position - Double(drop))
            }
        }
    }

    func pull(targetSampleRate: Double) -> AudioBus {
        lock.withLock {
            guard let available = channels.first?.count, available > 0, targetSampleRate > 0 else {
                return .silence
            }
            let channelCount = channels.count
            var bus = AudioBus(channelCount: channelCount)
            if Double(sampleRate) == targetSampleRate && position == 0 {
                let count = min(AudioGraph.quantum, available)
                for ch in 0..<channelCount {
                    let start = ch * AudioGraph.quantum
                    bus.samples.replaceSubrange(start..<start + count, with: channels[ch][0..<count])
                    channels[ch].removeFirst(count)
                }
                return bus
            }
            let step = Double(sampleRate) / targetSampleRate
            for i in 0..<AudioGraph.quantum {
                let index = Int(position)
                guard index < available else { break }
                let fraction = Float(position - Double(index))
                for ch in 0..<channelCount {
                    let first = channels[ch][index]
                    let second = index + 1 < available ? channels[ch][index + 1] : first
                    bus[ch, i] = first + (second - first) * fraction
                }
                position += step
            }
            let consumed = min(available, Int(position))
            if consumed > 0 {
                for ch in 0..<channelCount { channels[ch].removeFirst(consumed) }
                position -= Double(consumed)
            }
            if channels[0].isEmpty { position = 0 }
            return bus
        }
    }

    func clear() {
        lock.withLock {
            channels.removeAll()
            position = 0
        }
    }
}

private struct MediaStreamPCMProcessor: AudioEffect {
    let queue: AudioPCMQueue

    var isRinging: Bool { queue.hasSamples }

    mutating func process(_ input: AudioBus, in block: AudioBlock) -> AudioBus {
        queue.pull(targetSampleRate: block.sampleRate)
    }
}

/// Pulls PCM frames from a MediaStreamTrack into a live AudioContext graph node.
final class ScriptWebAudioMediaSource: ScriptAudioNode, @unchecked Sendable {
    private let lock = NSLock()
    private var track: ScriptMediaTrack?
    private let queue: AudioPCMQueue

    init(track: ScriptMediaTrack, in context: ScriptWebAudioContext) {
        let queue = AudioPCMQueue()
        self.track = track
        self.queue = queue
        super.init(
            .effect(MediaStreamPCMProcessor(queue: queue)),
            in: context,
            inputs: 0,
            channels: .init(count: 2, mode: .max)
        )
        track.addPresentationFrameHandler(for: queue) { [weak queue] frame in
            queue?.enqueue(frame)
        }
    }

    deinit { detach() }

    func detach() {
        let removed = lock.withLock { () -> ScriptMediaTrack? in
            defer { track = nil }
            return track
        }
        removed?.removePresentationFrameHandler(for: queue)
        queue.clear()
    }
}

/// The graph of an OfflineAudioContext, rendered once and as fast as possible.
final class ScriptOfflineAudioGraph: ScriptAudioGraph, @unchecked Sendable {
    struct Result: Sendable {
        let channels: [[Float]]
        /// Sources in the order in which they finished.
        let ended: [AudioGraph.NodeID]
        fileprivate let graph: AudioGraph
    }

    enum Outcome: Sendable {
        case completed(Result)
        case suspended(frame: Int, ended: [AudioGraph.NodeID], graph: AudioGraph)
    }

    let channelCount: Int
    let length: Int
    private let isCancelled = Atomic(false)
    private let renderLock = NSLock()
    private var suspendFrames = Set<Int>()
    private var savedChannels: [[Float]]?
    private var lastRenderedFrame = -1

    init(channelCount: Int, length: Int, sampleRate: Double) {
        self.channelCount = channelCount
        self.length = length
        super.init(sampleRate: sampleRate)
    }

    override func close() { isCancelled.store(true, ordering: .relaxed) }

    /// Schedules a suspension at a render-quantum-aligned frame.
    /// Returns `false` if that frame is already scheduled or already rendered.
    func scheduleSuspend(frame: Int) -> Bool {
        renderLock.withLock {
            if frame <= lastRenderedFrame || suspendFrames.contains(frame) { return false }
            suspendFrames.insert(frame)
            return true
        }
    }

    /// Renders the graph from its current frame until completion or the next
    /// scheduled suspend quantum. Later edits only reach the graph after a resume.
    func render(_ destination: AudioGraph.NodeID, completion: @escaping @Sendable (Outcome) -> Void) {
        let snapshot = withGraph { $0 }
        let initialChannels = renderLock.withLock { () -> [[Float]]? in
            defer { savedChannels = nil }
            return savedChannels
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var graph = snapshot
            var channels =
                initialChannels
                ?? Array(repeating: [Float](repeating: 0, count: length), count: channelCount)
            var ended: [AudioGraph.NodeID] = []
            while graph.frame < length {
                guard !isCancelled.load(ordering: .relaxed) else { return }
                let start = graph.frame
                let shouldSuspend = renderLock.withLock { () -> Bool in
                    if suspendFrames.remove(start) != nil {
                        savedChannels = channels
                        lastRenderedFrame = start
                        return true
                    }
                    return false
                }
                if shouldSuspend {
                    completion(.suspended(frame: start, ended: ended, graph: graph))
                    return
                }
                ended += graph.render()
                let output = graph.output(of: destination)
                if output.isActive {
                    let count = min(AudioGraph.quantum, length - start)
                    for channel in channels.indices {
                        channels[channel].replaceSubrange(
                            start..<start + count,
                            with: output.channel(channel).prefix(count)
                        )
                    }
                }
                renderLock.withLock { lastRenderedFrame = start }
            }
            completion(.completed(Result(channels: channels, ended: ended, graph: graph)))
        }
    }

    func adopt(_ result: Result) { withGraph { $0.adoptProgress(of: result.graph) } }
    func adopt(progressFrom rendered: AudioGraph) { withGraph { $0.adoptProgress(of: rendered) } }
}
