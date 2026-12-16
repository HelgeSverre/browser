# Browser

A macOS browser written in Swift. It loads HTML over HTTP(S), constructs a DOM, evaluates a subset of JavaScript, cascades CSS, lays out boxes and paints them using Metal. The AppKit window supports tabs, navigation and scrolling.

**Experimental. Use trusted test pages only.** The engine runs in-process. It lacks browser-grade isolation, complete origin and content security policies, and full web standards coverage. The first Chrome comparison still fails. No version has been released.

## Run

Use macOS 15 or later and Xcode. Swift 6.4.4 is the preferred toolchain. The package remains buildable with Xcode 26.3's Swift 6.2.4. There are no external package dependencies. With [just](https://just.systems/) installed, run the following from the repository root.

| Command | Result |
| --- | --- |
| `just dev` | Launch an empty window with the address field focused |
| `just dev https://helgesver.re/` | Launch and navigate to the supplied URL |
| `just screenshot https://example.com/` | Save a full-page screenshot in `agent/output/screenshot.png` and open it |
| `just test` | Run the local tests, optionally passing SwiftPM test arguments |
| `just acid` | Run Acid1, Acid2 and Acid3 offline and open the visual comparison in Preview |
| `just build` | Build `dist/Browser.app` |
| `just clean` | Remove `.build/` and `dist/`, keeping `agent/output/` and the installed app |
| `just install` or `just reinstall` | Build an optimized app and replace `~/Applications/Browser.app` |
| `just uninstall` | Remove only the installed app with bundle ID `no.helgesverre.browser` |

Alternatively use `swift run Browser` and `swift test`. Press ⌘L to enter a URL and ⌘R to reload. Each tab keeps its own document, scroll position, address and history. Tabs share an in-memory cookie jar until you quit.

Press ⌘T or click + to open a tab and ⌘W to close it. Control-Tab and Control-Shift-Tab cycle through tabs. ⌘1 through ⌘8 select by position and ⌘9 selects the last tab. Command-click or middle-click a link to open it in the background. Hold Shift as well to switch to it.

Use Page Up, Page Down, Home, End, ↑, ↓, Space or Shift-Space to scroll. In the page, ⌘↑ and ⌘↓ jump to the ends and ⌘← and ⌘→ move through history. Tab and Shift-Tab move between the address field and page targets. Return follows a focused link or activates a button. Hold Space to press a focused button and release it to click. Pages can handle keyboard, focus and mouse events.

## JavaScript shell

```sh
swift run js                            # Interactive session, .help for commands
swift run js -p '6 * 7'
swift run js -e 'print(scriptArgs[0])' -- hello
swift run js --check example.js
swift run js example.js
swift run js --test
swift run js --test --filter Promise
```

The shell runs classic scripts on the browser’s Swift engine. It accepts piped input and provides `print`, `console`, `scriptArgs` and `queueMicrotask`. Run `swift run js --help` for all options.

Add language regressions as small `.js` files in [Runtime](Tests/JavaScriptTests/Runtime). Use `test`, optional `describe` groups and `expect(value).toBe(expected)`, `.toEqual(...)` or `.toThrow(...)`. Return a Promise for asynchronous assertions. Each file gets a fresh realm. Run a single file with `swift run js --test path/to/test.js`. The same suite runs in `swift test` alongside the Swift host tests and the pinned Test262 corpus.

## Engine

| Target | Responsibility |
| --- | --- |
| DOM, HTML | Mutable tree, tokenizer, entities and tree construction |
| CSS | Selectors, declarations, cascade and custom properties |
| JavaScript | Independent lexer, parser, evaluator and host object interface |
| Networking | Redirects and cookie policy over an ephemeral URLSession |
| Web | Resource loading, document lifecycle and script bindings |
| Layout | CSS lengths, inline, block, flex, grid, table and positioned layout |
| Graphics, Rendering | Display commands, SIMD colors, Metal compositing and a software reference |
| Browser | AppKit window and navigation |
| SpecGen, Snapshot, PixelTest | Offline generation, headless rendering and exact image comparisons |

Browser uses system HTTP/TLS, ImageIO, CoreText, Core Graphics, AppKit and Metal. It embeds no WebKit, Chromium or system JavaScript engine. Chrome is an external reference for development only. Classic scripts can register DOM listeners and respond to document lifecycle events. The JavaScript engine implements lexical scopes, functions, objects, collections and bounded Promise jobs. Modules, hydration, many Web APIs and WebAssembly remain open.

