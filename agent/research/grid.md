# CSS Grid research report

## Overview 🟢

[CSS Grid Layout Module Level 2](https://www.w3.org/TR/css-grid-2/) defines a
two-dimensional grid that places items in tracks and cells. The first browser
milestone needs it because the captured target contains `display:grid`,
`grid-template-columns`, `minmax()`, `repeat()`, gaps and responsive templates.
The project currently targets the Level 1 layout surface. Subgrid remains a
recorded future capability.

## Glossary 🟢

| Specification term | Engine representation | Meaning |
| --- | --- | --- |
| Grid container | `Box` where `display == "grid"` | Formatting context owner |
| Grid item | a flow child `Box` | Box assigned to grid cells |
| Track | `GridTrack` | One row or column between two lines |
| Grid line | zero-based `Int` internally | Boundary between tracks |
| Explicit grid | parsed template tracks | Author-declared track collection |
| Implicit grid | appended fallback tracks | Tracks introduced by placement |
| Flexible track | `.flex(Double)` | `fr` distribution participant |

## Data model 🟢

```mermaid
classDiagram
  class Box
  class GridTrack
  class GridPlacement {
    columns: Range<Int>
    rows: Range<Int>
  }
  Box --> GridTrack : template tracks
  Box --> GridPlacement : item placement
  GridPlacement --> GridTrack : selects span
```

## Layout workflow 🟢

```mermaid
flowchart LR
  A[Computed styles] --> B[Parse template tracks]
  B --> C[Place explicit and automatic items]
  C --> D[Resolve fixed and intrinsic bases]
  D --> E[Distribute free space to fr tracks]
  E --> F[Lay out at cell width]
  F --> G[Resolve automatic row heights and align]
```

The implementation follows the sequencing in [Grid §12](https://www.w3.org/TR/css-grid-2/#layout-algorithm).
Track initialization and flexible expansion follow [§12.4 and §12.7](https://www.w3.org/TR/css-grid-2/#algo-init),
while automatic placement follows [§8.5](https://www.w3.org/TR/css-grid-2/#auto-placement-algo).

## Prototype scope 🟢

`Sources/Layout/Grid.swift` supports fixed lengths, percentages, `fr`,
`minmax()`, `fit-content()`, `repeat()`, automatic rows and columns, gaps,
named areas, numeric and spanning placement, `grid-auto-flow`, and item/content
alignment. Intrinsic track contributions use the engine's `intrinsic` hook and
reflow at final width before automatic rows resolve.

The track tokenizer deliberately recognizes adjacent completed function values.
This is needed for deployed minified CSS such as
`minmax(0,1fr)minmax(15rem,20rem)`, where whitespace is absent between two valid
track component values.

For the Grid defaults used by the target, `normal` content alignment stretches
automatic tracks after finite and flexible track sizing. This gives percentage
children their containing track width before `place-items:center` aligns them.
Track counts, spans, named-area dimensions and nested `repeat()` parsing are
bounded to keep malformed page input from creating unbounded work.

## Deliberate remaining work 🟡

The multi-phase spanning contribution rules, negative and named grid lines,
baseline alignment, masonry, and subgrid are not yet represented in the shared
box model. The implementation leaves a single distribution point for these
rules. This preserves deterministic layout while the first milestone focuses on
the target's observed Grid Level 1 usage.

## Sources

- [CSS Grid Layout Module Level 2](https://www.w3.org/TR/css-grid-2/)
- [Track sizing algorithm](https://www.w3.org/TR/css-grid-2/#algo-track-sizing)
- [Grid item placement algorithm](https://www.w3.org/TR/css-grid-2/#auto-placement-algo)
- [Grid alignment and gutters](https://www.w3.org/TR/css-grid-2/#alignment)
