# Historic Acid compatibility fixtures

These fixtures are diagnostic compatibility probes. They are useful for
finding large classes of parser, cascade, layout and paint defects. They do
not certify conformance to any web specification.

## Acid2

`acid2/test.html`, `reference.html` and `reference.png` are pinned copies from
the Web Platform Tests Acid directory at revision
`7950d0a36080a72e2a4398f55f8d33a8e39fd503`. That directory records that its
Acid2 copy was based on the historic `acidtests.org` page after maintenance
ceased. The original published page is
`https://acid2.acidtests.org/` and the contemporary guided tour is
`https://www.webstandards.org/action/acid2/guide/`.

The reference PNG is the 168 by 168 face. In the default Acid2 viewport it is
anchored at x 72 and y 108 after navigation to `#top` at 800 × 600 CSS pixels.
The test harness compares that exact region. The page intentionally contains invalid CSS and malformed
HTML. It needs data URLs, CSS parsing recovery, floats, fixed and absolute
positioning, generated content, table layout, paint order, clipping,
background positioning and the inline box model.

## Acid1

`acid1/test.xht` and `reference.png` are the historic CSS1 display, box,
float and clear test and its image from the same WPT revision. The source page
is the W3C CSS1 test suite. The illustration includes a browser window frame.
The comparison uses its 525 × 429 content rectangle beginning at (6, 72)
and renders the test at the same viewport size. The expected image depends on
Verdana and native form control metrics.

## Acid3

The original WPT page runs in the Swift engine at 800 × 600 CSS pixels.
An offline transport accepts only pinned files at the test origin and applies
the upstream header overrides. The harness advances document timers under
task and time limits. It records the numbered messages used by WPT, checks
them against the visible score and waits for the page to remove `reftest-wait`.
An interrupted run cannot count as a completed score. Virtual time does not
measure animation smoothness.

The visual reference is `reference.sub.html` rendered with its own background
image and text. The test score and the fraction of equal pixels are separate
measurements. The saved `acid3.json` includes the run state, per-test results,
failure messages and browser diagnostics.

## Licenses and use

`LICENSE.md` is the 3-Clause BSD license distributed with the pinned WPT
revision. WPT carries Acid2 and Acid3 for browser-vendor convenience and
explicitly cautions against using them for certification. The W3C CSS test
suite also publishes tests for software development under a 3-Clause BSD
license. Preserve the source and digest records in `PROVENANCE.md` when
refreshing the fixtures.

## Compare

Run `just acid` to open the report in Preview. It includes a difference mask
and the change in mismatched pixels since the last saved run on this computer.
The raw full-resolution PNGs and unmodified channel deltas remain available in
`agent/output/acid/`.

Run `swift test --filter AcidTests` for integrity checks, fragment alignment
and regression limits. Use `BROWSER_WRITE_ACID=1` to save the same artifacts
without opening Preview. `BROWSER_STRICT_ACID=1 swift test --filter AcidTests`
requires zero differing RGBA pixels on Acid1 and Acid3 and a clean 100/100 on Acid3.
Acid2 may differ by one level per channel. Its reference truncates blended colors,
while Core Graphics rounds them to the nearest level.
Regression limits guard progress and do not count as a full pass.
