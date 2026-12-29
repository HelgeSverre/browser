import CSS
import DOM
import Foundation
import JavaScript
import Layout

/// Parsed keyframe entry from `Element.animate(keyframes, options)`.
struct ScriptKeyframe: Sendable {
    var offset: Double?
    var easing: String = "linear"
    var composite: String = "auto"
    var properties: [(name: String, value: String)] = []
}

/// Parsed effect timing from `Element.animate(keyframes, options)` or `KeyframeEffect`.
struct ScriptEffectTiming: Sendable {
    var duration: Double = 0
    var durationIsAuto: Bool = true
    var delay: Double = 0
    var endDelay: Double = 0
    var iterations: Double = 1
    var iterationStart: Double = 0
    var direction: String = "normal"
    var fill: String = "auto"
    var easing: String = "linear"

    var activeDuration: Double {
        if duration == 0 || iterations == 0 { return 0 }
        if iterations.isInfinite || duration.isInfinite { return .infinity }
        return duration * iterations
    }

    var endTime: Double {
        let total = delay + activeDuration + endDelay
        if total.isNaN { return 0 }
        return max(0, total)
    }

    var fillsForwards: Bool {
        fill == "forwards" || fill == "both"
    }

    var resolvedFill: String {
        fill == "auto" ? "none" : fill
    }

    func timingObject(in context: JSContext) throws -> JSValue {
        let object = try context.makeObject()
        object["delay"] = .number(delay)
        object["direction"] = .string(direction)
        object["duration"] = durationIsAuto ? .string("auto") : .number(duration)
        object["easing"] = .string(easing)
        object["endDelay"] = .number(endDelay)
        object["fill"] = .string(fill)
        object["iterationStart"] = .number(iterationStart)
        object["iterations"] = .number(iterations)
        return .object(object)
    }

    func computedTimingObject(
        in context: JSContext,
        localTime: Double?,
        playbackRate: Double
    ) throws -> JSValue {
        let object = try context.makeObject()
        let active = activeDuration
        let end = endTime
        object["delay"] = .number(delay)
        object["direction"] = .string(direction)
        object["duration"] = .number(duration)
        object["easing"] = .string(easing)
        object["endDelay"] = .number(endDelay)
        object["fill"] = .string(fill)
        object["iterationStart"] = .number(iterationStart)
        object["iterations"] = .number(iterations)
        object["activeDuration"] = .number(active)
        object["endTime"] = .number(end)
        object["localTime"] = localTime.map(JSValue.number) ?? .null

        guard let local = localTime else {
            object["progress"] = .null
            object["currentIteration"] = .null
            return .object(object)
        }

        let beforeActiveBoundary = max(min(delay, end), 0)
        let activeAfterBoundary = max(min(delay + active, end), 0)
        let forward = playbackRate >= 0
        enum Phase { case before, active, after }
        let phase: Phase
        if local < beforeActiveBoundary || (local == beforeActiveBoundary && !forward) {
            phase = .before
        } else if local > activeAfterBoundary || (local == activeAfterBoundary && forward) {
            phase = .after
        } else {
            phase = .active
        }

        let effFill = resolvedFill
        let activeTime: Double?
        switch phase {
        case .before:
            activeTime =
                (effFill == "backwards" || effFill == "both") ? max(local - delay, 0) : nil
        case .active:
            activeTime = local - delay
        case .after:
            activeTime =
                (effFill == "forwards" || effFill == "both")
                ? max(min(local - delay, active), 0) : nil
        }

        guard let activeTime else {
            object["progress"] = .null
            object["currentIteration"] = .null
            return .object(object)
        }

        var overallProgress: Double
        if duration == 0 {
            overallProgress = phase == .before ? 0 : iterations
        } else {
            overallProgress = activeTime / duration
        }
        if iterations == 0 {
            overallProgress = 0
        }
        overallProgress += iterationStart

        var simpleIterationProgress: Double
        if overallProgress.isInfinite {
            simpleIterationProgress = iterationStart.truncatingRemainder(dividingBy: 1)
        } else {
            simpleIterationProgress = overallProgress.truncatingRemainder(dividingBy: 1)
        }
        if simpleIterationProgress == 0,
            phase == .active || phase == .after,
            activeTime == active,
            iterations != 0
        {
            simpleIterationProgress = 1.0
        }

        let currentIteration: Double
        if activeTime == active, iterations == .infinity {
            currentIteration = .infinity
        } else if simpleIterationProgress == 1.0 {
            currentIteration = floor(overallProgress) - 1
        } else {
            currentIteration = floor(overallProgress)
        }

        let reversed: Bool
        switch direction {
        case "reverse":
            reversed = true
        case "alternate":
            reversed = currentIteration.isFinite && currentIteration.truncatingRemainder(dividingBy: 2) == 1
        case "alternate-reverse":
            reversed =
                !currentIteration.isFinite || currentIteration.truncatingRemainder(dividingBy: 2) == 0
        default:
            reversed = false
        }
        let directedProgress = reversed ? 1.0 - simpleIterationProgress : simpleIterationProgress
        let transformedProgress =
            TimingFunction.parse(easing)?.value(at: directedProgress, before: phase == .before)
            ?? directedProgress

        object["progress"] = .number(transformedProgress)
        object["currentIteration"] = .number(currentIteration)
        return .object(object)
    }
}

/// Host state for Web Animations 1 `AnimationEffect` and `KeyframeEffect`.
final class ScriptKeyframeEffect {
    weak var owner: ScriptAnimations?
    weak var object: JSObject?
    weak var animation: ScriptAnimation?
    weak var target: Node?
    var pseudoElement: String?
    var composite: String
    var keyframes: [ScriptKeyframe]
    var timing: ScriptEffectTiming
    var usesDelegateState: Bool

    init(
        owner: ScriptAnimations,
        target: Node? = nil,
        pseudoElement: String? = nil,
        composite: String = "replace",
        keyframes: [ScriptKeyframe] = [],
        timing: ScriptEffectTiming = ScriptEffectTiming(),
        usesDelegateState: Bool = false
    ) {
        self.owner = owner
        self.target = target
        self.pseudoElement = pseudoElement
        self.composite = composite
        self.keyframes = keyframes
        self.timing = timing
        self.usesDelegateState = usesDelegateState
    }

    func effectiveTiming() -> ScriptEffectTiming {
        if usesDelegateState, let delegate = animation?.delegate {
            return ScriptEffectTiming(
                duration: delegate.durationMs,
                durationIsAuto: false,
                delay: delegate.delayMs,
                endDelay: 0,
                iterations: delegate.iterations,
                iterationStart: 0,
                direction: delegate.direction,
                fill: delegate.fill,
                easing: delegate.easing
            )
        }
        return timing
    }

    func effectiveKeyframes() -> [ScriptKeyframe] {
        if usesDelegateState, let delegate = animation?.delegate {
            return delegate.keyframes().map { snap in
                ScriptKeyframe(
                    offset: snap.offset,
                    easing: snap.easing,
                    composite: "auto",
                    properties: snap.properties
                )
            }
        }
        return keyframes
    }

    func setKeyframes(_ newKeyframes: [ScriptKeyframe]) throws {
        usesDelegateState = false
        keyframes = newKeyframes
        if let animation {
            animation.keyframes = newKeyframes
            try animation.syncEffectToTimeline()
        }
    }

    func updateTiming(_ newTiming: ScriptEffectTiming) throws {
        if usesDelegateState, let delegate = animation?.delegate {
            timing = effectiveTiming()
            usesDelegateState = false
            keyframes = delegate.keyframes().map { snap in
                ScriptKeyframe(
                    offset: snap.offset,
                    easing: snap.easing,
                    composite: "auto",
                    properties: snap.properties
                )
            }
        }
        timing = newTiming
        if let animation {
            animation.timing = newTiming
            try animation.syncEffectToTimeline()
        }
    }

    func setTarget(_ newTarget: Node?) throws {
        guard newTarget !== target else { return }
        target = newTarget
        if let animation {
            animation.element = newTarget
            try animation.retargetOnTimeline(to: newTarget)
        }
    }

    func setPseudoElement(_ value: String?) {
        pseudoElement = value
        if let animation {
            animation.pseudoElement = value
        }
    }

    func setComposite(_ value: String) throws {
        guard value != composite else { return }
        composite = value
        if let animation {
            try animation.syncEffectToTimeline()
        }
    }
}

/// Optional backing delegate so CSS-owned animations/transitions and Element.animate
/// effects in DocumentTimeline share the exact same JS Animation host object.
protocol ScriptAnimationDelegate: AnyObject {
    var handle: DocumentTimeline.AnimationHandle { get }
    var playState: String { get }
    var currentTimeMs: Double? { get }
    var startTimeMs: Double? { get }
    var playbackRate: Double { get }
    var isRelevant: Bool { get }
    var endTimeMs: Double { get }
    var durationMs: Double { get }
    var delayMs: Double { get }
    var iterations: Double { get }
    var direction: String { get }
    var fill: String { get }
    var easing: String { get }
    func keyframes() -> [DocumentTimeline.AnimationKeyframeSnapshot]
    func setID(_ id: String)
    func setCurrentTime(_ ms: Double?) throws
    func setStartTime(_ ms: Double?) throws
    func setPlaybackRate(_ rate: Double) throws
    func play() throws
    func pause() throws
    func cancel() throws
    func finish() throws
    func updateEffect(
        _ effect: CSSAnimationEffect,
        scriptTimeline: DocumentTimeline.ScriptProgressTimelineBinding?
    )
    func retarget(to node: Node)
    func remove()
}

/// Bridges a JS `Animation` / `CSSAnimation` / `CSSTransition` wrapper directly to
/// its live entry inside `DocumentTimeline`.
final class TimelineAnimationDelegate: ScriptAnimationDelegate {
    private weak var timeline: DocumentTimeline?
    private weak var bridge: ScriptBridge?
    let handle: DocumentTimeline.AnimationHandle
    private var lastPlaybackRate: Double
    private var lastEndTimeMs: Double

    init(
        timeline: DocumentTimeline,
        handle: DocumentTimeline.AnimationHandle,
        snapshot: DocumentTimeline.AnimationSnapshot,
        bridge: ScriptBridge?
    ) {
        self.timeline = timeline
        self.handle = handle
        self.bridge = bridge
        self.lastPlaybackRate = snapshot.playbackRate
        self.lastEndTimeMs = Self.endTime(for: snapshot)
    }

    deinit {
        timeline?.removeWebAnimationIfInactive(handle)
    }

    private static func endTime(for snapshot: DocumentTimeline.AnimationSnapshot) -> Double {
        let active: Double
        if snapshot.duration == 0 || snapshot.iterations == 0 {
            active = 0
        } else if snapshot.iterations.isInfinite || snapshot.duration.isInfinite {
            active = .infinity
        } else {
            active = snapshot.duration * snapshot.iterations
        }
        let total = snapshot.delay + active
        return total.isNaN ? 0 : max(0, total)
    }

    private func currentSnapshot() -> DocumentTimeline.AnimationSnapshot? {
        guard let snapshot = timeline?.animation(for: handle) else { return nil }
        lastPlaybackRate = snapshot.playbackRate
        lastEndTimeMs = Self.endTime(for: snapshot)
        return snapshot
    }

    private func markDirty() {
        bridge?.animatedStylesChanged = true
        bridge?.needsPaint = true
    }

    var playState: String {
        currentSnapshot()?.playState.rawValue ?? "idle"
    }

    var currentTimeMs: Double? {
        currentSnapshot()?.currentTime
    }

    var startTimeMs: Double? {
        currentSnapshot()?.startTime
    }

    var playbackRate: Double {
        currentSnapshot()?.playbackRate ?? lastPlaybackRate
    }

    var isRelevant: Bool {
        guard let snapshot = currentSnapshot() else { return false }
        switch snapshot.playState {
        case .running, .paused:
            return true
        case .finished:
            return timeline?.activeAnimations(for: snapshot.target, subtree: false)
                .contains(where: { $0.handle == handle }) ?? false
        case .idle:
            return false
        }
    }

    var endTimeMs: Double {
        _ = currentSnapshot()
        return lastEndTimeMs
    }

    var durationMs: Double {
        currentSnapshot()?.duration ?? 0
    }

    var delayMs: Double {
        currentSnapshot()?.delay ?? 0
    }

    var iterations: Double {
        currentSnapshot()?.iterations ?? 1
    }

    var direction: String {
        currentSnapshot()?.direction ?? "normal"
    }

    var fill: String {
        currentSnapshot()?.fill ?? "none"
    }

    var easing: String {
        currentSnapshot()?.easing ?? "linear"
    }

    func keyframes() -> [DocumentTimeline.AnimationKeyframeSnapshot] {
        timeline?.keyframes(for: handle) ?? []
    }

    func updateEffect(
        _ effect: CSSAnimationEffect,
        scriptTimeline: DocumentTimeline.ScriptProgressTimelineBinding?
    ) {
        _ = timeline?.updateWebAnimationEffect(handle, effect: effect, scriptTimeline: scriptTimeline)
        markDirty()
    }

