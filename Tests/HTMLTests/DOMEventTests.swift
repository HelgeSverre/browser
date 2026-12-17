import DOM
import Testing

@Suite("DOM event dispatch")
struct DOMEventTests {
    @Test func clipboardFormatsRemainAvailableWhenAnotherFormatIsAdded() {
        let store = DataTransfer()
        for index in 0..<300 { store.setData(String(index), for: "text/x-\(index)") }
        #expect(store.data(for: "text/x-0") == "0")
        #expect(store.data(for: "text/x-299") == "299")
    }

    @Test func captureAndBubbleFollowTheOriginalPathAfterReparenting() throws {
        let root = Node(tag: "root")
        let branch = Node(tag: "branch")
        let target = Node(tag: "target")
        root.append(branch)
        branch.append(target)
        var order: [String] = []
        var phases: [DOMEventPhase] = []
        let event = DOMEvent(type: "ping", bubbles: true)

        for node in [root, branch, target] {
            for capture in [true, false] {
                node.addEventListener("ping", options: .init(capture: capture)) { event in
                    guard let current = event.currentTarget as? Node, let original = event.target as? Node
                    else {
                        Issue.record("Missing event target during dispatch")
                        return
                    }
                    order.append(current.tag + (capture ? "+" : "-"))
                    phases.append(event.eventPhase)
                    if order.count == 1 { current.append(original) }
                }
            }
        }
        #expect(try target.dispatchEvent(event))
        #expect(order == ["root+", "branch+", "target+", "target-", "branch-", "root-"])
        #expect(phases == [.capturing, .capturing, .atTarget, .atTarget, .bubbling, .bubbling])
        #expect(event.target === target)
        #expect(event.currentTarget == nil && event.eventPhase == .none)
    }

    @Test func onlyActiveListenersCanCancelAndImmediateStopEndsTheInvocation() throws {
        let target = Node(tag: "target")
        target.addEventListener("save", options: .init(passive: true)) { event in
            event.preventDefault()
            #expect(!event.defaultPrevented)
        }
        target.addEventListener("save") { event in
            event.preventDefault()
            event.stopImmediatePropagation()
        }
        target.addEventListener("save") { _ in Issue.record("Listener ran after immediate stop") }

        #expect(try target.dispatchEvent(DOMEvent(type: "save")))
        #expect(try !target.dispatchEvent(DOMEvent(type: "save", cancelable: true)))
    }

    @Test func stopPropagationFinishesOnlyTheCurrentInvocation() throws {
        let target = Node(tag: "target")
        let event = DOMEvent(type: "notify")
        var calls: [String] = []
        target.addEventListener("notify", options: .init(capture: true)) { event in
            calls.append("first")
            event.stopPropagation()
        }
        target.addEventListener("notify", options: .init(capture: true)) { _ in calls.append("second") }
        target.addEventListener("notify") { _ in calls.append("other phase") }

        event.stopPropagation()
        try target.dispatchEvent(event)
        #expect(calls.isEmpty)
        try target.dispatchEvent(event)
        #expect(calls == ["first", "second"])
    }

    @Test func listenerChangesTakeEffectAtTheRightInvocation() throws {
        let target = Node(tag: "target")
        let other = Node(tag: "other")
        let foreign = other.addEventListener("change") { _ in }
        var calls: [String] = []
        var removable: DOMEventListenerToken?
        target.addEventListener("change", options: .init(once: true)) { event in
            calls.append("once")
            guard let current = event.currentTarget, let removable else { return }
            current.removeEventListener("change", token: removable)
            current.addEventListener("change") { _ in calls.append("late") }
        }
        removable = target.addEventListener("change") { _ in calls.append("removed") }
        target.removeEventListener("change", token: foreign)
        try target.dispatchEvent(DOMEvent(type: "change"))
        #expect(calls == ["once"])
        try target.dispatchEvent(DOMEvent(type: "change"))
        #expect(calls == ["once", "late"])
    }

    @Test func onceListenerIsRemovedBeforeNestedDispatch() throws {
        let target = Node(tag: "target")
        var calls = 0
        target.addEventListener("loop", options: .init(once: true)) { event in
            calls += 1
            guard calls == 1 else { return }
            #expect(throws: DOMEventError.alreadyDispatching) {
                try event.currentTarget?.dispatchEvent(event)
            }
            #expect((try? event.currentTarget?.dispatchEvent(DOMEvent(type: "loop"))) == true)
        }
        #expect(try target.dispatchEvent(DOMEvent(type: "loop")))
        #expect(calls == 1)
    }
}
