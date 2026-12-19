# Code Cleanup & Refactoring Sweep (`#1098`)

## Scope & Baseline

- **Repository:** `HelgeSverre/browser` (Swift 6, macOS 15.6 / arm64e, Xcode/Swift 6.4.3)
- **Baseline revision:** `1cdcbe54` (`main`, clean working tree, post PRs `#1088`, `#1093`–`#1097`)
- **Worktree / branch:** `/Users/helge/code/helge-browser-cleanup` (`chore/code-cleanup-sweep`)
- **Included scope:** Recently added/expanded subsystems across `Sources/CSS/`, `Sources/DOM/`, `Sources/Graphics/`, `Sources/JavaScript/`, `Sources/Layout/`, `Sources/Rendering/`, `Sources/Web/`, `Sources/WebAPIInventory/`, and their corresponding test suites.
- **Excluded scope:** Shell UI (`Sources/Browser/Shell`, `Sources/Interface`, `Sources/Profile`, `Sources/Workspace`), `Sources/Networking/`, `Sources/WebAssembly*`, upstream pinned specs under `agent/specs/`.
- **Deferred (out-of-scope feature work):** Full CSS Top-Layer paint/stacking elevation + `::backdrop` pseudo-element for `<dialog:modal>` (tracked as residual enhancement; pointer/selection inertness and focus/cross-document bugs ARE fixed in this sweep).

## Validation Matrix

| Gate ID | Requirement Source | Baseline (`1cdcbe54`) | Build Mode | Command | Outcome |
| --- | --- | --- | --- | --- | --- |
| G1 | `AGENTS.md` | `1cdcbe54` | Debug | `swift-format lint --strict <touched>` | Passed (0 errors) |
| G2 | `AGENTS.md` | `1cdcbe54` | Debug | `swift run SpecGen --check` | Passed |
| G3 | `AGENTS.md` | `1cdcbe54` | Debug | `swift test --filter SourceIndependenceTests` | Passed (6/6) |
| G4 | `AGENTS.md` | `1cdcbe54` | Debug | `swift test --filter 'CSSTests\|LayoutTests\|RenderingTests\|RendererTests'` | Passed |
| G5 | `AGENTS.md` | `1cdcbe54` | Debug | `swift test --filter 'WebAnimationsTests\|DocumentTimelineTests\|DialogTests\|ScriptWebRTCTests\|CompressionStreamTests\|ScriptStreams\|WebAPIInventoryTests'` | Passed |
| G6 | `AGENTS.md` | `1cdcbe54` | Debug | `swift test --filter JavaScriptTests` | Passed (92 tests + 54,429 Test262 passes) |

## Machine Inventory (Sweep A Discover @ `1cdcbe54`)

