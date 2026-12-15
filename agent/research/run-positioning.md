# Horizontal text-run positioning

Issue #87 isolates multi-glyph horizontal positioning from the single-glyph
coverage work in #80 and from the vertical layout work in #85. All inputs are
local, neutral, 240 × 80 CSS-pixel documents with one 48 px Times line.

## Method

Each probe was captured with the existing local Chrome CDP tool and Snapshot
binary at 1× and 2×. The same command was run for a contiguous text node and
for equivalent adjacent same-style `span` elements. Chrome's DOM snapshot
provided the inline text-box advances. Direct Core Text measurements provided
the advances used by the current per-item path.

The contiguous `AVAV` control is close but not fully coverage-identical to
Chrome at this large serif size (478 differing pixels / 0.1469 channel MAE at
1×, 983 / 0.1302 at 2×). As a control, every
boundary result below also compares Snapshot to its own contiguous version, so
the horizontal result is not attributed to that separate mask residue.

## Same-format boundaries incorrectly break shaping

Chrome renders contiguous `AVAV` and
`<span>A</span><span>V</span><span>A</span><span>V</span>` identically at
both scales. Its 1× text boxes occupy `[0, 31.578125]`, `[31.578125,
28.484375]`, `[60.0625, 28.484375]`, and `[88.546875, 31.578125]`, for a
120.09375 px total advance. It therefore preserves the `AV` kerning pairs
across the style-neutral boundaries.

Snapshot paints every text node as a separate Core Text line. The extra advance is the same in both direct measurements.

| Input at 48 px | One shaped run | Four independently shaped items | Extra advance |
| --- | ---: | ---: | ---: |
| `AVAV` | 120.09375 | 138.65625 | 18.5625 px |
| `AVAV`, `letter-spacing: 4px` | 136.09375 | 154.65625 | 18.5625 px |

Snapshot's split version differs from its own contiguous control by 1,785
pixels / 12.08375 channel MAE at 1× and 6,216 / 12.09586 at 2×. Its direct
difference from Chrome is 1,787 / 12.08348 at 1× and 6,214 / 12.08917 at 2×.
The control isolates a large change in run placement.

With `letter-spacing` on a single run, Chrome's tracked advance is
136.09375 px, exactly 16 px wider than its untracked four-character run, and
the browser's contiguous tracked rendering has the same small coverage control
residue. However, Chrome's contiguous and split tracked renderings are again
pixel-identical, while Snapshot's split tracked version differs from its own
contiguous version by 1,794 pixels at 1× and 6,234 at 2×. Tracking is
additional to kerning and preserves shaping across neutral boundaries.

Ligatures show the same rule. Core Text shapes contiguous `office` to five
glyphs with 109.2890625 px advance. Splitting inside the `fi` pair as
`<span>off</span><span>ice</span>` produces two independent three-glyph runs
with 55.125 + 55.9453125 px advances. Chrome's contiguous and split images are
pixel-identical at both scales. Snapshot's split image differs from its own
contiguous control by 782 pixels at 1× and 2,479 at 2× (and from Chrome by 782
and 2,485 respectively). A split outside the `fi` pair (`of` / `fice`) is a
useful negative control. Both engines match their contiguous form because the
remaining `fi` stays in one run.

CSS Text Level 3 requires shaping not to be broken across an inline-box
boundary when there is no effective glyph-affecting formatting change. It
requires a break for a nonzero inline-axis margin, border, or padding,
non-initial `vertical-align`, and bidi-isolation boundaries. It also says
tracking is additional to kerning and belongs between typographic character
units, with no extra space at a line edge. See [§7.2–§7.3](https://www.w3.org/TR/css-text-3/#letter-spacing-property).

## Word spacing is unimplemented

For `A A A` with `word-spacing: 12px`, Chrome's 1× text box advances
141.5 px. The normal Core Text run used by Snapshot is 117.4921875 px. The
24.0078125 px delta is the expected two word separators times 12 px, subject
to device quantization. Snapshot's image differs by 1,216 pixels / 8.25898
channel MAE at 1× and 4,226 / 8.25324 at 2×.

`word-spacing` is recognized by the stylesheet but is not resolved into `Box`
state and is not applied by `Engine.textWidth`, `InlineLineAccumulator.measure`,
or `attributedText`. CSS Text specifies it as extra spacing at word separators
after white-space processing. See
[§7.1](https://www.w3.org/TR/css-text-3/#word-spacing-property).

## Owning boundary and recommendation

`InlineLineAccumulator` currently creates one `InlineItem.text` per text node
or whitespace piece. It measures each with a separate `CTLine` and emits one
display-list text command per item. This is the immediate owner of both
cross-boundary failures.

Introduce a shaped-line stage that groups adjacent compatible text fragments
before measuring, wrapping, and painting. Preserve source-fragment ranges for
links, decorations, hit testing, and color, but feed their combined string and
font-affecting attributes to one shaping operation. The grouping must stop at
the CSS-required shaping boundaries above and at a real font, direction,
language, feature, or effective glyph-format change. Color and text decoration
alone should retain shaping continuity. Use the resulting run/glyph advances
to place fragment paint and interaction ranges.

Add a separately resolved word-spacing value after this run model exists. For
the current collapsed-space representation, the minimal behavioral seam is to
add its amount to each surviving word-separator advance after whitespace
processing, while the general implementation should classify separators and
avoid adding space to zero-advance separators. Do not compensate with
site-specific offsets or disable kerning/ligatures globally.

The ignored reproductions, captures, Core Text advance probe, and DOM-snapshot
reader are under `agent/output/run87/`. No product or test files changed.
