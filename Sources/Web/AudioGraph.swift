import Foundation

/// One block of planar samples leaving a node. A node that is not actively
/// processing emits one silent channel, whatever its usual channel count.
struct AudioBus: Sendable {
    static let silence = AudioBus(channelCount: 1, samples: [Float](repeating: 0, count: AudioGraph.quantum))

    private(set) var channelCount: Int
    /// Channels one after another, `AudioGraph.quantum` samples each.
    var samples: [Float]
    var isActive = false

    private init(channelCount: Int, samples: [Float]) {
        self.channelCount = channelCount
        self.samples = samples
    }

    init(channelCount: Int) {
        self.channelCount = channelCount
        samples = [Float](repeating: 0, count: channelCount * AudioGraph.quantum)
        isActive = true
    }

    func channel(_ index: Int) -> ArraySlice<Float> {
        samples[index * AudioGraph.quantum..<(index + 1) * AudioGraph.quantum]
    }

    /// Add another bus after mixing it to this bus's channel count.
    mutating func add(_ other: AudioBus, interpretation: AudioGraph.ChannelInterpretation) {
        let routes = Self.routes(from: other.channelCount, to: channelCount, interpretation)
        samples.withUnsafeMutableBufferPointer { output in
            other.samples.withUnsafeBufferPointer { input in
                for route in routes {
                    let target = route.output * AudioGraph.quantum
                    let source = route.input * AudioGraph.quantum
                    for index in 0..<AudioGraph.quantum {
                        output[target + index] += input[source + index] * route.gain
                    }
                }
            }
        }
    }

    private typealias Route = (output: Int, input: Int, gain: Float)

    /// The standard's speaker layouts. Every other pairing mixes discretely.
    private static func routes(
        from inputs: Int,
        to outputs: Int,
        _ interpretation: AudioGraph.ChannelInterpretation
    ) -> [Route] {
        let discrete = (0..<min(inputs, outputs)).map { Route($0, $0, 1) }
        guard interpretation == .speakers, inputs != outputs else { return discrete }
        let half = Float(0.5).squareRoot()
        switch (inputs, outputs) {
        case (1, 2), (1, 4): return [(0, 0, 1), (1, 0, 1)]
        case (1, 6): return [(2, 0, 1)]
        case (4, 6): return [(0, 0, 1), (1, 1, 1), (4, 2, 1), (5, 3, 1)]
        case (2, 1): return [(0, 0, 0.5), (0, 1, 0.5)]
        case (4, 1): return (0..<4).map { (0, $0, 0.25) }
        case (6, 1): return [(0, 0, half), (0, 1, half), (0, 2, 1), (0, 4, 0.5), (0, 5, 0.5)]
        case (4, 2): return [(0, 0, 0.5), (0, 2, 0.5), (1, 1, 0.5), (1, 3, 0.5)]
        case (6, 2): return [(0, 0, 1), (0, 2, half), (0, 4, half), (1, 1, 1), (1, 2, half), (1, 5, half)]
        case (6, 4): return [(0, 0, 1), (0, 2, half), (1, 1, 1), (1, 2, half), (2, 4, 1), (3, 5, 1)]
        default: return discrete
        }
    }
}

/// The start and stop times shared by every scheduled source.
struct AudioSchedule: Sendable {
    fileprivate(set) var start: Double?
    fileprivate(set) var stop = Double.infinity
    fileprivate(set) var isFinished = false

    fileprivate var isPlaying: Bool { start != nil && !isFinished }

    /// Seconds to frames. A time computed from a frame number can miss it by
    /// a rounding error, which must not delay the source by a whole frame.
    fileprivate static func position(_ time: Double, _ sampleRate: Double) -> Double {
        let position = time * sampleRate
        let nearest = position.rounded()
        return abs(position - nearest) < 1e-6 ? nearest : position
    }

    /// The offsets within a block at which the source plays.
    fileprivate func offsets(from frame: Int, sampleRate: Double) -> Range<Int> {
        guard let start, !isFinished else { return 0..<0 }
        func offset(_ time: Double) -> Int {
            let offset = Self.position(time, sampleRate).rounded(.up) - Double(frame)
            return Int(min(max(offset, 0), Double(AudioGraph.quantum)))
        }
        let first = offset(start)
        return first..<max(first, offset(stop))
    }

    fileprivate mutating func finishIfStopped(by frame: Int, sampleRate: Double) {
        if start != nil, Self.position(stop, sampleRate) <= Double(frame) { isFinished = true }
    }
}