| ID | Owner | State Representation | Entry Points | Terminal / Cleanup | Disposition |
| --- | --- | --- | --- | --- | --- |
| **M1** | `ScriptRTCPeerConnection` (`Sources/Web/ScriptRTCPeerConnection.swift`) | `signalingState`, `iceGatheringState`, `iceConnectionState`, `connectionState`, 4 `StoredDescription?`, `channels: [WeakChannel]`, `negotiationNeeded`, `iceRestartPending`, `gatheringGeneration` | `createDataChannel`, `createOffer`/`Answer`, `setLocal`/`RemoteDescription`, `addIceCandidate`, `restartIce`, `close` | `.closed`; `releaseReferences()` cancels timer tasks | **Changing (A-10)** |
| **M2** | `ScriptRTCDataChannel` (`Sources/Web/ScriptRTCPeerConnection.swift`) | `readyState`, `timers?`, `wrapperObject?`, `listeners` | `createDataChannel`, `send`, `close` | `.closed`; `releaseReferences()` | **Changing (A-10 weak capture)** |
| **M3** | `LegacyCallbackHolder` (`Sources/Web/ScriptWebRTC.swift`) | `success`, `failure`, `resultPromise?` | `attachLegacyCallbacks` | `releaseReferences()` on settle / GC | **Inspected (clean)** |
| **M4** | HTML `<dialog>` & Modal Stack (`Sources/DOM/Dialog.swift`, `Sources/Web/ScriptDialog.swift`, `Sources/Web/Page.swift`) | `dialogState` (`isModal`, `returnValue`, `weak previouslyFocused`), `Node["open"]`, `Document.modalDialogs: [WeakNode]` | `show`, `showModal`, `close`, `requestClose`, `Escape`, `<form method="dialog">`, DOM disconnect | `open == nil`, `isModal == false`, popped from stack | **Changing (A-8, A-9)** |
| **M5** | `DocumentFocus` (`Sources/Web/DocumentFocus.swift`) | `focused?`, `focusedPath`, `generation` | `focus`, `focusDialog`, `restoreFocusAfterClosingDialog` | `focused == nil` | **Changing (A-9)** |
| **M6** | `ZlibTransform` + `ScriptStream` (`Sources/Web/ScriptCompressionStreams.swift`, `Sources/Web/ScriptStreams*.swift`) | `z_stream`, `active`, `reachedEnd`; `TransformStream` `methods`, `finishPromise`, `writeError` | `transform`, `flush`, `cancel` | `active == false` (`deflateEnd`/`inflateEnd`) | **Changing (A-11)** |
| **M7** | `JSArrayFromAsync` (`Sources/JavaScript/Intrinsics+Array.swift`) | `promise`, `mode?` (`iterable`/`arrayLike`), `result?`, `mapper?`, `index`, `pendingRejection?` | `Array.fromAsync`, `awaitValue` continuations | `clear()` on resolve/reject/fatal | **Changing (A-11)** |
| **M8** | `JSDestructuring` / `AsyncFromSyncIterator` (`Sources/JavaScript/Patterns.swift`) | `levels`, `JSIteratorRecord`, adapter builtins | `bind`, `getAsyncIterator`, `createAsyncFromSyncIterator` | `levels.isEmpty` / `iteratorClose` | **Inspected (clean)** |
| **M9** | `DocumentTimeline` (`Sources/Layout/DocumentTimeline.swift`) | `states`, `animatedTargets`, `handleIndex`, `pendingEvents`, per-instance clocks/flags (`isPaused`, `isCanceled`, `hasExplicitPlayState`, `hasDispatchedStart/End`, `lastIteration`) | `update`, `updateStyle`, `discardSubtree`, `addWebAnimation`, playback controls, `pollLifecycleEvents` | `hideOrDiscardState`, `removeWebAnimationIfInactive`, `close()` | **Changing (A-5, A-6, A-7)** |
| **M10** | `ScriptAnimations` / `ScriptAnimation` (`Sources/Web/ScriptAnimations.swift`) | `tracked`, `timelineWrappers`, `liveWrappers` (weak), `pendingPlaybackEvents`; `startTimeMs?`, `holdTimeMs?`, `finishedSettled`, `finishedEventFired` | `new Animation`, `Element.animate`, `getAnimations`, playback methods, `deliverDue`, `close` | `close()`, `pruneIrrelevant()` | **Changing (A-4, A-5, A-6)** |
| **M11** | Filter / Transform Paint & Raster Pipeline (`DisplayList.swift`, `Paint.swift`, `Transform.swift`, `Renderer.swift`, `FilterRaster.swift`, `GPUCompositor.swift`) | `GroupEffects` (`filterOperations`, `transform`, `transformEffect`), `requiredInputBounds`, `filterOutputBounds`, offscreen bitmap/texture allocations | `Paint`, `SoftwarePass`, `GPUCompositor` | Frame completion | **Changing (A-1, A-2, A-3)** |

## Sweep A — Confirmed Issue Records