    func retarget(to node: Node) {
        _ = timeline?.retargetWebAnimation(handle, to: node)
        markDirty()
    }

    func remove() {
        _ = timeline?.removeWebAnimation(handle)
        markDirty()
    }

    func setID(_ id: String) {
        timeline?.setAnimationID(id, for: handle)
    }

    func setCurrentTime(_ ms: Double?) throws {
        guard let ms else {
            if currentTimeMs != nil {
                throw JSError.type("Cannot set currentTime to null when already resolved")
            }
            return
        }
        _ = timeline?.setCurrentTime(ms, for: handle)
        markDirty()
    }

    func setStartTime(_ ms: Double?) throws {
        _ = timeline?.setStartTime(ms, for: handle)
        markDirty()
    }

    func setPlaybackRate(_ rate: Double) throws {
        lastPlaybackRate = rate
        _ = timeline?.setPlaybackRate(rate, for: handle)
        markDirty()
    }

    func play() throws {
        if let snapshot = currentSnapshot(), snapshot.playbackRate < 0,
            Self.endTime(for: snapshot).isInfinite
        {
            let needsSeekToEnd = snapshot.currentTime.map { $0 <= 0 } ?? true
            if needsSeekToEnd {
                throw JSHostException("InvalidStateError", "Cannot play an infinite animation in reverse")
            }
        }
        _ = timeline?.play(handle)
        markDirty()
    }

    func pause() throws {
        if let snapshot = currentSnapshot(), snapshot.playbackRate < 0, snapshot.currentTime == nil,
            Self.endTime(for: snapshot).isInfinite
        {
            throw JSHostException("InvalidStateError", "Cannot pause an infinite animation in reverse")
        }
        _ = timeline?.pause(handle)
        markDirty()
    }

    func cancel() throws {
        _ = timeline?.cancel(handle)
        markDirty()
    }

    func finish() throws {
        let rate = playbackRate
        guard rate != 0 else {
            throw JSHostException("InvalidStateError", "Cannot finish an animation with zero playbackRate")
        }
        if rate > 0, endTimeMs.isInfinite {
            throw JSHostException("InvalidStateError", "Cannot finish an infinite animation")
        }
        guard timeline?.finish(handle) == true else {
            throw JSHostException("InvalidStateError", "Cannot finish animation")
        }
        markDirty()
    }
}

extension AnimationRangeEdge {
    fileprivate var needsLengthContext: Bool {
        switch self {
        case .length, .calculation, .named(_, .length), .named(_, .calculation): true
        default: false
        }
    }

    fileprivate func value(in bridge: ScriptBridge, target: Node?) -> JSValue {
        let name: String
        let offset: AnimationRangeOffset
        switch self {
        case .normal: return .string("normal")
        case .percentage(let ratio): (name, offset) = ("none", .percentage(ratio))
        case .length(let number, let unit): (name, offset) = ("none", .length(number, unit))
        case .calculation(let expression): (name, offset) = ("none", .calculation(expression))
        case .named(let range, let amount): (name, offset) = (range.rawValue, amount)
        }
        let object = try? bridge.context.makeObject()
        object?["rangeName"] = .string(name)
        switch offset {
        case .percentage(let ratio):
            object?["offset"] = .object(bridge.typedOM.make(.unit(ratio * 100, "percent")))
        case .length, .calculation:
            let computed = offset.computed(lengths: bridge.timelineLengths(for: target))
            object?["offset"] = .object(bridge.typedOM.make(computed))
        }
        return object.map(JSValue.object) ?? .string("normal")
    }
}

/// Host state for Web Animations 1 `Animation`, `CSSAnimation`, and `CSSTransition`.
final class ScriptAnimation: ScriptEventTarget {
    enum Kind: Equatable {
        case script
        case cssAnimation(name: String)
        case cssTransition(property: String)
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    let kind: Kind
    let creationOrder: UInt64
    weak var object: JSObject?
    weak var owner: ScriptAnimations?
    weak var element: Node?
    var pseudoElement: String?
    var id: String = "" {
        didSet { delegate?.setID(id) }
    }
    var keyframes: [ScriptKeyframe] = []
    var timing: ScriptEffectTiming = ScriptEffectTiming()
    var delegate: (any ScriptAnimationDelegate)?
    var effectObject: JSObject?
    var effectDetached: Bool = false
    var timelineObject: JSObject?
    var hasNullTimeline: Bool = false
    var timelineOriginMs: Double = 0
    var rangeStart = AnimationRangeEdge.normal
    var rangeEnd = AnimationRangeEdge.normal

    var effect: ScriptKeyframeEffect? {
        effectObject?.hostState as? ScriptKeyframeEffect
    }

    private var startTimeMs: Double?
    private var holdTimeMs: Double?
    private var playbackRateValue: Double = 1.0
    private var readyPromise: JSHostPromise?
    private var finishedPromise: JSHostPromise?
    private var finishedSettled = false
    private var finishedEventFired = false
    private(set) var replaceState: String = "active"

    init(
        kind: Kind,
        creationOrder: UInt64,
        owner: ScriptAnimations,
        element: Node? = nil,
        pseudoElement: String? = nil,
        id: String = "",
        keyframes: [ScriptKeyframe] = [],
        timing: ScriptEffectTiming = ScriptEffectTiming(),
        delegate: (any ScriptAnimationDelegate)? = nil,
        effectObject: JSObject? = nil,
        timelineObject: JSObject? = nil,
        hasNullTimeline: Bool = false,
        timelineOriginMs: Double = 0
    ) {
        self.kind = kind
        self.creationOrder = creationOrder
        self.owner = owner
        self.element = element
        self.pseudoElement = pseudoElement
        self.id = id
        self.keyframes = keyframes
        self.timing = timing
        self.delegate = delegate
        self.effectObject = effectObject
        self.timelineObject = timelineObject
        self.hasNullTimeline = hasNullTimeline
        self.timelineOriginMs = timelineOriginMs
        self.listeners = owner.events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        if let readyPromise { graph.visit(readyPromise) }
        if let finishedPromise { graph.visit(finishedPromise) }
        if let effectObject { graph.visit(.object(effectObject)) }
        if let timelineObject { graph.visit(.object(timelineObject)) }
    }

    func releaseReferences() {
        listeners.removeAll()
        readyPromise = nil
        finishedPromise = nil
        effectObject = nil
        timelineObject = nil
    }

    private func timelineNowMs() -> Double? {
        guard !hasNullTimeline else { return nil }
        if let timeline = timelineObject?.hostState as? TimelineState,
            let bridge = owner?.bridge
        {
            return timeline.numericTime(in: bridge)
        }
        return (owner?.timelineNowMs() ?? 0) - timelineOriginMs
    }

    var usesProgressTimeline: Bool {
        (timelineObject?.hostState as? TimelineState)?.isProgressBased == true
    }

    func currentTimeValue() -> JSValue {
        guard let current = currentTimeMs else { return .null }
        if usesProgressTimeline, let bridge = owner?.bridge {
            return .object(bridge.typedOM.make(.unit(current, "percent")))
        }
        return .number(current)
    }

    func startTimeValue() -> JSValue {
        guard let start = startTime else { return .null }
        if usesProgressTimeline, let bridge = owner?.bridge {
            return .object(bridge.typedOM.make(.unit(start, "percent")))
        }
        return .number(start)
    }

    var effectiveTiming: ScriptEffectTiming {
        effect?.effectiveTiming() ?? timing
    }

    var playbackRate: Double {
        delegate?.playbackRate ?? playbackRateValue
    }

    var currentTimeMs: Double? {
        if usesProgressTimeline {
            if let holdTimeMs { return holdTimeMs }
            return progressSample()?.time
        }
        if let delegate { return delegate.currentTimeMs }
        if let holdTimeMs { return holdTimeMs }
        guard let startTimeMs, let now = timelineNowMs() else { return nil }
        return (now - startTimeMs) * playbackRateValue
    }

    var effectCurrentTimeMs: Double? {
        guard usesProgressTimeline else { return currentTimeMs }
        guard let sample = progressSample() else { return nil }
        let progress = sample.span > 0 ? sample.time / sample.span : (sample.time > 0 ? 1.0 : 0.0)
        return progress * resolvedProgressTiming().endTime
    }

    func resolvedProgressTiming() -> ScriptEffectTiming {
        var timing = effectiveTiming
        if usesProgressTimeline, timing.durationIsAuto {
            // A progress timeline has a finite 100% active interval even when
            // the effect's specified duration is `auto`.
            timing.duration = 100
            timing.durationIsAuto = false
        }
        return timing
    }

    /// Resolve the scroll position and both attachment edges from one snapshot.
    /// Animation time is relative to the start, in percent of the full timeline.
    private func progressSample() -> (time: Double, span: Double)? {
        // An idle animation has no local time even when its source is scrollable.
        guard delegate != nil || startTimeMs != nil || holdTimeMs != nil,
            delegate?.playState != "idle",
            let bridge = owner?.bridge, let timeline = timelineObject?.hostState as? ScrollTimelineState
        else { return nil }
        let lengths =
            rangeStart.needsLengthContext || rangeEnd.needsLengthContext
            ? bridge.timelineLengths(for: effect?.target) : CSSLength(fontSize: 16, viewport: .zero)
        let elapsed: Double
        let span: Double
        if let view = timeline as? ViewTimelineState {
            guard let metrics = view.metrics(in: bridge) else { return nil }
            let cover = metrics.cover.end - metrics.cover.start
            guard cover > 0 else { return nil }
            let range = AnimationRange(start: rangeStart, end: rangeEnd)
            let mapping = range.viewKeyframeMapping(metrics: metrics, lengths: lengths)
            elapsed = (metrics.scrollOffset - mapping.activeStart) * 100 / cover
            span = max(0, mapping.activeEnd - mapping.activeStart) * 100 / cover
        } else {
            guard let sample = timeline.scrollSample(in: bridge) else { return nil }
            let start = rangeStart.resolve(maxScroll: sample.extent, lengths: lengths, isEnd: false)
            let end = rangeEnd.resolve(maxScroll: sample.extent, lengths: lengths, isEnd: true)
            elapsed = max(0, sample.offset - start) * 100 / sample.extent
            span = max(0, end - start) * 100 / sample.extent
        }
        return (holdTimeMs ?? min(span, elapsed), span)
    }

    var startTime: Double? {
        if let delegate {
            return delegate.startTimeMs.map { $0 - timelineOriginMs }
        }
        return startTimeMs
    }

    var playState: String {
        if let delegate {
            let state = delegate.playState
            // A temporarily unresolved source does not cancel playback.
            if usesProgressTimeline, state == "idle", delegate.startTimeMs != nil { return "running" }
            return state
        }
        guard let ct = currentTimeMs else {
            return startTimeMs == nil ? "idle" : "running"
        }
        if startTimeMs == nil { return "paused" }
        let end = effectiveTiming.endTime
        if (playbackRateValue > 0 && ct >= end) || (playbackRateValue < 0 && ct <= 0) {
            return "finished"
        }
        return "running"
    }

    /// Web Animations 1 §5.4: an animation is relevant while active, in effect
    /// (forwards-filling after finish), or paused. Idle/canceled animations are not.
    var isRelevant: Bool {
        if let delegate { return delegate.isRelevant }
        switch playState {
        case "running", "paused":
            return true
        case "finished":
            return effectiveTiming.fillsForwards
        default:
            return false
        }
    }

    var hasPendingFinishNotification: Bool {
        guard !finishedEventFired else { return false }
        let state = playState
        guard state == "running" || state == "finished" else { return false }
        return kind == .script || finishedPromise != nil || listeners.observes("finish")
    }

    private func delegateFinishInstant(
        _ delegate: any ScriptAnimationDelegate,
        origin: ContinuousClock.Instant
    ) -> ContinuousClock.Instant? {
        guard let start = delegate.startTimeMs else { return nil }
        let rate = delegate.playbackRate
        let targetTime: Double
        if rate > 0 {
            guard delegate.endTimeMs.isFinite else { return nil }
            targetTime = delegate.endTimeMs
        } else if rate < 0 {
            targetTime = 0
        } else {
            return nil
        }
        let finishMs = start + targetTime / rate
        return DocumentTimeline.safeAdd(finishMs / 1000.0, to: origin)
    }

