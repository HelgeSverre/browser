# Web Platform Tests

The [upstream checkout](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398) and [license](tests/LICENSE.md) are pinned to `67800dc28b488f37022d30fcc34dec51121f2398`. Files below `tests/` retain their original paths and bytes. The [manifest](MANIFEST.json) contains Git blob IDs, test types and references in that revision’s WPT format. The Swift runner verifies the IDs before loading any pages.

The [label](tests/html/semantics/forms/the-label-element) and [select](tests/html/semantics/forms/the-select-element) pages exercise label and checkable activation, disabled controls, [form reset](tests/html/semantics/forms/resetting-a-form) and mutation of [options collections](tests/html/infrastructure/common-dom-interfaces/collections/htmloptionscollection.html). They retain the [pinned HTML test sources](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/html).
The [document implementation](tests/dom/nodes/Document-implementation.html) and [HTML document creation](tests/dom/nodes/DOMImplementation-createHTMLDocument.html) pages use the [title cases](tests/dom/nodes/DOMImplementation-createHTMLDocument.js) from the same revision. They cover per-document identity, the initial document tree, title conversion, metadata, URL serialization and the absence of a browsing context.

The [DOMParser HTML page](tests/domparsing/DOMParser-parseFromString-html.html) checks content type, quirks mode, malformed markup, invalid type arguments and parsing with scripting disabled. It runs unchanged from [the pinned revision](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/domparsing/DOMParser-parseFromString-html.html).

The [MutationObserver pages and helper](tests/dom/nodes) cover callback arguments, re-observation, disconnect, overlapping registrations, option validation and draining records. Their manifest entries use Git blob IDs from the [pinned upstream directory](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/dom/nodes).

The [append](tests/dom/nodes/ParentNode-append.html), [prepend](tests/dom/nodes/ParentNode-prepend.html) and [replaceChildren](tests/dom/nodes/ParentNode-replaceChildren.html) pages check argument conversion and child order on elements and document fragments. They share the [hierarchy validation helper](tests/dom/nodes/pre-insertion-validation-hierarchy.js) from the same upstream directory. The same revision supplies the ChildNode before, after and replaceWith pages for sibling insertion, conversion and replacement.

The [DOM event tests](tests/dom/events) cover constructors, legacy initialization, the shared trust getter, nested dispatch, redispatch and cancellation. The manifest records Git blob IDs from the [same upstream revision](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/dom/events).

The [AbortSignal](tests/dom/abort/AbortSignal.any.js) and [abort event](tests/dom/abort/event.any.js) scripts check synchronous dispatch, already aborted signals, abort reasons and `throwIfAborted()`. Both run in a window and a dedicated worker as specified by the [upstream scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/dom/abort).

The [dedicated worker pages](tests/workers) create real workers from window scripts. They cover classic and module startup, message fields in both directions, delivery across `close()`, structured data, `ArrayBuffer` transfers, clone, parse and runtime errors, `import.meta.url` and termination. The [upstream HTML drivers and support scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/workers) run unchanged. Use `BROWSER_WPT_FILTER=/workers/ swift test --filter WebPlatformTests.run`. The separate [viewport tests](../../../Tests/BrowserTests/ViewportTests.swift) cover worker lifetime across owner navigation.

