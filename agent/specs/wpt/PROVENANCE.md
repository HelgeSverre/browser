# Web Platform Tests

The [upstream checkout](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398) and [license](tests/LICENSE.md) are pinned to `67800dc28b488f37022d30fcc34dec51121f2398`. Files below `tests/` retain their original paths and bytes. The [manifest](MANIFEST.json) contains Git blob IDs, test types and references in that revision’s WPT format. The Swift runner verifies the IDs before loading any pages.

The [MutationObserver pages and helper](tests/dom/nodes) cover callback arguments, re-observation, disconnect, overlapping registrations, option validation and draining records. Their manifest entries use Git blob IDs from the [pinned upstream directory](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/dom/nodes).

The [DOM event tests](tests/dom/events) cover constructors, legacy initialization, the shared trust getter, nested dispatch, redispatch and cancellation. The manifest records Git blob IDs from the [same upstream revision](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/dom/events).

The [dedicated worker pages](tests/workers) create real workers from window scripts. They cover classic and module startup, message delivery across `close()`, structured data, `ArrayBuffer` transfers, clone and parse errors, `import.meta.url` and termination. The [upstream HTML drivers and support scripts](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/workers) run unchanged. Use `BROWSER_WPT_FILTER=/workers/ swift test --filter WebPlatformTests.run`. The separate [viewport tests](../../../Tests/BrowserTests/ViewportTests.swift) cover worker lifetime across owner navigation.

Run `swift test --filter WebPlatformTests` from the browser checkout. The runner serves the selection in memory using an isolated URL session. It supplies the [reporting callback](https://web-platform-tests.org/writing-tests/testharness-api.html#reporting-api) at `/resources/testharnessreport.js`. Reftests use an 800 × 600 viewport at scale 1 and exact RGBA equality. This selection supports single-origin pages with no special server behavior and one equality reference per reftest.

For `.any.js` tests the runner generates the classic window page following [WPT's AnyHtmlHandler](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/serve/serve.py#L474-L494). The manifest retains the worker URLs and [JS shell variants](https://github.com/web-platform-tests/wpt/blob/67800dc28b488f37022d30fcc34dec51121f2398/tools/manifest/sourcefile.py#L109-L117). The runner lists both as omitted and counts only the window results. Local `META: script` dependencies run in order. Query variants, modules and special server headers are outside this selection.

The [WebAssembly JS API selection](tests/wasm/jsapi) covers interface descriptors, subclassing, asynchronous compilation, module construction, instance exports, memory construction and buffers, global values, table length and string tags. The [pinned upstream pages](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/wasm/jsapi) use two assertion helpers and the [module builder](tests/wasm/jsapi/wasm-module-builder.js) to construct test binaries in JavaScript. The builder retains the V8 project authors' copyright notice and [BSD license](https://github.com/v8/v8/blob/main/LICENSE). Run these windows with `BROWSER_WPT_FILTER=/wasm/jsapi/ swift test --filter WebPlatformTests.run`.

The encoding selection checks UTF-8 round trips with valid and unpaired surrogates. The decoder supports UTF-8 only, with [all six labels](https://encoding.spec.whatwg.org/#names-and-labels).

The Swift runner also loads the original [transferable cases](tests/html/webappapis/structured-clone/structured-clone-battery-of-tests-with-transferables.js) with their [battery harness](tests/html/webappapis/structured-clone/structured-clone-battery-of-tests-harness.js). It selects the two fixed-length ArrayBuffer subtests by name and verifies both results for `structuredClone` and both window `postMessage` overloads. This selection excludes other transferable types and resizable buffers.

To refresh, copy only the selected files and their dependencies from one upstream revision. In a separate WPT checkout at that same revision, run the following with `selection` set to the absolute directory containing this file.

```sh
./wpt manifest --no-download --rebuild --tests-root "$selection/tests" -p "$selection/MANIFEST.json"
```

Point `BROWSER_WPT_ROOT` at a matching local directory to exercise an expanded manifest without committing it. `BROWSER_WPT_FILTER` selects paths by substring. Keep the manifest, revision and tests together when updating the pin.