    /// Next deterministic instant at which a running finite animation reaches its end boundary.
    func completionDeadline(using clock: PerformanceClock, origin: ContinuousClock.Instant)
        -> ContinuousClock.Instant?
    {
        // Scroll progress has no wall-clock finish time. Scheduling its range
        // end as a time deadline can continually preempt the next timer.
        guard !usesProgressTimeline, hasPendingFinishNotification else { return nil }
        if let delegate {
            let state = delegate.playState
            if state == "finished" {
                if let candidate = delegateFinishInstant(delegate, origin: origin),
                    candidate <= clock.now()
                {
                    return candidate
                }
                return origin
            }
            guard state == "running" else { return nil }
            return delegateFinishInstant(delegate, origin: origin)
        }
        guard !hasNullTimeline, let startTimeMs, holdTimeMs == nil else {
            return playState == "finished" ? origin : nil
        }
        let end = effectiveTiming.endTime
        let targetTime: Double
        if playbackRateValue > 0 {
            guard end.isFinite else { return nil }
            targetTime = end
        } else if playbackRateValue < 0 {
            targetTime = 0
        } else {
            return nil
        }
        let finishTimelineMs = startTimeMs + timelineOriginMs + targetTime / playbackRateValue
        guard let candidate = DocumentTimeline.safeAdd(finishTimelineMs / 1000.0, to: origin) else {
            return playState == "finished" ? origin : nil
        }
        if playState == "finished", candidate > clock.now() {
            return origin
        }
        return candidate
    }

    func updateFinishedState(didSeek: Bool, dispatchEvents: Bool = true) throws {
        if let delegate {
            try owner?.drainTerminatedHandles()
            if delegate.playState == "finished" {
                try settleFinished(dispatchEvent: dispatchEvents)
            }
            return
        }
        guard let startTimeMs, holdTimeMs == nil, let now = timelineNowMs() else { return }
        let end = effectiveTiming.endTime
        let unconstrained = (now - startTimeMs) * playbackRateValue
        let reachedEnd =
            (playbackRateValue > 0 && unconstrained >= end)
            || (playbackRateValue < 0 && unconstrained <= 0)
        guard reachedEnd else { return }
        let limit = playbackRateValue > 0 ? end : 0
        holdTimeMs = didSeek ? unconstrained : limit
        try settleFinished(dispatchEvent: dispatchEvents)
    }

    func settleFinished(dispatchEvent: Bool, currentTimeOverride: Double? = nil) throws {
        guard let owner, let object else { return }
        if dispatchEvent, !finishedEventFired {
            let finishCurrentTime = currentTimeOverride ?? currentTimeMs
            let finishTimelineTime = timelineNowMs()
            finishedEventFired = true
            owner.enqueuePlaybackEvent(
                type: "finish",
                object: object,
                animation: self,
                currentTime: finishCurrentTime,
                timelineTime: finishTimelineTime
            )
        }
        if !finishedSettled {
            finishedSettled = true
            if let promise = finishedPromise {
                try owner.context.resolve(promise, with: .object(object))
            }
            // Web Animations 1 §6.4.9 resolves the finished promise before the queued finish event.
            owner.events.afterCallback()
        }
        if !isRelevant {
            owner.pruneIrrelevant()
        }
    }

    func handleExternalCancel() throws {
        guard let owner else { return }
        let pendingPromise = finishedSettled ? nil : finishedPromise
        resetFinishedPromise()
        if let object {
            owner.cancelQueuedEvents(for: object, type: "finish")
            owner.enqueuePlaybackEvent(
                type: "cancel",
                object: object,
                animation: self,
                currentTime: nil,
                timelineTime: timelineNowMs()
            )
        }
        if let promise = pendingPromise {
            try owner.context.reject(
                promise,
                because: JSHostException("AbortError", "The animation was aborted")
            )
            owner.events.afterCallback()
        }
        owner.pruneIrrelevant()
    }

    private func resetFinishedPromise() {
        finishedPromise = nil
        finishedSettled = false
        finishedEventFired = false
    }

    func ready(in context: JSContext) throws -> JSValue {
        if let readyPromise { return readyPromise.value }
        let promise = try context.makePromise(handled: true)
        readyPromise = promise
        if let object {
            try context.resolve(promise, with: .object(object))
        }
        return promise.value
    }

    func finished(in context: JSContext) throws -> JSValue {
        try updateFinishedState(didSeek: false, dispatchEvents: false)
        if let finishedPromise { return finishedPromise.value }
        let promise = try context.makePromise(handled: true)
        finishedPromise = promise
        if finishedSettled || playState == "finished", let object {
            finishedSettled = true
            try context.resolve(promise, with: .object(object))
        }
        return promise.value
    }

    private func canAttachToEngineTimeline() -> Bool {
        guard delegate == nil,
            kind == .script,
            !hasNullTimeline,
            let owner,
            owner.timeline != nil,
            let effect,
            effect.target != nil
        else { return false }
        if let tlState = timelineObject?.hostState as? TimelineState,
            let bridge = owner.bridge,
            tlState.bridge !== bridge
        {
            return false
        }
        return true
    }

    private func attachToTimelineIfNeeded() {
        guard canAttachToEngineTimeline(),
            let owner,
            let timeline = owner.timeline,
            let effect,
            let target = effect.target,
            let object
        else { return }
        guard let (cssEffect, binding) = rendererEffect() else { return }
        let snapshot = timeline.addWebAnimation(
            on: target,
            effect: cssEffect,
            id: id,
            scriptTimeline: binding
        )
        if usesProgressTimeline { owner.bridge?.clientGeometry?.refreshScrollTimelines() }
        let newDelegate = TimelineAnimationDelegate(
            timeline: timeline,
            handle: snapshot.handle,
            snapshot: snapshot,
            bridge: owner.bridge
        )
        delegate = newDelegate
        element = target
        pseudoElement = effect.pseudoElement
        keyframes = effect.keyframes
        timing = effect.timing
        if playbackRateValue != 1.0 {
            try? newDelegate.setPlaybackRate(playbackRateValue)
        }
        owner.detachFromStandaloneTracking(self)
        owner.registerWrapper(handle: snapshot.handle, animation: self, object: object)
        owner.bridge?.animatedStylesChanged = true
        owner.bridge?.needsPaint = true
    }

    private func detachFromTimelinePreservingState() {
        guard let delegate, let owner, kind == .script else { return }
        let current = delegate.currentTimeMs
        let start = delegate.startTimeMs.map { $0 - timelineOriginMs }
        let rate = delegate.playbackRate
        let state = delegate.playState
        let handle = delegate.handle
        delegate.remove()
        self.delegate = nil
        owner.removeWrapper(handle: handle)
        playbackRateValue = rate
        switch state {
        case "paused":
            holdTimeMs = current
            startTimeMs = nil
        case "running", "finished":
            holdTimeMs = nil
            startTimeMs = start
        default:
            holdTimeMs = nil
            startTimeMs = nil
        }
        owner.registerIfActive(self)
    }

    private func rendererEffect() -> (CSSAnimationEffect, DocumentTimeline.ScriptProgressTimelineBinding?)? {
        guard let owner, let effect else { return nil }
        var cssEffect = owner.makeCSSEffect(
            keyframes: effect.keyframes,
            timing: effect.timing,
            composite: effect.composite
        )
        let progress = owner.configureProgressTimelineEffect(
            &cssEffect,
            target: effect.target,
            timelineObject: timelineObject,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd
        )
        // Inactive timelines keep the animation attached but contribute no style.
        if usesProgressTimeline && !progress.drives { cssEffect.timeline = .none }
        return (cssEffect, progress.binding)
    }

    func syncEffectToTimeline() throws {
        if let delegate, kind == .script, let owner, let (cssEffect, binding) = rendererEffect() {
            delegate.updateEffect(cssEffect, scriptTimeline: binding)
            if usesProgressTimeline { owner.bridge?.clientGeometry?.refreshScrollTimelines() }
            if finishedSettled || finishedEventFired, delegate.playState != "finished" {
                resetFinishedPromise()
            }
            owner.registerIfActive(self)
            try updateFinishedState(didSeek: false)
        }
    }

    func retargetOnTimeline(to newTarget: Node?) throws {
        if let delegate, kind == .script {
            if let newTarget {
                delegate.retarget(to: newTarget)
            } else {
                detachFromTimelinePreservingState()
            }
        } else if delegate == nil, newTarget != nil, playState != "idle" {
            let savedHold = holdTimeMs
            let savedStart = startTimeMs
            let savedState = playState
            attachToTimelineIfNeeded()
            if let delegate {
                if savedState == "paused" {
                    try delegate.pause()
                    if let savedHold { try delegate.setCurrentTime(savedHold) }
                } else if let savedStart {
                    try delegate.setStartTime(savedStart + timelineOriginMs)
                }
            }
        }
    }

    func persist() {
        replaceState = "persisted"
    }

    func detachEffect() {
        effect?.animation = nil
        effectObject = nil
        effectDetached = true
        element = nil
        pseudoElement = nil
        keyframes = []
        if delegate != nil, kind == .script {
            detachFromTimelinePreservingState()
        }
    }

    func setEffect(_ value: JSValue) throws {
        switch value {
        case .null, .undefined:
            detachEffect()
        case .object(let object):
            guard let newEffect = object.hostState as? ScriptKeyframeEffect else {
                throw JSError.type("Expected an AnimationEffect")
            }
            guard newEffect !== effect else { return }
            if let previousAnimation = newEffect.animation, previousAnimation !== self {
                previousAnimation.detachEffect()
            }
            effect?.animation = nil
            effectObject = object
            effectDetached = false
            newEffect.animation = self
            element = newEffect.target
            pseudoElement = newEffect.pseudoElement
            keyframes = newEffect.effectiveKeyframes()
            timing = newEffect.effectiveTiming()
            if let delegate, kind == .script {
                if let newTarget = newEffect.target {
                    delegate.retarget(to: newTarget)
                    try syncEffectToTimeline()
                } else {
                    detachFromTimelinePreservingState()
                }
            } else if delegate == nil, newEffect.target != nil, playState != "idle" {
                let savedHold = holdTimeMs
                let savedStart = startTimeMs
                let savedState = playState
                attachToTimelineIfNeeded()
                if let delegate {
                    if savedState == "paused" {
                        try delegate.pause()
                        if let savedHold { try delegate.setCurrentTime(savedHold) }
                    } else if let savedStart {
                        try delegate.setStartTime(savedStart + timelineOriginMs)
                    }
                }
            }
        default:
            throw JSError.type("Expected an AnimationEffect")
        }
    }

    func setTimeline(_ value: JSValue) throws {
        switch value {
        case .null, .undefined:
            if hasNullTimeline { return }
            let ct = currentTimeMs
            let wasActive = playState != "idle"
            if delegate != nil, kind == .script {
                detachFromTimelinePreservingState()
            }
            hasNullTimeline = true
            timelineObject = nil
            timelineOriginMs = 0
            if wasActive {
                holdTimeMs = ct
                startTimeMs = nil
            } else {
                holdTimeMs = nil
                startTimeMs = nil
            }
        case .object(let object):
            let newState = try TimelineState.from(value)
            if timelineObject === object { return }
            let ct = currentTimeMs
            let oldState = playState
            let wasProgressBased = usesProgressTimeline
            if delegate != nil, kind == .script, newState.bridge !== owner?.bridge {
                detachFromTimelinePreservingState()
            }
            hasNullTimeline = false
            timelineObject = object
            timelineOriginMs = newState.origin
            if let delegate {
                if wasProgressBased || newState.isProgressBased {
                    try syncEffectToTimeline()
                }
                if !newState.isProgressBased, oldState == "running", let ct {
                    try delegate.setCurrentTime(ct)
                }
            } else if oldState == "paused" {
                holdTimeMs = ct
                startTimeMs = nil
            } else if oldState != "idle", let ct {
                if canAttachToEngineTimeline() {
                    attachToTimelineIfNeeded()
                    if let delegate { try delegate.setCurrentTime(ct) }
                } else if let now = timelineNowMs(), playbackRateValue != 0 {
                    startTimeMs = now - ct / playbackRateValue
                    holdTimeMs = nil
                } else {
                    holdTimeMs = ct
                }
            }
            owner?.registerIfActive(self)
        default:
            throw JSError.type("Expected an AnimationTimeline")
        }
    }

    func setRange(_ range: AnimationRangeEdge, isStart: Bool) throws {
        if isStart { rangeStart = range } else { rangeEnd = range }
        try syncEffectToTimeline()
        owner?.bridge?.animatedStylesChanged = true
        owner?.bridge?.needsPaint = true
    }

    func commitStyles() throws {
        guard let effect = effect else { return }
        guard let target = effect.target else { return }
        if let pseudo = effect.pseudoElement, !pseudo.isEmpty {
            throw JSHostException(
                "NoModificationAllowedError",
                "Cannot commit styles for a pseudo-element"
            )
        }
        guard target.isElement else { return }
        guard let owner, let bridge = owner.bridge else { return }
        guard target.root(composed: true) === bridge.document else {
            throw JSHostException(
                "InvalidStateError",
                "Cannot commit styles for a disconnected element"
            )
        }
        owner.syncAnimations?(.element(target, subtree: false))
        let computed = bridge.computedStyle(target, nil)
        if computed["display"]?.lowercased() == "none" {
            throw JSHostException(
                "InvalidStateError",
                "Cannot commit styles for an element that is not being rendered"
            )
        }
        let frames = effect.effectiveKeyframes()
        var properties: [String] = []
        var seen = Set<String>()
        for frame in frames {
            for (name, _) in ScriptAnimations.expandKeyframeProperties(frame.properties) {
                if seen.insert(name).inserted {
                    properties.append(name)
                }
            }
        }
        let style = bridge.elementStyle(for: target)
        for prop in properties {
            let value = computed[prop] ?? CSSInterpolation.initialValue(for: prop)
            style.set(property: prop, value: value, priority: "")
        }
    }

