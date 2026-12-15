# Inline flex baseline from the first item

## Reproduction

The first accumulated height discrepancy in the table trace is a line of inline flex content. This reduced input triggers it at viewport widths of both 85 and 210 CSS pixels.

```html
<!doctype html>
<style>
body { margin: 0; font: 12px/1.6 Verdana }
span { display: inline-flex; align-items: center }
.top { vertical-align: top }
</style>
<div><span><svg width=12 height=12></svg>abc</span></div>
<div><span class=top><svg width=12 height=12></svg>abc</span></div>
```

Compare the containing divs in a Chrome 159 DOM snapshot and the browser's `Snapshot --trace` output.

| Measurement in CSS pixels | Chrome | Browser before the change |
| --- | ---: | ---: |
| Flex box height in both rows | 19.1875 | 19.1875 |
| First SVG top edge | 3.59375 | 3.59375 |
| First div height | 20.78125 | 19.1875 |
| Second div height | 19.1875 | 19.1875 |

The second row begins 1.59375px too early. Using text alone or baseline alignment also removes the difference in the reduced case. Changing the font changes the amount of expansion.

## Interpretation

[CSS Flexbox §8.5](https://www.w3.org/TR/css-flexbox-1/#flex-baselines) defines the generated baseline when no item participates in baseline alignment. The first item here is an SVG. It has no text baseline, so one must be synthesized at its edge after cross-axis placement. The existing recursive text search skips the SVG and finds the later text. The SVG bottom lies 15.59375px below the container top while the surrounding text uses a 14px baseline. The extra ascent changes the line box. Top alignment bypasses that calculation.

Preserve the generated or synthesized flex baseline for the surrounding inline context. Compare following block positions with both alignments using a generic input. Then remeasure the full document since this accounts for only part of its height discrepancy.
