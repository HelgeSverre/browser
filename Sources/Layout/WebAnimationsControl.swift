import CSS
import DOM
import Foundation

extension DocumentTimeline {
    // MARK: - Web Animations / `getAnimations()` Query & Control

    /// Returns active animations in Web Animations composite order:
    /// CSS transitions -> CSS animations -> Web animations (`Element.animate`).
    package func activeAnimations(for node: Node? = nil, subtree: Bool = false) -> [AnimationSnapshot] {
        let time = now()
        var targetNodes: Set<ObjectIdentifier>?
        if let node, subtree {
            var set: Set<ObjectIdentifier> = [ObjectIdentifier(node)]
            for desc in node.flatTreeDescendants where desc.isElement {
                set.insert(ObjectIdentifier(desc))
            }
            targetNodes = set
        }

        var transitionItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []
        var cssAnimItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []
        var webAnimItems: [(order: UInt64, snapshot: AnimationSnapshot)] = []

        func collect(from state: State) {
            guard let target = state.node else { return }
            if node == nil, !Self.isConnected(target) { return }
            if let targetNodes, !targetNodes.contains(ObjectIdentifier(target)) { return }
            let pseudo = Self.formatPseudo(state.pseudo)

            for tr in state.transitions.values where !tr.isCanceled {
                guard tr.playState(at: time) != .finished else { continue }
                transitionItems.append(
                    (tr.creationOrder, tr.snapshot(target: target, pseudo: pseudo, origin: origin, at: time))
                )
            }
            for anim in state.cssAnimations where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) {
                cssAnimItems.append(
                    (
                        anim.creationOrder,
                        anim.snapshot(target: target, pseudo: pseudo, origin: origin, at: time)
                    )
                )
            }
            for anim in state.webAnimations where !anim.isCanceled && !anim.isFinishedNonFilling(at: time) {
                webAnimItems.append(
                    (
                        anim.creationOrder,
                        anim.snapshot(target: target, pseudo: pseudo, origin: origin, at: time)
                    )
                )
            }
        }

        if let node, !subtree {
            for pseudo in [nil, "before", "after"] {
                let key = Target(node, pseudo: pseudo)
                if let state = states[key], state.node === node {
                    collect(from: state)
                }
            }
        } else {
            for key in animatedTargets {
                guard let state = states[key] else { continue }
                collect(from: state)
            }
        }

        transitionItems.sort { $0.order < $1.order }
        cssAnimItems.sort { $0.order < $1.order }
        webAnimItems.sort { $0.order < $1.order }

