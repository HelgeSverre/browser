<div align="center">

# Browser

A macOS browser written from scratch in Swift, with its own HTML, CSS, JavaScript, layout and Metal rendering engine.

[![CI](https://github.com/HelgeSverre/browser/actions/workflows/ci.yml/badge.svg)](https://github.com/HelgeSverre/browser/actions/workflows/ci.yml)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)
![macOS 15 or later](https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey?logo=apple)
![No dependencies](https://img.shields.io/badge/dependencies-none-brightgreen)
[![MIT licence](https://img.shields.io/badge/licence-MIT-blue)](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="agent/design/screenshots/shell-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="agent/design/screenshots/shell-light.png">
  <img src="agent/design/screenshots/shell-dark.png" alt="A Browser window showing the tab strip with two tab groups, the toolbar, the bookmarks bar and the start page" width="880">
</picture>

</div>

## Contents

- [What it is](#what-it-is)
- [The shell](#the-shell)
- [Build and run](#build-and-run)
- [Using the browser](#using-the-browser)
- [JavaScript shell](#javascript-shell)
- [Engine](#engine)
- [Project layout](#project-layout)
- [Test and verify](#test-and-verify)
- [Roadmap](#roadmap)
- [Contributing](#contributing)

## What it is

Browser loads HTML over HTTP(S), constructs a DOM, evaluates a subset of JavaScript, cascades CSS, lays out boxes and paints them using Metal. The AppKit window has its own title bar with tabs and tab groups, a toolbar, bookmarks and a start page.

It uses system HTTP/TLS, ImageIO, CoreText, Core Graphics, AppKit and Metal. It embeds no WebKit, Chromium or system JavaScript engine, and has no external package dependencies. Chrome is an external reference for development only.

> [!NOTE]
> Work in progress. Web standards coverage is partial and no version has been released.

## The shell

The window chrome is drawn by the app with its own interface kit, in a light and a dark scheme.

| Part | What it does |
| --- | --- |
| Title bar | A custom tab strip beside the window buttons. Drag tabs to reorder them and search the open tabs from the button at the end of the strip. |
| Tab groups | Named groups in one of six colours. A group collapses to its label, and can be renamed, recoloured and dragged as one piece. |
| Toolbar | Back, forward, reload and an address field with suggestions. The star bookmarks the page. |
| Bookmarks | Links and folders, shown under the toolbar, in a side panel or along the bottom, or hidden. Bookmarks can be imported from an HTML bookmarks file. |
| Start page | What a new tab shows (`about:start`): a search field, up to eight pinned favorites and the window's tab groups, over two fading dot grids. |
| Settings | Open `about:settings` to change the appearance, tab and bookmark behaviour, search provider or downloads folder, or to review and clear browsing history. |
| Developer tools | Press ⌥⌘J to open the Console. Run JavaScript in the current page or switch to Network and reload to inspect requests. Dock the panel below the page or at the side. |
| Session restore | Windows, tabs and tab groups reopen as they were at quit. See [Using the browser](#using-the-browser). |

The kit lives in the `Interface` target. `swift run Gallery` opens every component in both schemes side by side. `swift run Gallery --render <dir>` writes one PNG per board instead. The approved design is in [agent/design/shell-kit](agent/design/shell-kit), and the plan and decisions are in [agent/research/shell.md](agent/research/shell.md).

## Build and run

Use macOS 15 or later and Xcode. Swift 6.4.4 is the preferred toolchain. The package remains buildable with Xcode 26.3's Swift 6.2.4. With [just](https://just.systems/) installed, run the following from the repository root.

| Command | Result |
| --- | --- |
| `just dev` | Restore the development profile’s session or open a new tab |
| `just dev https://example.com/` | Launch and navigate to the supplied URL |
| `just screenshot https://example.com/` | Save a full-page screenshot in `agent/output/screenshot.png` and open it |
| `just test` | Run the local tests, optionally passing SwiftPM test arguments |
| `just acid` | Run Acid1, Acid2 and Acid3 offline and open the visual comparison in Preview |
| `just build` | Build `dist/Browser.app` |
| `just clean` | Remove `.build/` and `dist/`, keeping `agent/output/` and the installed app |
| `just install` or `just reinstall` | Build an optimized app and replace `~/Applications/Browser.app` |
| `just uninstall` | Remove only the installed app with bundle ID `no.helgesverre.browser` |

Alternatively use `swift run Browser` and `swift test`. The [release procedure](agent/release.md) covers signing and notarization.

### Profile

Windows, bookmarks and settings are saved in a profile folder. The app keeps it in `~/Library/Application Support`, in a folder named after its bundle ID, and a development build adds `-dev` to that name. `swift run Browser` has no bundle and saves nothing. Pass `--profile=<dir>` to either one to use the folder you name, for example `just dev --profile=/tmp/profile`. A second Browser on a profile that is already open shows it without restoring windows or saving changes.

## Using the browser

Press ⌘L to enter a URL and ⌘R to reload. Each tab keeps its own document, scroll position, address and navigation history. Tabs share an in-memory cookie jar until you quit.

Use ⌘F to find text, ⌘G and ⇧⌘G to step through matches, and ⌘+, ⌘− and ⌘0 to zoom in, zoom out and reset. Open browsing history with ⌘Y and downloads with ⌥⌘L.

**Tabs.** Press ⌘T or click + to open a tab and ⌘W to close it. Control-Tab and Control-Shift-Tab cycle through tabs. ⌘1 through ⌘8 select by position and ⌘9 selects the last tab. Command-click or middle-click a link to open it in the background. Hold Shift as well to switch to it.

**Session.** Browser reopens the windows, tabs and tab groups that were open when it quit, each window where it was. Only the selected tab of each window loads at launch. The others show their saved title and load when you select them. Closing a window while another stays open forgets that window.

**Keyboard and pointer.** Use Page Up, Page Down, Home, End, ↑, ↓, Space or Shift-Space to scroll. In the page, ⌘↑ and ⌘↓ jump to the ends and ⌘← and ⌘→ move through history. Tab and Shift-Tab move between the address field and page targets. Return follows a focused link or activates a button. Hold Space to press a focused button and release it to click. Pages can handle keyboard, focus and mouse events.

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

Classic scripts can register DOM listeners and respond to document lifecycle events. The JavaScript engine implements lexical scopes, functions, objects, collections and bounded Promise jobs. Modules, hydration, many Web APIs and WebAssembly remain open.

Classic scripts can load from other HTTP(S) origins when the page and the response allow it. Browser checks [Content Security Policy](https://www.w3.org/TR/CSP3/) across redirects, [Cross-Origin-Resource-Policy](https://fetch.spec.whatwg.org/#cross-origin-resource-policy-header), and script MIME types. Cross-origin scripts with `crossorigin` or `integrity` remain unsupported. Nonces, hashes, `strict-dynamic`, full CORS and policies for other resource types remain open.

## Project layout

One Swift package. Each row is one or more targets under `Sources/`, with tests in `Tests/`.

| Target | Responsibility |
| --- | --- |
| DOM, HTML | Mutable tree, tokenizer, entities and tree construction |
| CSS | Selectors, declarations, cascade and custom properties |
| JavaScript | Independent lexer, parser, evaluator and host object interface |
| Networking | Redirects and cookie policy over an ephemeral URLSession |
| Web | Resource loading, document lifecycle and script bindings |
| Layout | CSS lengths, inline, block, flex, grid, table and positioned layout |
| Graphics, Rendering | Display commands, SIMD colors, Metal compositing and a software reference |
| Browser | AppKit window, shell and navigation |
| Interface, Workspace, Profile | Shell libraries: the interface kit, the tab strip and tab group model, and the saved profile. They depend on nothing else in the package, and no engine target imports them |
| Gallery | Shows the interface kit's components |
| JavaScriptShell | The `js` command line shell |
| SpecGen, Snapshot, PixelTest | Offline generation, headless rendering and exact image comparisons |

Plans, research, standards snapshots, fixtures and the shell design are under [agent](agent). Build and release scripts are under `Tools/`.

## Test and verify

`just test` or `swift test` runs everything. The narrower checks follow.

**Web Platform Tests.** Run `swift test --filter WebPlatformTests` for the [pinned Web Platform Tests](agent/specs/wpt/PROVENANCE.md). The offline runner loads the original pages, executes upstream `testharness.js` in the Swift engine and compares reftests pixel for pixel. Set `BROWSER_WPT_FILTER` to part of a test path to narrow the run.

**Acid.** The [Acid tests](agent/fixtures/acid) check pinned files and guard against visual regressions. Acid3 also runs the original script and checks all 100 results against the score on the page. `just acid` writes images, a comparison report and per-test outcomes in `agent/output/acid/acid3.json`. Strict mode (`BROWSER_STRICT_ACID=1 swift test --filter AcidTests`) requires exact pixels on all three pages and a clean 100/100 on Acid3.

**Generated files and Test262.** Run `swift run SpecGen --check` to verify pinned inputs and generated Swift. Use `swift run SpecGen` to regenerate after an intentional standards refresh. Use `swift test --filter Test262ConformanceTests` for the [pinned JavaScript suite](agent/specs/ecma/test262/STATUS.md) or `swift test --skip Test262ConformanceTests` for a faster local loop.

**Acceptance.** A fresh checkout can run the self-contained responsive paint and script checks offline.

```sh
swift build -c release --product Snapshot
swift Tools/Acceptance.swift
```

Whole-site captures, screenshots and assets stay outside Git. With the local inputs in `agent/output/sites/`, run `swift Tools/Acceptance.swift --sites` to check the pinned references. Use `ACCEPTANCE_FIXTURES` for another capture directory. The [release procedure](agent/release.md) describes the input format and strict tag gate.

**Single pages.** Run `swift run Snapshot input.html output.png 1280 900`. Add `--compare reference.png diff.png` for a zero-tolerance RGBA comparison. Any changed pixel returns status 3. Add `--full-page` to capture the whole document below the viewport. Layout keeps the given viewport size. Use `--scale 2` for Retina, `--metal` for GPU rendering, `--trace` for geometry and `--scripts` for trusted scripts. Use `--diagnostics` for fixed error categories without page titles, font names or raw traces. `Snapshot --help` lists every option and exit status. In development builds, hover over the address field for the same diagnostic summary.

## Roadmap

Follow the [project board](https://github.com/users/HelgeSverre/projects/3) and [issues](https://github.com/HelgeSverre/browser/issues). Contributions are closed for now; see [CONTRIBUTING.md](CONTRIBUTING.md).

1. [helgesver.re](https://github.com/HelgeSverre/browser/milestone/1) — zero changed RGBA pixels against Chrome for the pinned static homepage, plus live and responsive checks.
2. [crescat.io](https://github.com/HelgeSverre/browser/milestone/4) — responsive landing page, media and navigation.
3. [sema-lang.com](https://github.com/HelgeSverre/browser/milestone/5) — documentation, code examples and theme behavior.
4. [sema.run](https://github.com/HelgeSverre/browser/milestone/6) — stretch goal for a native Swift WebAssembly interpreter and module workers.

[Interactive documents](https://github.com/HelgeSverre/browser/milestone/2) and [distribution](https://github.com/HelgeSverre/browser/milestone/3) track cross-cutting work. Extensions and sync are deferred.

## Contributing

Read [AGENTS.md](AGENTS.md) first. It covers the project board, keeping the engine independent of test sites and how regression tests are written. The [board commands](agent/board.md), [engineering notes](agent/README.md) and [research](agent/research) have the detail.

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