| ID | Priority | Shared Root Cause / Invariant | Batch | Status |
| --- | --- | --- | --- | --- |
| **A-1** | Critical | Unbounded spatial filter buffer expansion & unguarded `Int(...)` / `Float(sigma)` conversions in `DisplayList`, `FilterRaster`, `GPUCompositor`, `Renderer` crash CPU (fatal trap/OOM) and abort GPU frames (`groupLimitExceeded`) on valid large `blur()` / `drop-shadow()`. | A1 | In progress |
| **A-2** | Critical | Near-singular 2D affine transforms (`scaleX(1e-9)`) allocate unbounded local bitmaps in `SoftwarePass.paint` (OOM on CPU & GPU), and missing post-`.integral` zero-size guards throw `bitmapContextCreationFailed` on sub-ULP rects. | A1 | In progress |
| **A-3** | High | `Box.preserves3D` fails to flatten on spatial `filter` (`blur`/`drop-shadow`), `clip-path` is emitted inside the `filter` isolation group instead of clipping filtered output, and `ScrollSnapshot` deferred-image bounds ignore spatial filter expansion. | A1 | In progress |
| **A-4** | High | `ScriptAnimation.settleFinished` runs `afterCallback()` microtasks before setting `finishedEventFired = true` and enqueuing `"finish"`, breaking `a.finished.then(() => a.play()/cancel())` and shifting `deliverDue()`'s `naturalStart` index. | A2 | In progress |
| **A-5** | High | `DocumentTimeline` drops handles without notifying `ScriptAnimations` (hanging `CSSTransition.finished` on natural completion and `CSSAnimation.finished` on CSS cancellation, and permanently bricking `Element.animate()` across disconnect/reconnect). | A2 | In progress |
| **A-6** | High | `AnimationInstance.play` / `TransitionInstance.play` don't reset `hasDispatchedStart`/`hasDispatchedEnd`/`lastIteration` after `cancel()`; `DocumentTimeline.resolve()` ignores `hasExplicitPlayState`/`isCanceled` (resurrecting canceled CSS animations); standalone `new Animation()` wedges in `"running"` with frozen `currentTime` after finish+seek or `rate 0 -> 1`. | A2 | In progress |
| **A-7** | Medium | Main-thread animated `filter`/`perspective` skips containing-block relayout; `refreshAnimatedStyles(.paint)` leaves `textIndex` stale; `Page.close()` omits `DocumentTimeline` teardown. | A2 | In progress |
| **A-8** | High | Modal `<dialog>` inertness (`isBlockedByModalDialog`) is bypassed by pointer hit-testing/hover/active (`FocusTarget.swift`) and text selection/find-in-page (`RenderedText.swift`). | A3 | In progress |
| **A-9** | Medium | `HTMLDialogElement.showModal()` accepts inactive documents (`createHTMLDocument`) and skips owning-bridge layout/focus across frames; `DocumentFocus.focus` splits modal-blocked focus transfer into two transitions (`relatedTarget: null` and clobbering `blur` handler focus). | A3 | In progress |
| **A-10** | High | `ScriptRTCPeerConnection`: `negotiationNeeded` wedges after aborted task + `"rollback"` and lacks `negotiationGeneration` (duplicate events); `setLocalDescription` dispatches `signalingstatechange` before ICE gathering without reentrancy guard and synthesizes offers before validating `signalingState`; timer closures strongly capture JS wrappers. | A4 | In progress |
| **A-11** | Medium | `Array.fromAsync` leaks an opened iterator when `arrayFromConstructor` throws (`IfAbruptCloseAsyncIterator`); `ScriptStream.finish(.cancel)` clears `methods` synchronously before `errorWritable`, hitting identity-transform fallback on immediate `writable.write()`. | A4 | In progress |

## Sweep B — Planned Module Depth & Refactoring Inventory

| ID | Cluster | Planned Disposition | Status |
| --- | --- | --- | --- |
| **B-1** | Legacy opacity-only animation stack (`OpacityTiming.swift`, `Keyframes.swift`, `CSS.swift`) | Delete zero-caller `OpacityKeyframe`/`OpacityAnimation`/`OpacityTransition`/`RunningOpacityTransition` and `StyleSheet.opacityAnimations`/`opacityTransition`; migrate legacy tests onto `CSSAnimationEffect`/`CSSTransition`. | Pending Sweep A |
| **B-2** | CSS `filter` parsing + `colorFilters(_:)` (`ColorFilter.swift`, `CSSInterpolation.swift`, `Layout/ColorFilters.swift`) | Unify `filter` parsing on `CSSColorFilter.parse` and delete dead `colorFilters(_:)`. | Pending Sweep A |
| **B-3** | Individual transform parsers (`rotate`/`scale`/`translate`) (`TransformInterpolation.swift`, `Layout/Transform.swift`) | Single CSS owner for `rotate`/`scale`/`translate` parsing (also fixes static `rotate: <angle> <axis>`). | Pending Sweep A |
| **B-4** | Shared CSS number formatting, timing boundary helpers, `<dialog>` close consolidation, WebRTC `require<T>` + legacy callback helper | Consolidate verbatim duplicates behind single owners. | Pending Sweep A |
| **B-5** | `WebAPIInventory/InstanceSamples.swift` | Add sample factories for newly exposed Web APIs (`CompressionStream`, `RTCPeerConnection`, `Animation`, `CSSKeyframesRule`, etc.). | Pending Sweep A |

## Round Log

- **Round 1 (Sweep A — Discover @ `1cdcbe54`):** Three independent read-only reviewers (Lifecycle, Retries/Reentrancy, Cross-Machine/Depth) audited M1–M11; synthesized A-1..A-11 and B-1..B-5 above.
