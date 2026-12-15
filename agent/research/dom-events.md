# DOM event dispatch slice

Sources consulted on 2026-12-15

- [DOM Standard event dispatch](https://dom.spec.whatwg.org/#concept-event-dispatch)
- [DOM Standard listener invocation](https://dom.spec.whatwg.org/#concept-event-listener-invoke)

Dispatch snapshots the `Node.parent` path once. Each invocation snapshots the current listener list. A removed registration is skipped even when it is present in a snapshot. A fresh registration can run in a later phase of the same event. Mark a one-shot registration removed before calling it so nested dispatch skips it.

The target has separate capture and non-capture invocations. A neutral Chrome probe with two capture listeners and one non-capture listener confirmed that `stopPropagation()` in the first listener allows the second and skips the third. An event stopped before dispatch runs no listeners on its first dispatch. Dispatch clears the stop flags on return. Cancellation persists.

The native API throws `DOMEventError.alreadyDispatching` when passed the active event again. A future JavaScript adapter can map that error to `InvalidStateError` and keep a false return value for default cancellation.

The bounded scope excludes shadow-tree retargeting, slots, abort signals,
trusted events, composed paths and JavaScript listener bindings. The DOM layer
uses Swift closures and opaque listener tokens, leaving host-language bindings
to the Web layer.