struct AudioOscillator: Sendable {
    var schedule = AudioSchedule()
    var waveform = AudioWaveform.sine
    /// Position within the period, in cycles.
    private var phase = 0.0
    private var hasBegun = false

    init(waveform: AudioWaveform = .sine) { self.waveform = waveform }

    fileprivate mutating func render(
        frequency: AudioGraph.Signal,
        detune: AudioGraph.Signal,
        frame: Int,
        sampleRate: Double
    ) -> AudioBus {
        let offsets = schedule.offsets(from: frame, sampleRate: sampleRate)
        guard let start = schedule.start, !offsets.isEmpty else { return .silence }
        let nyquist = sampleRate / 2
        var output = AudioBus(channelCount: 1)
        var table: [Float] = []
        var tableFrequency = Double.nan
        for offset in offsets {
            var rate = Double(frequency[offset])
            let cents = Double(detune[offset])
            if cents != 0 { rate *= exp2(cents / 1200) }
            rate = rate.isNaN ? 0 : min(max(rate, -nyquist), nyquist)
            if !hasBegun {
                hasBegun = true
                phase =
                    (Double(frame + offset) - AudioSchedule.position(start, sampleRate)) * rate / sampleRate
                phase -= phase.rounded(.down)
            }
            if abs(rate) >= nyquist {
                // Every partial is at or above the Nyquist frequency.
                output.samples[offset] = 0
            } else if waveform == .sine {
                output.samples[offset] = Float(sin(2 * .pi * phase))
            } else {
                if rate != tableFrequency {
                    table = waveform.table(frequency: rate, sampleRate: sampleRate)
                    tableFrequency = rate
                }
                output.samples[offset] = AudioWaveform.sample(table, at: phase)
            }
            phase += rate / sampleRate
            phase -= phase.rounded(.down)
        }
        return output
    }
}

/// Immutable sample data acquired from an AudioBuffer.
struct AudioSampleData: Sendable {
    let channels: [[Float]]
    let sampleRate: Double
    var length: Int { channels.first?.count ?? 0 }
}

/// Implements the standard's playback algorithm with positions counted in
/// buffer frames, so an unmodified rate lands exactly on every sample.
struct AudioBufferPlayer: Sendable {
    var schedule = AudioSchedule()
    var data: AudioSampleData?
    var loops = false
    var loopStart = 0.0
    var loopEnd = 0.0
    fileprivate(set) var offset = 0.0
    fileprivate(set) var duration = Double.infinity
    private var position = 0.0
    private var elapsed = 0.0
    private var hasBegun = false
    private var hasEnteredLoop = false

    fileprivate mutating func render(rate: Float, detune: Float, frame: Int, sampleRate: Double) -> AudioBus {
        let offsets = schedule.offsets(from: frame, sampleRate: sampleRate)
        guard let data, let start = schedule.start, !offsets.isEmpty else { return .silence }
        let length = Double(data.length)
        var step = Double(rate) * exp2(Double(detune) / 1200) * data.sampleRate / sampleRate
        if !step.isFinite { step = 0 }
        var loop = 0.0..<length
        if loops, loopStart >= 0, loopEnd > 0, loopStart < loopEnd {
            let first = min(AudioSchedule.position(loopStart, data.sampleRate), length)
            let last = min(AudioSchedule.position(loopEnd, data.sampleRate), length)
            if first < last { loop = first..<last }
        }
        if !loops { hasEnteredLoop = false }
        let limit = AudioSchedule.position(duration, data.sampleRate)
        var output = AudioBus(channelCount: data.channels.count)
        for index in offsets {
            if !hasBegun {
                begin(at: Double(frame + index), start: start, step: step, loop: loop, data, sampleRate)
            }
            guard elapsed < limit else {
                schedule.isFinished = true
                break
            }
            if loops, !loop.isEmpty { wrap(in: loop, step: step) }
            if position >= 0, position < length {
                for channel in data.channels.indices {
                    output.samples[channel * AudioGraph.quantum + index] = interpolate(
                        data.channels[channel],
                        loop: loop
                    )
                }
            } else if !loops, step >= 0 ? position >= length : position < 0 {
                schedule.isFinished = true
                break
            }
            position += step
            elapsed += abs(step)
        }
        if !loops, step > 0 ? position >= length : step < 0 && position < 0 { schedule.isFinished = true }
        if elapsed >= limit { schedule.isFinished = true }
        return output
    }

