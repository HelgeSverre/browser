import Foundation

/// The scheduled values of one AudioParam. The timeline keeps the event that
/// currently governs the value and the events still ahead of it, so rendering
/// never walks the history of a long-lived parameter.
struct AudioParamTimeline: Sendable {
    enum Failure: Error { case overlapsCurve }

    private enum Automation: Sendable {
        case set(Double)
        case linearRamp(Double)
        case exponentialRamp(Double)
        case target(Double, timeConstant: Double)
        /// `end` can precede `duration` when a hold cut the curve short.
        case curve([Float], duration: Double, end: Double)

        var isRamp: Bool {
            switch self {
            case .linearRamp, .exponentialRamp: true
            default: false
            }
        }
    }

    private struct Event: Sendable {
        var time: Double
        var automation: Automation

        var curveEnd: Double? {
            if case .curve(_, _, let end) = automation { return end }
            return nil
        }
    }

    /// The governing event. Before any event applies this holds the initial value.
    private var active: Event
    /// The value immediately before the governing event began.
    private var startValue: Double
    private var hasEvent = false
    private var pending: [Event] = []
    /// Consumed entries stay at the front until enough accumulate to compact.
    private var head = 0

    init(value: Float) {
        active = Event(time: 0, automation: .set(Double(value)))
        startValue = Double(value)
    }

    // MARK: Scheduling

    mutating func setValue(_ value: Float, at time: Double) throws {
        try requireNoCurve(at: time)
        // Repeated writes while time stands still would otherwise accumulate.
        if let index = pending.indices.last(where: { $0 >= head && pending[$0].time <= time }),
            pending[index].time == time, case .set = pending[index].automation
        {
            pending[index].automation = .set(Double(value))
            return
        }
        insert(Event(time: time, automation: .set(Double(value))))
    }

    mutating func linearRamp(to value: Float, at time: Double, now: Double) throws {
        try requireNoCurve(at: time)
        anchorRamp(at: time, now: now)
        insert(Event(time: time, automation: .linearRamp(Double(value))))
    }

    mutating func exponentialRamp(to value: Float, at time: Double, now: Double) throws {
        try requireNoCurve(at: time)
        anchorRamp(at: time, now: now)
        insert(Event(time: time, automation: .exponentialRamp(Double(value))))
    }

    mutating func setTarget(_ value: Float, at time: Double, timeConstant: Double) throws {
        try requireNoCurve(at: time)
        insert(Event(time: time, automation: .target(Double(value), timeConstant: timeConstant)))
    }

    mutating func setCurve(_ values: [Float], at time: Double, duration: Double) throws {
        try requireNoCurve(at: time)
        let end = time + duration
        guard !pending[head...].contains(where: { $0.time > time && $0.time < end }) else {
            throw Failure.overlapsCurve
        }
        insert(Event(time: time, automation: .curve(values, duration: duration, end: end)))
    }

    mutating func cancel(from time: Double) {
        compact()
        pending.removeAll { event in
            event.time >= time || event.curveEnd.map { time <= $0 } ?? false
        }
        if let end = active.curveEnd, time <= end {
            active.automation = .set(startValue)
        }
    }

    mutating func cancelAndHold(at time: Double) {
        compact()
        var original = self
        original.advance(to: time)
        let next = pending.first { $0.time > time }
        let previous = pending.last { $0.time <= time } ?? active
        pending.removeAll { $0.time > time }
        if case .curve(let values, let duration, let end) = previous.automation {
            guard time < end else { return }
            // A curve cut where it begins has no duration, so it never applies.
            guard time > previous.time else {
                if pending.isEmpty {
                    active.automation = .set(startValue)
                } else {
                    pending.removeLast()
                }
                return
            }
            // Sample the original curve up to the hold instead of rescaling it.
            let cut = Automation.curve(values, duration: duration, end: time)
            if pending.isEmpty {
                active.automation = cut
            } else {
                pending[pending.count - 1].automation = cut
            }
            return
        }
        // Parameter values are single precision, so later ramps start from one.
        let held = Double(Float(original.value(at: time)))
        switch next?.automation {
        // An exponential ramp cannot end at zero, which it only does by never moving.
        case .exponentialRamp where held != 0:
            pending.append(Event(time: time, automation: .exponentialRamp(held)))
        case .linearRamp: pending.append(Event(time: time, automation: .linearRamp(held)))
        case .exponentialRamp: pending.append(Event(time: time, automation: .set(held)))
        default:
            if case .target = previous.automation {
                pending.append(Event(time: time, automation: .set(held)))
            }
        }
    }

    private func requireNoCurve(at time: Double) throws {
        let overlaps = { (event: Event) in event.curveEnd.map { event.time <= time && time < $0 } ?? false }
        guard !overlaps(active), !pending[head...].contains(where: overlaps) else {
            throw Failure.overlapsCurve
        }
    }

