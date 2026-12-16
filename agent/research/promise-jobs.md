# Promise jobs and host checkpoints

## Decision

The JavaScript engine owns one realm-local FIFO for Promise reactions, thenable-resolution jobs and
host-enqueued callbacks. The embedding layer chooses when to call a bounded checkpoint. It does not
inspect, reorder or execute language jobs itself.

## Evidence

| Source | Finding | Confidence |
| --- | --- | --- |
| [ECMAScript Promise jobs](https://tc39.es/ecma262/multipage/control-abstraction-objects.html#sec-promise-jobs) | Settling a Promise creates a reaction job and passes it to `HostEnqueuePromiseJob`. A settled `then` also queues, rather than calls, its reaction. | 🟢 |
| [ECMAScript job hooks](https://tc39.es/ecma262/multipage/abstract-operations.html#sec-jobs-and-host-operations) | Job scheduling is a host hook, so task selection remains outside the language engine. | 🟢 |
| [HTML microtask checkpoint](https://html.spec.whatwg.org/multipage/webappapis.html#perform-a-microtask-checkpoint) | A checkpoint removes the oldest microtask until empty and uses a flag to make a nested checkpoint a no-op. | 🟢 |

## Public boundary

`JSContext.enqueueMicrotask(_:this:arguments:)` validates a realm-owned `JSCallback` and appends it to
the language FIFO. `performMicrotaskCheckpoint()` returns `JSJobCheckpoint`, including jobs run,
remaining work, uncaught host-callback errors and whether the job limit was reached. Callback return
values are intentionally discarded.

Promise handler throws reject the next Promise. An uncaught host callback error is reported in the
checkpoint result while later jobs continue. Invalidating a context discards queued jobs before its
realm is released.

## Bounds

`maximumQueuedJobs` rejects a new entry at capacity without dropping an existing entry.
`maximumJobsPerCheckpoint` leaves surplus entries FIFO-queued for the next host checkpoint. One
checkpoint shares the interpreter's step budget across all jobs. A step-budget failure reports the
failed job and preserves later queued work for the next checkpoint.