    func setCurrentTime(_ ms: Double?) throws {
        if delegate == nil, ms != nil {
            let wasPausedOrIdle = startTimeMs == nil
            attachToTimelineIfNeeded()
            if wasPausedOrIdle, let delegate {
                try delegate.pause()
            }
        }
        if let delegate {
            try delegate.setCurrentTime(ms)
            if finishedSettled || finishedEventFired, delegate.playState != "finished" {
                resetFinishedPromise()
            }
            owner?.registerIfActive(self)
            try updateFinishedState(didSeek: true)
            return
        }
        guard let ms else {
            if currentTimeMs != nil {
                throw JSError.type("Cannot set currentTime to null when already resolved")
            }
            return
        }
        if let now = timelineNowMs(), startTimeMs != nil, playbackRateValue != 0 {
            startTimeMs = now - ms / playbackRateValue
            holdTimeMs = nil
        } else {
            holdTimeMs = ms
        }
        let end = effectiveTiming.endTime
        if finishedSettled || finishedEventFired {
            let stillFinished =
                (playbackRateValue > 0 && ms >= end)
                || (playbackRateValue < 0 && ms <= 0)
            if !stillFinished { resetFinishedPromise() }
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: true)
    }

    func setStartTime(_ ms: Double?) throws {
        if delegate == nil, ms != nil {
            attachToTimelineIfNeeded()
        }
        if let delegate {
            try delegate.setStartTime(ms.map { $0 + timelineOriginMs })
            if finishedSettled || finishedEventFired, delegate.playState != "finished" {
                resetFinishedPromise()
            }
            owner?.registerIfActive(self)
            try updateFinishedState(didSeek: false)
            return
        }
        guard let ms else {
            let wasFinished = playState == "finished"
            if let ct = currentTimeMs { holdTimeMs = ct }
            startTimeMs = nil
            if wasFinished || finishedSettled || finishedEventFired { resetFinishedPromise() }
            owner?.registerIfActive(self)
            return
        }
        startTimeMs = ms
        if playbackRateValue != 0 {
            holdTimeMs = nil
        }
        let end = effectiveTiming.endTime
        if finishedSettled || finishedEventFired, let ct = currentTimeMs {
            let stillFinished =
                (playbackRateValue > 0 && ct >= end)
                || (playbackRateValue < 0 && ct <= 0)
            if !stillFinished { resetFinishedPromise() }
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: false)
    }

    func setPlaybackRate(_ rate: Double) throws {
        if let delegate {
            try delegate.setPlaybackRate(rate)
            if finishedSettled || finishedEventFired, delegate.playState != "finished" {
                resetFinishedPromise()
            }
            owner?.registerIfActive(self)
            try updateFinishedState(didSeek: false)
            return
        }
        let previous = currentTimeMs
        playbackRateValue = rate
        if let previous, startTimeMs != nil, let now = timelineNowMs() {
            if rate != 0 {
                startTimeMs = now - previous / rate
                holdTimeMs = nil
            } else {
                holdTimeMs = previous
            }
        }
        let end = effectiveTiming.endTime
        if finishedSettled || finishedEventFired, let ct = currentTimeMs {
            let stillFinished =
                (rate > 0 && ct >= end)
                || (rate < 0 && ct <= 0)
            if !stillFinished { resetFinishedPromise() }
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: false)
    }

    func play() throws {
        if delegate == nil {
            let savedHold = holdTimeMs
            let savedRate = playbackRateValue
            attachToTimelineIfNeeded()
            if let delegate {
                let end = effectiveTiming.endTime
                if savedRate < 0, end.isInfinite, savedHold.map({ $0 <= 0 }) ?? true {
                    throw JSHostException(
                        "InvalidStateError",
                        "Cannot play an infinite animation in reverse"
                    )
                }
                if let savedHold {
                    try delegate.setCurrentTime(savedHold)
                }
                try delegate.play()
                if finishedSettled || finishedEventFired { resetFinishedPromise() }
                owner?.registerIfActive(self)
                try updateFinishedState(didSeek: false)
                return
            }
        }
        if let delegate {
            try delegate.play()
            if finishedSettled || finishedEventFired { resetFinishedPromise() }
            owner?.registerIfActive(self)
            try updateFinishedState(didSeek: false)
            return
        }
        let current = currentTimeMs
        let end = effectiveTiming.endTime
        if playbackRateValue > 0, current.map({ $0 < 0 || $0 >= end }) ?? true {
            holdTimeMs = 0
        } else if playbackRateValue < 0, current.map({ $0 <= 0 || $0 > end }) ?? true {
            guard end.isFinite else {
                throw JSHostException("InvalidStateError", "Cannot play an infinite animation in reverse")
            }
            holdTimeMs = end
        } else if playbackRateValue == 0, current == nil {
            holdTimeMs = 0
        }
        let effective = holdTimeMs ?? current ?? 0
        if let now = timelineNowMs() {
            if playbackRateValue != 0 {
                startTimeMs = now - effective / playbackRateValue
                holdTimeMs = nil
            } else {
                startTimeMs = now
                holdTimeMs = effective
            }
        } else {
            startTimeMs = nil
            holdTimeMs = effective
        }
        if finishedSettled || finishedEventFired {
            resetFinishedPromise()
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: false)
    }

    func pause() throws {
        if delegate == nil {
            let savedHold = holdTimeMs
            attachToTimelineIfNeeded()
            if let delegate, let savedHold {
                try delegate.setCurrentTime(savedHold)
            }
        }
        if let delegate {
            let wasFinished = delegate.playState == "finished"
            try delegate.pause()
            if wasFinished || finishedSettled || finishedEventFired {
                resetFinishedPromise()
            }
            owner?.registerIfActive(self)
            return
        }
        if playState == "paused" { return }
        let wasFinished = playState == "finished"
        let end = effectiveTiming.endTime
        if let current = currentTimeMs {
            holdTimeMs = current
        } else if playbackRateValue >= 0 {
            holdTimeMs = 0
        } else {
            guard end.isFinite else {
                throw JSHostException("InvalidStateError", "Cannot pause an infinite animation in reverse")
            }
            holdTimeMs = end
        }
        startTimeMs = nil
        if wasFinished || finishedSettled || finishedEventFired {
            resetFinishedPromise()
        }
        owner?.registerIfActive(self)
    }

    func cancel() throws {
        let wasActive = playState != "idle"
        if let delegate {
            try delegate.cancel()
        } else {
            holdTimeMs = nil
            startTimeMs = nil
        }
        if wasActive, let owner {
            if let promise = finishedPromise, !finishedSettled {
                try owner.context.reject(
                    promise,
                    because: JSHostException("AbortError", "The animation was aborted")
                )
            }
            resetFinishedPromise()
            if let object {
                owner.cancelQueuedEvents(for: object, type: "finish")
                owner.enqueuePlaybackEvent(
                    type: "cancel",
                    object: object,
                    animation: self,
                    currentTime: nil,
                    timelineTime: timelineNowMs()
                )
            }
            owner.pruneIrrelevant()
        }
    }

    func finish() throws {
        if delegate == nil {
            attachToTimelineIfNeeded()
        }
        if let delegate {
            try delegate.finish()
            try settleFinished(dispatchEvent: true)
            return
        }
        guard playbackRateValue != 0 else {
            throw JSHostException("InvalidStateError", "Cannot finish an animation with zero playbackRate")
        }
        let end = effectiveTiming.endTime
        if playbackRateValue > 0, end.isInfinite {
            throw JSHostException("InvalidStateError", "Cannot finish an infinite animation")
        }
        let limit = playbackRateValue > 0 ? end : 0
        holdTimeMs = limit
        startTimeMs = timelineNowMs().map { $0 - limit / playbackRateValue }
        try settleFinished(dispatchEvent: true)
    }

    func reverse() throws {
        let previous = playbackRate
        guard previous != 0 else { return }
        try setPlaybackRate(-previous)
        do {
            try play()
        } catch {
            try? setPlaybackRate(previous)
            throw error
        }
    }
}

/// Realm-owned controller for Web Animations 1 interfaces (`Animation`, `CSSAnimation`,
/// `CSSTransition`) and script-driven `Element.animate(...)` instances.
final class ScriptAnimations {
    unowned let context: JSContext
    unowned let events: EventInterfaces
    private let clock: PerformanceClock
    private let origin: ContinuousClock.Instant
    fileprivate weak var timeline: DocumentTimeline?
    weak var bridge: ScriptBridge?
    private var nextOrder: UInt64 = 0
    private var nextPlaybackEventID: UInt64 = 0

    private var installedInterfaces:
        (
            effect: JSObject,
            keyframeEffect: JSObject,
            animation: JSObject,
            cssAnimation: JSObject,
            cssTransition: JSObject
        )?

    private func ensureInterfaces() -> (
        effect: JSObject,
        keyframeEffect: JSObject,
        animation: JSObject,
        cssAnimation: JSObject,
        cssTransition: JSObject
    ) {
        if let installedInterfaces { return installedInterfaces }
        let box = OwnerBox()
        box.animations = self
        let effect = context.makeLazyHostInterface("AnimationEffect") { interface in
            interface.method("getTiming", length: 0) { [weak box] receiver, _ in
                guard let owner = box?.animations else { throw JSError.host("Animation realm closed") }
                let effect = try Self.requireEffect(receiver)
                return try effect.effectiveTiming().timingObject(in: owner.context)
            }
            interface.method("getComputedTiming", length: 0) { [weak box] receiver, _ in
                guard let owner = box?.animations else { throw JSError.host("Animation realm closed") }
                let effect = try Self.requireEffect(receiver)
                let animation = effect.animation
                if let animation {
                    try animation.updateFinishedState(didSeek: false, dispatchEvents: false)
                }
                let localTime = effect.animation?.effectCurrentTimeMs
                let rate = effect.animation?.playbackRate ?? 1.0
                let timing = animation?.resolvedProgressTiming() ?? effect.effectiveTiming()
                return try timing.computedTimingObject(
                    in: owner.context,
                    localTime: localTime,
                    playbackRate: rate
                )
            }
            interface.method("updateTiming", length: 0) { [weak box] receiver, arguments in
                guard let owner = box?.animations else { throw JSError.host("Animation realm closed") }
                let effect = try Self.requireEffect(receiver)
                var updated = effect.effectiveTiming()
                if let arg = arguments.first {
                    try owner.applyTimingDictionary(arg, to: &updated)
                }
                try effect.updateTiming(updated)
                return .undefined
            }
        }

        let keyframeEffectInterface = context.makeLazyHostInterface(
            "KeyframeEffect",
            length: 1,
            inheriting: effect
        ) { [weak box] object, arguments in
            guard let owner = box?.animations else { throw JSError.host("Animation realm closed") }
            guard let first = arguments.first else {
                throw JSError.type("KeyframeEffect constructor requires at least 1 argument")
            }
            if arguments.count == 1, case .object(let srcObj) = first,
                let source = srcObj.hostState as? ScriptKeyframeEffect
            {
                let copied = ScriptKeyframeEffect(
                    owner: owner,
                    target: source.target,
                    pseudoElement: source.pseudoElement,
                    composite: source.composite,
                    keyframes: source.effectiveKeyframes(),
                    timing: source.effectiveTiming()
                )
                copied.object = object
                object.hostState = copied
                return
            }

            let target: Node?
            switch first {
            case .null, .undefined:
                target = nil
            case .object(let targetObj):
                guard let node = owner.bridge?.nodeWrapperTarget(targetObj), node.isElement else {
                    throw JSError.type("KeyframeEffect target must be an Element or null")
                }
                target = node
            default:
                throw JSError.type("KeyframeEffect target must be an Element or null")
            }
            let keyframes = try owner.parseKeyframes(arguments.dropFirst().first ?? .undefined)
            let parsed = try owner.parseEffectOptions(arguments.dropFirst(2).first ?? .undefined)
            let effect = ScriptKeyframeEffect(
                owner: owner,
                target: target,
                pseudoElement: parsed.pseudoElement,
                composite: parsed.composite ?? "replace",
                keyframes: keyframes,
                timing: parsed.timing
            )
            effect.object = object
            object.hostState = effect
        }
        let installedKeyframeEffect = keyframeEffectInterface.prototype

        let animationInterface = context.makeLazyHostInterface(
            "Animation",
            length: 0,
            inheriting: events.targetPrototype
        ) { object, arguments in
            guard let owner = box.animations else { throw JSError.host("Animation realm closed") }
            var effectObject: JSObject?
            var effectState: ScriptKeyframeEffect?
            if let effectArg = arguments.first {
                switch effectArg {
                case .null, .undefined:
                    break
                case .object(let candidate):
                    guard let state = candidate.hostState as? ScriptKeyframeEffect else {
                        throw JSError.type("Expected an AnimationEffect")
                    }
                    effectObject = candidate
                    effectState = state
                default:
                    throw JSError.type("Expected an AnimationEffect")
                }
            }

            let timelineObject: JSObject?
            let hasNullTimeline: Bool
            let timelineOriginMs: Double
            if arguments.count >= 2 {
                switch arguments[1] {
                case .undefined:
                    timelineObject = owner.bridge?.defaultDocumentTimeline()
                    hasNullTimeline = timelineObject == nil
                    timelineOriginMs =
                        (timelineObject?.hostState as? TimelineState)?.origin ?? 0
                case .null:
                    timelineObject = nil
                    hasNullTimeline = true
                    timelineOriginMs = 0
                case .object(let candidate):
                    let tlState = try TimelineState.from(arguments[1])
                    timelineObject = candidate
                    hasNullTimeline = false
                    timelineOriginMs = tlState.origin
                default:
                    throw JSError.type("Expected an AnimationTimeline")
                }
            } else {
                timelineObject = owner.bridge?.defaultDocumentTimeline()
                hasNullTimeline = timelineObject == nil
                timelineOriginMs =
                    (timelineObject?.hostState as? TimelineState)?.origin ?? 0
            }

            if let prevAnimation = effectState?.animation {
                prevAnimation.detachEffect()
            }
            let state = ScriptAnimation(
                kind: .script,
                creationOrder: owner.allocateOrder(),
                owner: owner,
                element: effectState?.target,
                pseudoElement: effectState?.pseudoElement,
                keyframes: effectState?.effectiveKeyframes() ?? [],
                timing: effectState?.effectiveTiming() ?? ScriptEffectTiming(),
                effectObject: effectObject,
                timelineObject: timelineObject,
                hasNullTimeline: hasNullTimeline,
                timelineOriginMs: timelineOriginMs
            )
            state.object = object
            object.hostState = state
            effectState?.animation = state
        }
        let installedAnimation = animationInterface.prototype

        let installedCSSAnimation = context.makeLazyHostInterface(
            "CSSAnimation",
            inheriting: installedAnimation
        ) { interface in
            interface.getter("animationName") { receiver in
                let animation = try Self.requireAnimation(receiver)
                guard case .cssAnimation(let name) = animation.kind else {
                    throw JSError.type("Expected a CSSAnimation")
                }
                return .string(name)
            }
        }

        let installedCSSTransition = context.makeLazyHostInterface(
            "CSSTransition",
            inheriting: installedAnimation
        ) { interface in
            interface.getter("transitionProperty") { receiver in
                let animation = try Self.requireAnimation(receiver)
                guard case .cssTransition(let property) = animation.kind else {
                    throw JSError.type("Expected a CSSTransition")
                }
                return .string(property)
            }
        }

        // Install remaining Animation and KeyframeEffect members
        let pair = (
            effect: effect,
            keyframeEffect: installedKeyframeEffect,
            animation: installedAnimation,
            cssAnimation: installedCSSAnimation,
            cssTransition: installedCSSTransition
        )
        installedInterfaces = pair
        installEffectAndAnimationMembers(
            keyframeEffectInterface: keyframeEffectInterface,
            animationInterface: animationInterface
        )
        return pair
    }