        return transitionItems.map(\.snapshot) + cssAnimItems.map(\.snapshot) + webAnimItems.map(\.snapshot)
    }

    private enum LocatedAnimation {
        case animation(AnimationInstance, State)
        case transition(TransitionInstance, State)
    }

    private func locate(_ handle: AnimationHandle) -> LocatedAnimation? {
        guard let target = handleIndex[handle], let state = states[target] else { return nil }
        if let anim = state.cssAnimations.first(where: { $0.handle == handle }) {
            return .animation(anim, state)
        }
        if let anim = state.webAnimations.first(where: { $0.handle == handle }) {
            return .animation(anim, state)
        }
        if let tr = state.transitions.values.first(where: { $0.handle == handle }) {
            return .transition(tr, state)
        }
        return nil
    }

    package func animation(for handle: AnimationHandle) -> AnimationSnapshot? {
        guard let found = locate(handle) else { return nil }
        let time = now()
        switch found {
        case .animation(let anim, let state):
            guard let target = state.node else { return nil }
            return anim.snapshot(
                target: target,
                pseudo: Self.formatPseudo(state.pseudo),
                origin: origin,
                at: time
            )
        case .transition(let tr, let state):
            guard let target = state.node else { return nil }
            return tr.snapshot(
                target: target,
                pseudo: Self.formatPseudo(state.pseudo),
                origin: origin,
                at: time
            )
        }
    }

    package func setAnimationID(_ id: String, for handle: AnimationHandle) {
        guard let found = locate(handle) else { return }
        switch found {
        case .animation(let anim, _): anim.id = id
        case .transition(let tr, _): tr.id = id
        }
    }

    package func setStartTime(_ ms: Double?, for handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setStartTime(ms, origin: origin, at: time)
        case .transition(let tr, _): tr.setStartTime(ms, origin: origin, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func setCurrentTime(_ ms: Double?, for handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setCurrentTime(ms, at: time)
        case .transition(let tr, _): tr.setCurrentTime(ms, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func setPlaybackRate(_ rate: Double, for handle: AnimationHandle) -> Bool {
        guard rate.isFinite, let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.setPlaybackRate(rate, at: time)
        case .transition(let tr, _): tr.setPlaybackRate(rate, at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func play(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.play(at: time)
        case .transition(let tr, _): tr.play(at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func pause(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, _): anim.pause(at: time)
        case .transition(let tr, _): tr.pause(at: time)
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func cancel(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        switch found {
        case .animation(let anim, let state):
            advanceEvents(for: state, at: time)
            cancelAnimation(anim, on: state.node, pseudo: state.pseudo, at: time)
            anim.holdTime = nil
            anim.startTime = nil
            anim.isPaused = false
            anim.hasExplicitPlayState = true
            anim.hasDispatchedStart = false
            anim.hasDispatchedEnd = false
            anim.lastIteration = 0
        case .transition(let tr, let state):
            advanceEvents(for: state, at: time)
            cancelTransition(tr, on: state.node, pseudo: state.pseudo, at: time)
            tr.holdTime = nil
            tr.startTime = nil
            tr.isPaused = false
            tr.hasDispatchedRun = false
            tr.hasDispatchedStart = false
            tr.hasDispatchedEnd = false
        }
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func finish(_ handle: AnimationHandle) -> Bool {
        guard let found = locate(handle) else { return false }
        let time = now()
        let ok: Bool
        switch found {
        case .animation(let anim, let state):
            ok = anim.finish(at: time)
            if ok { advanceEvents(for: state, at: time) }
        case .transition(let tr, let state):
            ok = tr.finish(at: time)
            if ok { advanceEvents(for: state, at: time) }
        }
        if ok {
            needsBoxSync = true
            recomputeStyleTick(at: time)
            recomputeLifecycleEventDeadline(at: time)
        }
        return ok
    }

    package func addWebAnimation(
        on node: Node,
        effect: CSSAnimationEffect,
        id: String = "",
        scriptTimeline: ScriptProgressTimelineBinding? = nil
    ) -> AnimationSnapshot {
        let time = now()
        let key = Target(node, pseudo: nil)
        let state: State
        if let existing = states[key], existing.node === node {
            state = existing
        } else {
            if let stale = states[key] {
                unregisterHandles(of: stale)
                removeAnimatedTarget(key)
            }
            state = State(node: node, pseudo: nil, baseStyle: [:], hasResolvedBaseStyle: false)
            states[key] = state
        }
        let instance = AnimationInstance(
            handle: allocateHandle(),
            creationOrder: allocateCreationOrder(),
            rule: effect,
            isWebAnimation: true,
            id: id,
            scriptTimeline: scriptTimeline,
            at: time
        )
        state.webAnimations.append(instance)
        handleIndex[instance.handle] = key
        updateAnimatedIndex(for: key, state: state)
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return instance.snapshot(target: node, pseudo: "", origin: origin, at: time)
    }

    package func keyframes(for handle: AnimationHandle) -> [AnimationKeyframeSnapshot] {
        guard let found = locate(handle) else { return [] }
        switch found {
        case .animation(let anim, _):
            var buckets:
                [(
                    offset: Double, easing: String, composite: String,
                    properties: [(name: String, value: String)]
                )] = []
            for prop in anim.rule.properties.keys.sorted() {
                guard let stops = anim.rule.properties[prop] else { continue }
                for stop in stops {
                    let easing = (stop.timing ?? anim.rule.timing).cssText
                    let composite = stop.composite?.rawValue ?? "auto"
                    if let index = buckets.firstIndex(where: {
                        abs($0.offset - stop.offset) < 1e-12 && $0.easing == easing
                            && $0.composite == composite
                    }) {
                        buckets[index].properties.append((prop, stop.value))
                    } else {
                        buckets.append((stop.offset, easing, composite, [(prop, stop.value)]))
                    }
                }
            }
            buckets.sort { $0.offset < $1.offset }
            return buckets.map {
                AnimationKeyframeSnapshot(
                    offset: $0.offset,
                    easing: $0.easing,
                    composite: $0.composite,
                    properties: $0.properties
                )
            }
        case .transition(let tr, _):
            return [
                AnimationKeyframeSnapshot(
                    offset: 0,
                    easing: tr.rule.transition.timing.cssText,
                    composite: "auto",
                    properties: [(tr.rule.property, tr.rule.from)]
                ),
                AnimationKeyframeSnapshot(
                    offset: 1,
                    easing: "linear",
                    composite: "auto",
                    properties: [(tr.rule.property, tr.rule.to)]
                ),
            ]
        }
    }

    package func updateWebAnimationEffect(
        _ handle: AnimationHandle,
        effect: CSSAnimationEffect,
        scriptTimeline: ScriptProgressTimelineBinding?
    ) -> Bool {
        guard let target = handleIndex[handle], let state = states[target] else { return false }
        guard let anim = state.webAnimations.first(where: { $0.handle == handle }) else { return false }
        let time = now()
        anim.rule = effect
        updateAnimatedIndex(for: target, state: state)
        anim.scriptTimeline = scriptTimeline
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func retargetWebAnimation(_ handle: AnimationHandle, to node: Node) -> Bool {
        guard let oldTarget = handleIndex[handle], let oldState = states[oldTarget] else { return false }
        guard let index = oldState.webAnimations.firstIndex(where: { $0.handle == handle }) else {
            return false
        }
        let anim = oldState.webAnimations.remove(at: index)
        updateAnimatedIndex(for: oldTarget, state: oldState)
        if !oldState.hasAnyEffects && (!oldState.hasResolvedBaseStyle || oldState.node == nil) {
            states.removeValue(forKey: oldTarget)
        }
        let newTarget = Target(node, pseudo: nil)
        let newState: State
        if let existing = states[newTarget], existing.node === node {
            newState = existing
        } else {
            if let stale = states[newTarget] {
                unregisterHandles(of: stale)
                removeAnimatedTarget(newTarget)
            }
            newState = State(node: node, pseudo: nil, baseStyle: [:], hasResolvedBaseStyle: false)
            states[newTarget] = newState
        }
        newState.webAnimations.append(anim)
        handleIndex[handle] = newTarget
        updateAnimatedIndex(for: newTarget, state: newState)
        let time = now()
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func removeWebAnimation(_ handle: AnimationHandle) -> Bool {
        guard let target = handleIndex[handle], let state = states[target] else { return false }
        guard let index = state.webAnimations.firstIndex(where: { $0.handle == handle }) else {
            return false
        }
        state.webAnimations.remove(at: index)
        handleIndex.removeValue(forKey: handle)
        updateAnimatedIndex(for: target, state: state)
        if !state.hasAnyEffects && (!state.hasResolvedBaseStyle || state.node == nil) {
            states.removeValue(forKey: target)
        }
        let time = now()
        needsBoxSync = true
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
        return true
    }

    package func removeWebAnimationIfInactive(_ handle: AnimationHandle) {
        guard let target = handleIndex[handle], let state = states[target] else { return }
        guard let index = state.webAnimations.firstIndex(where: { $0.handle == handle }) else { return }
        let anim = state.webAnimations[index]
        let time = now()
        guard state.node == nil || anim.isCanceled || anim.isFinishedNonFilling(at: time) else { return }
        state.webAnimations.remove(at: index)
        handleIndex.removeValue(forKey: handle)
        updateAnimatedIndex(for: target, state: state)
        if !state.hasAnyEffects && (!state.hasResolvedBaseStyle || state.node == nil) {
            states.removeValue(forKey: target)
        }
        recomputeStyleTick(at: time)
        recomputeLifecycleEventDeadline(at: time)
    }

}
