# Browser

A macOS browser written in Swift. It loads HTML over HTTP(S), constructs a DOM, evaluates a subset of JavaScript, cascades CSS, lays out boxes and paints them using Metal. The AppKit window supports tabs, navigation and scrolling.

**Experimental. Use trusted test pages only.** The engine runs in-process. It lacks browser-grade isolation, complete origin and content security policies, and full web standards coverage. The first Chrome comparison still fails. No version has been released.

## Run

Use macOS 15 or later and Xcode. Swift 6.4.3 is the preferred toolchain. The package remains buildable with Xcode 26.3's Swift 6.2.4. There are no external package dependencies. With [just](https://just.systems/) installed, run the following from the repository root.

| Command | Result |
| --- | --- |
| `just dev` | Launch an empty window with the address field focused |
| `just dev https://helgesver.re/` | Launch and navigate to the supplied URL |
| `just test` | Run the local tests, optionally passing SwiftPM test arguments |
| `just acid` | Render Acid1 and Acid2 offline and open a side-by-side comparison in Preview |
| `just build` | Build `dist/Browser.app` |
| `just install` or `just reinstall` | Build an optimized app and replace `~/Applications/Browser.app` |
| `just uninstall` | Remove only the installed app with bundle ID `no.helgesverre.browser` |

Alternatively use `swift run Browser` and `swift test`. Press ⌘L to enter a URL and ⌘R to reload. Each tab keeps its own document, scroll position, address and history. Tabs share an in-memory cookie jar until you quit.

Press ⌘T or click + to open a tab and ⌘W to close it. Control-Tab and Control-Shift-Tab cycle through tabs. ⌘1 through ⌘8 select by position and ⌘9 selects the last tab. Command-click or middle-click a link to open it in the background. Hold Shift as well to switch to it.

Use Page Up, Page Down, Home, End, ↑, ↓, Space or Shift-Space to scroll. In the page, ⌘↑ and ⌘↓ jump to the ends and ⌘← and ⌘→ move through history. Tab and Shift-Tab move between the address field and page targets. Return follows a focused link. Form activation and DOM keyboard events are still in progress.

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

Browser uses system HTTP/TLS, ImageIO, CoreText, Core Graphics, AppKit and Metal. It embeds no WebKit, Chromium or system JavaScript engine. Chrome is an external reference for development only. Script support includes simple classic scripts, lexical scopes, functions and objects. Modules, the complete Web API surface, hydration, most events and WebAssembly remain open.

Classic scripts can load from other HTTP(S) origins when the page and the response allow it. Browser checks [Content Security Policy](https://www.w3.org/TR/CSP3/) across redirects, [Cross-Origin-Resource-Policy](https://fetch.spec.whatwg.org/#cross-origin-resource-policy-header), and script MIME types. Cross-origin scripts with `crossorigin` or `integrity` remain unsupported. Nonces, hashes, `strict-dynamic`, full CORS and policies for other resource types remain open.

## Roadmap

Follow the [project board](https://github.com/users/HelgeSverre/projects/3) and [issues](https://github.com/HelgeSverre/browser/issues).

1. [helgesver.re](https://github.com/HelgeSverre/browser/milestone/1) — zero changed RGBA pixels against Chrome for the pinned static homepage, plus live and responsive checks.
2. [crescat.io](https://github.com/HelgeSverre/browser/milestone/4) — responsive landing page, media and navigation.
3. [sema-lang.com](https://github.com/HelgeSverre/browser/milestone/5) — documentation, code examples and theme behavior.
4. [sema.run](https://github.com/HelgeSverre/browser/milestone/6) — stretch goal for a native Swift WebAssembly interpreter and module workers.

[Interactive documents](https://github.com/HelgeSverre/browser/milestone/2) and [distribution](https://github.com/HelgeSverre/browser/milestone/3) track cross-cutting work. Bookmarks, extensions and sync are deferred.

## Verify

The [Acid fixtures](agent/fixtures/acid) have two independent checks. The regular suite verifies the pinned files and guards against visual regressions. `BROWSER_STRICT_ACID=1 swift test --filter AcidTests` requires zero differing pixels for both pages. `just acid` writes the full-size renders, references, differences and a progress report to `agent/output/acid/`.

Run `swift run SpecGen --check` to verify pinned inputs and generated Swift. Use `swift run SpecGen` to regenerate after an intentional standards refresh. Generated names are an inventory, not a conformance score.

```sh
mkdir -p agent/output
swift run -c release Snapshot agent/fixtures/homepage/index.html agent/output/browser.png 1280 900 \
  --compare agent/fixtures/homepage/reference/*.png agent/output/diff.png
```

The comparison exits with status 3 on any pixel mismatch. `--scale 2` renders a Retina image at twice the pixel dimensions while keeping the CSS viewport size. Add `--metal` to use the GPU, `--trace` to print box geometry, or `--scripts` to enable supported scripts on a trusted input. Use `--diagnostics` for fixed error categories. It suppresses the title, font names and raw trace. In development builds, hover over the address field to see the same summary after a page loads. The [fixture](agent/fixtures/homepage) isolates the server-rendered state with pinned assets and scripts removed. See [research](agent/research), [engineering notes](agent/README.md) and the [release procedure](agent/release.md).