    /// A ramp starts from the event before it. Without one, or when that event
    /// is an approach already in progress, it starts from the value right now.
    private mutating func anchorRamp(at time: Double, now: Double) {
        guard !pending[head...].contains(where: { $0.time <= time }) else { return }
        if hasEvent {
            guard case .target = active.automation else { return }
        }
        active = Event(time: now, automation: .set(value(at: now)))
        hasEvent = true
    }

    private mutating func insert(_ event: Event) {
        let index = pending.lastIndex { $0.time <= event.time }.map { $0 + 1 } ?? head
        pending.insert(event, at: max(index, head))
    }

    private mutating func compact() {
        pending.removeFirst(head)
        head = 0
    }

    // MARK: Evaluation

    /// Make the last event at or before `time` govern the value.
    mutating func advance(to time: Double) {
        while true {
            if let end = active.curveEnd, end <= time {
                let last = curveValue(at: end)
                active = Event(time: end, automation: .set(last))
                startValue = last
            }
            guard head < pending.count, pending[head].time <= time else { return }
            let next = pending[head]
            if let end = active.curveEnd, end <= next.time {
                let last = curveValue(at: end)
                active = Event(time: end, automation: .set(last))
            }
            startValue = value(at: next.time)
            active = next
            hasEvent = true
            head += 1
            if head > 64, head * 2 > pending.count { compact() }
        }
    }

    /// The value at a time no earlier than the governing event and before the next one.
    func value(at time: Double) -> Double {
        if head < pending.count, pending[head].automation.isRamp {
            let next = pending[head]
            if let end = active.curveEnd, time < end { return curveValue(at: time) }
            let origin = rampOrigin(at: time)
            let progress =
                next.time > active.time ? min((time - active.time) / (next.time - active.time), 1) : 1
            switch next.automation {
            case .linearRamp(let target):
                return Self.linearValue(from: origin, to: target, progress: progress)
            case .exponentialRamp(let target):
                if progress >= 1 { return target }
                guard origin != 0, (origin > 0) == (target > 0) else { return origin }
                return origin * pow(target / origin, progress)
            default: break
            }
        }
        return governingValue(at: time)
    }

    private func rampOrigin(at time: Double) -> Double {
        // An approach followed by a ramp never begins: the ramp replaces it.
        if case .target = active.automation { return startValue }
        return governingValue(at: time)
    }

    private static func linearValue(from origin: Double, to target: Double, progress: Double) -> Double {
        progress < 1 ? origin + (target - origin) * progress : target
    }

    private func governingValue(at time: Double) -> Double {
        switch active.automation {
        case .set(let value), .linearRamp(let value), .exponentialRamp(let value): return value
        case .target(let target, let timeConstant):
            guard timeConstant > 0 else { return target }
            return target + (startValue - target) * exp(-(time - active.time) / timeConstant)
        case .curve: return curveValue(at: time)
        }
    }

    private func curveValue(at time: Double) -> Double {
        guard case .curve(let values, let duration, _) = active.automation else { return startValue }
        let position = Double(values.count - 1) * ((time - active.time) / duration)
        guard position < Double(values.count - 1) else { return Double(values[values.count - 1]) }
        let index = max(Int(position), 0)
        let lower = Double(values[index])
        return lower + (Double(values[index + 1]) - lower) * (position - Double(index))
    }

    /// Fill one render quantum, preserving an unchanging value inline.
    mutating func render(from frame: Int, count: Int, sampleRate: Double) -> AudioGraph.Signal {
        // No event can become due when there is no pending work. A completed
        // ramp remains at its endpoint, just like a set value, so avoid
        // re-evaluating this common steady state for every render quantum.
        if head == pending.count {
            switch active.automation {
            case .set(let value), .linearRamp(let value), .exponentialRamp(let value):
                return AudioGraph.Signal(Float(value))
            case .target, .curve:
                break
            }
        }
        let start = Double(frame) / sampleRate
        advance(to: start)
        let first = Float(value(at: start))
        guard count > 1, changes(before: Double(frame + count) / sampleRate) else {
            return AudioGraph.Signal(first)
        }
        var output = [Float](repeating: first, count: count)
        // Within one linear segment the origin and duration are fixed. Leave
        // curves and blocks containing an event to the per-sample evaluator.
        if active.curveEnd == nil, head < pending.count,
            case .linearRamp(let target) = pending[head].automation,
            pending[head].time > Double(frame + count - 1) / sampleRate
        {
            let origin = rampOrigin(at: start)
            let duration = pending[head].time - active.time
            for offset in 1..<count {
                let time = Double(frame + offset) / sampleRate
                let progress = (time - active.time) / duration
                output[offset] = Float(Self.linearValue(from: origin, to: target, progress: progress))
            }
        } else {
            for offset in 1..<count {
                let time = Double(frame + offset) / sampleRate
                advance(to: time)
                output[offset] = Float(value(at: time))
            }
        }
        return AudioGraph.Signal(varying: output)
    }

    private func changes(before end: Double) -> Bool {
        if head < pending.count, pending[head].automation.isRamp || pending[head].time < end { return true }
        switch active.automation {
        case .target, .curve: return true
        case .set, .linearRamp, .exponentialRamp: return false
        }
    }
}