Classic scripts can load from other HTTP(S) origins when the page and the response allow it. Browser checks [Content Security Policy](https://www.w3.org/TR/CSP3/) across redirects, [Cross-Origin-Resource-Policy](https://fetch.spec.whatwg.org/#cross-origin-resource-policy-header), and script MIME types. Cross-origin scripts with `crossorigin` or `integrity` remain unsupported. Nonces, hashes, `strict-dynamic`, full CORS and policies for other resource types remain open.

## Roadmap

Follow the [project board](https://github.com/users/HelgeSverre/projects/3) and [issues](https://github.com/HelgeSverre/browser/issues). Contributions are closed for now; see [CONTRIBUTING.md](CONTRIBUTING.md).

1. [helgesver.re](https://github.com/HelgeSverre/browser/milestone/1) — zero changed RGBA pixels against Chrome for the pinned static homepage, plus live and responsive checks.
2. [crescat.io](https://github.com/HelgeSverre/browser/milestone/4) — responsive landing page, media and navigation.
3. [sema-lang.com](https://github.com/HelgeSverre/browser/milestone/5) — documentation, code examples and theme behavior.
4. [sema.run](https://github.com/HelgeSverre/browser/milestone/6) — stretch goal for a native Swift WebAssembly interpreter and module workers.

[Interactive documents](https://github.com/HelgeSverre/browser/milestone/2) and [distribution](https://github.com/HelgeSverre/browser/milestone/3) track cross-cutting work. Bookmarks, extensions and sync are deferred.

## Verify

Run `swift test --filter WebPlatformTests` for the [pinned Web Platform Tests](agent/specs/wpt/PROVENANCE.md). The offline runner loads the original pages, executes upstream `testharness.js` in the Swift engine and compares reftests pixel for pixel. Set `BROWSER_WPT_FILTER` to part of a test path to narrow the run.

The [Acid tests](agent/fixtures/acid) check pinned files and guard against visual regressions. Acid3 also runs the original script and checks all 100 results against the score on the page. `just acid` writes images, a comparison report and per-test outcomes in `agent/output/acid/acid3.json`. Strict mode (`BROWSER_STRICT_ACID=1 swift test --filter AcidTests`) requires exact pixels on all three pages and a clean 100/100 on Acid3.

Run `swift run SpecGen --check` to verify pinned inputs and generated Swift. Use `swift run SpecGen` to regenerate after an intentional standards refresh. Use `swift test --filter Test262ConformanceTests` for the [pinned JavaScript suite](agent/specs/ecma/test262/STATUS.md) or `swift test --skip Test262ConformanceTests` for a faster local loop.

A fresh checkout can run the self-contained responsive paint and script checks offline.

```sh
swift build -c release --product Snapshot
swift Tools/Acceptance.swift
```

Whole-site captures, screenshots and assets stay outside Git. With the local inputs in `agent/output/sites/`, run `swift Tools/Acceptance.swift --sites` to check the pinned references. Use `ACCEPTANCE_FIXTURES` for another capture directory. The [release procedure](agent/release.md) describes the input format and strict tag gate.

For a single page, run `swift run Snapshot input.html output.png 1280 900`. Add `--compare reference.png diff.png` for a zero-tolerance RGBA comparison. Any changed pixel returns status 3. Add `--full-page` to capture the whole document below the viewport. Layout keeps the given viewport size. Use `--scale 2` for Retina, `--metal` for GPU rendering, `--trace` for geometry and `--scripts` for trusted scripts. Use `--diagnostics` for fixed error categories without page titles, font names or raw traces. `Snapshot --help` lists every option and exit status. In development builds, hover over the address field for the same diagnostic summary.

See the [research](agent/research) and [engineering notes](agent/README.md).

## Performance

Run the [benchmarks](https://github.com/HelgeSverre/browser/issues/405) from a clean checkout on an idle Mac. Use the same Swift toolchain on your path for building and running.

```sh
mkdir -p agent/output
swift run -c release Benchmarks --output agent/output/before.json
# Rebuild after the change, then compare on the same Mac.
swift run -c release Benchmarks --baseline agent/output/before.json --output agent/output/after.json
```

Use `--list`, `--filter scroll.` or `--compare old.json new.json`. Each workload checks its output and reports the median, 90th percentile and median absolute deviation over 11 samples after three warm-ups. JSON retains raw nanoseconds. A negative change means less time. Keep workload versions, host, build and warm-ups matched. Use `--filter scroll.paint.long --profile 20` to sample a sustained run by PID. Profiling includes the untimed output checks.

Networking uses a local in-memory response. Offscreen Metal includes readback. Add `--chrome` to compare two checked JavaScript functions against an installed Chrome in an isolated temporary profile. Chrome batches calls to resolve short durations. Neither startup nor parsing is part of that comparison. The manual [Benchmarks workflow](https://github.com/HelgeSverre/browser/actions/workflows/benchmarks.yml) saves reports for 90 days and accepts a prior run ID.

## License

[MIT](LICENSE). Vendored specifications, test suites and fonts under [agent/specs](agent/specs) and [agent/fixtures/acid](agent/fixtures/acid) keep their own licenses, recorded next to them.
