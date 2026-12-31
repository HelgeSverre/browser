import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics
import simd

/// One timeline per document. Replacing a layout tree does not restart its animations.
/// A display list retains only the immutable effects and their start times.
package final class DocumentTimeline {
    typealias Instant = ContinuousClock.Instant

    /// A script-created progress timeline whose source cannot be represented by
    /// the target-relative CSS `scroll()` or `view()` grammar. Node identities
    /// are resolved during layout, so this stays independent of DOM ownership.
    package enum ScriptProgressTimelineBinding: Sendable, Equatable {
        case scroll(source: ObjectIdentifier, axis: ScrollTimelineAxis)
        case view(subject: ObjectIdentifier, axis: ScrollTimelineAxis, inset: ViewTimelineInset)
    }

    package struct Target: Hashable {
        let element: ObjectIdentifier
        let pseudo: String?

        package init(_ node: Node, pseudo: String?) {
            element = ObjectIdentifier(node)
            self.pseudo = pseudo
        }
    }

    package enum StyleTickImpact: Sendable, Equatable {
        case none
        case paint
        case layout
    }

    package enum AnimationEventKind: String, Sendable, Equatable {
        case start = "animationstart"
        case iteration = "animationiteration"
        case end = "animationend"
        case cancel = "animationcancel"
    }

    package struct AnimationLifecycleEvent {
        package let kind: AnimationEventKind
        package let target: Node
        package let animationName: String
        package let elapsedTime: Double
        package let pseudoElement: String

        package init(
            kind: AnimationEventKind,
            target: Node,
            animationName: String,
            elapsedTime: Double,
            pseudoElement: String
        ) {
            self.kind = kind
            self.target = target
            self.animationName = animationName
            self.elapsedTime = elapsedTime
            self.pseudoElement = pseudoElement
        }
    }

    package enum TransitionEventKind: String, Sendable, Equatable {
        case run = "transitionrun"
        case start = "transitionstart"
        case end = "transitionend"
        case cancel = "transitioncancel"
    }

    package struct TransitionLifecycleEvent {
        package let kind: TransitionEventKind
        package let target: Node
        package let propertyName: String
        package let elapsedTime: Double
        package let pseudoElement: String

        package init(
            kind: TransitionEventKind,
            target: Node,
            propertyName: String,
            elapsedTime: Double,
            pseudoElement: String
        ) {
            self.kind = kind
            self.target = target
            self.propertyName = propertyName
            self.elapsedTime = elapsedTime
            self.pseudoElement = pseudoElement
        }
    }

    package enum LifecycleEvent {
        case animation(AnimationLifecycleEvent)
        case transition(TransitionLifecycleEvent)
    }

    package struct AnimationHandle: Hashable, Sendable {
        fileprivate let rawValue: UInt64
    }

    package enum AnimationPlayState: String, Sendable, Equatable {
        case idle
        case running
        case paused
        case finished
    }

    package enum ManagedAnimationKind: Sendable, Equatable {
        case cssAnimation(name: String)
        case cssTransition(property: String)
        case webAnimation
    }

    package enum HandleTermination: Sendable, Equatable {
        case finished(currentTimeMs: Double)
        case canceled
    }

    package struct AnimationSnapshot {
        package let handle: AnimationHandle
        package let kind: ManagedAnimationKind
        package let target: Node
        package let pseudoElement: String
        package let id: String
        package let playState: AnimationPlayState
        package let currentTime: Double?
        package let startTime: Double?
        package let playbackRate: Double
        package let duration: Double
        package let delay: Double
        package let iterations: Double
        package let direction: String
        package let fill: String
        package let easing: String
        package let composite: String
    }

    package struct AnimationKeyframeSnapshot: Sendable {
        package let offset: Double
        package let easing: String
        package let composite: String
        package let properties: [(name: String, value: String)]
    }

    // MARK: - Internal Constants

    static let compositedTransformProperties: Set<String> = [
        "transform", "translate", "rotate", "scale",
    ]
    static let compositedProperties: Set<String> = [
        "opacity", "transform", "translate", "rotate", "scale",
    ]
    static let mainThreadPaintOnlyProperties: Set<String> = [
        "accent-color", "backdrop-filter", "background-attachment", "background-blend-mode",
        "background-clip",
        "background-color", "background-image", "background-origin", "background-position",
        "background-position-x", "background-position-y", "background-repeat", "background-size",
        "border-bottom-color", "border-left-color", "border-right-color", "border-top-color",
        "border-top-left-radius", "border-top-right-radius",
        "border-bottom-right-radius", "border-bottom-left-radius",
        "box-shadow", "caret-color", "clip-path", "cursor", "filter", "mix-blend-mode",
        "opacity", "outline-color", "outline-offset", "outline-style", "outline-width",
        "perspective", "perspective-origin", "pointer-events", "transform-origin",
        "visibility", "z-index",
    ]
    private static let styleTickCadence: Duration = .milliseconds(16)

    // MARK: - Timing Helpers

    package static func safeAdd(_ seconds: Double, to base: ContinuousClock.Instant)
        -> ContinuousClock.Instant?
    {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max / 2) else { return nil }
        return base + .seconds(seconds)
    }

    static func formatPseudo(_ pseudo: String?) -> String {
        guard let pseudo, !pseudo.isEmpty else { return "" }
        return pseudo.hasPrefix("::") ? pseudo : "::\(pseudo)"
    }

    static func snapBoundary(_ value: Double) -> Double {
        let nearest = value.rounded()
        if abs(value - nearest) < 1e-9 { return nearest }
        return value
    }

    static func hasEnded(elapsed: Double, end: Double) -> Bool {
        elapsed >= end || (elapsed > 0 && end.isFinite && elapsed.nextUp == end)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    private static func isASCIINone(_ utf8: Substring.UTF8View) -> Bool {
        guard utf8.count == 4 else { return false }
        var i = utf8.startIndex
        guard (utf8[i] | 0x20) == 0x6E else { return false }  // 'n'
        utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == 0x6F else { return false }  // 'o'
        utf8.formIndex(after: &i)
        guard (utf8[i] | 0x20) == 0x6E else { return false }  // 'n'
        utf8.formIndex(after: &i)
        return (utf8[i] | 0x20) == 0x65  // 'e'
    }

    private static func isASCIINoneTrimmed(_ value: String) -> Bool {
        let utf8 = value.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, isASCIIWhitespace(utf8[start]) {
            utf8.formIndex(after: &start)
        }
        while start < end {
            let prev = utf8.index(before: end)
            if isASCIIWhitespace(utf8[prev]) {
                end = prev
            } else {
                break
            }
        }
        return isASCIINone(value[start..<end].utf8)
    }

    private static func hasNonZeroTime(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let utf8 = value.utf8
        var tokenStart = utf8.startIndex
        var i = tokenStart
        var depth = 0

        func tokenIsNonZero(
            _ rangeStart: String.UTF8View.Index,
            _ rangeEnd: String.UTF8View.Index
        ) -> Bool {
            var s = rangeStart
            var e = rangeEnd
            while s < e, isASCIIWhitespace(utf8[s]) { utf8.formIndex(after: &s) }
            while s < e {
                let prev = utf8.index(before: e)
                if isASCIIWhitespace(utf8[prev]) { e = prev } else { break }
            }
            if s == e { return false }
            let count = utf8.distance(from: s, to: e)
            if count == 1 {
                return utf8[s] != 0x30  // '0'
            } else if count == 2 {
                let b0 = utf8[s]
                let b1 = utf8[utf8.index(after: s)]
                return !(b0 == 0x30 && (b1 | 0x20) == 0x73)  // "0s"
            } else if count == 3 {
                let b0 = utf8[s]
                let i1 = utf8.index(after: s)
                let b1 = utf8[i1]
                let b2 = utf8[utf8.index(after: i1)]
                return !(b0 == 0x30 && (b1 | 0x20) == 0x6D && (b2 | 0x20) == 0x73)  // "0ms"
            }
            return true
        }

        while i < utf8.endIndex {
            let b = utf8[i]
            if b == 0x28 {  // '('
                depth += 1
            } else if b == 0x29 {  // ')'
                if depth > 0 { depth -= 1 }
            } else if b == 0x2C, depth == 0 {  // ','
                if tokenIsNonZero(tokenStart, i) { return true }
                tokenStart = utf8.index(after: i)
            }
            utf8.formIndex(after: &i)
        }
        return tokenIsNonZero(tokenStart, utf8.endIndex)
    }

    static func hasAnimationName(_ style: ComputedStyle) -> Bool {
        guard style.hasNonInheritedExtras, let name = style["animation-name"], !name.isEmpty else {
            return false
        }
        return !isASCIINone(name[...].utf8)
    }

    static func hasActiveTransitionDeclaration(_ style: ComputedStyle) -> Bool {
        guard style.hasNonInheritedExtras else { return false }
        guard hasNonZeroTime(style["transition-duration"]) || hasNonZeroTime(style["transition-delay"])
        else { return false }
        if let prop = style["transition-property"], isASCIINoneTrimmed(prop) {
            return false
        }
        return true
    }

    private func isActiveDisplayExit(_ state: State, at time: Instant) -> Bool {
        guard let display = state.transitions["display"], !display.isCanceled else { return false }
        return display.rule.phase(elapsed: display.elapsed(at: time)) != .after
            && Display(display.rule.to) == .none
    }

    private func canTransitionToDisplayNone(
        _ old: State,
        afterStyle style: ComputedStyle,
        sheet: StyleSheet,
        at time: Instant
    ) -> Bool {
        guard old.hasResolvedBaseStyle,
            style.displayKind == .none,
            Self.hasActiveTransitionDeclaration(style),
            let displayRule = sheet.cssTransitions(style: style, properties: ["display"])["display"],
            displayRule.allowDiscrete
        else { return false }
        let previousDisplay = Display(
            old.baseStyle["display"] ?? CSSInterpolation.initialValue(for: "display")
        )
        return previousDisplay != .none || isActiveDisplayExit(old, at: time)
    }

    // MARK: - Live Timeline State (document executor only)

    final class AnimationInstance {
        let handle: AnimationHandle
        let isWebAnimation: Bool
        let creationOrder: UInt64
        var rule: CSSAnimationEffect
        var id: String
        var startTime: Instant?
        var holdTime: Double?
        var playbackRate: Double = 1.0
        var isPaused: Bool
        var isCanceled: Bool = false
        var hasExplicitPlayState: Bool = false
        var lastCSSPaused: Bool
        var scriptTimeline: ScriptProgressTimelineBinding?

        // CSS AnimationEvent tracking
        var hasDispatchedStart: Bool = false
        var lastIteration: Double = 0
        var hasDispatchedEnd: Bool = false

        init(
            handle: AnimationHandle,
            creationOrder: UInt64,
            rule: CSSAnimationEffect,
            isWebAnimation: Bool,
            id: String = "",
            scriptTimeline: ScriptProgressTimelineBinding? = nil,
            at time: Instant
        ) {
            self.handle = handle
            self.creationOrder = creationOrder
            self.rule = rule
            self.isWebAnimation = isWebAnimation
            self.id = id
            self.scriptTimeline = scriptTimeline
            self.isPaused = rule.paused
            self.lastCSSPaused = rule.paused
            if rule.paused {
                self.startTime = nil
                self.holdTime = 0
            } else {
                self.startTime = time
                self.holdTime = nil
            }
        }

        var scrollProgress: Double? = nil

        var isScrollDriven: Bool { rule.timeline != .auto }

        var isActiveForSampling: Bool {
            switch rule.timeline {
            case .auto: return !isCanceled
            case .none: return false
            case .scroll, .view, .named: return !isCanceled && scrollProgress != nil
            }
        }

        var samplingRule: CSSAnimationEffect {
            isScrollDriven ? rule.normalizedForScrollSampling() : rule
        }

        var rawEnd: Double { rule.delay + rule.activeDuration }
        var effectEnd: Double { max(0, rawEnd) }

        func elapsed(at time: Instant) -> Double {
            if isScrollDriven {
                let p = scrollProgress ?? 0
                let iters = samplingRule.iterations
                return p * (iters.isFinite && iters > 0 ? iters : 1)
            }
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func playState(at time: Instant) -> AnimationPlayState {
            if isCanceled { return .idle }
            if isScrollDriven {
                return scrollProgress != nil ? (isPaused ? .paused : .running) : .idle
            }
            if isPaused { return .paused }
            let t = elapsed(at: time)
            if playbackRate > 0, effectEnd.isFinite, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) {
                return .finished
            }
            if playbackRate < 0, t <= 0 {
                return .finished
            }
            return .running
        }

        func isFinishedNonFilling(at time: Instant) -> Bool {
            if isScrollDriven { return false }
            guard !isCanceled, !isPaused else { return false }
            let t = elapsed(at: time)
            if playbackRate > 0 {
                guard effectEnd.isFinite, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) else {
                    return false
                }
                return rule.fill == .none || rule.fill == .backwards
            } else if playbackRate < 0 {
                guard t <= 0 else { return false }
                return rule.fill == .none || rule.fill == .forwards
            }
            return false
        }

        func clampedCurrentTimeSeconds(at time: Instant) -> Double? {
            guard !isCanceled else { return nil }
            let t = elapsed(at: time)
            if !isPaused {
                if playbackRate > 0, effectEnd.isFinite, t >= effectEnd { return effectEnd }
                if playbackRate < 0, t <= 0 { return 0 }
            }
            return t
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func timedSnapshot() -> TimedAnimation {
            TimedAnimation(
                rule: rule,
                isWebAnimation: isWebAnimation,
                startTime: startTime,
                holdTime: holdTime,
                playbackRate: playbackRate,
                isPaused: isPaused,
                isCanceled: isCanceled,
                scrollProgress: scrollProgress
            )
        }

        func needsFrameAndWake(at time: Instant) -> (needsFrame: Bool, wake: Instant?) {
            timedSnapshot().needsFrameAndWake(at: time)
        }

        func pause(at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            holdTime = current
            startTime = nil
            isPaused = true
            isCanceled = false
            hasExplicitPlayState = true
        }

        func play(at time: Instant) {
            let wasCanceled = isCanceled
            var current = wasCanceled ? 0 : (clampedCurrentTimeSeconds(at: time) ?? 0)
            var restarted = wasCanceled
            if playbackRate > 0 {
                if current < 0 || (effectEnd.isFinite && current >= effectEnd) {
                    current = 0
                    restarted = true
                }
            } else if playbackRate < 0 {
                if current <= 0 || (effectEnd.isFinite && current > effectEnd) {
                    current = effectEnd.isFinite ? effectEnd : 0
                    restarted = true
                }
            }
            if restarted {
                hasDispatchedStart = false
                hasDispatchedEnd = false
                lastIteration = 0
            }
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
            if playbackRate == 0 {
                holdTime = current
                startTime = nil
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-current / playbackRate, to: time) ?? time
            }
        }

        func finish(at time: Instant) -> Bool {
            guard playbackRate != 0 else { return false }
            if playbackRate > 0, !effectEnd.isFinite { return false }
            let target = playbackRate > 0 ? effectEnd : 0
            holdTime = target
            startTime = DocumentTimeline.safeAdd(-target / playbackRate, to: time)
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
            return true
        }

        func setCurrentTime(_ ms: Double?, at time: Instant) {
            guard let ms else {
                holdTime = nil
                startTime = nil
                isCanceled = true
                return
            }
            let sec = ms / 1000.0
            let wasIdle = isCanceled
            isCanceled = false
            hasExplicitPlayState = true
            if wasIdle || isPaused || playbackRate == 0 {
                holdTime = sec
                startTime = nil
                if wasIdle { isPaused = true }
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-sec / playbackRate, to: time) ?? time
            }
        }

        func setStartTime(_ ms: Double?, origin: Instant, at time: Instant) {
            guard let ms else {
                let current = clampedCurrentTimeSeconds(at: time) ?? 0
                holdTime = current
                startTime = nil
                isPaused = true
                hasExplicitPlayState = true
                return
            }
            startTime = DocumentTimeline.safeAdd(ms / 1000.0, to: origin) ?? origin
            holdTime = nil
            isPaused = false
            isCanceled = false
            hasExplicitPlayState = true
        }

        func setPlaybackRate(_ rate: Double, at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            playbackRate = rate
            if !isPaused && !isCanceled {
                if rate == 0 {
                    holdTime = current
                    startTime = nil
                } else {
                    holdTime = nil
                    startTime = DocumentTimeline.safeAdd(-current / rate, to: time) ?? time
                }
            }
        }

        func snapshot(target: Node, pseudo: String, origin: Instant, at time: Instant) -> AnimationSnapshot {
            let state = playState(at: time)
            let curMs = clampedCurrentTimeSeconds(at: time).map { $0 * 1000.0 }
            let startMs: Double? =
                (isPaused || isCanceled)
                ? nil
                : startTime.map { (($0 - origin) / .seconds(1)) * 1000.0 }
            return AnimationSnapshot(
                handle: handle,
                kind: isWebAnimation ? .webAnimation : .cssAnimation(name: rule.name),
                target: target,
                pseudoElement: pseudo,
                id: id,
                playState: state,
                currentTime: curMs,
                startTime: startMs,
                playbackRate: playbackRate,
                duration: rule.duration * 1000.0,
                delay: rule.delay * 1000.0,
                iterations: rule.iterations,
                direction: rule.direction.rawValue,
                fill: rule.fill.rawValue,
                easing: rule.effectTiming.cssText,
                composite: rule.composition.rawValue
            )
        }
    }

    final class TransitionInstance {
        let handle: AnimationHandle
        let creationOrder: UInt64
        var rule: RunningCSSTransition
        var modalDefaults: [String: String] = [:]
        var id: String = ""
        var startTime: Instant?
        var holdTime: Double?
        var playbackRate: Double = 1.0
        var isPaused: Bool = false
        var isCanceled: Bool = false

        // CSS TransitionEvent tracking
        var hasDispatchedRun: Bool = false
        var hasDispatchedStart: Bool = false
        var hasDispatchedEnd: Bool = false

        init(handle: AnimationHandle, creationOrder: UInt64, rule: RunningCSSTransition, at time: Instant) {
            self.handle = handle
            self.creationOrder = creationOrder
            self.rule = rule
            self.startTime = time
        }

        var effectEnd: Double { max(0, rule.releaseTime) }

        func elapsed(at time: Instant) -> Double {
            if let holdTime { return holdTime }
            guard let startTime else { return 0 }
            return ((time - startTime) / .seconds(1)) * playbackRate
        }

        func playState(at time: Instant) -> AnimationPlayState {
            if isCanceled { return .idle }
            if isPaused { return .paused }
            let t = elapsed(at: time)
            if playbackRate > 0, DocumentTimeline.hasEnded(elapsed: t, end: effectEnd) {
                return .finished
            }
            if playbackRate < 0, t <= 0 { return .finished }
            return .running
        }

        func clampedCurrentTimeSeconds(at time: Instant) -> Double? {
            guard !isCanceled else { return nil }
            let t = elapsed(at: time)
            if !isPaused {
                if playbackRate > 0, t >= effectEnd { return effectEnd }
                if playbackRate < 0, t <= 0 { return 0 }
            }
            return t
        }

        func instant(forElapsed target: Double) -> Instant? {
            guard !isPaused, !isCanceled, playbackRate != 0, let startTime, target.isFinite else {
                return nil
            }
            return DocumentTimeline.safeAdd(target / playbackRate, to: startTime)
        }

        func timedSnapshot() -> TimedTransition {
            TimedTransition(
                rule: rule,
                startTime: startTime,
                holdTime: holdTime,
                playbackRate: playbackRate,
                isPaused: isPaused,
                isCanceled: isCanceled
            )
        }

        func pause(at time: Instant) {
            holdTime = clampedCurrentTimeSeconds(at: time) ?? 0
            startTime = nil
            isPaused = true
            isCanceled = false
        }

        func play(at time: Instant) {
            let wasCanceled = isCanceled
            var current = wasCanceled ? 0 : (clampedCurrentTimeSeconds(at: time) ?? 0)
            var restarted = wasCanceled
            if playbackRate > 0 && (current < 0 || current >= effectEnd) {
                current = 0
                restarted = true
            } else if playbackRate < 0 && (current <= 0 || current > effectEnd) {
                current = effectEnd
                restarted = true
            }
            if restarted {
                hasDispatchedStart = false
                hasDispatchedEnd = false
            }
            isPaused = false
            isCanceled = false
            if playbackRate == 0 {
                holdTime = current
                startTime = nil
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-current / playbackRate, to: time) ?? time
            }
        }

        func finish(at time: Instant) -> Bool {
            guard playbackRate != 0 else { return false }
            let target = playbackRate > 0 ? effectEnd : 0
            holdTime = target
            startTime = DocumentTimeline.safeAdd(-target / playbackRate, to: time)
            isPaused = false
            isCanceled = false
            return true
        }

        func setCurrentTime(_ ms: Double?, at time: Instant) {
            guard let ms else {
                holdTime = nil
                startTime = nil
                isCanceled = true
                return
            }
            let sec = ms / 1000.0
            let wasIdle = isCanceled
            isCanceled = false
            if wasIdle || isPaused || playbackRate == 0 {
                holdTime = sec
                startTime = nil
                if wasIdle { isPaused = true }
            } else {
                holdTime = nil
                startTime = DocumentTimeline.safeAdd(-sec / playbackRate, to: time) ?? time
            }
        }

        func setStartTime(_ ms: Double?, origin: Instant, at time: Instant) {
            guard let ms else {
                holdTime = clampedCurrentTimeSeconds(at: time) ?? 0
                startTime = nil
                isPaused = true
                return
            }
            startTime = DocumentTimeline.safeAdd(ms / 1000.0, to: origin) ?? origin
            holdTime = nil
            isPaused = false
            isCanceled = false
        }

        func setPlaybackRate(_ rate: Double, at time: Instant) {
            let current = clampedCurrentTimeSeconds(at: time) ?? 0
            playbackRate = rate
            if !isPaused && !isCanceled {
                if rate == 0 {
                    holdTime = current
                    startTime = nil
                } else {
                    holdTime = nil
                    startTime = DocumentTimeline.safeAdd(-current / rate, to: time) ?? time
                }
            }
        }

        func snapshot(target: Node, pseudo: String, origin: Instant, at time: Instant) -> AnimationSnapshot {
            let state = playState(at: time)
            let curMs = clampedCurrentTimeSeconds(at: time).map { $0 * 1000.0 }
            let startMs: Double? =
                (isPaused || isCanceled)
                ? nil
                : startTime.map { (($0 - origin) / .seconds(1)) * 1000.0 }
            return AnimationSnapshot(
                handle: handle,
                kind: .cssTransition(property: rule.property),
                target: target,
                pseudoElement: pseudo,
                id: id,
                playState: state,
                currentTime: curMs,
                startTime: startMs,
                playbackRate: playbackRate,
                duration: rule.duration * 1000.0,
                delay: rule.delay * 1000.0,
                iterations: 1,
                direction: "normal",
                fill: "backwards",
                easing: rule.transition.timing.cssText,
                composite: "replace"
            )
        }
    }

    final class State {
        weak var node: Node?
        let pseudo: String?
        var baseStyle: ComputedStyle
        var importantProperties: Set<String>
        var cssAnimations: [AnimationInstance]
        var webAnimations: [AnimationInstance]
        var transitions: [String: TransitionInstance]
        var context: CSSInterpolationContext
        var isInlineContainer: Bool = false
        var hasResolvedBaseStyle: Bool
        var hasSheetRegistrations: Bool

        init(
            node: Node,
            pseudo: String?,
            baseStyle: ComputedStyle,
            importantProperties: Set<String> = [],
            cssAnimations: [AnimationInstance] = [],
            webAnimations: [AnimationInstance] = [],
            transitions: [String: TransitionInstance] = [:],
            context: CSSInterpolationContext = .init(),
            hasResolvedBaseStyle: Bool = true,
            hasSheetRegistrations: Bool = false
        ) {
            self.node = node
            self.pseudo = pseudo
            self.baseStyle = baseStyle
            self.importantProperties = importantProperties
            self.cssAnimations = cssAnimations
            self.webAnimations = webAnimations
            self.transitions = transitions
            self.context = context
            self.hasResolvedBaseStyle = hasResolvedBaseStyle
            self.hasSheetRegistrations = hasSheetRegistrations
        }

        var hasAnyEffects: Bool {
            !cssAnimations.isEmpty || !webAnimations.isEmpty || !transitions.isEmpty
        }

        /// All properties touched by any active animation or transition on this state at `time`.
        func activeAnimatedProperties(at time: Instant, includeSuppressed: Bool = false) -> Set<String> {
            guard hasAnyEffects else { return [] }
            var props = Set<String>()
            for anim in cssAnimations where !anim.isCanceled {
                if includeSuppressed {
                    props.formUnion(anim.rule.animatedProperties)
                } else {
                    props.formUnion(anim.rule.animatedProperties.subtracting(importantProperties))
                }
            }
            for (prop, tr) in transitions where !tr.isCanceled {
                props.insert(prop)
            }
            for anim in webAnimations where anim.isActiveForSampling && !anim.isFinishedNonFilling(at: time) {
                props.formUnion(anim.rule.animatedProperties)
            }
            return props
        }

        func opacitySampler(at time: Instant) -> OpacityEffectSampler? {
            guard hasAnyEffects else { return nil }
            let cssOp = cssAnimations.filter { !$0.isCanceled && $0.rule.properties["opacity"] != nil }
                .map { $0.timedSnapshot() }
            let webOp = webAnimations.filter {
                !$0.isCanceled && !$0.isFinishedNonFilling(at: time)
                    && $0.rule.properties["opacity"] != nil
            }.map { $0.timedSnapshot() }
            let trOp = transitions["opacity"].flatMap { $0.isCanceled ? nil : $0.timedSnapshot() }
            let suppressed = importantProperties.contains("opacity")
            let hasActiveCSS = !suppressed && !cssOp.isEmpty
            guard hasActiveCSS || trOp != nil || !webOp.isEmpty else { return nil }
            let underlying = baseStyle["opacity"].flatMap(normalizedComponent) ?? 1
            return OpacityEffectSampler(
                underlying: underlying,
                cssAnimations: cssOp,
                webAnimations: webOp,
                suppressed: suppressed,
                transition: trOp
            )
        }

        func transformSampler(at time: Instant) -> TransformEffectSampler? {
            guard hasAnyEffects else { return nil }
            let tProps = DocumentTimeline.compositedTransformProperties
            let cssTr = cssAnimations.filter {
                !$0.isCanceled && !$0.rule.animatedProperties.isDisjoint(with: tProps)
            }.map { $0.timedSnapshot() }
            let webTr = webAnimations.filter {
                !$0.isCanceled && !$0.isFinishedNonFilling(at: time)
                    && !$0.rule.animatedProperties.isDisjoint(with: tProps)
            }.map { $0.timedSnapshot() }
            var trMap: [String: TimedTransition] = [:]
            for prop in tProps {
                if let tr = transitions[prop], !tr.isCanceled {
                    trMap[prop] = tr.timedSnapshot()
                }
            }
            let hasActiveCSS = cssTr.contains {
                !$0.rule.animatedProperties.intersection(tProps).subtracting(importantProperties).isEmpty
            }
            guard hasActiveCSS || !trMap.isEmpty || !webTr.isEmpty else { return nil }
            return TransformEffectSampler(
                underlyingTranslate: baseStyle["translate"] ?? "none",
                underlyingRotate: baseStyle["rotate"] ?? "none",
                underlyingScale: baseStyle["scale"] ?? "none",
                underlyingTransform: baseStyle["transform"] ?? "none",
                cssAnimations: cssTr,
                webAnimations: webTr,
                suppressedProperties: importantProperties.intersection(tProps),
                transitions: trMap,
                baseContext: context
            )
        }

        func samplePropertyValue(
            _ property: String,
            at time: Instant,
            base: String,
            suppressed: Bool,
            context: CSSInterpolationContext,
            includeTransitions: Bool = true
        ) -> (value: String?, needsFrame: Bool, wake: Instant?) {
            guard hasAnyEffects else { return (nil, false, nil) }
            var current = base
            var produced: String?
            var needsFrame = false
            var wake: Instant?

            if !suppressed {
                for anim in cssAnimations
                where anim.isActiveForSampling && anim.rule.properties[property] != nil {
                    let t = anim.elapsed(at: time)
                    let sample = anim.samplingRule.sampleProperty(
                        property,
                        elapsed: t,
                        underlying: current,
                        context: context,
                        preserveTransformList: property == "transform"
                    )
                    if let v = sample.value {
                        current = v
                        produced = v
                        if !sample.usesUnderlying {
                            needsFrame = false
                            wake = nil
                        }
                    }
                    let schedule = anim.needsFrameAndWake(at: time)
                    if schedule.needsFrame { needsFrame = true }
                    if let w = schedule.wake { wake = min(wake ?? w, w) }
                }
            }

            if includeTransitions, let tr = transitions[property], !tr.isCanceled {
                let t = tr.elapsed(at: time)
                let sample = tr.rule.sample(elapsed: t, context: context)
                if let v = sample.value {
                    current = v
                    produced = v
                    let schedule = tr.timedSnapshot().needsFrameAndWake(at: time)
                    needsFrame = schedule.needsFrame
                    wake = schedule.wake
                }
            }

            for anim in webAnimations
            where anim.isActiveForSampling && !anim.isFinishedNonFilling(at: time)
                && anim.rule.properties[property] != nil
            {
                let t = anim.elapsed(at: time)
                let sample = anim.samplingRule.sampleProperty(
                    property,
                    elapsed: t,
                    underlying: current,
                    context: context,
                    preserveTransformList: property == "transform"
                )
                if let v = sample.value {
                    current = v
                    produced = v
                    if !sample.usesUnderlying {
                        needsFrame = false
                        wake = nil
                    }
                }
                let schedule = anim.needsFrameAndWake(at: time)
                if schedule.needsFrame { needsFrame = true }
                if let w = schedule.wake { wake = min(wake ?? w, w) }
            }

            if property == "transform", let text = produced, text != "none",
                let matrix = TransformInterpolation.interpolate(
                    from: text,
                    to: text,
                    progress: 1,
                    context: context
                )
            {
                produced = matrix.cssText
            }

            return (produced, needsFrame, wake)
        }

        /// Sample main-thread animated overrides (all non-composited properties) at `time`.
        func sampleMainThreadOverrides(at time: Instant) -> (
            overrides: [String: String],
            needsFrame: Bool,
            wake: Instant?,
            earliestFiniteEnd: Instant?,
            affectsLayout: Bool
        ) {
            guard hasAnyEffects else { return ([:], false, nil, nil, false) }
            // Placeholder text has no layer of its own. Even opacity must be
            // sampled when the control repaints, and cannot resize the field.
            let placeholder = pseudo == "placeholder"
            let composited =
                placeholder
                ? DocumentTimeline.compositedTransformProperties
                : DocumentTimeline.compositedProperties
            let props = activeAnimatedProperties(at: time).subtracting(composited)
            guard !props.isEmpty else { return ([:], false, nil, nil, false) }

            var ctx = context
            var overrides: [String: String] = [:]
            var needsFrame = false
            var wake: Instant?
            var affectsLayout = false

            // Sample `color` first so `currentcolor` resolves against live animated `color`.
            var ordered: [String] = []
            if props.contains("color") { ordered.append("color") }
            for prop in props where prop != "color" { ordered.append(prop) }

            for prop in ordered {
                let base = baseStyle[prop] ?? CSSInterpolation.initialValue(for: prop)
                let sample = samplePropertyValue(
                    prop,
                    at: time,
                    base: base,
                    suppressed: importantProperties.contains(prop),
                    context: ctx
                )
                if let value = sample.value {
                    overrides[prop] = value
                    if prop == "color", let parsed = parseColor(value) {
                        ctx.currentColor = parsed
                    }
                }
                if sample.needsFrame {
                    needsFrame = true
                    if !placeholder,
                        isInlineContainer || !DocumentTimeline.mainThreadPaintOnlyProperties.contains(prop)
                    {
                        affectsLayout = true
                    }
                }
                if let w = sample.wake {
                    wake = min(wake ?? w, w)
                }
            }

            if overrides["overlay"] == "auto", let transition = transitions["overlay"] {
                overrides.merge(transition.modalDefaults) { animated, _ in animated }
            }

            // Compute earliest finite active end among running main-thread animations/transitions
            // so the 60Hz tick lands precisely on the final frame.
            var earliestEnd: Instant?
            if needsFrame {
                for anim in cssAnimations
                where !anim.isScrollDriven && !anim.isCanceled && !anim.isPaused && anim.playbackRate != 0 {
                    let mtProps = anim.rule.animatedProperties
                        .subtracting(composited)
                        .subtracting(importantProperties)
                    guard !mtProps.isEmpty else { continue }
                    let target = anim.playbackRate > 0 ? anim.rawEnd : 0
                    if let end = anim.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
                for anim in webAnimations
                where !anim.isScrollDriven && !anim.isCanceled && !anim.isFinishedNonFilling(at: time)
                    && !anim.isPaused
                    && anim.playbackRate != 0
                {
                    guard
                        !anim.rule.animatedProperties.subtracting(composited)
                            .isEmpty
                    else { continue }
                    let target = anim.playbackRate > 0 ? anim.rawEnd : 0
                    if let end = anim.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
                for (prop, tr) in transitions
                where !composited.contains(prop) && !tr.isCanceled && !tr.isPaused
                    && tr.playbackRate != 0
                {
                    let target = tr.playbackRate > 0 ? tr.rule.releaseTime : 0
                    if let end = tr.instant(forElapsed: target), end > time {
                        earliestEnd = min(earliestEnd ?? end, end)
                    }
                }
            }

            return (overrides, needsFrame, wake, earliestEnd, affectsLayout)
        }
    }

    // MARK: - Stored Properties

    private let clock: @Sendable () -> Instant
    private var scriptInstant: Instant?
    var isRunningScript: Bool { scriptInstant != nil }
    let origin: Instant
    var states = [Target: State]()
    var animatedTargets: Set<Target> = []
    private var variableTargets: Set<Target> = []
    var handleIndex: [AnimationHandle: Target] = [:]
    private var nextHandleID: UInt64 = 1
    private var nextCreationOrder: UInt64 = 1
    private var pendingEvents: [LifecycleEvent] = []
    private var terminatedHandles: [(AnimationHandle, HandleTermination)] = []
    private var nextRelease: Instant?
    /// When the box tree last received its animated values.
    private var sampledAt: Instant?
    /// Most recent stylesheet seen during layout/style updates, so late Web Animations
    /// attached to static states receive registered `@property` definitions lazily.
    private var lastSheet: StyleSheet?
    /// Tracks whether any box has ever received a composited opacity/transform effect on
    /// this timeline, avoiding copying optional closure tuples on static initial-load boxes.
    private var hasAttachedCompositedEffects: Bool = false
    private var pendingStyleTickImpact: StyleTickImpact = .none
    var needsBoxSync: Bool = false

    package private(set) var nextPaintDeadline: ContinuousClock.Instant?
    package private(set) var nextStyleTick: ContinuousClock.Instant?
    package private(set) var nextLifecycleEventDeadline: ContinuousClock.Instant?

    package var nextDeadline: ContinuousClock.Instant? {
        [nextPaintDeadline, nextStyleTick, nextLifecycleEventDeadline].compactMap { $0 }.min()
    }

    /// Avoid a box-tree walk on ordinary scrolling. The small set of animated
    /// targets is the only state inspected before sampling scroll timelines.
    var hasScrollDrivenAnimations: Bool {
        animatedTargets.contains { key in
            guard let state = states[key] else { return false }
            return state.cssAnimations.contains(where: \.isScrollDriven)
                || state.webAnimations.contains(where: \.isScrollDriven)
        }
    }

    func now() -> Instant { scriptInstant ?? clock() }

    package var currentInstant: ContinuousClock.Instant { now() }

    /// Web Animations §4.4. Keep the document timeline stable while a script
    /// runs, including reentrant scripts and the ensuing microtask checkpoint.
    package func withScriptTime(_ body: () -> Void) {
        if scriptInstant != nil { return body() }
        scriptInstant = clock()
        defer { scriptInstant = nil }
        body()
    }

    package var currentTime: Double {
        (now() - origin) / .milliseconds(1)
    }

    static func isConnected(_ node: Node?) -> Bool {
        guard let node, let document = node.nodeDocument else { return false }
        return node.root(composed: true) === document
    }

    func removeAnimatedTarget(_ key: Target) {
        animatedTargets.remove(key)
        variableTargets.remove(key)
    }

    func updateAnimatedIndex(for key: Target, state: State) {
        guard state.hasAnyEffects else {
            if !animatedTargets.isEmpty { removeAnimatedTarget(key) }
            return
        }
        if !state.hasSheetRegistrations, let sheet = lastSheet {
            state.context = sheet.interpolationContext(state.context)
            state.hasSheetRegistrations = true
        }
        animatedTargets.insert(key)
        if state.transitions.keys.contains(where: { $0.hasPrefix("--") })
            || state.cssAnimations.contains(where: {
                $0.rule.animatedProperties.contains { $0.hasPrefix("--") }
            })
            || state.webAnimations.contains(where: {
                $0.rule.animatedProperties.contains { $0.hasPrefix("--") }
            })
        {
            variableTargets.insert(key)
        } else {
            variableTargets.remove(key)
        }
    }

    private func recordTermination(_ handle: AnimationHandle, _ termination: HandleTermination) {
        terminatedHandles.append((handle, termination))
    }

    package func hasTerminatedHandle(where predicate: (AnimationHandle) -> Bool) -> Bool {
        terminatedHandles.contains { predicate($0.0) }
    }

    package func pruneTerminatedHandles(keeping predicate: (AnimationHandle) -> Bool) {
        guard !terminatedHandles.isEmpty else { return }
        terminatedHandles.removeAll { !predicate($0.0) }
    }

    package func pollTerminatedHandles() -> [(AnimationHandle, HandleTermination)] {
        let drained = terminatedHandles
        terminatedHandles.removeAll(keepingCapacity: true)
        return drained
    }

    package func close() {
        states.removeAll()
        animatedTargets.removeAll()
        variableTargets.removeAll()
        handleIndex.removeAll()
        pendingEvents.removeAll()
        terminatedHandles.removeAll()
        nextRelease = nil
        lastSheet = nil
        hasAttachedCompositedEffects = false
        pendingStyleTickImpact = .none
        needsBoxSync = false
        nextPaintDeadline = nil
        nextStyleTick = nil
        nextLifecycleEventDeadline = nil
    }

    func unregisterHandles(of state: State) {
        for tr in state.transitions.values {
            if !tr.isCanceled { recordTermination(tr.handle, .canceled) }
            handleIndex.removeValue(forKey: tr.handle)
        }
        for anim in state.cssAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
        for anim in state.webAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
    }

    package init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        origin: ContinuousClock.Instant? = nil
    ) {
        self.clock = now
        self.origin = origin ?? now()
    }

    func allocateHandle() -> AnimationHandle {
        let id = nextHandleID
        nextHandleID &+= 1
        return AnimationHandle(rawValue: id)
    }

    func allocateCreationOrder() -> UInt64 {
        let order = nextCreationOrder
        nextCreationOrder &+= 1
        return order
    }

    // MARK: - Paint & Tick Scheduling

    func didPaint(_ list: DisplayList) {
        nextPaintDeadline = nextRelease == nil ? nil : list.nextAnimationRelease
    }

    /// Consume the deadline once. The retained layout refreshes stacking order
    /// when it paints, even when the document has no JavaScript event loop.
    package func requestRepaint() { nextPaintDeadline = nil }

    /// Consume a due main-thread style tick, recomputing the next cadence or
    /// delay wake deadline, and report whether layout or paint-only refresh is needed.
    package func consumeStyleTick() -> StyleTickImpact {
        let time = now()
        if let tick = nextStyleTick, tick > time {
            return .none
        }
        var hasActive = false
        var affectsLayout = false
        var earliestWake: Instant?
        var earliestEnd: Instant?

        for key in animatedTargets {
            guard let state = states[key], Self.isConnected(state.node), state.hasAnyEffects else {
                continue
            }
            let sample = state.sampleMainThreadOverrides(at: time)
            if sample.needsFrame {
                hasActive = true
                if sample.affectsLayout { affectsLayout = true }
                if let end = sample.earliestFiniteEnd {
                    earliestEnd = min(earliestEnd ?? end, end)
                }
            }
            if let w = sample.wake {
                earliestWake = min(earliestWake ?? w, w)
            }
        }

        let impact: StyleTickImpact
        if hasActive {
            impact = affectsLayout ? .layout : .paint
            let cadence = time + Self.styleTickCadence
            nextStyleTick = earliestEnd.map { min(cadence, $0) } ?? cadence
            needsBoxSync = true
        } else if let wake = earliestWake {
            // Delay expired or waiting for a later delay. Apply any finished/filling values now.
            impact = pendingStyleTickImpact != .none ? pendingStyleTickImpact : .paint
            nextStyleTick = wake
            needsBoxSync = true
        } else if nextStyleTick != nil {
            // Main-thread animation just reached its end instant.
            impact = pendingStyleTickImpact != .none ? pendingStyleTickImpact : .layout
            nextStyleTick = nil
            needsBoxSync = true
        } else {
            impact = .none
        }
        pendingStyleTickImpact = hasActive ? impact : .none
        return impact
    }

    func recomputeStyleTick(at time: Instant) {
        var hasActive = false
        var affectsLayout = false
        var earliestWake: Instant?
        var earliestEnd: Instant?

        for key in animatedTargets {
            guard let state = states[key], Self.isConnected(state.node), state.hasAnyEffects else {
                continue
            }
            let sample = state.sampleMainThreadOverrides(at: time)
            if sample.needsFrame {
                hasActive = true
                if sample.affectsLayout { affectsLayout = true }
                if let end = sample.earliestFiniteEnd {
                    earliestEnd = min(earliestEnd ?? end, end)
                }
            }
            if let w = sample.wake {
                earliestWake = min(earliestWake ?? w, w)
            }
        }

        if hasActive {
            let cadence = time + Self.styleTickCadence
            nextStyleTick = earliestEnd.map { min(cadence, $0) } ?? cadence
            pendingStyleTickImpact = affectsLayout ? .layout : .paint
        } else {
            nextStyleTick = earliestWake
            pendingStyleTickImpact = earliestWake != nil ? .layout : .none
        }
    }

    // MARK: - Lifecycle Events

    func advanceEvents(for state: State, at time: Instant) {
        guard let node = state.node else { return }
        let pseudo = Self.formatPseudo(state.pseudo)

        for tr in state.transitions.values where !tr.isCanceled && !tr.hasDispatchedEnd {
            let elapsed = tr.elapsed(at: time)
            if elapsed >= tr.rule.delay {
                if !tr.hasDispatchedStart {
                    tr.hasDispatchedStart = true
                    pendingEvents.append(
                        .transition(
                            TransitionLifecycleEvent(
                                kind: .start,
                                target: node,
                                propertyName: tr.rule.property,
                                elapsedTime: tr.rule.startEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                if tr.rule.phase(elapsed: elapsed) == .after {
                    tr.hasDispatchedEnd = true
                    pendingEvents.append(
                        .transition(
                            TransitionLifecycleEvent(
                                kind: .end,
                                target: node,
                                propertyName: tr.rule.property,
                                elapsedTime: tr.rule.endEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
            }
        }

        for anim in state.cssAnimations
        where !anim.isScrollDriven && !anim.isCanceled && !anim.hasDispatchedEnd {
            let elapsed = anim.elapsed(at: time)
            let delay = anim.rule.delay
            let activeDur = anim.rule.activeDuration
            let end = delay + activeDur
            guard elapsed >= delay else { continue }

            if activeDur == 0 {
                if !anim.hasDispatchedStart {
                    anim.hasDispatchedStart = true
                    pendingEvents.append(
                        .animation(
                            AnimationLifecycleEvent(
                                kind: .start,
                                target: node,
                                animationName: anim.rule.name,
                                elapsedTime: anim.rule.startEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                if !anim.hasDispatchedEnd {
                    anim.hasDispatchedEnd = true
                    pendingEvents.append(
                        .animation(
                            AnimationLifecycleEvent(
                                kind: .end,
                                target: node,
                                animationName: anim.rule.name,
                                elapsedTime: anim.rule.endEventElapsedTime(),
                                pseudoElement: pseudo
                            )
                        )
                    )
                }
                continue
            }

            let endedNow = Self.hasEnded(elapsed: elapsed, end: end)
            if !anim.hasDispatchedStart {
                anim.hasDispatchedStart = true
                let startElapsed = anim.rule.startEventElapsedTime()
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .start,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: startElapsed,
                            pseudoElement: pseudo
                        )
                    )
                )
                if anim.rule.duration > 0 {
                    let ratio = startElapsed / anim.rule.duration
                    anim.lastIteration = ratio.isFinite ? floor(Self.snapBoundary(ratio)) : 0
                }
            }

            if endedNow {
                anim.hasDispatchedEnd = true
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .end,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.endEventElapsedTime(),
                            pseudoElement: pseudo
                        )
                    )
                )
            } else if anim.rule.duration > 0 {
                let activeElapsed = max(0, elapsed - delay)
                let ratio = activeElapsed / anim.rule.duration
                if ratio.isFinite {
                    let currentIter = floor(Self.snapBoundary(ratio))
                    if currentIter > anim.lastIteration {
                        anim.lastIteration = currentIter
                        pendingEvents.append(
                            .animation(
                                AnimationLifecycleEvent(
                                    kind: .iteration,
                                    target: node,
                                    animationName: anim.rule.name,
                                    elapsedTime: anim.rule.iterationEventElapsedTime(
                                        iteration: currentIter
                                    ),
                                    pseudoElement: pseudo
                                )
                            )
                        )
                    }
                }
            }
        }
    }

    func cancelAnimation(_ anim: AnimationInstance, on node: Node?, pseudo: String?, at time: Instant) {
        guard !anim.isWebAnimation, !anim.isCanceled, !anim.hasDispatchedEnd else {
            anim.isCanceled = true
            return
        }
        let elapsed = anim.elapsed(at: time)
        if anim.playState(at: time) == .finished
            || (anim.playbackRate > 0 && Self.hasEnded(elapsed: elapsed, end: anim.rawEnd))
        {
            anim.isCanceled = true
            return
        }
        // If already in the active phase before cancellation, fire start first if not yet emitted.
        if let node {
            let formatted = Self.formatPseudo(pseudo)
            if !anim.hasDispatchedStart, elapsed >= anim.rule.delay {
                anim.hasDispatchedStart = true
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .start,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.startEventElapsedTime(),
                            pseudoElement: formatted
                        )
                    )
                )
            }
            if anim.hasDispatchedStart, !anim.hasDispatchedEnd {
                pendingEvents.append(
                    .animation(
                        AnimationLifecycleEvent(
                            kind: .cancel,
                            target: node,
                            animationName: anim.rule.name,
                            elapsedTime: anim.rule.cancelEventElapsedTime(elapsed: elapsed),
                            pseudoElement: formatted
                        )
                    )
                )
            }
        }
        anim.isCanceled = true
    }

    func cancelTransition(_ tr: TransitionInstance, on node: Node?, pseudo: String?, at time: Instant) {
        guard !tr.isCanceled, !tr.hasDispatchedEnd else {
            tr.isCanceled = true
            return
        }
        let elapsed = tr.elapsed(at: time)
        if tr.playState(at: time) == .finished || tr.rule.phase(elapsed: elapsed) == .after {
            tr.isCanceled = true
            return
        }
        if let node {
            let formatted = Self.formatPseudo(pseudo)
            if !tr.hasDispatchedStart, elapsed >= tr.rule.delay {
                tr.hasDispatchedStart = true
                pendingEvents.append(
                    .transition(
                        TransitionLifecycleEvent(
                            kind: .start,
                            target: node,
                            propertyName: tr.rule.property,
                            elapsedTime: tr.rule.startEventElapsedTime(),
                            pseudoElement: formatted
                        )
                    )
                )
            }
            pendingEvents.append(
                .transition(
                    TransitionLifecycleEvent(
                        kind: .cancel,
                        target: node,
                        propertyName: tr.rule.property,
                        elapsedTime: tr.rule.cancelEventElapsedTime(elapsed: elapsed),
                        pseudoElement: formatted
                    )
                )
            )
        }
        tr.isCanceled = true
    }

    /// Cancels CSS animations and CSS transitions on an element that became `display: none`
    /// or disconnected. Preserves Web Animations (`Element.animate`) while the element is
    /// still alive so detached elements can be reconnected without breaking live JS handles.
    private func hideOrDiscardState(_ state: State, key: Target, at time: Instant) -> Bool {
        advanceEvents(for: state, at: time)
        for tr in state.transitions.values {
            let wasAlreadyCanceled = tr.isCanceled
            let wasFinished =
                !wasAlreadyCanceled
                && (tr.playState(at: time) == .finished
                    || tr.rule.phase(elapsed: tr.elapsed(at: time)) == .after)
            cancelTransition(tr, on: state.node, pseudo: state.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = tr.playbackRate < 0 ? 0.0 : tr.effectEnd * 1000.0
                    recordTermination(tr.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(tr.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: tr.handle)
        }
        state.transitions.removeAll()
        for anim in state.cssAnimations {
            let wasAlreadyCanceled = anim.isCanceled
            let wasFinished = !wasAlreadyCanceled && anim.playState(at: time) == .finished
            cancelAnimation(anim, on: state.node, pseudo: state.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = anim.playbackRate < 0 ? 0.0 : anim.effectEnd * 1000.0
                    recordTermination(anim.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(anim.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: anim.handle)
        }
        state.cssAnimations.removeAll()
        state.baseStyle = [:]
        state.importantProperties.removeAll()
        state.hasResolvedBaseStyle = false

        if state.node != nil, !state.webAnimations.isEmpty {
            updateAnimatedIndex(for: key, state: state)
            return true
        }
        for anim in state.webAnimations {
            if !anim.isCanceled { recordTermination(anim.handle, .canceled) }
            handleIndex.removeValue(forKey: anim.handle)
        }
        state.webAnimations.removeAll()
        removeAnimatedTarget(key)
        return false
    }

    func recomputeLifecycleEventDeadline(at time: Instant) {
        if !pendingEvents.isEmpty {
            nextLifecycleEventDeadline = time
            return
        }
        var earliest: Instant?
        for key in animatedTargets {
            guard let state = states[key], state.node != nil else { continue }
            for tr in state.transitions.values
            where !tr.isCanceled && !tr.isPaused && !tr.hasDispatchedEnd && tr.playbackRate > 0 {
                let targetElapsed: Double
                if !tr.hasDispatchedStart {
                    targetElapsed = max(0, tr.rule.delay)
                } else {
                    targetElapsed = tr.rule.releaseTime
                }
                if tr.elapsed(at: time) >= targetElapsed {
                    earliest = min(earliest ?? time, time)
                } else if let due = tr.instant(forElapsed: targetElapsed) {
                    earliest = min(earliest ?? due, due)
                }
            }
            for anim in state.cssAnimations
            where !anim.isScrollDriven && !anim.isCanceled && !anim.isPaused && !anim.hasDispatchedEnd
                && anim.playbackRate > 0
            {
                let delay = anim.rule.delay
                let activeDur = anim.rule.activeDuration
                let targetElapsed: Double
                if !anim.hasDispatchedStart {
                    targetElapsed = max(0, delay)
                } else if activeDur == 0 {
                    targetElapsed = max(0, delay)
                } else {
                    let end = delay + activeDur
                    let nextIterationIndex = max(anim.lastIteration + 1.0, anim.lastIteration.nextUp)
                    let nextIter =
                        anim.rule.duration > 0
                        ? delay + nextIterationIndex * anim.rule.duration
                        : end
                    targetElapsed = end.isFinite ? min(nextIter, end) : nextIter
                }
                if anim.elapsed(at: time) >= targetElapsed {
                    earliest = min(earliest ?? time, time)
                } else if let due = anim.instant(forElapsed: targetElapsed) {
                    earliest = min(earliest ?? due, due)
                }
            }
        }
        nextLifecycleEventDeadline = earliest
    }

    /// Advance phase/iteration tracking up to `now()`, drain and return all due
    /// CSS animation and transition lifecycle events, and refresh `nextLifecycleEventDeadline`.
    package func pollLifecycleEvents() -> [LifecycleEvent] {
        let time = now()
        for key in animatedTargets {
            guard let state = states[key] else { continue }
            advanceEvents(for: state, at: time)
        }
        let drained = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        recomputeLifecycleEventDeadline(at: time)
        return drained
    }

    // MARK: - Box Tree Integration

    private func existingState(for key: Target, node: Node) -> State? {
        guard !states.isEmpty, let existing = states[key] else { return nil }
        if existing.node === node { return existing }
        unregisterHandles(of: existing)
        removeAnimatedTarget(key)
        return nil
    }

    private func updateElementBox(
        _ box: Box,
        node: Node,
        key: Target,
        previous: State?,
        parent: Box?,
        sheet: StyleSheet,
        viewport: CGSize,
        fonts: FontBook?,
        at time: Instant,
        refresh: inout LayoutEngine.AttributeStyleUpdate
    ) -> State {
        let style = box.cascadedStyle
        let referenceBox =
            box.frame.size == .zero ? (previous?.context.referenceBox ?? .zero) : box.frame.size
        let boxHasAnimatedBase = !box.animatedBaseStyle.isEmpty
        let boxHasInheritedAnimatedBase = !box.inheritedAnimatedBaseStyle.isEmpty
        let currentColor: Color?
        if (!boxHasAnimatedBase || box.animatedBaseStyle["color"] == nil)
            && (!boxHasInheritedAnimatedBase || box.inheritedAnimatedBaseStyle["color"] == nil)
            && box.style.hasSameColor(as: style)
        {
            currentColor = box.color
        } else {
            currentColor = parseColor(style["color"] ?? "") ?? parent?.color
        }
        let parentFontSize: Double
        if let parent {
            parentFontSize =
                (parent.animatedBaseStyle.isEmpty && parent.inheritedAnimatedBaseStyle.isEmpty)
                ? parent.fontSize
                : parent.unanimatedFontSize
        } else {
            parentFontSize = 16
        }
        let context = CSSInterpolationContext(
            fontSize: box.fontSize,
            rootFontSize: box.rootFontSize,
            viewport: viewport,
            referenceBox: referenceBox,
            currentColor: currentColor,
            zeroAdvance: box.zeroAdvance,
            parentFontSize: parentFontSize,
            fontFamily: style.fontFamilyValue
        )

        let hasExtras = style.hasNonInheritedExtras
        let hasAnimationName = hasExtras && Self.hasAnimationName(style)
        let hasTransitionRule = hasExtras && Self.hasActiveTransitionDeclaration(style)
        let hadEffects = previous?.hasAnyEffects ?? false
        let needsTransitionCheck =
            hasTransitionRule
            && ((previous?.hasResolvedBaseStyle ?? false) || sheet.hasStartingStyle)

        let next: State
        if hasAnimationName || needsTransitionCheck || hadEffects {
            next = resolveChecked(
                key,
                node: node,
                previous: previous,
                style: style,
                parentStyle: parent?.cascadedStyle ?? [:],
                sheet: sheet,
                context: context,
                isInlineContainer: box.isInlineContainer,
                hasAnimationName: hasAnimationName,
                hasTransitionRule: hasTransitionRule,
                at: time
            )
        } else if let previous {
            if !previous.importantProperties.isEmpty { previous.importantProperties.removeAll() }
            previous.baseStyle = style
            previous.context = context
            previous.isInlineContainer = box.isInlineContainer
            previous.hasResolvedBaseStyle = true
            previous.hasSheetRegistrations = false
            next = previous
        } else {
            let state = State(node: node, pseudo: key.pseudo, baseStyle: style, context: context)
            state.isInlineContainer = box.isInlineContainer
            next = state
        }

        let parentHasAnimatedBase = parent.map { !$0.animatedBaseStyle.isEmpty } ?? false
        if next.hasAnyEffects || hasAttachedCompositedEffects || parentHasAnimatedBase
            || boxHasAnimatedBase || boxHasInheritedAnimatedBase
        {
            applyBoxEffects(
                next,
                to: box,
                parent: parent,
                parentHasAnimatedBase: parentHasAnimatedBase,
                boxHasAnimatedBase: boxHasAnimatedBase,
                boxHasInheritedAnimatedBase: boxHasInheritedAnimatedBase,
                sheet: sheet,
                fonts: fonts,
                at: time,
                refresh: &refresh
            )
        }
        return next
    }

    @inline(never)
    private func applyBoxEffects(
        _ next: State,
        to box: Box,
        parent: Box?,
        parentHasAnimatedBase: Bool,
        boxHasAnimatedBase: Bool,
        boxHasInheritedAnimatedBase: Bool,
        sheet: StyleSheet,
        fonts: FontBook?,
        at time: Instant,
        refresh: inout LayoutEngine.AttributeStyleUpdate
    ) {
        if next.hasAnyEffects {
            let hadOpacity = box.opacityEffect != nil
            let hadTransform = box.transformEffect != nil
            attachComposited(next, to: box, at: time)
            let opacityChanged = hadOpacity != (box.opacityEffect != nil)
            let transformChanged = hadTransform != (box.transformEffect != nil)
            if opacityChanged || transformChanged, refresh != .rebuild {
                if (box.isInlineContainer && opacityChanged)
                    || (transformChanged && !box.styleChildren.isEmpty)
                {
                    refresh = .rebuild
                } else {
                    refresh = .paint
                }
            }

            let applied = box.applyAnimatedStyle(
                boxOverrides(for: next, at: time, box: box, parent: parent, sheet: sheet),
                parent: parent,
                fonts: fonts,
                sheet: sheet
            )
            if applied.changed {
                if applied.needsLayout || applied.needsRebuild {
                    refresh = .rebuild
                } else if refresh == .unchanged {
                    refresh = .paint
                }
            }
            return
        }

        if hasAttachedCompositedEffects, box.opacityEffect != nil || box.transformEffect != nil {
            let hadOpacity = box.opacityEffect != nil
            let hadTransform = box.transformEffect != nil
            box.opacityEffect = nil
            box.transformEffect = nil
            if refresh != .rebuild {
                if (box.isInlineContainer && hadOpacity)
                    || (hadTransform && !box.styleChildren.isEmpty)
                {
                    refresh = .rebuild
                } else {
                    refresh = .paint
                }
            }
        }

        if parentHasAnimatedBase {
            let overrides = boxOverrides(for: next, at: time, box: box, parent: parent, sheet: sheet)
            if !overrides.isEmpty || boxHasAnimatedBase {
                let applied = box.applyAnimatedStyle(
                    overrides,
                    parent: parent,
                    fonts: fonts,
                    sheet: sheet
                )
                if applied.changed {
                    if applied.needsLayout || applied.needsRebuild {
                        refresh = .rebuild
                    } else if refresh == .unchanged {
                        refresh = .paint
                    }
                }
            }
        } else if boxHasAnimatedBase || boxHasInheritedAnimatedBase {
            let applied = box.applyAnimatedStyle(
                [:],
                parent: parent,
                fonts: fonts,
                sheet: sheet
            )
            if applied.changed {
                if applied.needsLayout || applied.needsRebuild {
                    refresh = .rebuild
                } else if refresh == .unchanged {
                    refresh = .paint
                }
            }
        }
    }

    @inline(never)
    private func updatePlaceholder(
        _ box: Box,
        node: Node,
        parentContext: CSSInterpolationContext,
        sheet: StyleSheet,
        at time: Instant,
        hasExistingStates: Bool,
        refresh: inout LayoutEngine.AttributeStyleUpdate,
        record: (Target, State?) -> Void
    ) {
        // Placeholder text paints inside its control, so it has no child box
        // to visit. Give it an independent style history on the same clock.
        let hint = Target(node, pseudo: "placeholder")
        let old = hasExistingStates ? existingState(for: hint, node: node) : nil
        guard node.showsTextPlaceholder else {
            if let old {
                record(hint, stateAfterRemoval(old, key: hint, sheet: sheet, at: time))
                if refresh == .unchanged { refresh = .paint }
            }
            return
        }
        let style = box.cascadedStyle
        let placeholderStyle = box.placeholderStyle(in: sheet, inheriting: style)
        var hintContext = parentContext
        hintContext.parentFontSize =
            (box.animatedBaseStyle.isEmpty && box.inheritedAnimatedBaseStyle.isEmpty)
            ? box.fontSize
            : box.unanimatedFontSize
        hintContext.currentColor = parseColor(placeholderStyle["color"] ?? "") ?? box.color
        let placeholderChanged =
            refresh == .unchanged && (old?.baseStyle != placeholderStyle || old?.hasAnyEffects == true)
        let state = resolve(
            hint,
            node: node,
            previous: old,
            style: placeholderStyle,
            parentStyle: style,
            sheet: sheet,
            context: hintContext,
            isInlineContainer: true,
            at: time
        )
        if refresh == .unchanged, placeholderChanged || state.hasAnyEffects {
            refresh = .paint
        }
        record(hint, state)
    }

    private func recomputeNextRelease(at time: Instant) {
        var earliest: Instant?
        for key in animatedTargets {
            guard let state = states[key], state.node != nil else { continue }
            if let sampler = state.opacitySampler(at: time), let end = sampler.release, time < end {
                earliest = min(earliest ?? end, end)
            }
            if !state.isInlineContainer, let sampler = state.transformSampler(at: time),
                let end = sampler.release, time < end
            {
                earliest = min(earliest ?? end, end)
            }
        }
        nextRelease = earliest
    }

    /// Update the supplied boxes in style tree order, leaving other targets intact.
    @discardableResult
    func updateChanged(
        _ changedBoxes: [(box: Box, parent: Box?)],
        sheet: StyleSheet,
        viewport: CGSize = CGSize(width: 800, height: 600),
        fonts: FontBook? = nil,
        at instant: ContinuousClock.Instant? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        if changedBoxes.isEmpty && animatedTargets.isEmpty && nextRelease == nil {
            return .unchanged
        }
        guard !changedBoxes.isEmpty else { return .unchanged }
        let time = instant ?? now()
        lastSheet = sheet
        var refresh = LayoutEngine.AttributeStyleUpdate.unchanged
        for (box, parent) in changedBoxes {
            let node = box.isGenerated ? box.node.parent : box.node
            guard let node, node.isElement, box.displayKind != .none else { continue }
            let key = Target(node, pseudo: box.pseudoElement)
            let previous = existingState(for: key, node: node)
            let next = updateElementBox(
                box,
                node: node,
                key: key,
                previous: previous,
                parent: parent,
                sheet: sheet,
                viewport: viewport,
                fonts: fonts,
                at: time,
                refresh: &refresh
            )
            states[key] = next
            if box.pseudoElement == nil, box.usesTextControl {
                updatePlaceholder(
                    box,
                    node: node,
                    parentContext: next.context,
                    sheet: sheet,
                    at: time,
                    hasExistingStates: true,
                    refresh: &refresh
                ) { hint, state in
                    states[hint] = state
                }
            }
        }
        refreshDeadlinesAfterChanges(at: time)
        return refresh
    }

    private func refreshDeadlinesAfterChanges(at time: Instant) {
        recomputeNextRelease(at: time)
        if nextRelease == nil { nextPaintDeadline = nil }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    /// Only the absolute subtree changed. Fall back to a full sample if another
    /// target needs its effects applied or a timeline tick has yet to reach the boxes.
    func updateIsolatedDisplay(
        _ box: Box,
        parent: Box,
        inserting: Bool,
        sheet: StyleSheet,
        viewport: CGSize,
        fonts: FontBook
    ) -> LayoutEngine.AttributeStyleUpdate? {
        guard !needsBoxSync else { return nil }
        if inserting {
            guard animatedTargets.isEmpty else { return nil }
            var added: [(box: Box, parent: Box?)] = []
            func collect(_ child: Box, parent: Box) {
                added.append((child, parent))
                for descendant in child.styleChildren { collect(descendant, parent: child) }
            }
            collect(box, parent: parent)
            let time = now()
            sampledAt = time
            return updateChanged(added, sheet: sheet, viewport: viewport, fonts: fonts, at: time)
        }

        var removed = Set<Target>()
        box.visitStyleTree { child in
            let node = child.isGenerated ? child.node.parent : child.node
            guard let node, node.isElement else { return }
            removed.insert(Target(node, pseudo: child.pseudoElement))
            if child.usesTextControl { removed.insert(Target(node, pseudo: "placeholder")) }
        }
        guard animatedTargets.isSubset(of: removed) else { return nil }
        let time = now()
        sampledAt = time
        for key in removed {
            guard let old = states[key] else { continue }
            states[key] = stateAfterRemoval(old, key: key, sheet: sheet, at: time)
        }
        refreshDeadlinesAfterChanges(at: time)
        return .unchanged
    }

    /// A missing box may still have an active display exit or a connected Web Animation.
    private func stateAfterRemoval(_ oldState: State, key: Target, sheet: StyleSheet, at time: Instant)
        -> State?
    {
        if let node = oldState.node, node.isElement, Self.isConnected(node),
            oldState.hasResolvedBaseStyle
        {
            if isActiveDisplayExit(oldState, at: time) {
                return oldState
            }
            if key.pseudo == nil {
                let afterStyle = sheet.style(
                    for: node,
                    inheriting: [:],
                    containers: [],
                    rootFontSize: oldState.context.rootFontSize
                )
                if canTransitionToDisplayNone(oldState, afterStyle: afterStyle, sheet: sheet, at: time) {
                    let next = resolve(
                        key,
                        node: node,
                        previous: oldState,
                        style: afterStyle,
                        parentStyle: [:],
                        sheet: sheet,
                        context: oldState.context,
                        isInlineContainer: oldState.isInlineContainer,
                        at: time
                    )
                    if isActiveDisplayExit(next, at: time) {
                        return next
                    }
                }
            }
        }
        return hideOrDiscardState(oldState, key: key, at: time) ? oldState : nil
    }

    /// Resolve an entire style change at the same instant. Omitting the boxes of a
    /// hidden subtree cancels its effects, even if its descendants still have rules.
    @discardableResult
    func update(
        _ root: Box,
        sheet: StyleSheet,
        viewport: CGSize = CGSize(width: 800, height: 600),
        fonts: FontBook? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        let time = now()
        var refresh = LayoutEngine.AttributeStyleUpdate.unchanged
        nextRelease = nil
        needsBoxSync = false
        sampledAt = time
        lastSheet = sheet

        let hadStates = !states.isEmpty
        var current = [Target: State](minimumCapacity: hadStates ? states.count : 64)

        func visit(_ box: Box, parent: Box?) {
            if box.displayKind != .none {
                let node = box.isGenerated ? box.node.parent : box.node
                if let node, node.isElement {
                    let key = Target(node, pseudo: box.pseudoElement)
                    let previous = hadStates ? existingState(for: key, node: node) : nil
                    let next = updateElementBox(
                        box,
                        node: node,
                        key: key,
                        previous: previous,
                        parent: parent,
                        sheet: sheet,
                        viewport: viewport,
                        fonts: fonts,
                        at: time,
                        refresh: &refresh
                    )
                    current[key] = next
                    if box.pseudoElement == nil, box.usesTextControl {
                        updatePlaceholder(
                            box,
                            node: node,
                            parentContext: next.context,
                            sheet: sheet,
                            at: time,
                            hasExistingStates: hadStates,
                            refresh: &refresh
                        ) { hint, state in
                            current[hint] = state
                        }
                    }
                }
            }
            for child in box.styleChildren {
                if !child.isGenerated && !child.node.isElement && child.styleChildren.isEmpty {
                    continue
                }
                visit(child, parent: box)
            }
        }

        visit(root, parent: nil)

        // Any previously tracked element absent from `current` became `display: none` or was detached.
        if hadStates {
            for (key, oldState) in states where current[key] == nil {
                current[key] = stateAfterRemoval(oldState, key: key, sheet: sheet, at: time)
            }
        }

        states = current
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return refresh
    }

    /// Record laid-out border box sizes so subsequent `computedStyle` calls resolve
    /// percentage transforms against the element's current reference box.
    func updateReferenceBoxes(_ root: Box) {
        guard !states.isEmpty else { return }
        root.visitStyleTree { box in
            let node = box.isGenerated ? box.node.parent : box.node
            guard let node, node.isElement, box.displayKind != .none else { return }
            let key = Target(node, pseudo: box.pseudoElement)
            if let state = states[key], state.node === node {
                state.context.referenceBox = box.frame.size
            }
        }
    }

    /// Whether an effect may have given a box a stacking level that its own style does not have.
    private(set) var changesStacking = false

    private func boxOverrides(
        for state: State,
        at time: Instant,
        box: Box,
        parent: Box?,
        sheet: StyleSheet?
    ) -> [String: String] {
        var overrides = state.sampleMainThreadOverrides(at: time).overrides
        if let sheet, let node = state.node, let parent, !parent.animatedBaseStyle.isEmpty {
            var samples: [String: String] = [:]
            for name in parent.animatedBaseStyle.keys where name.hasPrefix("--") && overrides[name] == nil {
                samples[name] = parent.style[name]
            }
            if !samples.isEmpty {
                let inherited = sheet.inheritedAnimatedVariables(
                    samples,
                    for: node,
                    pseudoElement: state.pseudo,
                    containers: box.ancestorContainers,
                    rootFontSize: box.rootFontSize
                )
                overrides.merge(inherited) { direct, _ in direct }
            }
        }
        if let sheet, let node = state.node, overrides.keys.contains(where: { $0.hasPrefix("--") }) {
            var sampled = box.cascadedStyle
            for (name, value) in overrides { sampled[name] = value }
            let dependent = sheet.animatedVariableOverrides(
                for: node,
                pseudoElement: state.pseudo,
                sampled: sampled,
                animated: Set(overrides.keys),
                inheriting: parent?.cascadedStyle ?? [:],
                containers: box.ancestorContainers,
                rootFontSize: box.rootFontSize
            )
            overrides.merge(dependent) { direct, _ in direct }
        }
        noteStacking(overrides)
        return overrides
    }

    private func noteStacking(_ overrides: [String: String]) {
        if !changesStacking, overrides.keys.contains(where: ComputedStyle.stackingProperties.contains) {
            changesStacking = true
        }
    }

    private func attachComposited(_ state: State, to box: Box, at time: Instant) {
        defer {
            if box.opacityEffect != nil || box.transformEffect != nil {
                changesStacking = true
                hasAttachedCompositedEffects = true
            }
        }
        box.opacityEffect = nil
        box.transformEffect = nil

        if let sampler = state.opacitySampler(at: time) {
            let release = sampler.release
            if let end = release {
                if time < end {
                    nextRelease = min(nextRelease ?? end, end)
                    box.opacityEffect = (sampler.sample(at:), release)
                }
            } else {
                box.opacityEffect = (sampler.sample(at:), nil)
            }
        }

        if !box.isInlineContainer, let sampler = state.transformSampler(at: time) {
            let release = sampler.release
            if let end = release {
                if time < end {
                    nextRelease = min(nextRelease ?? end, end)
                    box.transformEffect = (sampler.sample(at:boxSize:), release)
                }
            } else {
                box.transformEffect = (sampler.sample(at:boxSize:), nil)
            }
        }
    }

    struct RefreshOutcome {
        var update: LayoutEngine.AttributeStyleUpdate
        var structureChanged: Bool
    }

    func syncBoxTree(
        in root: Box,
        fonts: FontBook?,
        sheet: StyleSheet?,
        at time: Instant,
        initialUpdate: LayoutEngine.AttributeStyleUpdate = .unchanged,
        releaseDue: Bool = false
    ) -> RefreshOutcome {
        nextRelease = nil
        needsBoxSync = false
        sampledAt = time

        var outcome = RefreshOutcome(update: initialUpdate, structureChanged: false)
        syncEffects(root, parent: nil, fonts: fonts, sheet: sheet, at: time, outcome: &outcome)
        if nextRelease == nil {
            nextPaintDeadline = nil
        } else if releaseDue || nextPaintDeadline == nil {
            nextPaintDeadline = nextRelease
        }
        recomputeStyleTick(at: time)
        return outcome
    }

    private func syncEffects(
        _ box: Box,
        parent: Box?,
        fonts: FontBook?,
        sheet: StyleSheet?,
        at time: Instant,
        outcome: inout RefreshOutcome
    ) {
        func recordEffectChange(opacityChanged: Bool, transformChanged: Bool, on box: Box) {
            guard opacityChanged || transformChanged else { return }
            if (box.isInlineContainer && opacityChanged)
                || (transformChanged && !box.styleChildren.isEmpty)
            {
                outcome.update = .rebuild
            } else if outcome.update == .unchanged {
                outcome.update = .paint
            }
        }

        func applyMainThread(_ overrides: [String: String], to box: Box, parent: Box?) {
            let applied = box.applyAnimatedStyle(
                overrides,
                parent: parent,
                fonts: fonts,
                sheet: sheet
            )
            guard applied.changed else { return }
            if applied.needsRebuild {
                outcome.structureChanged = true
                outcome.update = .rebuild
            } else if applied.needsLayout {
                outcome.update = .rebuild
            } else if outcome.update == .unchanged {
                outcome.update = .paint
            }
        }

        let node = box.isGenerated ? box.node.parent : box.node
        if let node, node.isElement, box.displayKind != .none {
            let key = Target(node, pseudo: box.pseudoElement)
            if outcome.update == .unchanged, !animatedTargets.isEmpty, node.showsTextPlaceholder,
                animatedTargets.contains(Target(node, pseudo: "placeholder"))
            {
                outcome.update = .paint
            }
            let parentHasAnimatedBase = parent.map { !$0.animatedBaseStyle.isEmpty } ?? false
            if !animatedTargets.isEmpty && animatedTargets.contains(key),
                let state = states[key], state.node === node
            {
                let hadOpacity = box.opacityEffect != nil
                let hadTransform = box.transformEffect != nil
                attachComposited(state, to: box, at: time)
                recordEffectChange(
                    opacityChanged: hadOpacity != (box.opacityEffect != nil),
                    transformChanged: hadTransform != (box.transformEffect != nil),
                    on: box
                )
                let overrides = boxOverrides(for: state, at: time, box: box, parent: parent, sheet: sheet)
                applyMainThread(overrides, to: box, parent: parent)
            } else if parentHasAnimatedBase, let state = states[key], state.node === node {
                if box.opacityEffect != nil || box.transformEffect != nil {
                    let hadOpacity = box.opacityEffect != nil
                    let hadTransform = box.transformEffect != nil
                    box.opacityEffect = nil
                    box.transformEffect = nil
                    recordEffectChange(
                        opacityChanged: hadOpacity,
                        transformChanged: hadTransform,
                        on: box
                    )
                }
                let overrides = boxOverrides(for: state, at: time, box: box, parent: parent, sheet: sheet)
                if !overrides.isEmpty || !box.animatedBaseStyle.isEmpty {
                    applyMainThread(overrides, to: box, parent: parent)
                }
            } else if box.opacityEffect != nil || box.transformEffect != nil
                || !box.animatedBaseStyle.isEmpty
            {
                let hadOpacity = box.opacityEffect != nil
                let hadTransform = box.transformEffect != nil
                box.opacityEffect = nil
                box.transformEffect = nil
                recordEffectChange(
                    opacityChanged: hadOpacity,
                    transformChanged: hadTransform,
                    on: box
                )
                applyMainThread([:], to: box, parent: parent)
            }
        }
        for child in box.styleChildren {
            if !child.isGenerated && !child.node.isElement && child.styleChildren.isEmpty {
                continue
            }
            syncEffects(child, parent: box, fonts: fonts, sheet: sheet, at: time, outcome: &outcome)
        }
    }

    /// Layout can build or reuse the contents of a query container after the box tree was sampled.
    /// Bring those boxes to the same point in time as the rest of the tree.
    func applyEffects(toContentsOf container: Box, fonts: FontBook, sheet: StyleSheet) {
        guard let sampledAt, !states.isEmpty else { return }
        container.propagateAnimatedStyleToContents(fonts: fonts, sheet: sheet)
        var outcome = RefreshOutcome(update: .unchanged, structureChanged: false)
        for child in container.styleChildren {
            syncEffects(
                child,
                parent: container,
                fonts: fonts,
                sheet: sheet,
                at: sampledAt,
                outcome: &outcome
            )
        }
    }

    func expireEffects(
        in root: Box,
        fonts: FontBook? = nil,
        sheet: StyleSheet? = nil
    ) -> LayoutEngine.AttributeStyleUpdate {
        let time = now()
        let releaseDue = nextRelease.map { time >= $0 } ?? false
        guard releaseDue || needsBoxSync else { return .unchanged }
        let outcome = syncBoxTree(
            in: root,
            fonts: fonts,
            sheet: sheet,
            at: time,
            initialUpdate: releaseDue ? .paint : .unchanged,
            releaseDue: releaseDue
        )
        return outcome.update
    }

    /// Re-sample all active animated styles onto an existing box tree without
    /// mutating `cascadedStyle` or re-triggering transitions.
    func refreshAnimatedStyles(
        in root: Box,
        fonts: FontBook? = nil,
        sheet: StyleSheet? = nil
    ) -> (update: LayoutEngine.AttributeStyleUpdate, structureChanged: Bool) {
        let time = now()
        let outcome = syncBoxTree(in: root, fonts: fonts, sheet: sheet, at: time)
        recomputeLifecycleEventDeadline(at: time)
        return (outcome.update, outcome.structureChanged)
    }

    // MARK: - Style Flush & Computed Style

    /// A style flush for any descendant observes the same hidden subtree.
    package func discardSubtree(_ root: Node) {
        let time = now()
        func discard(_ node: Node) {
            guard node.isElement else { return }
            for pseudo in [nil, "before", "after", "placeholder"] {
                let key = Target(node, pseudo: pseudo)
                if let old = states[key], old.node === node {
                    if !hideOrDiscardState(old, key: key, at: time) {
                        states.removeValue(forKey: key)
                    }
                }
            }
        }
        discard(root)
        root.flatTreeDescendants.forEach(discard)
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    /// Resolve a possible display exit before a style read discards a hidden
    /// subtree or a fresh layout omits it. Keep the unanimated cascade as the target.
    package func displayExitStyle(
        for node: Node,
        base: ComputedStyle,
        sheet: StyleSheet,
        parentStyle: ComputedStyle?,
        viewport: CGSize
    ) -> ComputedStyle? {
        let key = Target(node, pseudo: nil)
        guard base["transition-behavior"] != nil, states[key]?.node === node else { return nil }
        updateStyle(
            for: node,
            pseudo: nil,
            style: base,
            sheet: sheet,
            parentStyle: parentStyle,
            viewport: viewport
        )
        guard let state = states[key], isActiveDisplayExit(state, at: now()) else { return nil }
        let active = computedStyle(for: node, pseudo: nil, base: base)
        return active.displayKind == .none ? nil : active
    }

    /// A synchronous computed style read may start or interrupt an effect before
    /// the next layout. Keep unanimated values in the style cache.
    package func updateStyle(
        for node: Node,
        pseudo: String?,
        style: ComputedStyle,
        sheet: StyleSheet,
        parentStyle: ComputedStyle? = nil,
        viewport: CGSize = .zero
    ) {
        let time = now()
        lastSheet = sheet
        let key = Target(node, pseudo: pseudo)
        let hidesByContent =
            pseudo == "placeholder"
            ? !node.showsTextPlaceholder
            : pseudo != nil && ["none", "normal"].contains(style["content"] ?? "normal")
        if style.displayKind == .none || hidesByContent {
            if let old = states[key], old.node === node {
                if !hidesByContent, Self.isConnected(node),
                    canTransitionToDisplayNone(old, afterStyle: style, sheet: sheet, at: time)
                {
                    let effectiveViewport = viewport == .zero ? old.context.viewport : viewport
                    let context = CSSInterpolationContext(
                        fontSize: old.context.fontSize,
                        rootFontSize: old.context.rootFontSize,
                        viewport: effectiveViewport,
                        referenceBox: old.context.referenceBox,
                        currentColor: parseColor(style["color"] ?? "") ?? old.context.currentColor,
                        zeroAdvance: old.context.zeroAdvance,
                        parentFontSize: old.context.parentFontSize,
                        fontFamily: style.fontFamilyValue ?? old.context.fontFamily
                    )
                    let next = resolve(
                        key,
                        node: node,
                        previous: old,
                        style: style,
                        parentStyle: parentStyle ?? [:],
                        sheet: sheet,
                        context: context,
                        isInlineContainer: old.isInlineContainer,
                        at: time
                    )
                    if isActiveDisplayExit(next, at: time) {
                        states[key] = next
                        recomputeStyleTick(at: time)
                        recomputeLifecycleEventDeadline(at: time)
                        return
                    }
                }
                if !hideOrDiscardState(old, key: key, at: time) {
                    states.removeValue(forKey: key)
                }
            }
            recomputeStyleTick(at: time)
            recomputeLifecycleEventDeadline(at: time)
            return
        }

        let previous = existingState(for: key, node: node)
        let effectiveViewport =
            viewport == .zero
            ? (previous?.context.viewport ?? CGSize(width: 800, height: 600))
            : viewport
        func fontSize(of style: ComputedStyle?) -> Double? {
            style?["font-size"].flatMap {
                CSSLength(fontSize: 16, viewport: effectiveViewport, rootFontSize: 16).resolve($0, basis: 16)
            }
        }
        let context = CSSInterpolationContext(
            fontSize: fontSize(of: style) ?? previous?.context.fontSize ?? 16,
            rootFontSize: previous?.context.rootFontSize ?? 16,
            viewport: effectiveViewport,
            referenceBox: previous?.context.referenceBox ?? .zero,
            currentColor: parseColor(style["color"] ?? ""),
            zeroAdvance: previous?.context.zeroAdvance,
            parentFontSize: fontSize(of: parentStyle) ?? 16,
            fontFamily: style.fontFamilyValue
        )
        states[key] = resolve(
            key,
            node: node,
            previous: previous,
            style: style,
            parentStyle: parentStyle ?? [:],
            sheet: sheet,
            context: context,
            isInlineContainer: previous?.isInlineContainer ?? false,
            at: time
        )
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

    /// No layout is required for a computed style read. Walk down the same
    /// inheritance path as the box tree only when a variable can be animated.
    private func inheritedSamples(
        for node: Node,
        pseudo: String?,
        sheet: StyleSheet,
        at time: Instant,
        containers: [ContainerSnapshot]
    ) -> [String: String] {
        var samples: [String: String] = [:]
        for element in node.flatTreeElementAncestors.reversed() {
            let key = Target(element, pseudo: nil)
            if !samples.isEmpty {
                samples = sheet.inheritedAnimatedVariables(
                    samples,
                    for: element,
                    pseudoElement: nil,
                    containers: containers,
                    rootFontSize: states[key]?.context.rootFontSize ?? 16
                )
            }
            if element === node && pseudo == nil { break }
            guard variableTargets.contains(key), let state = states[key], state.node === element else {
                continue
            }
            for (name, value) in state.sampleMainThreadOverrides(at: time).overrides
            where name.hasPrefix("--") {
                samples[name] = value
            }
        }
        if let pseudo, !samples.isEmpty {
            samples = sheet.inheritedAnimatedVariables(
                samples,
                for: node,
                pseudoElement: pseudo,
                containers: containers,
                rootFontSize: states[Target(node, pseudo: pseudo)]?.context.rootFontSize ?? 16
            )
        }
        return samples
    }

    package func computedStyle(
        for node: Node,
        pseudo: String?,
        base: ComputedStyle,
        sheet: StyleSheet? = nil,
        inheriting parent: @autoclosure () -> ComputedStyle? = nil,
        containers: @autoclosure () -> [ContainerSnapshot] = []
    ) -> ComputedStyle {
        let key = Target(node, pseudo: pseudo)
        guard let state = states[key], state.node === node, state.hasAnyEffects || !variableTargets.isEmpty
        else { return base }
        let time = now()
        var result = base
        var inherited: [String: String] = [:]
        if !variableTargets.isEmpty, let sheet {
            inherited = inheritedSamples(
                for: node,
                pseudo: pseudo,
                sheet: sheet,
                at: time,
                containers: containers()
            )
            for (name, value) in inherited { result[name] = value }
        }
        guard state.hasAnyEffects || !inherited.isEmpty else { return base }
        var ctx = state.context

        // 1. Sample `color` first so `currentcolor` resolves against live animated `color`.
        let props = state.activeAnimatedProperties(at: time)
        if props.contains("color") {
            let baseColor = base["color"] ?? CSSInterpolation.initialValue(for: "color")
            let sample = state.samplePropertyValue(
                "color",
                at: time,
                base: baseColor,
                suppressed: state.importantProperties.contains("color"),
                context: ctx
            )
            if let value = sample.value {
                result["color"] = value
                if let parsed = parseColor(value) { ctx.currentColor = parsed }
            }
        } else if let baseColor = base["color"], let parsed = parseColor(baseColor) {
            ctx.currentColor = parsed
        }

        // 2. Opacity via numeric fast path (explicit en_US_POSIX formatting).
        if let sampler = state.opacitySampler(at: time) {
            let frame = sampler.sample(at: time)
            result["opacity"] = CSSInterpolation.formatNumber(min(1, max(0, frame.opacity)))
        }

        // 3. Transform via matrix formatting (`matrix(...)` / `matrix3d(...)`).
        if props.contains("transform") {
            let baseTransform = base["transform"] ?? "none"
            let sample = state.samplePropertyValue(
                "transform",
                at: time,
                base: baseTransform,
                suppressed: state.importantProperties.contains("transform"),
                context: ctx
            )
            if let value = sample.value {
                result["transform"] = value
            }
        }

        // 4. All other animated/transitioned properties (`translate`, `rotate`, `scale`,
        //    backgrounds, borders, lengths, shadows, filters, clip-path, visibility, discrete).
        for prop in props where prop != "color" && prop != "opacity" && prop != "transform" {
            let baseValue = base[prop] ?? CSSInterpolation.initialValue(for: prop)
            let sample = state.samplePropertyValue(
                prop,
                at: time,
                base: baseValue,
                suppressed: state.importantProperties.contains(prop),
                context: ctx
            )
            if let value = sample.value {
                result[prop] = value
            }
        }

        if result["overlay"] == "auto", let transition = state.transitions["overlay"] {
            for (name, value) in transition.modalDefaults where !props.contains(name) {
                result[name] = value
            }
        }
        let changed = inherited.isEmpty ? props : props.union(inherited.keys)
        if let sheet, changed.contains(where: { $0.hasPrefix("--") && result[$0] != base[$0] }) {
            let dependent = sheet.animatedVariableOverrides(
                for: node,
                pseudoElement: pseudo,
                sampled: result,
                animated: changed,
                inheriting: parent() ?? [:],
                containers: containers(),
                rootFontSize: ctx.rootFontSize
            )
            for (name, value) in dependent { result[name] = value }
        }
        return result
    }

    // MARK: - Resolution & Transition Detection

    private func resolve(
        _ key: Target,
        node: Node,
        previous: State?,
        style: ComputedStyle,
        parentStyle: ComputedStyle,
        sheet: StyleSheet,
        context: CSSInterpolationContext,
        isInlineContainer: Bool,
        at time: Instant
    ) -> State {
        let hasExtras = style.hasNonInheritedExtras
        let hasAnimationName = hasExtras && Self.hasAnimationName(style)
        let hasTransitionRule = hasExtras && Self.hasActiveTransitionDeclaration(style)
        let hadEffects = previous?.hasAnyEffects ?? false
        let needsTransitionCheck =
            hasTransitionRule
            && ((previous?.hasResolvedBaseStyle ?? false) || sheet.hasStartingStyle)

        // Fast path: static element with no animations, no active transition check, and no prior effects.
        guard hasAnimationName || needsTransitionCheck || hadEffects else {
            if let previous {
                if !previous.importantProperties.isEmpty { previous.importantProperties.removeAll() }
                previous.baseStyle = style
                previous.context = context
                previous.isInlineContainer = isInlineContainer
                previous.hasResolvedBaseStyle = true
                previous.hasSheetRegistrations = false
                return previous
            }
            let state = State(node: node, pseudo: key.pseudo, baseStyle: style, context: context)
            state.isInlineContainer = isInlineContainer
            return state
        }

        return resolveChecked(
            key,
            node: node,
            previous: previous,
            style: style,
            parentStyle: parentStyle,
            sheet: sheet,
            context: context,
            isInlineContainer: isInlineContainer,
            hasAnimationName: hasAnimationName,
            hasTransitionRule: hasTransitionRule,
            at: time
        )
    }

    private func resolveChecked(
        _ key: Target,
        node: Node,
        previous: State?,
        style: ComputedStyle,
        parentStyle: ComputedStyle,
        sheet: StyleSheet,
        context: CSSInterpolationContext,
        isInlineContainer: Bool,
        hasAnimationName: Bool,
        hasTransitionRule: Bool,
        at time: Instant
    ) -> State {
        var precomputedStarting: ComputedStyle?
        if !hasAnimationName && !(previous?.hasAnyEffects ?? false)
            && !(previous?.hasResolvedBaseStyle ?? false)
        {
            guard hasTransitionRule,
                let starting = sheet.startingStyleIfMatched(
                    for: node,
                    pseudoElement: key.pseudo,
                    inheriting: parentStyle,
                    rootFontSize: context.rootFontSize
                )
            else {
                if let previous {
                    if !previous.importantProperties.isEmpty { previous.importantProperties.removeAll() }
                    previous.baseStyle = style
                    previous.context = context
                    previous.isInlineContainer = isInlineContainer
                    previous.hasResolvedBaseStyle = true
                    previous.hasSheetRegistrations = false
                    return previous
                }
                let state = State(node: node, pseudo: key.pseudo, baseStyle: style, context: context)
                state.isInlineContainer = isInlineContainer
                return state
            }
            precomputedStarting = starting
        }

        let context = sheet.interpolationContext(context)

        let (rules, importantProperties): ([CSSAnimationEffect], Set<String>) =
            hasAnimationName
            ? sheet.cssAnimations(
                for: node,
                style: style,
                pseudoElement: key.pseudo,
                parentStyle: parentStyle
            )
            : ([], [])

        // Advance existing event tracking before diffing/cancelling.
        if let previous {
            advanceEvents(for: previous, at: time)
        }

        // 1. Resolve transitions against `previous`, or seed entry transitions from `@starting-style`
        //    when an element is newly rendered or returning from `display: none` (CSS Transitions 2 §5).
        var transitions: [String: TransitionInstance] = [:]
        if let previous, previous.hasResolvedBaseStyle {
            var candidates = Set<String>()
            for prop in previous.transitions.keys { candidates.insert(prop) }
            if hasTransitionRule {
                candidates.formUnion(style.changedNames(from: previous.baseStyle))
                if previous.importantProperties != importantProperties {
                    candidates.formUnion(
                        previous.importantProperties.symmetricDifference(importantProperties)
                    )
                }
                if !candidates.isEmpty {
                    candidates = candidates.filter {
                        CSSInterpolation.kind(for: $0) != .notAnimatable
                    }
                }
            }

            let transitionRules: [String: CSSTransition]
            if hasTransitionRule && !candidates.isEmpty {
                let rawRules = sheet.cssTransitions(style: style, properties: candidates)
                // When exiting `display: <non-none> -> none` with `allow-discrete`, companion
                // properties (such as `opacity`) continue transitioning while the element remains
                // rendered. `StyleSheet.cssTransitions` suppresses non-`display` entries when
                // `display: none` directly, so evaluate companion rules against the pre-exit display.
                if let displayRule = rawRules["display"], displayRule.allowDiscrete,
                    style.displayKind == .none
                {
                    // Later style reads and layout rebuilds see the already-hidden base.
                    let prevDisplay =
                        (previous.transitions["display"]?.rule.from ?? previous.baseStyle["display"]
                        ?? CSSInterpolation.initialValue(for: "display"))
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if Display(prevDisplay) != .none {
                        var companionStyle = style
                        companionStyle["display"] = prevDisplay
                        var merged = sheet.cssTransitions(style: companionStyle, properties: candidates)
                        merged["display"] = displayRule
                        transitionRules = merged
                    } else {
                        transitionRules = rawRules
                    }
                } else {
                    transitionRules = rawRules
                }
            } else {
                transitionRules = [:]
            }

            for prop in candidates {
                let prevInstance = previous.transitions[prop]
                let active: TransitionInstance? = prevInstance.flatMap { inst in
                    guard !inst.isCanceled, inst.rule.phase(elapsed: inst.elapsed(at: time)) != .after else {
                        return nil
                    }
                    return inst
                }

                guard let rule = transitionRules[prop] else {
                    if let active {
                        let wasFinished = active.playState(at: time) == .finished
                        cancelTransition(active, on: node, pseudo: key.pseudo, at: time)
                        if wasFinished {
                            let endMs = active.playbackRate < 0 ? 0.0 : active.effectEnd * 1000
                            recordTermination(active.handle, .finished(currentTimeMs: endMs))
                        } else {
                            recordTermination(active.handle, .canceled)
                        }
                    }
                    continue
                }

                let beforeBase = previous.baseStyle[prop] ?? CSSInterpolation.initialValue(for: prop)
                let afterBase = style[prop] ?? CSSInterpolation.initialValue(for: prop)
                let suppressionChanged =
                    previous.importantProperties.contains(prop) != importantProperties.contains(prop)
                let baseChanged =
                    !CSSInterpolation.valuesEqual(
                        property: prop,
                        beforeBase,
                        afterBase,
                        context: context
                    ) || suppressionChanged

                // Merely advancing an animation is not a change in the transition's
                // target. A layout pass must leave the running transition alone.
                guard baseChanged else {
                    if let active { transitions[prop] = active }
                    continue
                }

                // CSS Transitions §3 uses the previous animations at the same time
                // on both sides of a style change. A transition overrides that stack.
                let target: String
                if previous.hasAnyEffects {
                    let targetSample = previous.samplePropertyValue(
                        prop,
                        at: time,
                        base: afterBase,
                        suppressed: importantProperties.contains(prop),
                        context: context,
                        includeTransitions: false
                    )
                    target = targetSample.value ?? afterBase
                } else {
                    target = afterBase
                }

                if let active {
                    if CSSInterpolation.valuesEqual(
                        property: prop,
                        active.rule.to,
                        target,
                        context: context
                    ) {
                        transitions[prop] = active
                        continue
                    }
                    let elapsed = active.elapsed(at: time)
                    let wasFinished = active.playState(at: time) == .finished
                    cancelTransition(active, on: node, pseudo: key.pseudo, at: time)
                    if wasFinished {
                        let endMs = active.playbackRate < 0 ? 0.0 : active.effectEnd * 1000
                        recordTermination(active.handle, .finished(currentTimeMs: endMs))
                    } else {
                        recordTermination(active.handle, .canceled)
                    }
                    if let retargeted = active.rule.retarget(
                        to: target,
                        elapsed: elapsed,
                        transition: rule,
                        context: context
                    ) {
                        let inst = TransitionInstance(
                            handle: allocateHandle(),
                            creationOrder: allocateCreationOrder(),
                            rule: retargeted,
                            at: time
                        )
                        inst.hasDispatchedRun = true
                        pendingEvents.append(
                            .transition(
                                TransitionLifecycleEvent(
                                    kind: .run,
                                    target: node,
                                    propertyName: retargeted.property,
                                    elapsedTime: retargeted.startEventElapsedTime(),
                                    pseudoElement: Self.formatPseudo(key.pseudo)
                                )
                            )
                        )
                        transitions[prop] = inst
                    }
                } else {
                    let from: String
                    if previous.hasAnyEffects {
                        let fromSample = previous.samplePropertyValue(
                            prop,
                            at: time,
                            base: beforeBase,
                            suppressed: previous.importantProperties.contains(prop),
                            context: previous.context,
                            includeTransitions: true
                        )
                        from = fromSample.value ?? beforeBase
                    } else {
                        from = beforeBase
                    }
                    if let started = rule.start(from: from, to: target, context: context) {
                        let inst = TransitionInstance(
                            handle: allocateHandle(),
                            creationOrder: allocateCreationOrder(),
                            rule: started,
                            at: time
                        )
                        inst.hasDispatchedRun = true
                        pendingEvents.append(
                            .transition(
                                TransitionLifecycleEvent(
                                    kind: .run,
                                    target: node,
                                    propertyName: started.property,
                                    elapsedTime: started.startEventElapsedTime(),
                                    pseudoElement: Self.formatPseudo(key.pseudo)
                                )
                            )
                        )
                        transitions[prop] = inst
                    }
                }
            }
        } else if hasTransitionRule && sheet.hasStartingStyle,
            let starting = precomputedStarting
                ?? sheet.startingStyleIfMatched(
                    for: node,
                    pseudoElement: key.pseudo,
                    inheriting: parentStyle,
                    rootFontSize: context.rootFontSize
                )
        {
            let changed = style.changedNames(from: starting)
            if !changed.isEmpty {
                let candidates = changed.filter {
                    CSSInterpolation.kind(for: $0) != .notAnimatable
                }
                if !candidates.isEmpty {
                    let transitionRules = sheet.cssTransitions(style: style, properties: candidates)
                    for prop in candidates {
                        guard let rule = transitionRules[prop] else { continue }
                        let beforeBase = starting[prop] ?? CSSInterpolation.initialValue(for: prop)
                        let afterBase = style[prop] ?? CSSInterpolation.initialValue(for: prop)
                        guard
                            !CSSInterpolation.valuesEqual(
                                property: prop,
                                beforeBase,
                                afterBase,
                                context: context
                            )
                        else { continue }
                        if let started = rule.start(from: beforeBase, to: afterBase, context: context) {
                            let inst = TransitionInstance(
                                handle: allocateHandle(),
                                creationOrder: allocateCreationOrder(),
                                rule: started,
                                at: time
                            )
                            inst.hasDispatchedRun = true
                            pendingEvents.append(
                                .transition(
                                    TransitionLifecycleEvent(
                                        kind: .run,
                                        target: node,
                                        propertyName: started.property,
                                        elapsedTime: started.startEventElapsedTime(),
                                        pseudoElement: Self.formatPseudo(key.pseudo)
                                    )
                                )
                            )
                            transitions[prop] = inst
                        }
                    }
                }
            }
        }

        // Sync transition handles in `handleIndex`.
        if let previous {
            for (prop, prevTr) in previous.transitions where transitions[prop] !== prevTr {
                if !prevTr.isCanceled {
                    let elapsed = prevTr.elapsed(at: time)
                    if prevTr.rule.phase(elapsed: elapsed) == .after
                        || prevTr.playState(at: time) == .finished
                    {
                        let finishMs = prevTr.playbackRate < 0 ? 0.0 : prevTr.effectEnd * 1000.0
                        recordTermination(prevTr.handle, .finished(currentTimeMs: finishMs))
                    } else {
                        recordTermination(prevTr.handle, .canceled)
                    }
                }
                handleIndex.removeValue(forKey: prevTr.handle)
            }
        }
        for tr in transitions.values {
            handleIndex[tr.handle] = key
        }

        // 2. Match CSS animations by name from the end, once per animation (CSS Animations §2).
        var remaining = previous?.cssAnimations ?? []
        var matchedReversed: [AnimationInstance] = []
        matchedReversed.reserveCapacity(rules.count)
        for rule in rules.reversed() {
            if let index = remaining.lastIndex(where: { $0.rule.name == rule.name }) {
                let existing = remaining.remove(at: index)
                existing.rule = rule
                if rule.paused != existing.lastCSSPaused {
                    existing.lastCSSPaused = rule.paused
                    if !existing.isCanceled && !existing.hasExplicitPlayState {
                        if rule.paused {
                            existing.pause(at: time)
                            existing.hasExplicitPlayState = false
                        } else if existing.isPaused {
                            let current = existing.holdTime ?? 0
                            existing.isPaused = false
                            if existing.playbackRate == 0 {
                                existing.holdTime = current
                                existing.startTime = nil
                            } else {
                                existing.holdTime = nil
                                existing.startTime =
                                    Self.safeAdd(-current / existing.playbackRate, to: time) ?? time
                            }
                        }
                    }
                }
                matchedReversed.append(existing)
            } else {
                let created = AnimationInstance(
                    handle: allocateHandle(),
                    creationOrder: allocateCreationOrder(),
                    rule: rule,
                    isWebAnimation: false,
                    at: time
                )
                matchedReversed.append(created)
            }
        }
        // Any unmatched previous CSS animation was removed from `animation-name`.
        for removed in remaining {
            let wasAlreadyCanceled = removed.isCanceled
            let wasFinished = !wasAlreadyCanceled && removed.playState(at: time) == .finished
            cancelAnimation(removed, on: node, pseudo: key.pseudo, at: time)
            if !wasAlreadyCanceled {
                if wasFinished {
                    let finishMs = removed.playbackRate < 0 ? 0.0 : removed.effectEnd * 1000.0
                    recordTermination(removed.handle, .finished(currentTimeMs: finishMs))
                } else {
                    recordTermination(removed.handle, .canceled)
                }
            }
            handleIndex.removeValue(forKey: removed.handle)
        }
        for anim in matchedReversed {
            handleIndex[anim.handle] = key
        }

        if let overlay = transitions["overlay"], overlay.rule.to == "none", node.isHTMLDialog {
            overlay.modalDefaults = sheet.modalExitDefaults(for: node, inheriting: parentStyle)
        }
        let webAnimations = previous?.webAnimations ?? []
        let state = State(
            node: node,
            pseudo: key.pseudo,
            baseStyle: style,
            importantProperties: importantProperties,
            cssAnimations: matchedReversed.reversed(),
            webAnimations: webAnimations,
            transitions: transitions,
            context: context,
            hasResolvedBaseStyle: true,
            hasSheetRegistrations: true
        )
        state.isInlineContainer = isInlineContainer
        updateAnimatedIndex(for: key, state: state)
        return state
    }

}