    var animationEffectPrototype: JSObject { ensureInterfaces().effect }
    var keyframeEffectPrototype: JSObject { ensureInterfaces().keyframeEffect }
    var animationPrototype: JSObject { ensureInterfaces().animation }
    var cssAnimationPrototype: JSObject { ensureInterfaces().cssAnimation }
    var cssTransitionPrototype: JSObject { ensureInterfaces().cssTransition }

    private struct Tracked {
        let animation: ScriptAnimation
        let object: JSObject
    }

    private struct WeakTracked {
        weak var animation: ScriptAnimation?
        weak var object: JSObject?
    }

    private struct PendingPlaybackEvent {
        let id: UInt64
        let type: String
        let object: JSObject
        weak var animation: ScriptAnimation?
        let currentTime: Double?
        let timelineTime: Double?
        let due: ContinuousClock.Instant
    }

    private var tracked: [Tracked] = []
    private var timelineWrappers: [DocumentTimeline.AnimationHandle: Tracked] = [:]
    private var liveWrappers: [DocumentTimeline.AnimationHandle: WeakTracked] = [:]
    private var pendingPlaybackEvents: [PendingPlaybackEvent] = []

    /// Flushes pending CSS style updates on `Page` before `getAnimations()`.
    var syncAnimations: ((AnimationScope) -> Void)?

    enum AnimationScope {
        case element(Node, subtree: Bool)
        case treeRoot(Node)
    }

    private final class OwnerBox {
        weak var animations: ScriptAnimations?
    }

    init(
        context: JSContext,
        events: EventInterfaces,
        clock: PerformanceClock,
        origin: ContinuousClock.Instant? = nil,
        timeline: DocumentTimeline? = nil
    ) {
        self.context = context
        self.events = events
        self.clock = clock
        self.origin = origin ?? clock.now()
        self.timeline = timeline

        context.defineLazyGlobals(schema: LazyWebAPIs.animations.schema) { [weak self] index in
            guard let self else { return }
            let pair = self.ensureInterfaces()
            let name = LazyWebAPIs.animations[index]
            let prototype: JSObject =
                switch name {
                case "AnimationEffect": pair.effect
                case "KeyframeEffect": pair.keyframeEffect
                case "Animation": pair.animation
                case "CSSAnimation": pair.cssAnimation
                case "CSSTransition": pair.cssTransition
                default: pair.animation
                }
            self.context.exposeLazyGlobal(name, for: prototype)
        }
    }

    private func installEffectAndAnimationMembers(
        keyframeEffectInterface: JSHostInterface,
        animationInterface: JSHostInterface
    ) {
        installKeyframeEffectMembers(on: keyframeEffectInterface)
        installAnimationMembers(on: animationInterface)
    }

    private func requireState(_ receiver: JSValue) throws -> ScriptAnimation {
        try Self.requireAnimation(receiver)
    }

    private static func requireAnimation(_ receiver: JSValue) throws -> ScriptAnimation {
        guard case .object(let object) = receiver,
            let state = object.hostState as? ScriptAnimation
        else { throw JSError.type("Expected an Animation") }
        return state
    }

    private static func requireEffect(_ receiver: JSValue) throws -> ScriptKeyframeEffect {
        guard case .object(let object) = receiver,
            let state = object.hostState as? ScriptKeyframeEffect
        else { throw JSError.type("Expected an AnimationEffect") }
        return state
    }

    private static func requireKeyframeEffect(_ receiver: JSValue) throws -> ScriptKeyframeEffect {
        guard case .object(let object) = receiver,
            let state = object.hostState as? ScriptKeyframeEffect
        else { throw JSError.type("Expected a KeyframeEffect") }
        return state
    }

    private func installKeyframeEffectMembers(on interface: JSHostInterface) {
        interface.accessor(
            "target",
            get: { [weak self] receiver in
                guard let self else { return .null }
                let effect = try Self.requireKeyframeEffect(receiver)
                guard let target = effect.target, let bridge else { return .null }
                return bridge.wrap(target)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let effect = try Self.requireKeyframeEffect(receiver)
                switch value {
                case .null, .undefined:
                    try effect.setTarget(nil)
                case .object(let object):
                    guard let node = bridge?.nodeWrapperTarget(object), node.isElement else {
                        throw JSError.type("KeyframeEffect target must be an Element or null")
                    }
                    try effect.setTarget(node)
                default:
                    throw JSError.type("KeyframeEffect target must be an Element or null")
                }
            }
        )
        interface.accessor(
            "pseudoElement",
            get: { receiver in
                let effect = try Self.requireKeyframeEffect(receiver)
                return effect.pseudoElement.map(JSValue.string) ?? .null
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let effect = try Self.requireKeyframeEffect(receiver)
                let normalized = try parsePseudoElement(value)
                effect.setPseudoElement(normalized)
            }
        )
        interface.accessor(
            "composite",
            get: { receiver in
                let effect = try Self.requireKeyframeEffect(receiver)
                return .string(effect.composite)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let effect = try Self.requireKeyframeEffect(receiver)
                try effect.setComposite(try validateEffectComposite(context.string(value)))
            }
        )
        interface.method("getKeyframes", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let effect = try Self.requireKeyframeEffect(receiver)
            let frames = effect.effectiveKeyframes()
            let offsets = Self.computedOffsets(for: frames)
            var result: [JSValue] = []
            result.reserveCapacity(frames.count)
            for (index, frame) in frames.enumerated() {
                let object = try context.makeObject()
                for (cssName, value) in frame.properties {
                    let idlName = Self.idlPropertyName(from: cssName)
                    object[idlName] = .string(value)
                }
                object["offset"] = frame.offset.map(JSValue.number) ?? .null
                object["computedOffset"] = .number(offsets[index])
                object["easing"] = .string(frame.easing)
                object["composite"] = .string(frame.composite)
                result.append(.object(object))
            }
            return try context.makeArray(result)
        }
        interface.method("setKeyframes", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let effect = try Self.requireKeyframeEffect(receiver)
            let frames = try parseKeyframes(arguments.first ?? .null)
            try effect.setKeyframes(frames)
            return .undefined
        }
    }