    private mutating func begin(
        at frame: Double,
        start: Double,
        step: Double,
        loop: Range<Double>,
        _ data: AudioSampleData,
        _ sampleRate: Double
    ) {
        hasBegun = true
        position = min(AudioSchedule.position(offset, data.sampleRate), Double(data.length))
        if loops {
            position = step >= 0 ? min(position, loop.upperBound) : max(position, loop.lowerBound)
        }
        // The first output frame can fall after the exact start time. A buffer
        // assigned later than that begins at the frame where it became available.
        let lag = frame - AudioSchedule.position(start, sampleRate)
        if lag < 1 {
            position += lag * step
            elapsed = lag * abs(step)
        }
    }

    private mutating func wrap(in loop: Range<Double>, step: Double) {
        if !hasEnteredLoop {
            let origin = data.map { AudioSchedule.position(offset, $0.sampleRate) } ?? 0
            hasEnteredLoop =
                origin < loop.upperBound ? position >= loop.lowerBound : position < loop.upperBound
            // Forward playback that starts past the loop end is moved to the end itself.
            if step >= 0, position >= loop.upperBound { hasEnteredLoop = true }
        }
        guard hasEnteredLoop, !loop.contains(position) else { return }
        let length = loop.upperBound - loop.lowerBound
        let distance = (position - loop.lowerBound).truncatingRemainder(dividingBy: length)
        position = loop.lowerBound + (distance < 0 ? distance + length : distance)
        // Adding the length back can round up to the excluded end.
        if position >= loop.upperBound { position = loop.lowerBound }
    }

    private func interpolate(_ samples: [Float], loop: Range<Double>) -> Float {
        let index = Int(position)
        let fraction = position - Double(index)
        let lower = samples[index]
        guard fraction > 0 else { return lower }
        let next: Float
        if hasEnteredLoop, Double(index + 1) >= loop.upperBound {
            next = samples[Int(loop.lowerBound)]
        } else if index + 1 < samples.count {
            next = samples[index + 1]
        } else {
            // Continue the slope past the last frame, so buffers that split
            // one signal join without a step.
            next = index > 0 ? 2 * lower - samples[index - 1] : lower
        }
        return Float(Double(lower) + (Double(next) - Double(lower)) * fraction)
    }
}

/// A Web Audio rendering graph as a value. An offline render advances a copy
/// off the document thread while script keeps its own. A live context
/// advances the one it shares with script under a lock.
struct AudioGraph: Sendable {
    /// Frames per render quantum.
    static let quantum = 128

    enum ChannelCountMode: String, Sendable {
        case max
        case clampedMax = "clamped-max"
        case explicit
    }

    enum ChannelInterpretation: String, Sendable { case speakers, discrete }

    struct NodeID: Hashable, Sendable { fileprivate let value: Int }

    struct ParamID: Hashable, Sendable {
        let node: NodeID
        let index: Int
    }

    struct Channels: Sendable {
        var count = 2
        var mode = ChannelCountMode.max
        var interpretation = ChannelInterpretation.speakers
    }

    enum Processor: Sendable {
        /// Collects its input for an offline result, a stream or the context output.
        case destination
        case gain
        case merger
        case constant(AudioSchedule)
        case oscillator(AudioOscillator)
        case buffer(AudioBufferPlayer)
    }

    struct Param: Sendable {
        let defaultValue: Float
        let range: ClosedRange<Float>
        /// Only the value computed from several parameters is limited to a range.
        var isCompound = false
        var isAudioRate = true
        var timeline: AudioParamTimeline
        /// The intrinsic value at the start of the latest quantum.
        var current: Float

        init(
            default defaultValue: Float,
            initial: Float? = nil,
            range: ClosedRange<Float> = -Float.greatestFiniteMagnitude...Float.greatestFiniteMagnitude,
            isCompound: Bool = false,
            isAudioRate: Bool = true
        ) {
            self.defaultValue = defaultValue
            self.range = range
            self.isCompound = isCompound
            self.isAudioRate = isAudioRate
            current = initial ?? defaultValue
            timeline = AudioParamTimeline(value: current)
        }
    }

    /// One block of a parameter. A constant block stores a single value.
    struct Signal {
        fileprivate var values: [Float]
        subscript(offset: Int) -> Float { values.count == 1 ? values[0] : values[offset] }
    }

    private struct Node: Sendable {
        var processor: Processor
        var channels: Channels
        var inputs: [[NodeID]]
        var params: [Param]
        var paramInputs: [[NodeID]]
        var output = AudioBus.silence
        /// Script can still reach the node.
        var isHeld = true

