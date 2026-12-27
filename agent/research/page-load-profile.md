# Page load profile on real pages and framework apps (#2224)

Measured on 27 December 2026 on Apple M2 Max (macOS 15.6, Build 24G84) with release builds of `Benchmarks` and `Snapshot` at commit `10f0962ea` (which includes #2374 lazy JS parser, #2375 JS library on plain memory, #2376 full bytecode compiler, #2386 typed `ComputedStyle`, #2306 cached author sheets, #2313 lazy Window/Navigator interfaces, #2326 text-run reuse, and #2312/#2391 speculative preload scanner), compared against Google Chrome `159.0.8154.113`.

## 1. Tooling inventory: what `Benchmarks --page` and `agent/framework-apps` measure

| Tool | What it measures | Chrome comparison mode | Strengths & gaps |
| --- | --- | --- | --- |
| `Benchmarks --page <url> [--chrome] [--trace-layouts]` | Per-navigation `navigation.response-end`, `navigation.dom-content-loaded`, `navigation.load`, and `navigation.metal-readback` (`Page.load(.windowLoad())` + `page.layout(1280×900)` + `MetalRenderer.render`), plus forced-layout summary (`--trace-layouts`). | `--chrome` creates a **fresh `BrowserContext`** per sample in headless Chrome via CDP and alternates rounds. | Measures full cold navigation + layout + Metal readback in-process; `--profile <seconds>` loops `browserSample` for external `/usr/bin/sample` CPU profiling. Fresh Chrome `BrowserContext` adds ~40–110 ms Chrome setup overhead on small pages, so `--chrome` flatters our browser on small apps. Also stops at `window.load` rather than waiting for post-load async `fetch()` renders. |
| `node agent/framework-apps/run.mjs time [filter]` | Time to **Content** (injected `MutationObserver` until expected DOM text matches) and **Load** (`navigation.loadEventStart`) across 13 framework feeds (`journal/`, 26 routes) and 66 library pages (`cases/`). | Reuses **one warm Chrome tab** with `cache-control: no-store` while launching a **fresh `Snapshot` process** per load. | Measures true time-to-rendered-content against a warm Chrome tab (closer to real tab navigation). Does not separate main-thread phases internally. |
| External `/usr/bin/sample` + `/usr/bin/time -l` | 1 ms call-stack sampling of `Benchmarks --page <url> --profile` across `Document execution` and Swift cooperative threads, plus kernel hardware counters (`instructions retired`, `cycles elapsed`, peak memory). | N/A (browser-side attribution). | Attributes every sample (including ARC, malloc, CoreText, Metal) via call-stack ancestry into JS parse, JS compile, user JS exec, JS realm init, DOM/Web API runtime, DOM/Web API bootstrap (`ScriptBridge.init`), HTML parse, Style, Layout, Paint (incl. Metal GPU wait), Idle, and `Page.close()` teardown. Hardware instructions remain deterministic even on a shared Mac. |

## 2. Main-thread breakdown across saved real pages and framework apps

All 16 pages were served from a zero-cache loopback HTTP server (`127.0.0.1`) at `1280 × 900`, `1×`. Percentages are shares of **wall-clock load time excluding `Page.close()` teardown** (rows may differ from 100% by 0.1–1.5% due to minor `network_resources` / `other` ticks and rounding):

- **Parse+Comp**: `JSParser` / `JSLexer` / `JSNameTable` + `JSBytecodeCompiler` / `JSBytecodeAssembler` / `JSFunctionNames`.
- **JS Exec**: user script bytecode execution (`Execute*`, `Object`, `JSShape`, `Intrinsics*`, `CycleCollection`, `RegExp`), **excluding** `JSContext` and `ScriptBridge` startup.
- **JS Init**: `JSContext.__allocating_init` / `JSInterpreter.init` (built-in JS intrinsics).
- **DOM/API**: runtime DOM mutations, events, selectors, fetch/timers, host bindings.
- **WebAPI Init**: eager `ScriptBridge.init` host interface registration (`NodeInterfaces.init`, CSSOM `sheetPrototype`/`ruleInterfaces`, `WebAssemblyHost.init`, `PerformanceTimeline.init`, `EventInterfaces.init`, etc.).
- **Style / Layout / Paint / HTML / Idle**: CSS resource scan + parse + cascade (`CSS`), box/text/flex/grid/table layout (`Layout` + `CoreText`), display list + `MetalRenderer`/`GPUCompositor` (incl. GPU sync), `HTMLParser`, and wall-clock idle/blocked wait.

### Table A: `Benchmarks --page --chrome` milestones, hardware instructions, and main-thread shares

| Page (archetype & size) | DCL (ms) | Load (ms) | Metal (ms) | Chrome Load (ms) | Br/Chr | M ins / load | Parse | Comp | JS Exec | JS Init | DOM/API | WebAPI Init | Style | Layout | Paint | HTML | Idle |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Saved real pages** | | | | | | | | | | | | | | | | | |
| SSR docs (27 KB HTML, 234 KB CSS, 0 JS)¹ | 27471.7 | 27632.4 | 27871.2 | 95.0 | 290.9× | — | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | **100.0%** | 0.0% | 0.0% | 0.0% | 0.0% |
| SSR SaaS marketing (272 KB HTML, ~130 KB CSS, 7 fonts, 33 imgs, 0 JS) | 21211.9 | 21566.0 | 22043.0 | 113.8 | 189.5× | — | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | **100.0%** | 0.0% | 0.0% | 0.0% | 0.0% |
| SSR personal site (36 KB HTML, ~110 KB CSS, fonts, 0 JS) | 16693.5 | 16780.1 | 16982.2 | 159.8 | 105.0× | 176,412 | 0.0% | 0.0% | 0.0% | 0.0% | 0.1% | 0.0% | **100.0%** | 0.0% | 0.0% | 0.0% | 0.0% |
| Dense table forum (33 KB HTML, 8 KB CSS, 0 JS) | 108.2 | 126.1 | 290.1 | 94.7 | 1.3× | 1,628 | 0.0% | 0.0% | 0.1% | 0.5% | 14.4% | 2.9% | **46.5%** | 22.4% | 5.7% | 1.3% | 5.6% |
| Interactive web-components app (11 KB HTML, 13 KB CSS, 760 KB JS)² | 391.3 | 416.7 | 515.5 | 151.4 | 2.8× | 5,058 | 3.2% | 1.8% | 8.9% | 0.8% | 9.5% | 0.5% | **55.8%** | 13.8% | 2.7% | 0.1% | 2.5% |
| **Framework journal feeds (`agent/framework-apps/journal`)** | | | | | | | | | | | | | | | | | |
| Angular (1,026 KB JS) | 416.0 | 423.0 | 436.0 | 142.4 | 3.0× | 2,209 | **25.6%** | **16.8%** | **45.7%** | 5.8% | 1.3% | 2.1% | 0.5% | 0.2% | 0.7% | 0.1% | 0.7% |
| Next.js (434 KB JS + 5.7 KB SSR) | 43.7 | 44.2 | 48.5 | 75.4 | 0.6× | 497 | **33.4%** | **17.9%** | 11.8% | 0.8% | 5.8% | 13.7% | 2.2% | 1.6% | 3.9% | 0.2% | 7.2% |
| Vue 3 (195 KB JS) | 39.3 | 39.9 | 43.7 | 90.4 | 0.4× | 427 | **34.1%** | **20.3%** | 12.0% | 1.6% | 3.3% | 12.8% | 2.5% | 1.6% | 4.0% | 0.1% | 6.2% |
| React 19 (194 KB JS) | 32.2 | 33.0 | 37.3 | 113.6 | 0.3× | 322 | **30.4%** | **13.8%** | 8.2% | 2.1% | 4.7% | **18.4%** | 3.4% | 2.1% | 6.8% | 0.2% | 7.5% |
| Nuxt (151 KB JS + 3.5 KB SSR) | 26.5 | 27.6 | 31.8 | 45.8 | 0.6× | 266 | **25.6%** | 5.6% | 6.2% | 2.8% | 7.3% | **23.2%** | 4.0% | 3.3% | 6.7% | 0.3% | 11.7% |
| jQuery (89 KB JS) | 32.6 | 33.7 | 38.8 | 95.5 | 0.4× | 308 | **22.2%** | 11.7% | 9.2% | 6.1% | 6.3% | **18.8%** | 3.8% | 2.4% | 7.0% | 0.2% | 9.9% |
| Svelte 5 (53 KB JS) | 16.8 | 17.4 | 20.5 | 84.4 | 0.2× | 255 | **19.8%** | 11.5% | 4.6% | 3.7% | 6.1% | **24.4%** | 4.5% | 3.7% | 9.0% | 0.4% | 9.8% |
| Preact (11 KB JS) | 8.1 | 8.5 | 10.9 | 96.7 | 0.1× | 199 | 5.6% | 0.8% | 1.2% | 4.0% | 7.0% | **40.1%** | 6.3% | 4.4% | 15.0% | 0.4% | 11.5% |
| Astro (0.8 KB HTML, inline JS) | 8.6 | 9.5 | 12.3 | 42.7 | 0.2× | 192 | 0.5% | 0.5% | 0.8% | 3.6% | 6.1% | **36.5%** | 7.6% | 5.7% | 13.7% | 0.6% | 20.0% |
| **Heavy library cases (`agent/framework-apps/cases`)** | | | | | | | | | | | | | | | | | |
| Tailwind Play (`cases/utility`, 262 KB JS) | 44.3 | 45.8 | 48.7 | 22.0 | 2.1× | 618 | **21.2%** | **13.8%** | **39.9%** | 1.8% | 1.7% | 9.2% | 4.0% | 0.2% | 2.9% | 0.1% | 4.5% |
| CodeMirror (`cases/editor`, 175 KB JS) | 47.1 | 47.4 | 49.5 | 92.3 | 0.5× | 557 | **22.0%** | **14.5%** | 8.1% | 1.0% | 6.6% | 8.4% | **18.1%** | **13.9%** | 3.6% | 0.1% | 3.0% |

¹ 1 sample / 0 warm-ups (single load takes 27.6 s due to `imageSetOpenParen`); all other rows are median of 5 samples after 1 warm-up (instructions: mean of 3 samples via `/usr/bin/time -l`).
² `--trace-layouts` recorded **3 forced synchronous layouts (155.7 ms total)** on the interactive web-components app (`60.4 ms`, `52.3 ms`, `43.0 ms`); all other pages recorded 0 forced layouts.

### Table B: Warm-tab Chrome comparison (`agent/framework-apps/run.mjs time journal --rounds 3`)

Because `Benchmarks --page --chrome` creates a fresh Chrome `BrowserContext` per sample, `run.mjs time` complements it by comparing **time to rendered content** against a **reused warm Chrome tab** (median of 3 loads, empty HTTP cache, ms; note our browser starts a fresh `Snapshot` process per load):

| Framework (`#latest` / `#older`) | Content, browser (ms) | Content, Chrome (ms) | Content ratio | Load, browser (ms) | Load, Chrome (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Angular | 220 / 207 | 56 / 52 | 3.9× / 4.0× | 211 / 198 | 55 / 51 |
| Next.js | 85 / 84 | 14 / 14 | 6.1× / 6.0× | 55 / 57 | 12 / 12 |
| Nuxt | 83 / 83 | 26 / 25 | 3.2× / 3.3× | 27 / 30 | 13 / 15 |
| Vue 3 | 81 / 80 | 14 / 14 | 5.8× / 5.7× | 73 / 64 | 13 / 13 |
| React 19 | 80 / 69 | 12 / 12 | 6.7× / 5.8× | 43 / 38 | 10 / 10 |
| Alpine | 52 / 77 | 9 / 10 | 5.8× / 7.7× | 38 / 62 | 8 / 8 |
| jQuery | 54 / 49 | 10 / 9 | 5.4× / 5.4× | 36 / 31 | 9 / 8 |
| Preact | 41 / 34 | 9 / 9 | 4.6× / 3.8× | 29 / 26 | 8 / 7 |
| Svelte 5 | 34 / 56 | 10 / 9 | 3.4× / 6.2× | 27 / 45 | 9 / 9 |
| htmx | 34 / 35 | 9 / 8 | 3.8× / 4.4× | 26 / 27 | 8 / 7 |
| Solid | 32 / 35 | 8 / 6 | 4.0× / 5.8× | 25 / 29 | 8 / 6 |
| Lit | 28 / 29 | 8 / 7 | 3.5× / 4.1× | 21 / 22 | 7 / 6 |
| Astro | 28 / 27 | 7 / 6 | 4.0× / 4.5× | 22 / 20 | 6 / 5 |

## 3. Top 3 largest costs across pages (with issues and measured sizes)

1. **CSS stylesheet scanning & container-unit checks — Issue #2396 (`area:css`, `performance`)**
   - **`ResourceURL.swift:82` `imageSetOpenParen(in:at:)`**: calls `remaining.count >= prefix.count` twice per non-identifier boundary on a Swift `Substring` ($O(N)$ grapheme count inside an $O(N)$ scan = **$O(N^2)$** in stylesheet length). On `10f0962ea`, this single function consumes **99.8%–99.9%** of load time on real pages with 110–234 KB stylesheets (**16.8 s – 27.6 s** vs Chrome's **95 – 160 ms**, 105×–291× slower), **28.0%** even on an 8 KB stylesheet (dense table forum), and **17.5%** even on a 13 KB stylesheet (760 KB JS web-components app).
   - **`ComputedLengths.swift:87` `isContainerRelative(_:)`**: allocates `value.asciiLowercased` up to 6 times per check on every `ComputedStyleStorage.setExtra` write. Consumes **14.2%** (~73 ms) of the interactive web-components app and **1.8%** of CodeMirror.
2. **JavaScript parsing & bytecode compilation — Issue #2231 (`area:js`, `performance`, active)**
   - Accounts for **31.2%–54.4%** of wall-clock load across medium and large framework apps: Vue 3 **54.4%** (`34.1% parse + 20.3% compile`), Next.js **51.3%**, React 19 **44.2%**, Angular **42.4%**, CodeMirror **36.5%**, Tailwind Play **35.0%**, jQuery **33.9%**, Svelte 5 **31.3%**, Nuxt **31.2%**.
   - Hotspots at `10f0962ea`: `JSNameTable.intern(_:count:)` (~2% across apps), `JSBytecodeCompiler` / `JSBytecodeAssembler` / `JSFunctionNames` (addressed by `agy/js-compiler-speed-2231`, cutting 5–6% of total load instructions on React/Vue/Next), plus `JSLexer` and `JSParser` AST construction/ARC.
3. **Eager DOM, CSSOM & WebAssembly interface installation in `ScriptBridge.init` — Issue #2397 (`area:web`, `performance`, follow-up to #2271)**
   - Even after #2271/#2313 made Window and Navigator interfaces lazy, `ScriptBridge.init` still imposes a fixed **~4.5–7.5 ms** startup tax on every scripted page before user script runs: **40.1%** of Preact, **36.5%** of Astro, **24.4%** of Svelte 5, **23.2%** of Nuxt, **18.8%** of jQuery, **18.4%** of React 19, **13.7%** of Next.js, and **12.8%** of Vue 3.
   - Inside `ScriptBridge.init` on Astro (excluding `JSContext.__allocating_init` at ~3.6%), **`NodeInterfaces.init(_:)`** is ~50% of the cost, followed by CSSOM `sheetPrototype`/`ruleInterfaces` (~8%), `WebAssemblyHost.__allocating_init` (~5%), `PerformanceTimeline.init` (~5%), `JSContext.defineLazyGlobals` (~4%), and `EventInterfaces.init` (~3%).

Secondary costs already tracked or noted for follow-up:
- **JS execution runtime overhead** on heavy apps (Angular 45.7%, Tailwind Play 39.9%): tracked in **#2194** (object creation/copy), **#2265** (bytecode ICs), **#2266** (compact `JSValue`), and **#1534** (captured variables/calls).
- **Dense-DOM hit-region walk** on the table forum page: `FocusTarget.swift` (`InteractionGeometry.applyHitRegions` / `action(for:)`) + `Focus.swift` (`Node.elementAncestors`, `flatTreeParent`) account for **~10%** of active load time.
- **Forced synchronous layouts** on the web-components app: **3 forced layouts totaling 155.7 ms** (30% of metal-readback).

## 4. Recommendation on #1663 (ARM64 baseline JIT)

**Recommendation: Do NOT start #1663 now. Keep #1663 in Backlog and revisit only after #2396, #2231, #2397, #2194, #2265, and #2266 land — or when profiling interactive post-load workloads (e.g. #1440) rather than page loads.**

### Quantitative evidence from `js_exec` call-stack sub-attribution (`10f0962ea`)

Breaking down true user `JS Exec` (after separating `JSContext` and `ScriptBridge` startup) into what a baseline ARM64 JIT can inline (`dispatch_alu` + `calls_frames` + cached `members`) vs what still calls straight back into the Swift runtime (`alloc_gc_scopes`, `builtins_strings`, `slow_eval_modules`, `regexp`):

| Page | User JS Exec (% wall) | Dispatch / ALU (`Execute.swift`) | Calls / Frames | Members / Caches | Alloc / GC / Scopes | Built-ins / Strings | Slow paths / Modules / Classes | RegExp |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Angular (1,026 KB JS) | **45.7%** | 27.2% (**12.4%** wall) | 6.4% (2.9%) | 9.7% (4.4%) | **22.5%** (10.3%) | **16.3%** (7.4%) | **17.2%** (7.9%) | 0.6% |
| Tailwind Play (262 KB JS) | **39.9%** | 34.0% (**13.6%** wall) | 5.1% (2.0%) | 9.9% (4.0%) | **26.6%** (10.6%) | 12.7% (5.1%) | 10.2% (4.1%) | 1.1% |
| Vue 3 (195 KB JS) | 12.0% | 17.4% (2.1% wall) | 4.1% | 19.6% | 19.1% | 25.7% | 13.8% | 0.0% |
| Next.js (434 KB JS) | 11.8% | 12.1% (1.4% wall) | 6.0% | 24.5% | 18.6% | 26.4% | 10.9% | 0.2% |
| jQuery (89 KB JS) | 9.2% | 11.2% (1.0% wall) | 8.4% | 26.9% | 17.8% | 21.9% | 12.2% | 0.9% |
| Web-components app (760 KB JS) | 8.9% | 19.0% (1.7% wall) | 6.9% | 14.3% | 27.6% | 5.5% | 26.4% | 0.0% |
| React 19 (194 KB JS) | 8.2% | 15.6% (1.3% wall) | 5.7% | 18.1% | 19.5% | 31.2% | 9.6% | 0.0% |
| CodeMirror (175 KB JS) | 8.1% | 16.7% (1.4% wall) | 7.0% | 21.7% | 14.4% | 28.8% | 10.0% | 0.7% |
| Nuxt (151 KB JS) | 6.2% | 11.7% (0.7% wall) | 2.8% | 18.8% | 22.5% | 23.0% | 17.4% | 0.5% |
| Svelte 5 (53 KB JS) | 4.6% | 16.4% (0.8% wall) | 10.1% | 15.7% | 15.1% | 31.4% | 9.4% | 0.6% |

Why #1663 does not pay for page loads today:
1. **Most pages barely execute JS during load**: on 8 of 9 framework feeds, CodeMirror, and the 760 KB web-components app, user JS execution is **0.8%–12.0%** of total load time, and interpreter dispatch/ALU is **0.7%–2.1%** of load time.
2. **Even on Angular (45.7% JS exec) and Tailwind Play (39.9% JS exec), runtime calls dominate over dispatch**: over half of `JS Exec` (**56.0%** on Angular, **49.5%** on Tailwind) is object/scope allocation, cycle collection (`3.0%` of Tailwind's entire load!), string hashing (`JSString.hash`), built-ins, and slow paths/module init — all of which a baseline JIT calls right back into.
3. **Amdahl's Law upper bound**: even if an idealized zero-compile-overhead baseline JIT cut all of `dispatch_alu + calls_frames + inline member hits` (**19.7%** of Angular's load, **19.6%** of Tailwind's load) by 65%, Angular would drop by at most **~13% (~55 ms out of 436 ms)** and Tailwind by **~13% (~6 ms)**, while adding native code-gen overhead on cold/warm 1-shot bootstrap functions could easily make React/Vue/Next/Svelte *slower*.
4. **Much higher ROI fixes exist right now**: fixing #2396 (`imageSetOpenParen` + `isContainerRelative`) gives **100×–290×** speedups on real CSS pages; #2397 (lazy `NodeInterfaces` / CSSOM / WebAssembly) saves **13%–40%** on light/medium pages; #2231 + lexer/parser work attacks **31%–54%** of framework loads; and #2194 / #2265 / #2266 attack the runtime allocation, IC, and value-size share directly without `MAP_JIT` / hardened-runtime complexity.

## 5. Reproduction commands

```sh
# 1. Build release tools and framework apps (requires Node 24 for framework-apps build)
swift build -c release --product Benchmarks
swift build -c release --product Snapshot
node agent/framework-apps/run.mjs build

# 2. Warm-tab Chrome vs fresh Snapshot comparison across all 13 framework journal feeds
node agent/framework-apps/run.mjs time journal --rounds 3

# 3. Serve framework apps (and/or saved pages under ignored agent/output/sites/) with Cache-Control: no-store
node agent/framework-apps/run.mjs serve   # note printed http://127.0.0.1:<port> URLs

# 4. Measure milestones vs Chrome, forced layouts, hardware instructions, and 1 ms CPU call graph
url="http://127.0.0.1:<port>/journal/angular/#latest"
.build/release/Benchmarks --page "$url" --chrome --warmups 1 --samples 5 --trace-layouts
/usr/bin/time -l .build/release/Benchmarks --page "$url" --warmups 0 --samples 3

# 5. Profile main-thread call stacks (sample attaches once PID is printed on stderr)
.build/release/Benchmarks --page "$url" --warmups 1 --profile 7 &
# read PID from "Profiling page in PID <pid>", then:
/usr/bin/sample <pid> 5 1 -file agent/output/profile-2224/page.sample
```