Run `swift test --filter WebPlatformTests` from the browser checkout. The runner serves the selection in memory using an isolated URL session. It supplies the [reporting callback](https://web-platform-tests.org/writing-tests/testharness-api.html#reporting-api) at `/resources/testharnessreport.js`. Reftests use an 800 × 600 viewport at scale 1 and exact RGBA equality. This selection supports single-origin pages with no special server behavior and one equality reference per reftest.

For `.any.js` tests the runner generates the [classic window page](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/serve/serve.py#L474-L494) and, when listed, the [dedicated worker page](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/serve/serve.py#L282-L297) and [classic worker script](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/serve/serve.py#L753-L769). The latter runs the original script and its ordered `META: script` dependencies in a dedicated worker. The page collects results with `fetch_tests_from_worker`. The runner reports `.any.html` and `.any.worker.html` separately. It lists shared worker, service worker and [JS shell variants](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/manifest/sourcefile.py#L109-L117) as omitted. For `.window.js` tests it generates the [window wrapper](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/serve/serve.py#L314-L324). Missing resources fail the harness even when a test expects a rejected promise.

The [WebAssembly JS API selection](tests/wasm/jsapi) covers interface descriptors, subclassing, asynchronous compilation, module construction, instance exports, memory construction and buffers, global values, table length and string tags. The [pinned upstream pages](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/wasm/jsapi) use two assertion helpers and the [module builder](tests/wasm/jsapi/wasm-module-builder.js) to construct test binaries in JavaScript. The builder retains the V8 project authors' copyright notice and [BSD license](https://github.com/v8/v8/blob/main/LICENSE). Run both realms with `BROWSER_WPT_FILTER=/wasm/jsapi/ swift test --filter WebPlatformTests.run`.

The [WebAssembly Web API selection](tests/wasm/webapi) uses [six upstream scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/wasm/webapi) and the same module builder to check streaming compilation and instantiation. They cover rejected promises, invalid arguments, empty and consumed bodies, invalid code and omitted imports. Run both realms with `BROWSER_WPT_FILTER=/wasm/webapi/ swift test --filter WebPlatformTests.run`. Query variants, module wrappers, dynamic HTTP status and MIME headers, readable streams and cancellation remain outside the selection.

The [stream selection](tests/streams) includes ten [transform stream scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/streams/transform-streams), eleven [piping scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/streams/piping) and three [support files](tests/streams/resources). They exercise default streams, locks, backpressure, cancellation, error and close propagation, option conversion and transform chains. Run both realms with `BROWSER_WPT_FILTER=/streams/ swift test --filter WebPlatformTests.run`. The separate upstream piping files `abort.any.js` and `then-interception.any.js` also exercise byte streams or teeing, which are outside this selection.

The [form control pages](tests/html/semantics/forms) exercise live and default values, dirty flags, type changes, number and range sanitization, URL trimming, file input restrictions, textarea line endings and [text field selection](tests/html/semantics/forms/textfieldselection). They are unchanged from the [pinned forms directory](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/html/semantics/forms).

The encoding selection checks UTF-8 round trips with valid and unpaired surrogates. The decoder supports UTF-8 only, with [all six labels](https://encoding.spec.whatwg.org/#names-and-labels).

The Swift runner also loads the original [transferable cases](tests/html/webappapis/structured-clone/structured-clone-battery-of-tests-with-transferables.js) with their [battery harness](tests/html/webappapis/structured-clone/structured-clone-battery-of-tests-harness.js). It selects the two fixed-length ArrayBuffer subtests by name and verifies both results for `structuredClone` and both window `postMessage` overloads. This selection excludes other transferable types and resizable buffers.

To refresh, copy only the selected files and their dependencies from one upstream revision. In a separate WPT checkout at that same revision, run the following with `selection` set to the absolute directory containing this file.

```sh
./wpt manifest --no-download --rebuild --tests-root "$selection/tests" -p "$selection/MANIFEST.json"
```

Point `BROWSER_WPT_ROOT` at a matching local directory to exercise an expanded manifest without committing it. `BROWSER_WPT_FILTER` selects paths by substring. Keep the manifest, revision and tests together when updating the pin.

The [CSSOM selection](tests/css/cssom) runs the upstream `escape.html` and `CSS-namespace-object-class-string.html` pages unchanged. They cover identifier serialization, argument conversion, function arity, lone surrogates, and the namespace object's `Symbol.toStringTag` descriptor.

The [Navigator selection](tests/html/webappapis/system-state-and-capabilities/the-navigator-object) runs `navigator.any.js` (window and dedicated worker), `clientinformation.window.js`, `navigatorcookies-cookieenabled-true.html` and `plugins-and-mimetypes.html` unchanged from the [pinned upstream directory](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/html/webappapis/system-state-and-capabilities/the-navigator-object). The offline transport mirrors `/xhr/resources/inspect-headers.py` against the actual outgoing `URLRequest` headers so `navigator.any.js` also verifies the `User-Agent` header in both realms.

The [WebRTC selection](tests/webrtc) uses seven unchanged single-origin [upstream cases](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/webrtc): peer-connection construction, data-channel event construction, data-channel reliability field range conversion, ICE candidate construction, `canTrickleIceCandidates` signaling after remote-description processing, and the insecure-context media-device gate. `webrtc-selection.json` is the compact promotion list generated from this pinned revision's manifest data. It records the upstream Git blob identifier for each test; the runner verifies it before execution. The media-device case is recorded as a skip because it requires an HTTP origin and this local server currently exposes only a secure origin; its reason is printed in the focused run. This deliberately excludes HTTPS-only capture permissions, testdriver, multiple origins, and networked peer tests until their fixture requirements are available. Run the selected cases with `BROWSER_WPT_FILTER=/webrtc/ swift test --filter WebPlatformTests.run` or `BROWSER_WPT_FILTER=/mediacapture-streams/ swift test --filter WebPlatformTests.run`.

## Web API cross-reference

[api-index.tsv](api-index.tsv) records paths from the same WPT Git tree as the selection. Its directory rows are the intersection of actual WPT directories with declared WPT test paths for the [pinned Webref specs with IDL](https://github.com/w3c/webref/blob/8d48b3927592f2bb829c15092eececff61941e56/ed/index.json). Webref test paths for other repositories are excluded. The interface rows list upstream IDL files. The inventory matches a spec shortname first, then its series shortname.

| File | SHA-256 |
| --- | --- |
| Webref `index.json` | `7af6b5eddc04e1ab0becddd791fc32bb1c92f50c54df4b346a3038c65f9887b6` |
| WPT `api-index.tsv` | `cd3bdfcb5d1c3160bde0c2bccde46f677a4b98dca11d25b3585733b04a332531` |

The [indexer](../../qa/index-wpt-apis.swift) looks for HTML and JavaScript filenames containing `idlharness` outside the top-level `resources/` and `tools/` directories. This includes manual tests and helpers. Harness rows record only the literal source array in the first argument of [`idl_test`](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/resources/idlharness.js). Dependencies in the second argument do not count. Files without a single readable literal call are marked `unresolved`. The inventory also flags targets with a missing interface file, such as the [worklets harness](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/worklets/idlharness.https.any.js) at this revision. This method can miss tests with other names or custom setup. Neither a directory match nor an IDL target establishes individual member coverage or a passing result.

To refresh, set `WPT` to the upstream Git repository and `WEBREF` to the directory containing the curated Webref index. From the browser checkout run

```sh
mkdir -p agent/output
swiftc -parse-as-library Sources/WebAPIInventory/WPTIndex.swift agent/qa/index-wpt-apis.swift -o agent/output/index-wpt-apis
agent/output/index-wpt-apis "$WPT" "$WEBREF/index.json" > agent/output/api-index.tsv
diff -u agent/specs/wpt/api-index.tsv agent/output/api-index.tsv
```

Update `WPTIndex.revision` with the WPT pin. Review changes to literal calls and unresolved rows before replacing the snapshot. The local selection is read separately from [MANIFEST.json](MANIFEST.json) without applying runtime environment filters.
