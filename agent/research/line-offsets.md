# Inline ancestor alignment contribution

## Finding

The first remaining document-height delta is a nested table row whose line box is
too short by `0.703125` CSS px. In `Sources/Layout/Inline.swift`,
`Engine.inline` flattens a non-atomic inline
ancestor, so its `vertical-align` and line-height contribution disappear before
`InlineLineAccumulator` computes the line box.

The SVG size is correct. `middle` on the enclosing inline contributes a
different line box than `middle` on the SVG itself. Keep the two alignments
independent.

## Current trace boundary

At 1280 CSS px, the trace has identical geometry through the preceding main and
sidebar cells. The first divergence is the nested table inside the footer row.

| Boundary | Reference | Current Snapshot | Delta |
| --- | ---: | ---: | ---: |
| Nested table row height | 20.203125 | 19.5 | -0.703125 |
| Following table top | 2377.171875 | 2376.46875 | -0.703125 |
| Document height | 2402.671875 | 2401.96875 | -0.703125 |

The row contains ordinary text and a 14 px SVG inside an inline element with
`vertical-align: middle`. The computed size on the nested table cell is 13 px,
with a unitless `line-height: 1.5`. The outer cell uses a smaller font.

## Independent reduced reproduction

The following neutral input is saved only as ignored diagnostic material under
`agent/output/height85/ancestor-middle-{85,210}.html`.

```html
<!doctype html>
<style>
  body { margin: 0; font: 13px/1.5 Verdana, Geneva, sans-serif }
  table { border-spacing: 0; width: 100% }
  td { padding: 0 }
  .middle { vertical-align: middle }
</style>
<table><tr><td>abc <span class=middle><svg width=14 height=14></svg></span></td></tr></table>
```

Commands run at each width (`85` and `210`):

```sh
agent/output/chrome-cdp agent/output/height85/ancestor-middle-W.html \
  agent/output/height85/chrome-ancestor-W.png \
  agent/output/height85/chrome-ancestor-W.json W 120
.build/debug/Snapshot agent/output/height85/ancestor-middle-W.html \
  agent/output/height85/snapshot-ancestor-W.png W 120 --trace
```

| Width | Chrome table/row height | Snapshot table/row height | Delta |
| ---: | ---: | ---: | ---: |
| 85 | 20.203125 | 19.5 | -0.703125 |
| 210 | 20.203125 | 19.5 | -0.703125 |

Chrome places the SVG at `y=0.703125`. Snapshot places it at `y=0`. The
inline `span` has no independent box in Snapshot's line accumulator, which
matches the loss of its alignment contribution.

As a control, placing `vertical-align: middle` directly on the SVG produces a
19.5 px row in both engines, with the SVG near `y=3.453125`. The existing
atomic-middle path is therefore already correct for that distinct rule.

## Standard and suggested implementation

[CSS 2.2 §10.8](https://www.w3.org/TR/CSS22/visudet.html#propdef-vertical-align)
requires each inline-level box to participate in line-height calculation before
vertical alignment, and sets the line box to the union of the aligned boxes.
For `middle`, the aligned box midpoint is the parent baseline plus half the
parent x-height. The same section distinguishes an inline's line-height box
from a replaced child's margin box.

Model non-atomic inline ancestors as alignment contexts during the inline-tree
walk. An item representing an ancestor needs its own line-height strut,
`vertical-align`, and aligned descendant bounds. Use that resulting subtree
extent when updating the containing line's ascent/descent and when positioning
the descendant atomic box. Do not flatten descendants through an ancestor whose
alignment metrics differ from the containing line. Keep the existing direct
atomic `middle` path as a separate case.

The reduced `span` case isolates the line height and SVG offset at two widths.
The control changes only which element receives the alignment.
