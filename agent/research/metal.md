# macOS Metal and typography research

## System overview

🟢 Metal is the appropriate macOS presentation and GPU rasterization API for a
native browser. It provides a command queue, command buffers, render-pass
encoders, textures, buffers, programmable shaders, and a drawable presented by
`CAMetalLayer`. It does not define CSS layout, painting order, font selection,
text shaping policy, scrolling, event dispatch, or image decoding. Those remain
browser-owned behavior.

The initial implementation should use AppKit for the process, window and input,
`CAMetalLayer` for presentation, Metal for compositing browser-generated display
items, CoreText/CoreGraphics only behind a clearly scoped macOS font backend,
and Network/Security system frameworks for TLS and requests. This satisfies a
pure Swift browser implementation while treating operating-system services as
platform services rather than embedded browser engines.

Sources: [Metal render passes](https://developer.apple.com/documentation/metal/render-passes), [Metal command structure](https://developer.apple.com/documentation/metal/setting-up-a-command-structure), [CAMetalLayer](https://developer.apple.com/documentation/quartzcore/cametallayer).

## Glossary

🟢

| Term | Generic concept | Browser use |
| --- | --- | --- |
| `MTLDevice` | GPU capability endpoint | Creates all Metal resources. |
| `MTLCommandQueue` | ordered GPU work submission | One renderer-owned queue per window initially. |
| `MTLCommandBuffer` | transaction of GPU work | Encodes each frame then presents its drawable. |
| render pass | drawing into one or more textures | Main compositing pass and optional off-screen layer passes. |
| `CAMetalLayer` drawable | displayable GPU texture | Terminal destination, acquired only when frame data is ready. |
| display list | immutable paint commands | Output of the browser paint phase, input to Metal lowering. |
| glyph run | glyph IDs with positions and font | Output of shaping, retained in the display list. |
| texture atlas | packed reusable texture | Caches glyph masks and decoded images. |
| premultiplied alpha | RGB already multiplied by alpha | Internal compositing representation, stated explicitly in all texture APIs. |

## Data and ownership boundaries

🟢 The following is the recommended one-way ownership graph. It keeps DOM,
layout, platform typography and GPU resources independently testable.

```mermaid
flowchart LR
  DOM[DOM and CSSOM] --> Style[Style resolution]
  Style --> Layout[Layout tree]
  Layout --> Paint[Paint order and display list]
  Font[Font backend] --> Paint
  Paint --> Lower[Metal display-list lowering]
  Lower --> Atlas[Image and glyph atlases]
  Atlas --> GPU[Metal renderer]
  GPU --> Surface[CAMetalLayer drawable]
```

The `BrowserRendering` module owns value-semantic public records such as
`DisplayList`, `DisplayItem`, `Paint`, `Clip`, `Transform`, `GlyphRun`, and
`ImageResourceID`. It must not import Metal, AppKit, CoreText, DOM, or JavaScript.
`MacFontBackend` converts the browser's fully specified font request and Unicode
text into an engine-owned `GlyphRun`. `MetalRenderer` consumes that stable
representation and owns `MTLTexture`, `MTLBuffer`, pipeline state, and caches.

This division makes deterministic unit snapshots possible. A display-list test
can run without a window or GPU. A Metal integration test can render a supplied
display list to an off-screen `MTLTexture`. An app test alone covers
`CAMetalLayer` presentation.

## Text and pixel-parity findings

🟢 Core Text is a supported low-level macOS text API. Apple documents its
character-to-glyph conversion, kerning, ligatures, fallback font cascading,
metrics and glyph data. Its objects are thread-safe at the font level while
layout objects must stay on one operation, queue or thread. That makes it a
useful **font shaping and measurement backend** behind an actor or serialized
worker. Sources: [Core Text](https://developer.apple.com/documentation/coretext),
[About Core Text](https://developer.apple.com/library/archive/documentation/StringsTextFonts/Conceptual/CoreText_Programming/Introduction/Introduction.html).

🟢 Chromium's published UI-text architecture says its macOS implementation uses
CoreText for shaping and fallback, then uses a common Skia drawing path. The
article applies directly to Chrome UI and is useful evidence that the platform
font stack matters on macOS. It does not establish Blink web-content internals,
so it cannot prove that CoreText plus a custom renderer will be pixel-identical
to Chrome. Source: [Chromium RenderText](https://www.chromium.org/developers/design-documents/rendertext/).

🟡 For `helgesver.re`, the highest-risk parity variable is text. Pixel output
also depends on the exact downloaded web fonts, font-loading timing, font
fallback, device scale factor, color space, anti-aliasing, CSS rounding,
line-breaking, image decode color management and each paint primitive's blend
mode. A same-machine fixed baseline makes this tractable. Bit-for-bit agreement
with an arbitrary Chrome/macOS pair cannot be promised merely by selecting
CoreText, because Chrome's raster and compositing decisions are independent.

**Recommendation.** Treat Chrome parity as an executable fixed-environment
acceptance contract:

1. Record Chrome version, macOS build, viewport in CSS pixels, backing scale,
   colour profile, device pixel ratio, font files and their SHA-256 values.
2. Capture a PNG reference only after the network is idle and document the
   capture command.
3. Render the same immutable test fixture into an off-screen Metal texture in
   sRGB, read it back, and compare raw RGBA pixels.
4. Fail the milestone test only at zero differing channels. During development,
   emit a heat-map PNG and max/mean channel error as diagnostics.
5. Re-baseline deliberately when the browser target or local font asset changes.

## Frame workflow

🟢 This follows Metal's documented command model, which encodes work before
committing it to the command queue.

```mermaid
sequenceDiagram
  participant Main as Browser state
  participant Paint as Paint worker
  participant R as Metal renderer
  participant L as CAMetalLayer
  Main->>Paint: immutable styled layout snapshot
  Paint->>R: immutable display list
  R->>R: update atlases and encode render pass
  R->>L: acquire drawable when ready
  R->>R: commit command buffer
  R->>L: present drawable
```

At first, retain a single renderer actor to serialize GPU resource mutation.
Allow parsing, script execution, style/layout and display-list construction to
run independently and hand snapshots to the renderer. Coalesce invalidations so
that a superseded list never queues an unnecessary frame. Acquire a drawable
late, because the system recycles drawables and premature acquisition can block
the pipeline. Source: [Metal command structure](https://developer.apple.com/documentation/metal/setting-up-a-command-structure).

## Suggested first renderer scope

🟢 These primitives cover the target site's likely first paint needs while
preserving a future-complete paint architecture:

| Display item | Metal implementation | Verification |
| --- | --- | --- |
| solid rectangle and rounded rectangle | instanced quad, fragment coverage | unit geometry plus off-screen snapshot |
| border | analytic fragment shader or tessellated path | corner/radius regression fixtures |
| text glyph run | alpha mask in atlas, exact glyph positions | font, kerning and baseline fixtures |
| image | decoded RGBA texture, explicit sRGB conversion | visual fixtures with known pixels |
| clip rectangle | scissor | nested clip unit test |
| rounded/path clip | stencil buffer | nested rounded clip snapshot |
| transform and opacity | per-item transform and premultiplied blend | composition-order snapshot |
| linear gradient | fragment interpolation | stop and color-space tests |

Do not merge CSS layout with CoreText frame layout. The engine must calculate
CSS inline formatting, whitespace, `letter-spacing`, `word-spacing`,
`text-transform`, bidi order and line boxes according to web specifications.
CoreText receives shaping runs and returns glyph placement and font metrics.
Its framesetter's own paragraph line breaking is useful only as a controlled
backend capability after browser-owned line-break decisions are made.

## Strengths and limitations

🟢 Strengths include a native Metal path, full control over browser paint order,
off-screen deterministic renderer tests, hardware compositing, macOS font
fallback and no WebKit/Chromium embedding.

🟡 CoreText's shaping and font fallback can materially reduce early text
implementation risk. It also makes results dependent on the host macOS font
database. Downloaded `@font-face` data and locked fixture fonts are essential
for stable tests.

🔴 Full CSS/SVG filter behavior, complex blend/isolation groups, color-font
formats, video, canvas, PDF, HDR and accessibility tree rendering require
separate design work. They must not be implied by the first-site milestone.

## Sources consulted

* https://developer.apple.com/documentation/metal/render-passes
* https://developer.apple.com/documentation/metal/setting-up-a-command-structure
* https://developer.apple.com/documentation/quartzcore/cametallayer
* https://developer.apple.com/documentation/coretext
* https://developer.apple.com/library/archive/documentation/StringsTextFonts/Conceptual/CoreText_Programming/Introduction/Introduction.html
* https://developer.apple.com/library/archive/documentation/StringsTextFonts/Conceptual/CoreText_Programming/LayoutOperations/LayoutOperations.html
* https://www.chromium.org/developers/design-documents/rendertext/
