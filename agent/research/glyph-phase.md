# Dense fractional text phases

Issue #92 tests continuous text runs only. It excludes inline boundaries,
wrapping, line height, and page-specific inputs so that an observed difference
can be attributed to horizontal glyph raster phase.

## Method

The ignored `agent/output/phase92/` fixtures place the same black text at
origins `20 + n/16` CSS px for `n = 0…15`, one row per phase. They contain an
isolated `H`, an isolated `p`, and a continuous `Hpxq0 AV` run. The latter has
ordinary mixed glyphs, a space, and a kerning opportunity without any markup
boundary. A locally available variable WOFF2 face is also tested from beneath
the fixture directory, avoiding the file-resource failure identified in #80.

Chrome CDP and the existing Snapshot binary were captured at 1× and 2×.
Per-row RGB error, ink centroid, changed-pixel bounds, and the lowest error
after every whole-device-pixel translation from -2 through +2 were recorded.
Small Swift probes independently read Chrome text-box geometry and Core Text
advances.

## Geometry and advances preserve the requested phase

Chrome's text boxes retain all input positions. At 1× the system run begins at
`20.00000`, `20.06250`, …, `20.93750`; at 2× those become physical positions
`40.00000`, `40.12500`, …, `41.87500`. Its width is invariant across all
sixteen rows (75.31250 px at 1× and 150.60938 physical px at 2×). The variable
run behaves the same way, with invariant widths 81.60938 and 163.20312.

The independent Core Text advances are 75.3046875 CSS px for the system run
and 81.6 CSS px for the variable run. The small Chrome display-list rounding
difference is constant across phase, so neither implementation has a
cumulative advance or placement discontinuity in this probe.

For the full runs, no whole-device-pixel translation improves the pixel error
at any phase. Ink-centroid deltas are within 0.036 CSS px at 1× and 0.018 at
2× for the system run, and within 0.033 and 0.018 for the variable run. This
rules out a missing integer placement adjustment.

## Isolated glyphs reveal a device-phase grid difference

For system `H` and `p`, and for variable-face `p`, Snapshot and Chrome are
exactly equal at the positions in the table below.

| Backing scale | Exact CSS phases |
| --- | --- |
| 1× | `.00`, `.25`, `.50`, `.75` |
| 2× | `.00`, `.125`, `.25`, `.375`, `.50`, `.625`, `.75`, `.875` |

At intermediate phases the glyph remains in the same device-pixel bounds, but
its coverage changes. At 1×, `H` differs by 1,968–4,086 RGB units and `p` by
1,752–3,630; at 2× the intermediate rows differ by about 7,524–8,145 and
7,524–8,085 respectively. The best whole-pixel translation remains zero.

Cross-row comparisons establish the phase direction. At 1× Chrome's isolated
glyph at `.0625` has the same mask as Snapshot at `.00`, while Chrome `.125`
has the same mask as Snapshot `.25`; the pattern repeats in quarter-pixel
cells. At 2×, Chrome `.0625` has the same mask as Snapshot `.125`, then the
same pattern repeats in eighth-CSS-pixel cells. In these isolated-glyph
captures, Chrome uses a quarter *backing-pixel* phase grid with upward ties,
while Core Text in the current renderer preserves the finer input phase. This
rounding occurs at rasterization. The CSS geometry stays fractional.

## A continuous run cannot be fixed by snapping its origin

The system `Hpxq0 AV` run is deliberately different from a single glyph. With
the original continuous positions, Chrome versus Snapshot has 6,100 differing
pixels / 0.34358 channel MAE at 1× and 12,038 / 0.17657 at 2×. CPU and Metal
are byte-for-byte identical to each other.

As a falsification control, the Snapshot fixture was given the isolated-glyph
grid-rounded origins: nearest quarter CSS px at 1× and nearest eighth CSS px
at 2×. This did not produce parity. The 1× MAE increases to 0.34837; the 2×
MAE increases to 0.24254, with individual 2× rows rising from roughly 24–28k
RGB error to 43–44k. The variable continuous run shows the same nonzero,
phase-dependent coverage pattern, and Metal follows the CPU result exactly.

The controls indicate that glyphs in a continuous shaped run reach
rasterization with their own fractional positions from accumulated advances.
Rounding just the run origin changes every glyph's phase together and cannot
make those per-glyph phases agree with Chrome.

## Conclusion

Preserve fractional layout origins and shaped advances. A global x offset,
whole-pixel translation or run-origin phase snap fails the dense control.
The CPU and Metal paths share the same Core Text raster, so a fix belongs in
the shared text rasterization step.

For the zero-difference milestone, test a per-glyph backing-pixel phase policy
on shaped runs. Include both the isolated control and mixed text at both
scales. Confirm that fallback fonts and combining marks keep their placement.
Measure page-level impact separately with the full comparison harness.