        var schedule: AudioSchedule? {
            get {
                switch processor {
                case .constant(let schedule): schedule
                case .oscillator(let oscillator): oscillator.schedule
                case .buffer(let player): player.schedule
                case .destination, .gain, .merger: nil
                }
            }
            set {
                guard let newValue else { return }
                switch processor {
                case .constant: processor = .constant(newValue)
                case .oscillator(var oscillator):
                    oscillator.schedule = newValue
                    processor = .oscillator(oscillator)
                case .buffer(var player):
                    player.schedule = newValue
                    processor = .buffer(player)
                case .destination, .gain, .merger: break
                }
            }
        }
    }

    let sampleRate: Double
    /// The first frame of the next quantum.
    private(set) var frame = 0
    private var nodes: [NodeID: Node] = [:]
    private var nextID = 0
    /// Nodes in dependency order, rebuilt after the connections change.
    private var order: [(node: NodeID, isMuted: Bool)]?
    private var released = 0

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    var currentTime: Double { Double(frame) / sampleRate }
    var nodeCount: Int { nodes.count }
    /// A source is playing or waiting for its start time.
    var isPlaying: Bool { nodes.values.contains { $0.schedule?.isPlaying == true } }

    // MARK: Nodes

    mutating func add(
        _ processor: Processor,
        inputs: Int,
        channels: Channels = .init(),
        params: [Param] = []
    ) -> NodeID {
        let id = NodeID(value: nextID)
        nextID += 1
        nodes[id] = Node(
            processor: processor,
            channels: channels,
            inputs: Array(repeating: [], count: inputs),
            params: params,
            paramInputs: Array(repeating: [], count: params.count)
        )
        order = nil
        return id
    }

    /// Script dropped its last reference. The node keeps rendering for as
    /// long as a playing or reachable node can still feed it.
    mutating func release(_ id: NodeID) {
        guard nodes[id] != nil else { return }
        nodes[id]!.isHeld = false
        released += 1
        pruneIfNeeded()
    }

    private mutating func pruneIfNeeded() {
        guard released > Swift.max(32, nodes.count / 2) else { return }
        released = 0
        var consumers: [NodeID: [NodeID]] = [:]
        for (id, node) in nodes {
            for sources in node.inputs + node.paramInputs {
                for source in sources { consumers[source, default: []].append(id) }
            }
        }
        var reachable = Set<NodeID>()
        var visiting = nodes.filter { $0.value.isHeld || $0.value.schedule?.isPlaying == true }.map(\.key)
        while let id = visiting.popLast() {
            if reachable.insert(id).inserted { visiting += consumers[id] ?? [] }
        }
        guard reachable.count < nodes.count else { return }
        nodes = nodes.filter { reachable.contains($0.key) }
        for id in reachable {
            for index in nodes[id]!.inputs.indices {
                nodes[id]!.inputs[index].removeAll { !reachable.contains($0) }
            }
            for index in nodes[id]!.paramInputs.indices {
                nodes[id]!.paramInputs[index].removeAll { !reachable.contains($0) }
            }
        }
        order = nil
    }

    subscript(channels id: NodeID) -> Channels {
        get { nodes[id]?.channels ?? .init() }
        set { nodes[id]?.channels = newValue }
    }

    subscript(param id: ParamID) -> Param {
        get { nodes[id.node]!.params[id.index] }
        set { nodes[id.node]!.params[id.index] = newValue }
    }

    func waveform(of id: NodeID) -> AudioWaveform? {
        guard case .oscillator(let oscillator) = nodes[id]?.processor else { return nil }
        return oscillator.waveform
    }

    mutating func setWaveform(_ waveform: AudioWaveform, of id: NodeID) {
        guard case .oscillator(var oscillator) = nodes[id]?.processor else { return }
        oscillator.waveform = waveform
        nodes[id]!.processor = .oscillator(oscillator)
    }

    func player(_ id: NodeID) -> AudioBufferPlayer? {
        guard case .buffer(let player) = nodes[id]?.processor else { return nil }
        return player
    }

    mutating func updatePlayer(_ id: NodeID, _ update: (inout AudioBufferPlayer) -> Void) {
        guard case .buffer(var player) = nodes[id]?.processor else { return }
        update(&player)
        nodes[id]!.processor = .buffer(player)
    }

    func output(of id: NodeID) -> AudioBus { nodes[id]?.output ?? .silence }

    // MARK: Scheduling

