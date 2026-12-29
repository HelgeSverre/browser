# Research synthesis

The [brief](brief.md) separates data extraction, browser behavior and visual verification. Start with a native macOS vertical slice whose inputs and expected outputs can be inspected independently.

## Evidence matrix

| Source | Data we can use | Behavior to implement or measure | Confidence |
| --- | --- | --- | --- |
| [Ladybird](ladybird.md) | Generator and process boundaries | Separate host, engine and graphics ownership | 🟢 architecture, 🟡 Swift translation |
| [W3C Webref](webref.md) | Curated CSS, element and IDL fragments | Link partial interfaces, preserve unknown names | 🟢 |
| [HTML](html.md) | WHATWG entities | State transitions, insertion modes, tree recovery | 🟢 |
| [ECMA-262](ecma.md) | Grammar references and Test262 pilot | Parse and evaluate with host-defined bindings | 🟢 |
| [Script engine speed](js-engine-speed.md) | Cycles per benchmark section in eight engines | Object shapes, smaller objects, flat bytecode and full compile coverage, in that order | 🟢 measurements, 🟡 predicted gains |
| [Script library speed](js-library-speed.md) | Cycles of regular expressions, strings, dates, JSON, BigInt, arrays and collections next to QuickJS | Flat bytecode, texts and values read where they are and one buffer per result; the rest is object allocation and reference counts | 🟢 measurements |
| [JavaScript parser speed](js-parser-speed.md) | Page loads and parsing alone before and after | Numbered tokens and names; functions are checked first and get a syntax tree on their first call | 🟢 measurements |
| [Page load profile](page-load-profile.md) | Real-page & framework-app main-thread shares vs Chrome, hardware instructions, JS exec sub-breakdown | Fix quadratic CSS scan (#2396), JS parse/compile (#2231), lazy `ScriptBridge` interfaces (#2397); defer JIT (#1663) | 🟢 measurements |
| [Media benchmarks](media-benchmarks.md) | Web Audio, inline video, and WebRTC measurements vs Chrome with synthetic generated inputs | Fix `AudioBiquad` per-sample allocs (#2411), `setInterval` deadline drift (#2412), video frame/drop tracking (#2413), ICE connect delay (#2414), SCTP MTU fragmentation & drain (#2415); video call tracked by #1204/#1361 | 🟢 measurements |
| [Build wait](build-wait.md) | Build and test time in agent transcripts for two weeks, SwiftPM levers, prior art and techniques from five other languages | Meter every build, record its cost, share one build cache between worktrees; split the largest module | 🟢 measurements, 🟡 predicted gains |
| [CSS values](values.md) | Unit and color grammar | Resolve per element and containing block | 🟢 |
| [CSS Fonts](fonts.md), [Text](inline.md), [metrics](font-metrics.md), [coverage](text-coverage.md) and [individual glyphs](glyph-coverage.md) | Page font bytes, advances | Shape with CoreText and place lines in Swift | 🟡 raster parity |
| [Grid](grid.md), [Flex](flex.md), [inline baselines](vertical-layout.md), [Tables](table.md) | Track, item and cell constraints | Separate sizing and placement per formatting context | 🟢 algorithms, 🟡 coverage |
| [Metal](metal.md) and [repeated rendering](render-performance.md) | Display commands and textures | Device compositing, independent pixel readback | 🟢 API, 🟡 parity |
| [Backgrounds](gradients.md) and [borders](borders.md) | Box geometry and pixel samples | Position and tile layers before clipping | 🟡 paint parity |
| [DOM events](dom-events.md), [callbacks](script-callbacks.md), [cookies](cookie-policy.md) and [network performance](network-performance.md) | Dispatch and navigation policies | Keep target state in DOM and cookie state in Networking | 🟡 host integration |
| [Gopher](gopher.md) | Pinned RFC 1436, RFC 4266 and Gopher+ memo | Fetch over TCP, turn menus into documents, limit what a link can send | 🟢 protocol, 🟡 server practice |
| [Gemini](gemini.md) | Pinned protocol and gemtext 0.24.1 | Share the Gopher transport, remember server certificates, hide sensitive answers | 🟢 protocol, 🟡 macOS transport |
| [FTP and SFTP](file-servers.md) | RFC 959, 4217, 4251 to 4254 and the SFTP version 3 draft | Share the URL loading of HTTP, keep credentials behind a replaceable backend, show folders in a [native view](../design/file-views/README.md) | 🟢 protocol, 🟡 macOS transport |
| [Content blocking](content-blocking.md), [filter lists](filter-list-syntax.md) and [existing engines](content-blocking-engines.md) | Public filter lists, downloaded at run time | Check requests in the session, hide elements from a user cascade origin, update lists in the profile | 🟢 syntax and list measurements, 🟡 Swift engine cost |
| [WPT](wpt.md) | Upstream assertions and reftests | Track supported and skipped cases separately | 🟢 |
| [Chrome](chrome.md) | Versioned captures | Fixed viewport and assets, then live smoke | 🟢 capture, 🟡 live reproducibility |
| [Shell](shell.md) and its [design kit](../design/shell-kit) | Tokens, component metrics and window layouts | Keep the interface kit, tab model and profile store out of the engine | 🟢 plan, 🟡 title bar behaviour |

## Decisions

1. **Generate stable vocabulary.** [Webref](https://github.com/w3c/webref) provides names and relationships. [HTML entities](https://html.spec.whatwg.org/entities.json) supply actual decoding data. Keep checked outputs and input digests together. WebIDL describes an API surface. The [HTML parser](https://html.spec.whatwg.org/multipage/parsing.html), [CSS cascade](https://www.w3.org/TR/css-cascade-5/) and [ECMAScript evaluator](https://tc39.es/ecma262/) require reviewed algorithms. A generated case says nothing about behavioral support.
2. **Keep the DOM device independent.** The JavaScript interpreter exposes globals and accessors. Web binds these to document nodes. Layout consumes styles and nodes, then emits a display list using the [Graphics contract](../../Sources/Graphics/DisplayList.swift). Rendering has no DOM, parser or scripting dependency. The next isolation boundary is the content process.
3. **Test independent outputs.** A zero-tolerance Chrome image comparison, reduced layout tests, WPT and Test262 answer different questions. Pin environmental inputs and report pixel counts without rounding to a pass. Initial static SSR coverage leaves hydration, animations and interactions open. The live deployment changes independently of commits.
4. **Use OS primitives deliberately.** System HTTP and TLS, image codecs, font shaping, windows, and GPU access supply low-level services. Swift owns cookies, document interpretation, sizing, painting and the host bridge. CoreText and Chrome can differ in hinting, fallback and antialiasing. Keep both full screenshots and small isolated cases to distinguish positioning from raster differences.
