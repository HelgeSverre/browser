# Responsive geometry diagnostic (#98)

Captured from the archived post-inline-alignment source (`728580c2`, which contains
`351b025f`). Comparisons use the pinned 390 × 844, 1024 × 768, and 1280 × 900
viewports and their matching Chrome DOM snapshots in `agent/output/responsive98/results/`.

| Viewport | Chrome document height | Snapshot document height | First material divergence |
| --- | ---: | ---: | --- |
| 1280 × 900 | 2402.671875 | 2402.671875 | None found in the inspected geometry. |
| 1024 × 768 | 2451.96875 | 2575.984375 | A grid item with `grid-column: 1 / -1` is only one track wide (305.34375 instead of 962.5625), raising its height by 124.015625. |
| 390 × 844 | 4335.453125 | 4773.484375 | A nested table with `display: block` lays its cells as block children instead of retaining an inner table formatting context. The first affected row starts at y=1379.234375. |

## Isolated evidence

`results/grid-span.html` is a neutral two-column grid. Chrome places the final
item at `(0, 30, 370, 20)`. Snapshot gives it `(0, 30, 200, 20)`. The grid
placement parser deliberately defers negative lines, so its `-1` endpoint is
discarded and the span defaults to one track.

`results/block-table-table-cells.html` is a neutral nested table whose outer
cell and inner table are blockified. Chrome retains a 90/280 horizontal cell
pair (36 px high). Snapshot stacks the cells (90 px then 370 px), also 36 px
overall in the minimal case. The same rule compounds across content in the
mobile capture. The direct-child-only control (`child-combinator-table.html`)
does retain the pair, so selector matching is not the cause.

## Follow-up

1. [#104](https://github.com/HelgeSverre/browser/issues/104) covers `Layout/Grid.swift`. Resolve negative line references against the
   explicit grid before placement. Add one focused layout test for `1 / -1`
   spanning all explicit tracks (the existing positive `span 2` test does not
   cover this).
2. [#105](https://github.com/HelgeSverre/browser/issues/105) covers CSS anonymous table box construction. Reproduce the cell pair under a block parent, including ordinary CSS table rows, with a self-authored example.

Both issues use small neutral examples. The full site captures and comparison traces stay local.