    func isStarted(_ id: NodeID) -> Bool { nodes[id]?.schedule?.start != nil }

    mutating func start(_ id: NodeID, at time: Double, offset: Double = 0, duration: Double = .infinity) {
        updatePlayer(id) { player in
            player.offset = offset
            player.duration = duration
        }
        let start = Swift.max(time, currentTime)
        nodes[id]?.schedule?.start = start
    }

    mutating func stop(_ id: NodeID, at time: Double) {
        guard nodes[id]?.schedule?.isFinished == false else { return }
        let stop = Swift.max(time, currentTime)
        nodes[id]!.schedule?.stop = stop
    }

    // MARK: Connections

    mutating func connect(_ source: NodeID, to id: NodeID, input: Int) {
        guard nodes[id]?.inputs[input].contains(source) == false else { return }
        nodes[id]!.inputs[input].append(source)
        order = nil
    }

    mutating func connect(_ source: NodeID, to param: ParamID) {
        guard nodes[param.node]?.paramInputs[param.index].contains(source) == false else { return }
        nodes[param.node]!.paramInputs[param.index].append(source)
        order = nil
    }

    mutating func disconnect(_ source: NodeID) {
        for id in nodes.keys {
            _ = disconnect(source, from: id)
            for index in nodes[id]!.paramInputs.indices {
                _ = disconnect(source, from: ParamID(node: id, index: index))
            }
        }
    }

    /// Returns false when there was no such connection.
    mutating func disconnect(_ source: NodeID, from id: NodeID, input: Int? = nil) -> Bool {
        var found = false
        for index in nodes[id]?.inputs.indices ?? 0..<0 where input == nil || input == index {
            guard let position = nodes[id]!.inputs[index].firstIndex(of: source) else { continue }
            nodes[id]!.inputs[index].remove(at: position)
            found = true
        }
        if found { order = nil }
        return found
    }

    mutating func disconnect(_ source: NodeID, from param: ParamID) -> Bool {
        guard let position = nodes[param.node]?.paramInputs[param.index].firstIndex(of: source) else {
            return false
        }
        nodes[param.node]!.paramInputs[param.index].remove(at: position)
        order = nil
        return true
    }

    // MARK: Rendering

    /// Render one quantum and return the sources that finished during it.
    mutating func render() -> [NodeID] {
        let order = self.order ?? makeOrder()
        self.order = order
        var finished: [NodeID] = []
        for (id, isMuted) in order {
            let params = nodes[id]!.params.indices.map { signal(for: ParamID(node: id, index: $0)) }
            let wasPlaying = nodes[id]!.schedule?.isPlaying == true
            let output = process(id, params: params)
            nodes[id]!.output = isMuted ? .silence : output
            guard wasPlaying else { continue }
            nodes[id]!.schedule?.finishIfStopped(by: frame + Self.quantum, sampleRate: sampleRate)
            if nodes[id]!.schedule?.isFinished == true { finished.append(id) }
        }
        frame += Self.quantum
        if !finished.isEmpty {
            released += finished.count
            pruneIfNeeded()
        }
        return finished
    }

    /// Pass the time up to a frame while nothing plays. Every output is silent
    /// then, so only the last quantum is rendered, for its parameter values.
    mutating func skip(to end: Int) {
        let quanta = (end - frame) / Self.quantum
        guard quanta > 0 else { return }
        frame += (quanta - 1) * Self.quantum
        _ = render()
    }

    /// Take over the observable progress of a finished copy of this graph.
    mutating func adoptProgress(of rendered: AudioGraph) {
        frame = rendered.frame
        for (id, node) in rendered.nodes where nodes[id] != nil {
            for index in node.params.indices { nodes[id]!.params[index].current = node.params[index].current }
            if node.schedule?.isFinished == true { nodes[id]!.schedule?.isFinished = true }
        }
    }

