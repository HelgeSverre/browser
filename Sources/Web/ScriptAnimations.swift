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

/// Parsed effect timing from `Element.animate(keyframes, options)`.
struct ScriptEffectTiming: Sendable {
    var duration: Double = 0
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
}

/// Optional backing delegate so CSS-owned animations/transitions and Element.animate
/// effects in DocumentTimeline share the exact same JS Animation host object.
protocol ScriptAnimationDelegate: AnyObject {
    var playState: String { get }
    var currentTimeMs: Double? { get }
    var startTimeMs: Double? { get }
    var playbackRate: Double { get }
    var isRelevant: Bool { get }
    var endTimeMs: Double { get }
    func setID(_ id: String)
    func setCurrentTime(_ ms: Double?) throws
    func setStartTime(_ ms: Double?) throws
    func setPlaybackRate(_ rate: Double) throws
    func play() throws
    func pause() throws
    func cancel() throws
    func finish() throws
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
        delegate: (any ScriptAnimationDelegate)? = nil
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
        self.listeners = owner.events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        if let readyPromise { graph.visit(readyPromise) }
        if let finishedPromise { graph.visit(finishedPromise) }
    }

    func releaseReferences() {
        listeners.removeAll()
        readyPromise = nil
        finishedPromise = nil
    }

    private func timelineNowMs() -> Double {
        owner?.timelineNowMs() ?? 0
    }

    var playbackRate: Double {
        delegate?.playbackRate ?? playbackRateValue
    }

    var currentTimeMs: Double? {
        if let delegate { return delegate.currentTimeMs }
        if let holdTimeMs { return holdTimeMs }
        guard let startTimeMs else { return nil }
        return (timelineNowMs() - startTimeMs) * playbackRateValue
    }

    var startTime: Double? {
        if let delegate { return delegate.startTimeMs }
        return startTimeMs
    }

    var playState: String {
        if let delegate { return delegate.playState }
        guard let ct = currentTimeMs else {
            return startTimeMs == nil ? "idle" : "running"
        }
        if startTimeMs == nil { return "paused" }
        if (playbackRateValue > 0 && ct >= timing.endTime) || (playbackRateValue < 0 && ct <= 0) {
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
            return timing.fillsForwards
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
        guard hasPendingFinishNotification else { return nil }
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
        guard let startTimeMs, holdTimeMs == nil else {
            return playState == "finished" ? origin : nil
        }
        let targetTime: Double
        if playbackRateValue > 0 {
            guard timing.endTime.isFinite else { return nil }
            targetTime = timing.endTime
        } else if playbackRateValue < 0 {
            targetTime = 0
        } else {
            return nil
        }
        let finishTimelineMs = startTimeMs + targetTime / playbackRateValue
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
        guard let startTimeMs, holdTimeMs == nil else { return }
        let unconstrained = (timelineNowMs() - startTimeMs) * playbackRateValue
        let reachedEnd =
            (playbackRateValue > 0 && unconstrained >= timing.endTime)
            || (playbackRateValue < 0 && unconstrained <= 0)
        guard reachedEnd else { return }
        let limit = playbackRateValue > 0 ? timing.endTime : 0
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

    func setCurrentTime(_ ms: Double?) throws {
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
        let now = timelineNowMs()
        if startTimeMs != nil, playbackRateValue != 0 {
            startTimeMs = now - ms / playbackRateValue
            holdTimeMs = nil
        } else {
            holdTimeMs = ms
        }
        if finishedSettled || finishedEventFired {
            let stillFinished =
                (playbackRateValue > 0 && ms >= timing.endTime)
                || (playbackRateValue < 0 && ms <= 0)
            if !stillFinished { resetFinishedPromise() }
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: true)
    }

    func setStartTime(_ ms: Double?) throws {
        if let delegate {
            try delegate.setStartTime(ms)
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
        if finishedSettled || finishedEventFired, let ct = currentTimeMs {
            let stillFinished =
                (playbackRateValue > 0 && ct >= timing.endTime)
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
        if let previous, startTimeMs != nil {
            if rate != 0 {
                startTimeMs = timelineNowMs() - previous / rate
                holdTimeMs = nil
            } else {
                holdTimeMs = previous
            }
        }
        if finishedSettled || finishedEventFired, let ct = currentTimeMs {
            let stillFinished =
                (rate > 0 && ct >= timing.endTime)
                || (rate < 0 && ct <= 0)
            if !stillFinished { resetFinishedPromise() }
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: false)
    }

    func play() throws {
        if let delegate {
            try delegate.play()
            if finishedSettled || finishedEventFired { resetFinishedPromise() }
            owner?.registerIfActive(self)
            try updateFinishedState(didSeek: false)
            return
        }
        let current = currentTimeMs
        let end = timing.endTime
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
        let now = timelineNowMs()
        if playbackRateValue != 0 {
            startTimeMs = now - effective / playbackRateValue
            holdTimeMs = nil
        } else {
            startTimeMs = now
            holdTimeMs = effective
        }
        if finishedSettled || finishedEventFired {
            resetFinishedPromise()
        }
        owner?.registerIfActive(self)
        try updateFinishedState(didSeek: false)
    }

    func pause() throws {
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
        if let current = currentTimeMs {
            holdTimeMs = current
        } else if playbackRateValue >= 0 {
            holdTimeMs = 0
        } else {
            guard timing.endTime.isFinite else {
                throw JSHostException("InvalidStateError", "Cannot pause an infinite animation in reverse")
            }
            holdTimeMs = timing.endTime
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
        if let delegate {
            try delegate.finish()
            try settleFinished(dispatchEvent: true)
            return
        }
        guard playbackRateValue != 0 else {
            throw JSHostException("InvalidStateError", "Cannot finish an animation with zero playbackRate")
        }
        if playbackRateValue > 0, timing.endTime.isInfinite {
            throw JSHostException("InvalidStateError", "Cannot finish an infinite animation")
        }
        let limit = playbackRateValue > 0 ? timing.endTime : 0
        holdTimeMs = limit
        startTimeMs = timelineNowMs() - limit / playbackRateValue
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
    private weak var timeline: DocumentTimeline?
    weak var bridge: ScriptBridge?
    private var nextOrder: UInt64 = 0
    private var nextPlaybackEventID: UInt64 = 0

    let animationPrototype: JSObject
    let cssAnimationPrototype: JSObject
    let cssTransitionPrototype: JSObject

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

        let box = OwnerBox()
        let animationInterface = context.installHostInterface(
            "Animation",
            length: 0,
            inheriting: events.targetPrototype
        ) { object, _ in
            guard let owner = box.animations else { throw JSError.host("Animation realm closed") }
            let state = ScriptAnimation(
                kind: .script,
                creationOrder: owner.allocateOrder(),
                owner: owner
            )
            state.object = object
            object.hostState = state
        }
        let installedAnimation = animationInterface.prototype

        let installedCSSAnimation = context.installHostInterface(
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

        let installedCSSTransition = context.installHostInterface(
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

        self.animationPrototype = installedAnimation
        self.cssAnimationPrototype = installedCSSAnimation
        self.cssTransitionPrototype = installedCSSTransition
        box.animations = self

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
                return state.currentTimeMs.map(JSValue.number) ?? .null
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                let ms: Double?
                switch value {
                case .null, .undefined: ms = nil
                default:
                    let number = try context.number(value)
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
                return state.startTime.map(JSValue.number) ?? .null
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let state = try requireState(receiver)
                let ms: Double?
                switch value {
                case .null, .undefined: ms = nil
                default:
                    let number = try context.number(value)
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
        let state = ScriptAnimation(
            kind: kind,
            creationOrder: allocateOrder(),
            owner: self,
            element: snapshot.target,
            pseudoElement: snapshot.pseudoElement.isEmpty ? nil : snapshot.pseudoElement,
            id: snapshot.id,
            delegate: delegate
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
        let (timing, id) = try parseOptions(arguments.dropFirst().first ?? .undefined)

        if let timeline {
            let effect = makeCSSEffect(keyframes: keyframes, timing: timing)
            let snapshot = timeline.addWebAnimation(on: element, effect: effect, id: id)
            let object = wrapSnapshot(snapshot, in: timeline)
            if let entry = timelineWrappers[snapshot.handle] {
                entry.animation.keyframes = keyframes
                entry.animation.timing = timing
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
            id: id,
            keyframes: keyframes,
            timing: timing
        )
        animation.object = object
        object.hostState = animation
        try animation.play()
        return .object(object)
    }

    private func makeCSSEffect(
        keyframes: [ScriptKeyframe],
        timing: ScriptEffectTiming
    ) -> CSSAnimationEffect {
        // Compute missing keyframe offsets per Web Animations 1 §5.3.3.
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

        var properties: [String: [CSSKeyframeStop]] = [:]
        for (index, frame) in keyframes.enumerated() {
            let offset = offsets[index] ?? 1.0
            let stopTiming = TimingFunction.parse(frame.easing)
            let expanded = Self.expandKeyframeProperties(frame.properties)
            for (name, value) in expanded {
                var list = properties[name] ?? []
                if let existing = list.lastIndex(where: { $0.offset == offset }) {
                    list[existing] = CSSKeyframeStop(offset: offset, value: value, timing: stopTiming)
                } else {
                    list.append(CSSKeyframeStop(offset: offset, value: value, timing: stopTiming))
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
            paused: false
        )
    }

    private static let extraShorthandNames: Set<String> = [
        "border-inline-start", "border-inline-end", "border-block-start", "border-block-end",
        "scroll-margin-block-start", "scroll-padding-block-start",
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
    private static func expandKeyframeProperties(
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

    private func parseOptions(_ value: JSValue) throws -> (ScriptEffectTiming, String) {
        var timing = ScriptEffectTiming()
        var id = ""
        switch value {
        case .undefined, .null:
            return (timing, id)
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
                timing.duration = try parseDuration(duration)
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
            let idValue = try context.property("id", of: value)
            if case .undefined = idValue {
            } else {
                id = try context.string(idValue)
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
            return (timing, id)
        default:
            let duration = try context.number(value)
            guard !duration.isNaN, duration >= 0 else {
                throw JSError.type("Animation duration must be non-negative")
            }
            timing.duration = duration
            return (timing, id)
        }
    }

    private func parseDuration(_ value: JSValue) throws -> Double {
        if case .string(let text) = value {
            if text == "auto" { return 0 }
        }
        let number = try context.number(value)
        guard !number.isNaN, number >= 0 else {
            throw JSError.type("Animation duration must be non-negative or 'auto'")
        }
        return number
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
