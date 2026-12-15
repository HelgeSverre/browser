# CSS table layout research

## Overview 🟢

CSS 2.2 defines a row-primary table model. A table has rows, cells, optional
row groups, columns and captions. Columns are derived from cells when they are
not declared. The [CSS table model](https://www.w3.org/TR/CSS22/tables.html)
maps the familiar HTML elements to `display` values and defines the wrapper,
table box, spacing and border models. The [HTML table processing model](https://html.spec.whatwg.org/multipage/tables.html#processing-model)
forms a non-overlapping grid from `rowspan` and `colspan`.

## Glossary 🟢

| Term | Meaning in Browser |
| --- | --- |
| table wrapper | The outer box carrying the table's margins and captions. |
| table grid | Rows and columns formed by cells and their spans. |
| fixed layout | Uses table and column widths, then first-row cell widths. |
| automatic layout | Measures all cells before choosing column widths. |
| border spacing | Space between cells in the separated-border model. |

## Data model 🟢

```mermaid
flowchart TD
  T[table] --> G[ordered rows]
  G --> R[row]
  R --> C[cell]
  C --> S[colspan and rowspan]
  T --> K[declared columns]
  K --> W[column width hints]
```

`Table.swift` forms a slot grid from rows, preserves row-group ordering and
uses attributes as presentational width and spacing hints. It deliberately
keeps accessibility header association in DOM rather than layout.

## Algorithm and decisions 🟢

The fixed algorithm is normative. Column elements have priority, then width
hints from first-row cells, then remaining available width is distributed
equally. CSS 2.2 says automatic layout is UA-defined, while documenting a
two-pass interoperable approach. This implementation measures content in a
first pass, applies CSS and legacy width minimums, expands columns for spanning
cells, then distributes available remaining width. It handles `colspan`,
`rowspan`, `colgroup`, `cellpadding`, `cellspacing`, `border-spacing`, and
`width` attributes.

## Limitations 🟡

Collapsed-border conflict resolution, baseline alignment and the complete CSS
Tables Level 3 min/max-content algorithm remain later milestones. The target
homepage uses legacy presentational tables with `cellpadding`, `cellspacing`,
column widths and simple spans. Those are covered now.

## Sources

- [CSS 2.2 section 17](https://www.w3.org/TR/CSS22/tables.html)
- [Fixed table layout](https://www.w3.org/TR/CSS22/tables.html#fixed-table-layout)
- [Automatic table layout](https://www.w3.org/TR/CSS22/tables.html#auto-table-layout)
- [HTML table processing model](https://html.spec.whatwg.org/multipage/tables.html#processing-model)
