# CSS inline-layout research

## Overview 🟢

The browser implements the subset of the [CSS Text Level 3 processing
model](https://www.w3.org/TR/css-text-3/) and [CSS Inline Layout Level
3](https://www.w3.org/TR/css-inline-3/) needed by the first rendering target.
CSS Text defines the ordering of text transformation, whitespace processing,
wrapping, alignment, and spacing. CSS Inline defines line boxes and the
block-axis alignment of inline-level content. The target page relies heavily on
ordinary inline text, explicit line breaks, `white-space`, `letter-spacing`,
icons, and inline links.

## Glossary 🟢

| Specification term | Browser model |
| --- | --- |
| inline formatting context | `Engine.inline` invocation for a block container |
| inline box | a flattened `Box` whose display is `inline` |
| atomic inline | image or `inline-block`, laid out as an indivisible item |
| line box | one accumulated run with a shared baseline and used height |
| segment break | a newline processed according to `white-space` |
| soft wrap opportunity | an inter-word boundary where a line may be broken |

## Data model 🟢

```mermaid
flowchart LR
 DOM[DOM text / elements] --> Boxes[Styled Boxes]
 Boxes --> Flatten[inline item stream]
 Flatten --> Lines[line accumulator]
 Lines --> Commands[DisplayList text / image commands]
 Lines --> Frames[box frames]
```

Each item preserves its `Box`, so its font, foreground color, letter spacing,
whitespace mode and link ancestor remain available until painting. The display
list remains separate from DOM and layout state.

## Processing workflow 🟢

1. Flatten descendants while keeping atomic inline boxes whole.
2. Apply CSS whitespace collapsing or preservation before line breaking.
3. Measure with Core Text using the computed `CTFont` and tracking.
4. Break at forced segment breaks, spaces and the Unicode line breaking
   opportunities that `word-break`, `line-break` and `hyphens` leave
   (`LineBreaks.swift`). Without one, `overflow-wrap` allows breaks between
   characters.
5. Position each run at a common baseline and append immutable draw commands.

## Strengths and limitations 🟡

Core Text gives native shaping and metrics on macOS. The first implementation
covers left/center/right alignment, normal/pre/pre-wrap/no-wrap whitespace,
tracking, text transform, overflow wrapping and atomic inline images. Bidirectional
reordering, automatic hyphenation, justification, ruby, initial letters and
vertical writing are deliberately tracked for later conformance work. WPT CSS text and css-inline directories are the source
of future regression cases.

## Sources

* [CSS Text Module Level 3](https://www.w3.org/TR/css-text-3/)
* [CSS Inline Layout Module Level 3](https://www.w3.org/TR/css-inline-3/)
* [CSS Text Module Level 4](https://www.w3.org/TR/css-text-4/)