    private mutating func process(_ id: NodeID, params: [Signal]) -> AudioBus {
        switch nodes[id]!.processor {
        case .destination: return mix(nodes[id]!.inputs[0], as: nodes[id]!.channels)
        case .gain:
            var output = mix(nodes[id]!.inputs[0], as: nodes[id]!.channels)
            guard output.isActive else { return output }
            for index in output.samples.indices { output.samples[index] *= params[0][index % Self.quantum] }
            return output
        case .merger:
            let inputs = nodes[id]!.inputs.map { mix($0, as: nodes[id]!.channels) }
            guard inputs.contains(where: \.isActive) else { return .silence }
            var output = AudioBus(channelCount: inputs.count)
            for (channel, input) in inputs.enumerated() where input.isActive {
                let start = channel * Self.quantum
                output.samples.replaceSubrange(start..<start + Self.quantum, with: input.channel(0))
            }
            return output
        case .constant(let schedule):
            let offsets = schedule.offsets(from: frame, sampleRate: sampleRate)
            guard !offsets.isEmpty else { return .silence }
            var output = AudioBus(channelCount: 1)
            for offset in offsets { output.samples[offset] = params[0][offset] }
            return output
        case .oscillator(var oscillator):
            let output = oscillator.render(
                frequency: params[0],
                detune: params[1],
                frame: frame,
                sampleRate: sampleRate
            )
            nodes[id]!.processor = .oscillator(oscillator)
            return output
        case .buffer(var player):
            let output = player.render(
                rate: params[0][0],
                detune: params[1][0],
                frame: frame,
                sampleRate: sampleRate
            )
            nodes[id]!.processor = .buffer(player)
            return output
        }
    }

    private func mix(_ sources: [NodeID], as channels: Channels) -> AudioBus {
        let buses = sources.map { nodes[$0]!.output }
        guard buses.contains(where: \.isActive) else { return .silence }
        let widest = buses.lazy.map(\.channelCount).max() ?? 1
        let count =
            switch channels.mode {
            case .max: widest
            case .clampedMax: min(widest, channels.count)
            case .explicit: channels.count
            }
        var output = AudioBus(channelCount: count)
        for bus in buses where bus.isActive { output.add(bus, interpretation: channels.interpretation) }
        return output
    }

    private mutating func signal(for id: ParamID) -> Signal {
        let count = nodes[id.node]!.params[id.index].isAudioRate ? Self.quantum : 1
        var values = nodes[id.node]!.params[id.index].timeline.render(
            from: frame,
            count: count,
            sampleRate: sampleRate
        )
        nodes[id.node]!.params[id.index].current = values[0]
        let input = mix(
            nodes[id.node]!.paramInputs[id.index],
            as: Channels(count: 1, mode: .explicit)
        )
        if input.isActive {
            if values.count < count { values = Array(repeating: values[0], count: count) }
            for index in values.indices { values[index] += input.samples[index] }
        }
        let param = nodes[id.node]!.params[id.index]
        for index in values.indices {
            if values[index].isNaN { values[index] = param.defaultValue }
            if !param.isCompound {
                values[index] = min(Swift.max(values[index], param.range.lowerBound), param.range.upperBound)
            }
        }
        return Signal(values: values)
    }

    /// Tarjan's algorithm over each node's inputs yields dependencies first.
    /// Nodes on a cycle are muted, because only a delay could break the cycle.
    private func makeOrder() -> [(node: NodeID, isMuted: Bool)] {
        struct Visit {
            let id: NodeID
            let sources: [NodeID]
            var next = 0
        }
        func visit(_ id: NodeID) -> Visit {
            Visit(id: id, sources: (nodes[id]!.inputs + nodes[id]!.paramInputs).flatMap { $0 })
        }
        var order: [(node: NodeID, isMuted: Bool)] = []
        var indices: [NodeID: Int] = [:]
        var lowest: [NodeID: Int] = [:]
        var component: [NodeID] = []
        var isOpen = Set<NodeID>()
        // Creation order keeps rounding in fan-in sums reproducible.
        for root in nodes.keys.sorted(by: { $0.value < $1.value }) where indices[root] == nil {
            var path = [visit(root)]
            while let current = path.last {
                let id = current.id
                if current.next == 0, indices[id] == nil {
                    lowest[id] = indices.count
                    indices[id] = indices.count
                    component.append(id)
                    isOpen.insert(id)
                }
                if current.next < current.sources.count {
                    path[path.count - 1].next += 1
                    let source = current.sources[current.next]
                    if indices[source] == nil {
                        path.append(visit(source))
                    } else if isOpen.contains(source) {
                        lowest[id] = min(lowest[id]!, indices[source]!)
                    }
                    continue
                }
                path.removeLast()
                if let parent = path.last?.id { lowest[parent] = min(lowest[parent]!, lowest[id]!) }
                guard lowest[id] == indices[id], let start = component.lastIndex(of: id) else { continue }
                let members = component[start...]
                let isCycle = members.count > 1 || current.sources.contains(id)
                for member in members {
                    isOpen.remove(member)
                    order.append((member, isCycle))
                }
                component.removeSubrange(start...)
            }
        }
        return order
    }
}