    private func installAnimationMembers(on interface: JSHostInterface) {
        interface.accessor(
            "id",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try requireState(receiver).id)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                state.id = try context.string(value)
            }
        )
        interface.getter("playState") { [weak self] receiver in
            guard let self else { return .undefined }
            let state = try requireState(receiver)
            try state.updateFinishedState(didSeek: false, dispatchEvents: false)
            return .string(state.playState)
        }
        interface.getter("pending") { [weak self] receiver in
            guard let self else { return .undefined }
            _ = try requireState(receiver)
            return .boolean(false)
        }
        interface.getter("replaceState") { [weak self] receiver in
            guard let self else { return .undefined }
            return .string(try requireState(receiver).replaceState)
        }
        interface.accessor(
            "currentTime",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let state = try requireState(receiver)
                try state.updateFinishedState(didSeek: false, dispatchEvents: false)
                return state.currentTimeValue()
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                let ms: Double?
                switch value {
                case .null, .undefined: ms = nil
                default:
                    let number = try timelineTime(value, for: state)
                    guard number.isFinite else { throw JSError.type("Invalid currentTime") }
                    ms = number
                }
                try state.setCurrentTime(ms)
            }
        )
        interface.accessor(
            "startTime",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let state = try requireState(receiver)
                return state.startTimeValue()
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                let ms: Double?
                switch value {
                case .null, .undefined: ms = nil
                default:
                    let number = try timelineTime(value, for: state)
                    guard number.isFinite else { throw JSError.type("Invalid startTime") }
                    ms = number
                }
                try state.setStartTime(ms)
            }
        )
        interface.accessor(
            "playbackRate",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .number(try requireState(receiver).playbackRate)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                let rate = try context.number(value)
                guard rate.isFinite else { throw JSError.type("Invalid playbackRate") }
                try state.setPlaybackRate(rate)
            }
        )
        interface.getter("ready") { [weak self] receiver in
            guard let self else { return .undefined }
            return try requireState(receiver).ready(in: context)
        }
        interface.getter("finished") { [weak self] receiver in
            guard let self else { return .undefined }
            return try requireState(receiver).finished(in: context)
        }
        for type in ["finish", "cancel", "remove"] {
            interface.accessor(
                "on" + type,
                get: { [weak self] receiver in
                    guard let self else { return .null }
                    let state = try requireState(receiver)
                    return state.listeners.handler(type, on: state.target)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let state = try requireState(receiver)
                    state.listeners.setHandler(type, on: state.target, to: value)
                }
            )
        }
        interface.method("play", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).play()
            return .undefined
        }
        interface.method("pause", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).pause()
            return .undefined
        }
        interface.method("cancel", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).cancel()
            return .undefined
        }
        interface.method("finish", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).finish()
            return .undefined
        }
        interface.method("reverse", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).reverse()
            return .undefined
        }
        interface.accessor(
            "effect",
            get: { [weak self] receiver in
                guard let self else { return .null }
                let state = try requireState(receiver)
                if let existing = state.effectObject { return .object(existing) }
                // Lazily materialize KeyframeEffect for CSS animations/transitions and
                // delegate-backed animations created by element.animate().
                guard !state.effectDetached, state.delegate != nil else {
                    return .null
                }
                let usesDelegate = state.delegate != nil && state.keyframes.isEmpty
                let effectObject = makeEffectObject(for: state, usesDelegateState: usesDelegate)
                state.effectObject = effectObject
                return .object(effectObject)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                try state.setEffect(value)
            }
        )
        interface.accessor(
            "timeline",
            get: { [weak self] receiver in
                guard let self else { return .null }
                let state = try requireState(receiver)
                if state.hasNullTimeline { return .null }
                if let timelineObject = state.timelineObject { return .object(timelineObject) }
                if let defaultTimeline = bridge?.defaultDocumentTimeline() {
                    state.timelineObject = defaultTimeline
                    return .object(defaultTimeline)
                }
                return .null
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                try state.setTimeline(value)
            }
        )
        for (name, keyPath) in [
            ("rangeStart", \ScriptAnimation.rangeStart),
            ("rangeEnd", \ScriptAnimation.rangeEnd),
        ] {
            interface.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let state = try requireState(receiver)
                    guard let bridge = state.owner?.bridge else { return .string("normal") }
                    return state[keyPath: keyPath].value(in: bridge, target: state.effect?.target)
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let state = try requireState(receiver)
                    let isStart = name == "rangeStart"
                    try state.setRange(try parseAnimationRange(value, isStart: isStart), isStart: isStart)
                }
            )
        }
        interface.method("persist", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).persist()
            return .undefined
        }
        interface.method("commitStyles", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try requireState(receiver).commitStyles()
            return .undefined
        }
        interface.method("updatePlaybackRate", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let state = try requireState(receiver)
            guard let first = arguments.first else { throw JSError.type("Missing playbackRate") }
            let rate = try context.number(first)
            guard rate.isFinite else { throw JSError.type("Invalid playbackRate") }
            try state.setPlaybackRate(rate)
            return .undefined
        }
    }

    func allocateOrder() -> UInt64 {
        nextOrder &+= 1
        return nextOrder
    }

    func timelineNowMs() -> Double {
        timeline?.currentTime ?? clock.timestamp(at: clock.now())
    }

    func track(_ animation: ScriptAnimation, object: JSObject) {
        guard !tracked.contains(where: { $0.animation === animation }) else { return }
        tracked.append(Tracked(animation: animation, object: object))
    }

    func detachFromStandaloneTracking(_ animation: ScriptAnimation) {
        tracked.removeAll { $0.animation === animation }
    }

    func registerWrapper(
        handle: DocumentTimeline.AnimationHandle,
        animation: ScriptAnimation,
        object: JSObject
    ) {
        liveWrappers[handle] = WeakTracked(animation: animation, object: object)
        timelineWrappers[handle] = Tracked(animation: animation, object: object)
    }

    func removeWrapper(handle: DocumentTimeline.AnimationHandle) {
        liveWrappers.removeValue(forKey: handle)
        timelineWrappers.removeValue(forKey: handle)
    }

    private func makeEffectObject(
        for state: ScriptAnimation,
        usesDelegateState: Bool
    ) -> JSObject {
        let object = context.makeHostObject(prototype: keyframeEffectPrototype)
        let effect = ScriptKeyframeEffect(
            owner: self,
            target: state.element,
            pseudoElement: state.pseudoElement,
            composite: "replace",
            keyframes: state.keyframes,
            timing: state.timing,
            usesDelegateState: usesDelegateState
        )
        effect.object = object
        effect.animation = state
        object.hostState = effect
        return object
    }

    func registerIfActive(_ animation: ScriptAnimation) {
        guard let object = animation.object else { return }
        if let delegate = animation.delegate as? TimelineAnimationDelegate {
            liveWrappers[delegate.handle] = WeakTracked(animation: animation, object: object)
            if animation.isRelevant || animation.hasPendingFinishNotification {
                timelineWrappers[delegate.handle] = Tracked(animation: animation, object: object)
            }
        } else if animation.isRelevant || animation.hasPendingFinishNotification {
            track(animation, object: object)
        }
    }

    func enqueuePlaybackEvent(
        type: String,
        object: JSObject,
        animation: ScriptAnimation,
        currentTime: Double?,
        timelineTime: Double?
    ) {
        nextPlaybackEventID &+= 1
        pendingPlaybackEvents.append(
            PendingPlaybackEvent(
                id: nextPlaybackEventID,
                type: type,
                object: object,
                animation: animation,
                currentTime: currentTime,
                timelineTime: timelineTime,
                due: clock.now()
            )
        )
    }

    func drainTerminatedHandles() throws {
        guard let timeline else { return }
        let terminated = timeline.pollTerminatedHandles()
        guard !terminated.isEmpty else { return }
        var pending:
            [(animation: ScriptAnimation, object: JSObject, outcome: DocumentTimeline.HandleTermination)] =
                []
        pending.reserveCapacity(terminated.count)
        for (handle, outcome) in terminated {
            if let entry = timelineWrappers[handle] {
                pending.append((entry.animation, entry.object, outcome))
            } else if let weakEntry = liveWrappers[handle],
                let animation = weakEntry.animation,
                let object = weakEntry.object
            {
                pending.append((animation, object, outcome))
            }
        }
        for item in pending {
            switch item.outcome {
            case .finished(let currentTimeMs):
                try item.animation.settleFinished(dispatchEvent: true, currentTimeOverride: currentTimeMs)
            case .canceled:
                try item.animation.handleExternalCancel()
            }
        }
    }

    func cancelQueuedEvents(for object: JSObject, type: String) {
        pendingPlaybackEvents.removeAll { $0.object === object && $0.type == type }
    }

    func pruneIrrelevant() {
        tracked.removeAll { !$0.animation.isRelevant && !$0.animation.hasPendingFinishNotification }
        if let timeline {
            timelineWrappers = timelineWrappers.filter { handle, entry in
                timeline.animation(for: handle) != nil
                    && (entry.animation.isRelevant || entry.animation.hasPendingFinishNotification)
            }
        }
        liveWrappers = liveWrappers.filter { $0.value.object != nil && $0.value.animation != nil }
    }

    private func wrapSnapshot(_ snapshot: DocumentTimeline.AnimationSnapshot, in timeline: DocumentTimeline)
        -> JSObject
    {
        if let existing = timelineWrappers[snapshot.handle] {
            return existing.object
        }
        if let weakEntry = liveWrappers[snapshot.handle],
            let state = weakEntry.animation,
            let object = weakEntry.object
        {
            if state.isRelevant || state.hasPendingFinishNotification {
                timelineWrappers[snapshot.handle] = Tracked(animation: state, object: object)
            }
            return object
        }
        let delegate = TimelineAnimationDelegate(
            timeline: timeline,
            handle: snapshot.handle,
            snapshot: snapshot,
            bridge: bridge
        )
        let prototype: JSObject
        let kind: ScriptAnimation.Kind
        switch snapshot.kind {
        case .cssAnimation(let name):
            prototype = cssAnimationPrototype
            kind = .cssAnimation(name: name)
        case .cssTransition(let property):
            prototype = cssTransitionPrototype
            kind = .cssTransition(property: property)
        case .webAnimation:
            prototype = animationPrototype
            kind = .script
        }
        let object = context.makeHostObject(prototype: prototype)
        let defaultTimeline = bridge?.defaultDocumentTimeline()
        let state = ScriptAnimation(
            kind: kind,
            creationOrder: allocateOrder(),
            owner: self,
            element: snapshot.target,
            pseudoElement: snapshot.pseudoElement.isEmpty ? nil : snapshot.pseudoElement,
            id: snapshot.id,
            delegate: delegate,
            timelineObject: defaultTimeline,
            hasNullTimeline: defaultTimeline == nil
        )
        state.object = object
        object.hostState = state
        liveWrappers[snapshot.handle] = WeakTracked(animation: state, object: object)
        timelineWrappers[snapshot.handle] = Tracked(animation: state, object: object)
        return object
    }

    /// `Element.prototype.animate(keyframes, options)` per Web Animations 1 §6.16.
    func animate(element: Node, arguments: [JSValue]) throws -> JSValue {
        guard let keyframesArg = arguments.first else {
            throw JSError.type("Element.animate requires at least 1 argument")
        }
        let keyframes = try parseKeyframes(keyframesArg)
        let parsed = try parseEffectOptions(arguments.dropFirst().first ?? .undefined)
        let timing = parsed.timing
        let id = parsed.id
        let defaultTimeline = bridge?.defaultDocumentTimeline()
        let timelineObject: JSObject?
        let hasNullTimeline: Bool
        let timelineOriginMs: Double
        switch parsed.timeline {
        case .undefined:
            timelineObject = defaultTimeline
            hasNullTimeline = defaultTimeline == nil
            timelineOriginMs = (defaultTimeline?.hostState as? TimelineState)?.origin ?? 0
        case .null:
            timelineObject = nil
            hasNullTimeline = true
            timelineOriginMs = 0
        case .object(let object):
            let state = try TimelineState.from(parsed.timeline)
            timelineObject = object
            hasNullTimeline = false
            timelineOriginMs = state.origin
        default:
            throw JSError.type("Expected an AnimationTimeline")
        }
        let progressTimeline = (timelineObject?.hostState as? TimelineState)?.isProgressBased == true
        var effect = makeCSSEffect(
            keyframes: keyframes,
            timing: timing,
            composite: parsed.composite ?? "replace"
        )
        let progressEffect = configureProgressTimelineEffect(
            &effect,
            target: element,
            timelineObject: timelineObject,
            rangeStart: parsed.rangeStart,
            rangeEnd: parsed.rangeEnd
        )

        if let timeline, !hasNullTimeline, !progressTimeline || progressEffect.drives {
            let snapshot = timeline.addWebAnimation(
                on: element,
                effect: effect,
                id: id,
                scriptTimeline: progressEffect.binding
            )
            if progressTimeline { bridge?.clientGeometry?.refreshScrollTimelines() }
            let object = wrapSnapshot(snapshot, in: timeline)
            if let entry = timelineWrappers[snapshot.handle] {
                entry.animation.keyframes = keyframes
                entry.animation.timing = timing
                entry.animation.timelineObject = timelineObject
                entry.animation.hasNullTimeline = hasNullTimeline
                entry.animation.timelineOriginMs = timelineOriginMs
                entry.animation.rangeStart = parsed.rangeStart
                entry.animation.rangeEnd = parsed.rangeEnd
                let effectObject = makeEffectObject(for: entry.animation, usesDelegateState: false)
                if let composite = parsed.composite,
                    let effectState = effectObject.hostState as? ScriptKeyframeEffect
                {
                    effectState.composite = composite
                }
                if let pseudo = parsed.pseudoElement,
                    let effectState = effectObject.hostState as? ScriptKeyframeEffect
                {
                    effectState.pseudoElement = pseudo
                    entry.animation.pseudoElement = pseudo
                }
                entry.animation.effectObject = effectObject
                try entry.animation.updateFinishedState(didSeek: false, dispatchEvents: false)
            }
            bridge?.animatedStylesChanged = true
            bridge?.needsPaint = true
            return .object(object)
        }

        let object = context.makeHostObject(prototype: animationPrototype)
        let animation = ScriptAnimation(
            kind: .script,
            creationOrder: allocateOrder(),
            owner: self,
            element: element,
            pseudoElement: parsed.pseudoElement,
            id: id,
            keyframes: keyframes,
            timing: timing,
            timelineObject: timelineObject,
            hasNullTimeline: hasNullTimeline,
            timelineOriginMs: timelineOriginMs
        )
        animation.rangeStart = parsed.rangeStart
        animation.rangeEnd = parsed.rangeEnd
        let effectObject = makeEffectObject(for: animation, usesDelegateState: false)
        if let composite = parsed.composite,
            let effectState = effectObject.hostState as? ScriptKeyframeEffect
        {
            effectState.composite = composite
        }
        animation.effectObject = effectObject
        animation.object = object
        object.hostState = animation
        try animation.play()
        return .object(object)
    }

    /// Compute missing keyframe offsets per Web Animations 1 §5.3.3.
    static func computedOffsets(for keyframes: [ScriptKeyframe]) -> [Double] {
        var offsets: [Double?] = keyframes.map(\.offset)
        if offsets.count == 1 {
            if offsets[0] == nil { offsets[0] = 1.0 }
        } else if offsets.count > 1 {
            if offsets[0] == nil { offsets[0] = 0.0 }
            if offsets[offsets.count - 1] == nil { offsets[offsets.count - 1] = 1.0 }
            var lastAnchored = 0
            for index in 1..<offsets.count {
                if let endOffset = offsets[index] {
                    if index - lastAnchored > 1, let startOffset = offsets[lastAnchored] {
                        let span = Double(index - lastAnchored)
                        for mid in (lastAnchored + 1)..<index {
                            offsets[mid] =
                                startOffset + (endOffset - startOffset) * Double(mid - lastAnchored) / span
                        }
                    }
                    lastAnchored = index
                }
            }
        }
        return offsets.map { $0 ?? 1.0 }
    }

    func makeCSSEffect(
        keyframes: [ScriptKeyframe],
        timing: ScriptEffectTiming,
        composite: String = "replace"
    ) -> CSSAnimationEffect {
        let offsets = Self.computedOffsets(for: keyframes)
        let effectComposition = AnimationComposition(rawValue: composite) ?? .replace

        var properties: [String: [CSSKeyframeStop]] = [:]
        for (index, frame) in keyframes.enumerated() {
            let offset = offsets[index]
            let stopTiming = TimingFunction.parse(frame.easing)
            let stopComposite: AnimationComposition? =
                frame.composite == "auto" ? nil : AnimationComposition(rawValue: frame.composite)
            let expanded = Self.expandKeyframeProperties(frame.properties)
            for (name, value) in expanded {
                var list = properties[name] ?? []
                let stop = CSSKeyframeStop(
                    offset: offset,
                    value: value,
                    timing: stopTiming,
                    composite: stopComposite
                )
                if let existing = list.lastIndex(where: { $0.offset == offset }) {
                    list[existing] = stop
                } else {
                    list.append(stop)
                }
                properties[name] = list
            }
        }
        for key in properties.keys {
            properties[key]?.sort { $0.offset < $1.offset }
        }

        let fillName = timing.fill == "auto" ? "none" : timing.fill
        return CSSAnimationEffect(
            name: "",
            properties: properties,
            duration: timing.duration / 1000.0,
            delay: timing.delay / 1000.0,
            timing: TimingFunction.parse(timing.easing) ?? .linear,
            iterations: timing.iterations,
            direction: AnimationDirection(rawValue: timing.direction) ?? .normal,
            fill: AnimationFill(rawValue: fillName) ?? .none,
            paused: false,
            composition: effectComposition
        )
    }

    /// Reuse the layout-owned scroll sampler for script animations whenever
    /// the Web API timeline has the same target/source relationship as its
    /// CSS counterpart. This keeps paint sampling tied to scroll and avoids a
    /// wall-clock animation for a progress timeline.
    func configureProgressTimelineEffect(
        _ effect: inout CSSAnimationEffect,
        target: Node?,
        timelineObject: JSObject?,
        rangeStart: AnimationRangeEdge,
        rangeEnd: AnimationRangeEdge
    ) -> (drives: Bool, binding: DocumentTimeline.ScriptProgressTimelineBinding?) {
        guard let target, let state = timelineObject?.hostState as? TimelineState,
            state.isProgressBased
        else { return (false, nil) }
        let axis = ScrollTimelineAxis(rawValue: (state as? ScrollTimelineState)?.axis ?? "block") ?? .block
        effect.range = AnimationRange(start: rangeStart, end: rangeEnd)
        if let view = state as? ViewTimelineState {
            guard let subject = view.subjectNode else { return (false, nil) }
            let inset = view.inset
            if subject === target {
                effect.timeline = .view(axis: axis, inset: inset)
                return (true, nil)
            }
            effect.timeline = .view(axis: axis, inset: inset)
            return (true, .view(subject: ObjectIdentifier(subject), axis: axis, inset: inset))
        } else if let scroll = state as? ScrollTimelineState {
            guard !scroll.sourceIsNull else { return (false, nil) }
            let scroller: ScrollTimelineScroller
            if scroll.sourceNode == nil {
                scroller = .root
            } else if scroll.sourceNode === target {
                scroller = .selfElement
            } else if let bridge = scroll.bridge, scroll.isNearestSource(for: target, in: bridge) {
                scroller = .nearest
            } else if let source = scroll.sourceNode {
                effect.timeline = .scroll(scroller: .root, axis: axis)
                return (true, .scroll(source: ObjectIdentifier(source), axis: axis))
            } else {
                return (false, nil)
            }
            effect.timeline = .scroll(scroller: scroller, axis: axis)
        } else {
            return (false, nil)
        }
        return (true, nil)
    }

    private static let extraShorthandNames: Set<String> = [
        "border-inline-start", "border-inline-end", "border-block-start", "border-block-end",
        "white-space", "text-wrap", "grid-area", "grid-row", "grid-column",
        "grid", "grid-template", "place-content", "place-items", "place-self",
        "-webkit-appearance", "-webkit-user-select", "-webkit-mask",
        "-webkit-mask-image", "-webkit-mask-position", "-webkit-mask-size", "-webkit-mask-repeat",
    ]

    private static func isShorthandOrAlias(_ name: String) -> Bool {
        StyleSheet.expandTransitionShorthand(name) != nil || extraShorthandNames.contains(name)
    }

    /// Expands CSS shorthands in a keyframe to longhands (shorthands before longhands per
    /// Web Animations 1 §5.3.2) and validates/normalizes each declaration value.
    static func expandKeyframeProperties(
        _ raw: [(name: String, value: String)]
    ) -> [(name: String, value: String)] {
        var shorthands: [(name: String, value: String)] = []
        var longhands: [(name: String, value: String)] = []
        for entry in raw {
            let canonical = canonicalCSSProperty(entry.name)
            if canonical == "animation" || canonical.hasPrefix("animation-")
                || canonical == "transition" || canonical.hasPrefix("transition-")
            {
                continue
            }
            guard let normalized = StyleSheet.propertyValue(entry.value, for: canonical) else { continue }
            if isShorthandOrAlias(canonical) {
                shorthands.append((canonical, normalized))
            } else {
                longhands.append((canonical, StyleSheet.cascadedValue(normalized, for: canonical)))
            }
        }
        var result: [(name: String, value: String)] = []
        if !shorthands.isEmpty {
            let dummy = Node(tag: "div", namespace: .html)
            for (name, value) in shorthands {
                let sheet = StyleSheet("@keyframes _ { from { \(name): \(value); } }", viewportWidth: 0)
                if let effect = sheet.cssAnimations(for: dummy, style: ["animation-name": "_"]).rules.first {
                    for (prop, stops) in effect.properties.sorted(by: { $0.key < $1.key }) {
                        if let stop = stops.first {
                            result.append((prop, stop.value))
                        }
                    }
                }
            }
        }
        result.append(contentsOf: longhands)
        return result
    }

    func animations(for scope: AnimationScope) throws -> [JSValue] {
        syncAnimations?(scope)
        try drainTerminatedHandles()

        // Refresh finished state of standalone script animations.
        for entry in tracked {
            try entry.animation.updateFinishedState(didSeek: false, dispatchEvents: false)
        }
        for entry in timelineWrappers.values {
            try entry.animation.updateFinishedState(didSeek: false, dispatchEvents: false)
        }

        var result: [JSObject] = []
        if let timeline {
            // DocumentTimeline returns snapshots in composite order:
            // CSS transitions -> CSS animations -> Web animations.
            let snapshots: [DocumentTimeline.AnimationSnapshot]
            switch scope {
            case .element(let element, let subtree):
                snapshots = timeline.activeAnimations(for: element, subtree: subtree).filter { snapshot in
                    if snapshot.target === element {
                        return subtree || snapshot.pseudoElement.isEmpty
                    }
                    return subtree && element.contains(snapshot.target)
                }
            case .treeRoot(let root):
                snapshots = timeline.activeAnimations(for: nil, subtree: true).filter { snapshot in
                    snapshot.target.root(composed: false) === root
                }
            }
            for snapshot in snapshots {
                result.append(wrapSnapshot(snapshot, in: timeline))
            }
        }

        for entry in tracked {
            guard entry.animation.isRelevant, let target = entry.animation.element else { continue }
            let matches: Bool
            switch scope {
            case .element(let element, let subtree):
                if target === element {
                    matches = subtree || entry.animation.pseudoElement == nil
                } else {
                    matches = subtree && element.contains(target)
                }
            case .treeRoot(let root):
                matches = target.root(composed: false) === root
            }
            if matches { result.append(entry.object) }
        }

        pruneIrrelevant()
        return result.map(JSValue.object)
    }

    func pruneUntrackedTerminatedHandles() {
        timeline?.pruneTerminatedHandles { [self] handle in
            timelineWrappers[handle] != nil || liveWrappers[handle]?.animation != nil
        }
    }

    var nextDeadline: ContinuousClock.Instant? {
        var earliest: ContinuousClock.Instant?
        if let timeline {
            pruneUntrackedTerminatedHandles()
            if timeline.hasTerminatedHandle(where: { handle in
                timelineWrappers[handle] != nil || liveWrappers[handle]?.animation != nil
            }) {
                earliest = origin
            }
        }
        for event in pendingPlaybackEvents {
            earliest = min(earliest ?? event.due, event.due)
        }
        for entry in tracked {
            if let deadline = entry.animation.completionDeadline(using: clock, origin: origin) {
                earliest = min(earliest ?? deadline, deadline)
            }
        }
        for entry in timelineWrappers.values {
            if let deadline = entry.animation.completionDeadline(using: clock, origin: origin) {
                earliest = min(earliest ?? deadline, deadline)
            }
        }
        return earliest
    }

    func deliverDue() throws {
        if !pendingPlaybackEvents.isEmpty {
            let queued = pendingPlaybackEvents
            pendingPlaybackEvents.removeAll(keepingCapacity: true)
            for event in queued {
                try events.dispatchAnimationPlayback(
                    event.type,
                    on: event.object,
                    currentTime: event.currentTime,
                    timelineTime: event.timelineTime
                )
            }
        }

        let naturalThreshold = nextPlaybackEventID
        try drainTerminatedHandles()
        let standalone = tracked
        for entry in standalone {
            try entry.animation.updateFinishedState(didSeek: false, dispatchEvents: true)
        }
        let delegated = Array(timelineWrappers.values)
        for entry in delegated {
            try entry.animation.updateFinishedState(didSeek: false, dispatchEvents: true)
        }

        let natural = pendingPlaybackEvents.filter { $0.id > naturalThreshold }
        if !natural.isEmpty {
            pendingPlaybackEvents.removeAll { $0.id > naturalThreshold }
            for event in natural {
                try events.dispatchAnimationPlayback(
                    event.type,
                    on: event.object,
                    currentTime: event.currentTime,
                    timelineTime: event.timelineTime
                )
            }
        }

        pruneIrrelevant()
    }

    func visitActiveNodes(_ visit: (Node) -> Void) {
        for entry in tracked where entry.animation.isRelevant {
            if let element = entry.animation.element { visit(element) }
        }
        for entry in timelineWrappers.values where entry.animation.isRelevant {
            if let element = entry.animation.element { visit(element) }
        }
        for event in pendingPlaybackEvents {
            if let element = event.animation?.element { visit(element) }
        }
    }

    func close() {
        tracked.removeAll()
        timelineWrappers.removeAll()
        liveWrappers.removeAll()
        pendingPlaybackEvents.removeAll()
        syncAnimations = nil
        timeline = nil
    }

    // MARK: - Keyframe & Options Parsing

    private func parseKeyframes(_ value: JSValue) throws -> [ScriptKeyframe] {
        switch value {
        case .null, .undefined:
            return []
        case .object(let object):
            var items: [JSValue] = []
            let iterable = try context.forEachIterable(value) { items.append($0) }
            if iterable {
                return try parseKeyframeList(items)
            }
            return try parsePropertyIndexedKeyframes(object)
        default:
            throw JSError.type("Keyframes must be null or an object")
        }
    }

    private func parseKeyframeList(_ items: [JSValue]) throws -> [ScriptKeyframe] {
        var result: [ScriptKeyframe] = []
        result.reserveCapacity(items.count)
        var lastOffset: Double?
        for item in items {
            switch item {
            case .null, .undefined:
                result.append(ScriptKeyframe())
                continue
            case .object(let object):
                var frame = ScriptKeyframe()
                try context.forEachRecordEntry(
                    object,
                    validatingKey: { _ in },
                    { key, value in
                        switch key {
                        case "offset":
                            switch value {
                            case .null, .undefined:
                                frame.offset = nil
                            default:
                                let offset = try context.number(value)
                                guard offset.isFinite, offset >= 0, offset <= 1 else {
                                    throw JSError.type("Keyframe offset must be between 0 and 1")
                                }
                                frame.offset = offset
                            }
                        case "easing":
                            if case .undefined = value { break }
                            frame.easing = try validateEasing(context.string(value))
                        case "composite":
                            if case .undefined = value { break }
                            frame.composite = try validateComposite(context.string(value))
                        default:
                            if case .undefined = value { break }
                            guard let cssName = cssPropertyName(from: key) else { break }
                            frame.properties.append((cssName, try context.string(value)))
                        }
                    }
                )
                if let offset = frame.offset {
                    if let lastOffset, offset < lastOffset {
                        throw JSError.type("Keyframe offsets must be loosely sorted")
                    }
                    lastOffset = offset
                }
                result.append(frame)
            default:
                throw JSError.type("Each keyframe must be an object")
            }
        }
        return result
    }

    private func parsePropertyIndexedKeyframes(_ object: JSObject) throws -> [ScriptKeyframe] {
        var offsets: [Double?] = []
        var easings: [String] = []
        var composites: [String] = []
        var propertySeries: [(name: String, values: [String])] = []
        var maxCount = 0

        try context.forEachRecordEntry(
            object,
            validatingKey: { _ in },
            { key, value in
                switch key {
                case "offset":
                    var list: [JSValue] = []
                    let isList: Bool
                    if case .string = value {
                        isList = false
                    } else {
                        isList = try context.forEachIterable(value) { list.append($0) }
                    }
                    if isList {
                        for entry in list {
                            switch entry {
                            case .null, .undefined: offsets.append(nil)
                            default:
                                let n = try context.number(entry)
                                guard n.isFinite, n >= 0, n <= 1 else {
                                    throw JSError.type("Keyframe offset must be between 0 and 1")
                                }
                                offsets.append(n)
                            }
                        }
                    } else {
                        switch value {
                        case .null, .undefined: offsets = [nil]
                        default:
                            let n = try context.number(value)
                            guard n.isFinite, n >= 0, n <= 1 else {
                                throw JSError.type("Keyframe offset must be between 0 and 1")
                            }
                            offsets = [n]
                        }
                    }
                case "easing":
                    var list: [String] = []
                    let isList: Bool
                    if case .string = value {
                        isList = false
                    } else {
                        isList = try context.forEachIterable(value) {
                            list.append(try validateEasing(context.string($0)))
                        }
                    }
                    if isList {
                        easings = list
                    } else if case .undefined = value {
                        break
                    } else {
                        easings = [try validateEasing(context.string(value))]
                    }
                case "composite":
                    var list: [String] = []
                    let isList: Bool
                    if case .string = value {
                        isList = false
                    } else {
                        isList = try context.forEachIterable(
                            value,
                            { list.append(try validateComposite(context.string($0))) }
                        )
                    }
                    if isList {
                        composites = list
                    } else if case .undefined = value {
                        break
                    } else {
                        composites = [try validateComposite(context.string(value))]
                    }
                default:
                    if case .undefined = value { break }
                    guard let cssName = cssPropertyName(from: key) else { break }
                    var list: [String] = []
                    let isList: Bool
                    if case .string = value {
                        isList = false
                    } else {
                        isList = try context.forEachIterable(value) { list.append(try context.string($0)) }
                    }
                    let values = isList ? list : [try context.string(value)]
                    maxCount = max(maxCount, values.count)
                    propertySeries.append((cssName, values))
                }
            }
        )

        guard maxCount > 0 else { return [] }
        var lastExplicitOffset: Double?
        for explicit in offsets {
            if let explicit {
                if let lastExplicitOffset, explicit < lastExplicitOffset {
                    throw JSError.type("Keyframe offsets must be loosely sorted")
                }
                lastExplicitOffset = explicit
            }
        }

        let hasVaryingLengths = propertySeries.contains {
            $0.values.count > 1 && $0.values.count != maxCount
        }
        if hasVaryingLengths {
            // Web Animations 1 §5.3.2: distribute each property's values evenly across [0, 1]
            // independently rather than zipping by array index.
            var buckets: [(offset: Double, properties: [(name: String, value: String)])] = []
            func appendProperty(_ name: String, value: String, at offset: Double) {
                if let index = buckets.firstIndex(where: { abs($0.offset - offset) < 1e-12 }) {
                    buckets[index].properties.append((name, value))
                } else {
                    buckets.append((offset, [(name, value)]))
                }
            }
            for (name, values) in propertySeries where !values.isEmpty {
                if values.count == 1 {
                    appendProperty(name, value: values[0], at: 1.0)
                } else {
                    let denom = Double(values.count - 1)
                    for (index, val) in values.enumerated() {
                        appendProperty(name, value: val, at: Double(index) / denom)
                    }
                }
            }
            buckets.sort { $0.offset < $1.offset }
            var frames = buckets.map { bucket in
                ScriptKeyframe(offset: bucket.offset, properties: bucket.properties)
            }
            for index in frames.indices {
                if !easings.isEmpty {
                    frames[index].easing = easings[index % easings.count]
                }
                if !composites.isEmpty {
                    frames[index].composite = composites[index % composites.count]
                }
            }
            return frames
        }

        var frames = (0..<maxCount).map { _ in ScriptKeyframe() }
        for (name, values) in propertySeries where !values.isEmpty {
            if values.count == 1 {
                frames[maxCount - 1].properties.append((name, values[0]))
            } else {
                for (index, val) in values.enumerated() {
                    frames[index].properties.append((name, val))
                }
            }
        }
        for index in frames.indices {
            if index < offsets.count, let offset = offsets[index] {
                frames[index].offset = offset
            }
            if !easings.isEmpty {
                frames[index].easing = easings[index % easings.count]
            }
            if !composites.isEmpty {
                frames[index].composite = composites[index % composites.count]
            }
        }
        return frames
    }

    private func validateEasing(_ value: String) throws -> String {
        guard TimingFunction.parse(value) != nil else {
            throw JSError.type("Invalid animation easing")
        }
        return value
    }

    private func validateComposite(_ value: String) throws -> String {
        switch value {
        case "replace", "add", "accumulate", "auto":
            return value
        default:
            throw JSError.type("Invalid keyframe composite operation")
        }
    }

    private func validateEffectComposite(_ value: String) throws -> String {
        switch value {
        case "replace", "add", "accumulate":
            return value
        default:
            throw JSError.type("Invalid effect composite operation")
        }
    }

    private func parsePseudoElement(_ value: JSValue) throws -> String? {
        switch value {
        case .null, .undefined:
            return nil
        default:
            let text = try context.string(value)
            if text.isEmpty { return nil }
            guard let name = ElementSelector.pseudoElementName(text) else {
                throw JSHostException("SyntaxError", "Invalid pseudoElement selector")
            }
            return "::\(name)"
        }
    }

    private struct ParsedEffectOptions {
        var timing = ScriptEffectTiming()
        var id = ""
        var composite: String?
        var pseudoElement: String?
        var timeline: JSValue = .undefined
        var rangeStart = AnimationRangeEdge.normal
        var rangeEnd = AnimationRangeEdge.normal
    }

    private func timelineTime(_ value: JSValue, for animation: ScriptAnimation) throws -> Double {
        if animation.usesProgressTimeline {
            return try percentage(value)
        }
        return try context.number(value)
    }

    private func percentage(_ value: JSValue) throws -> Double {
        if case .string(let text) = value, text.text.hasSuffix("%"),
            let number = Double(text.text.dropLast())
        {
            return number
        }
        if case .object(let object) = value, let numeric = object.numericState,
            let number = try numeric.number(context).converted(
                to: "percent",
                checkpoint: context.hostIterationStep
            )
        {
            return number
        }
        throw JSError.type("Expected a percentage")
    }

    private func parseAnimationRange(_ value: JSValue, isStart: Bool) throws -> AnimationRangeEdge {
        switch value {
        case .undefined: return .normal
        case .string(let text):
            guard let edge = ScrollTimeline.parseRangeEdge(text.text, isEnd: !isStart) else {
                throw JSError.type("Invalid animation range")
            }
            return edge
        case .object(let object):
            let nameValue = try context.property("rangeName", of: .object(object))
            let offsetValue = try context.property("offset", of: .object(object))
            let name =
                if case .undefined = nameValue { "none" } else { try context.string(nameValue) }
            guard name == "none" || ViewTimelineRangeName(rawValue: name) != nil else {
                throw JSError.type("Invalid animation range")
            }
            let offset: AnimationRangeOffset
            if case .undefined = offsetValue {
                offset = .percentage(isStart ? 0 : 1)
            } else if case .object(let value) = offsetValue {
                offset = try AnimationRangeOffset(typed: value, context: context)
            } else {
                offset = .percentage(try percentage(offsetValue) / 100)
            }
            if let range = ViewTimelineRangeName(rawValue: name) { return .named(range, offset: offset) }
            return AnimationRangeEdge(offset: offset)
        default: throw JSError.type("Invalid animation range")
        }
    }

    private func applyTimingDictionary(_ value: JSValue, to timing: inout ScriptEffectTiming) throws {
        switch value {
        case .undefined, .null:
            return
        case .object:
            let delay = try context.property("delay", of: value)
            if case .undefined = delay {
            } else {
                let n = try context.number(delay)
                guard n.isFinite else { throw JSError.type("Invalid animation delay") }
                timing.delay = n
            }
            let direction = try context.property("direction", of: value)
            if case .undefined = direction {
            } else {
                let d = try context.string(direction)
                guard ["normal", "reverse", "alternate", "alternate-reverse"].contains(d) else {
                    throw JSError.type("Invalid animation direction")
                }
                timing.direction = d
            }
            let duration = try context.property("duration", of: value)
            if case .undefined = duration {
            } else {
                let parsed = try parseDuration(duration)
                timing.duration = parsed.value
                timing.durationIsAuto = parsed.isAuto
            }
            let easing = try context.property("easing", of: value)
            if case .undefined = easing {
            } else {
                timing.easing = try validateEasing(context.string(easing))
            }
            let endDelay = try context.property("endDelay", of: value)
            if case .undefined = endDelay {
            } else {
                let n = try context.number(endDelay)
                guard n.isFinite else { throw JSError.type("Invalid animation endDelay") }
                timing.endDelay = n
            }
            let fill = try context.property("fill", of: value)
            if case .undefined = fill {
            } else {
                let f = try context.string(fill)
                guard ["none", "forwards", "backwards", "both", "auto"].contains(f) else {
                    throw JSError.type("Invalid animation fill")
                }
                timing.fill = f
            }
            let iterationStart = try context.property("iterationStart", of: value)
            if case .undefined = iterationStart {
            } else {
                let n = try context.number(iterationStart)
                guard n.isFinite, n >= 0 else { throw JSError.type("Invalid iterationStart") }
                timing.iterationStart = n
            }
            let iterations = try context.property("iterations", of: value)
            if case .undefined = iterations {
            } else {
                let n = try context.number(iterations)
                guard !n.isNaN, n >= 0 else { throw JSError.type("Invalid animation iterations") }
                timing.iterations = n
            }
        default:
            throw JSError.type("Timing options must be an object")
        }
    }

    private func parseEffectOptions(_ value: JSValue) throws -> ParsedEffectOptions {
        var parsed = ParsedEffectOptions()
        switch value {
        case .undefined, .null:
            return parsed
        case .object:
            try applyTimingDictionary(value, to: &parsed.timing)
            let idValue = try context.property("id", of: value)
            if case .undefined = idValue {
            } else {
                parsed.id = try context.string(idValue)
            }
            let compositeValue = try context.property("composite", of: value)
            if case .undefined = compositeValue {
            } else {
                parsed.composite = try validateEffectComposite(context.string(compositeValue))
            }
            let pseudoValue = try context.property("pseudoElement", of: value)
            if case .undefined = pseudoValue {
            } else {
                parsed.pseudoElement = try parsePseudoElement(pseudoValue)
            }
            let timelineValue = try context.property("timeline", of: value)
            if case .undefined = timelineValue {
            } else if case .null = timelineValue {
                parsed.timeline = timelineValue
            } else {
                _ = try TimelineState.from(timelineValue)
                parsed.timeline = timelineValue
            }
            let rangeStart = try context.property("rangeStart", of: value)
            if case .undefined = rangeStart {
            } else {
                parsed.rangeStart = try parseAnimationRange(rangeStart, isStart: true)
            }
            let rangeEnd = try context.property("rangeEnd", of: value)
            if case .undefined = rangeEnd {
            } else {
                parsed.rangeEnd = try parseAnimationRange(rangeEnd, isStart: false)
            }
            return parsed
        default:
            let duration = try context.number(value)
            guard !duration.isNaN, duration >= 0 else {
                throw JSError.type("Animation duration must be non-negative")
            }
            parsed.timing.duration = duration
            parsed.timing.durationIsAuto = false
            return parsed
        }
    }

    private func parseDuration(_ value: JSValue) throws -> (value: Double, isAuto: Bool) {
        if case .string(let text) = value {
            if text == "auto" { return (0, true) }
        }
        let number = try context.number(value)
        guard !number.isNaN, number >= 0 else {
            throw JSError.type("Animation duration must be non-negative or 'auto'")
        }
        return (number, false)
    }

    /// Web Animations 1 §5.3.2: convert CSS property name back to IDL camelCase name.
    static func idlPropertyName(from css: String) -> String {
        if css.hasPrefix("--") { return css }
        if css == "float" { return "cssFloat" }
        if css == "offset" { return "cssOffset" }
        var output = ""
        output.reserveCapacity(css.count)
        var uppercaseNext = false
        for char in css {
            if char == "-" {
                uppercaseNext = true
            } else if uppercaseNext {
                output.append(char.uppercased())
                uppercaseNext = false
            } else {
                output.append(char)
            }
        }
        return output
    }

    /// Web Animations 1 §5.3.2: convert IDL camelCase property name to CSS property name.
    /// Returns `nil` for non-custom hyphenated names and `"float"` (which must be `"cssFloat"`).
    private func cssPropertyName(from idl: String) -> String? {
        if idl.hasPrefix("--") { return idl }
        if idl == "cssFloat" { return "float" }
        if idl == "cssOffset" { return "offset" }
        if idl == "float" || idl.contains("-") { return nil }
        var output = ""
        output.reserveCapacity(idl.count + 4)
        for scalar in idl.unicodeScalars {
            if scalar.value >= 0x41, scalar.value <= 0x5A {
                output.append("-")
                output.append(Character(UnicodeScalar(scalar.value + 0x20)!))
            } else {
                output.append(Character(scalar))
            }
        }
        return output
    }
}
