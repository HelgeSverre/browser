# Layout Atlas

Compare the same local HTML in Chrome and Browser on one Mac. Install Google Chrome in `/Applications` and use an Xcode that builds `Snapshot` (tested with Xcode 26.6). No website captures, package downloads or web server are required. Run from the repository root:

```sh
agent/layout-atlas F06 G04       # Nested flex sizing and auto-repeat boundaries
agent/layout-atlas               # Every page, including generated combinations
open agent/output/layout-atlas/index.html
```

Exit **0** means no unapproved differences, **3** means differences to inspect, **1** means the comparison failed. A strict run currently finds differences. Only trust a report after a completed run. The last successful comparison replaces `index.html` and `results.json`, even for a subset. The HTML includes the images and works offline. Expand a strip to switch between both captures at 1:1 and inspect the amplified diff and box coordinates. The overview trims blank space; every comparison includes the full strip.

## Check for regressions

1. Run the relevant pages on the unchanged engine. Review the differences. Preserve a copy of the results outside the next run's output files, for example `cp agent/output/layout-atlas/results.json agent/output/before.json`.
2. After the change, run `agent/layout-atlas --baseline agent/output/before.json F06 G04` with the same selection, or omit IDs for two full runs. Review the **Unapproved** filter. Fixed strips pass. A remaining difference counts as known only when both captures have identical normalized RGBA pixels to their respective baselines and the shifted rectangles are unchanged. An improvement short of a match still needs review. If Atlas rejects an older fingerprint format, rerun the unchanged engine with the current Atlas to recreate the baseline.
3. Use `--refresh` to recapture Chrome when checking repeatability or after changing installed fonts. Browser always renders again. The cache key covers the expanded page, including the CSS and bundled font, viewport, Chrome and OS versions, and Chrome capture tool. A changed environment or page invalidates baseline comparison. For an edited fixture compare both engine revisions against the same new input. Keep results local.

`agent/capture-chrome-cdp.swift` captures at 1× in sRGB. The runner uses Snapshot's software renderer and `PixelTest.PixelDifference` for exact RGBA. It compares Snapshot's `--trace-client-rects` to Chrome's `getBoundingClientRect()` after layout at scroll position zero. The capture saves these as `clientRects` in `chrome.json`. The separate CDP layout snapshot can round the edges of transformed boxes. A strip differs if any pixel differs or a measured edge moves by at least 1/64 CSS px. The reported Δ is the largest edge shift. Pixels alone can miss clipped overflow. A pixel-only result can mean text wrapping within the same box, glyph rasterization, rounding or paint. Inspect the two images before assigning a cause. This measures element boxes, not every glyph or line fragment. Chrome is a comparison target, not the specification.

## Find or extend a case

| IDs | Coverage |
| --- | --- |
| F01–F06 | Growth, shrink, basis, box sizing, automatic minima, nested intrinsic sizing |
| F07–F12 | Wrapping, free space, stretch, line distribution, direction, columns |
| G01–G06 | Fixed/fractional tracks, intrinsic widths, limits, repetition, grid lines, implicit tracks |
| G07–G12 | Placement, names, item alignment, track alignment, stacking, axes and subgrid |
| T01–T08 | Baselines, breaks, whitespace, spacing, justification, indents, ellipsis, line clamps, scripts, writing modes, decorations, backgrounds clipped to text and list markers |
| T09 | Font features, small capitals, face matching, synthetic slant and weight |
| T10 | Default styles of text elements, rules and tables, and font size keywords |
| M01–M10 | Toolbars, cards, panes, forms, images, clipped rails, fixed boxes, table groups and spans, sticky boxes and backdrop filters at 390, 1024 and 1280px |
| PF, PG | Deterministic pairwise flex and grid inputs in `agent/atlas/Permutations.swift` |
| PW, PM, PR | Three-way wrap thresholds, automatic minima and empty track collapse |

Open any authored HTML file directly, or use the expanded `agent/output/layout-atlas/<ID>-<width>/page.html` to reproduce exactly. The same directory holds `chrome.json`, `browser.trace` and the three PNGs. Example: `F06-640.2` is the second strip in F06 at 640px. `p2_3_span` is its third measured descendant in source order.

- Start from a sibling HTML file. Use a unique family letter plus two digits, a descriptive suffix and a plain `<title>`. Keep the exact stylesheet link. Each `<section title="…">` is an independent 144px strip with 16px padding and clipped overflow. Keep the outer frame unchanged. Use a normal block wrapper and put the layout under test inside it. Check the smallest width for unintended clipping.
- Use lowercase static markup. The runner inserts class probes into `section`, `div`, `b`, `span`, `label`, `input` and `img`. Reserve classes for it. Avoid hidden probe elements and multi-fragment inline spans. A short span around a word can expose a changed line position. Keep scripts, external resources and report labels out of the page.
- Use empty `b` boxes for geometry. `common.css` assigns the six light tab-group hues from `Sources/Interface/Tokens/Hue.swift` by source order. For text, use the pinned [Ahem](../acid/PROVENANCE.md) for deterministic advances, or Menlo and system fallback for realistic shaping. Include an asymmetric control and test one pixel below, at and above a threshold before adding more combinations.
- Include `<meta name="show-scrollbars">` on a dedicated scrollbar page to keep Chrome from suppressing both custom scrollbars and their gutters. Other fixtures hide scrollbars for stable captures.
- Keep stable IDs and append specimens rather than reordering. Add a generator axis only if it exposes a distinct interaction. Keep extracted regressions in the owning Swift tests independent of the atlas.
