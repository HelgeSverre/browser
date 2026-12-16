# Script callback boundary for DOM events

Issues #77 and #91 connect native dispatch to one script realm per document.
The [HTML end-of-parsing steps](https://html.spec.whatwg.org/multipage/parsing.html#the-end)
inform the transition to interactive, deferred classic scripts and DOMContentLoaded.
Asset loading precedes the transition to complete and window load. The window
is a separate event target. Load reports the document as its target while
running listeners at the window. Native document events still fire when
scripting is disabled, and script-free pages allocate no interpreter.

## Evidence

The [DOM event dispatch algorithm](https://dom.spec.whatwg.org/#concept-event-listener-invoke)
calls a listener with the event argument and the current target as its receiver.
It reports an exception and continues dispatching. The
[EventTarget definition](https://dom.spec.whatwg.org/#interface-eventtarget) also
requires registration identity, capture, `once`, and passive behavior. The existing
DOM layer already implements propagation, cancellation, listener snapshots, tokens,
`once`, and passive delivery in `Sources/DOM/Events.swift`.

The HTML event loop performs a microtask checkpoint after a task and prevents a
checkpoint from entering itself. See [the HTML event loop](https://html.spec.whatwg.org/multipage/webappapis.html#perform-a-microtask-checkpoint).
Promise jobs are still #31, so the initial callback boundary must not invent a
separate queue or drain work after every listener.

## JavaScript API

Add an opaque, non-Sendable `JSCallback` in the JavaScript module. It represents
one callable object in one `JSContext`. It compares and hashes by the callable
object's identity and an unforgeable context identity.

```swift
public struct JSCallback: Hashable {
    // Stored implementation details remain module-private.
}

public extension JSContext {
    func callback(from value: JSValue) throws -> JSCallback

    @discardableResult
    func invoke(
        _ callback: JSCallback,
        this receiver: JSValue = .undefined,
        arguments: [JSValue] = []
    ) throws -> JSValue

    func invalidate()
}
```

`callback(from:)` rejects all non-callable values with `JSError.type`. `invoke`
rejects a callback from another context or one that was invalidated. It calls the
same internal call operation used for source expressions, preserving the receiver
for ordinary functions and the lexical receiver for arrows. It returns the
callback result for later APIs but event delivery deliberately ignores it.

An outer `invoke` starts the same bounded activation as `evaluate`. Nested host
calls share its remaining step budget and the interpreter's existing call-depth
limit. This keeps a callback from receiving a fresh unlimited budget through
nested event dispatch. An invocation reports JavaScript throws through the
existing `JSError` conversion and does not leak internal `JSThrow` values.

`invalidate()` is an explicit lifecycle operation. It removes host functions and
breaks interpreter object and scope references. The Test262 branch already has
the corresponding internal `releaseObjectGraph()` implementation. An invalidated
context cannot evaluate or invoke again.

## Web binding and lifetime

`Page` retains one `ScriptBridge` while its document is active. `Content.navigate`
closes the previous page only after a replacement loads successfully. A failed
navigation leaves the old listeners usable.

`ScriptBridge` installs `addEventListener` and `removeEventListener` on
wrapped event targets. It stores DOM listener tokens in a map keyed by node
identity, event type, capture flag, and `JSCallback`. This matches removal by the
same JavaScript callback without using source text or string evaluation.

Each DOM listener closure captures the bridge weakly. It resolves the current
target wrapper, creates a short-lived event wrapper, and invokes the callback through the same context.

```swift
try context.invoke(callback, this: currentTargetWrapper, arguments: [.object(eventWrapper)])
```

The event wrapper exposes the current native event's `type`, `target`,
`currentTarget`, `eventPhase`, `defaultPrevented`, `preventDefault()`,
`stopPropagation()`, and `stopImmediatePropagation()`. The binding keeps it alive through dispatch. A listener that stores the event must still see the same object after dispatch with a cleared current target. Native `DOMEvent` remains the authority for cancellation
and passive-listener restrictions.

The bridge records a callback exception through a weak page diagnostic reporter.
It must then return from the DOM closure so later listeners still run. This is
the specified exception behavior and avoids turning a script exception into a
Swift dispatch failure.

`Page.close()` clears the bridge's token map, invalidates the context, and drops
the bridge reference. This avoids the cycle formed by a page retaining its DOM,
the DOM retaining listener closures, and callbacks retaining a JavaScript scope
that can reach DOM wrappers. `deinit` is insufficient as the only cleanup point
because that cycle can prevent it from running.

## Sequencing and branch compatibility

The call boundary builds on the interpreter in #45 and #63. Issue #32
will run the #31 job checkpoint as part of the document task boundary.
The DOM module has no JavaScript dependency.

## Small regression set

Extend existing JavaScript and Web event suites with these behavioral checks.

1. A callback registered twice is one removal identity and receives its target
   as `this` plus the event argument.
2. A callback changes `textContent`, the subsequent layout observes the mutation,
   and an author callback exception is reported while the next listener runs.
3. A nested dispatch shares the invocation budget and honors the DOM active-event
   guard.
4. Replacing a successfully loaded page invalidates its callback handles. A
   failed replacement leaves them live.

These cases cover distinct contracts. Existing DOM tests continue covering phase,
passive, once, removal and propagation semantics.

## Open boundaries

Inline `onclick`, `handleEvent` objects, abort signals, trusted events, shadow
retargeting, timers, promises and cross-document task queues remain outside this
first binding. Script callbacks remain isolated to their document realm and do
not make DOM types visible to the JavaScript module.
