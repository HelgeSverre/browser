# Neutral font metrics probe

## Purpose

Separate text shaping and baseline placement from page geometry while comparing
the native browser implementation with a fresh, pinned Chrome capture. The
probe is intentionally independent of any website fixture. It uses four
absolute-positioned, black-on-white samples in a 320 × 160 CSS pixel viewport.

| Sample | CSS | Text |
| --- | --- | --- |
| regular system UI | `font: 400 17px system-ui` | `Hpxq AV 0` |
| bold system UI | `font: 700 17px system-ui` | `Hpxq AV 0` |
| serif | `font: 400 19px Times` | `Hpxq AV 0` |
| tracked monospace | `font: 400 15px Menlo; letter-spacing: .25px` | `Hpxq AV 0` |

The `font` declarations intentionally follow an inherited `line-height: 1`.
This isolates the CSS shorthand reset rule from unrelated block positioning.
The probes used local HTML and the desktop Chrome build recorded in the pinned visual fixtures.

## Capture procedure

Chrome was captured using [the development capture tool](../capture-chrome-cdp.swift) with a new temporary
profile, local-file navigation, networking blocked, sRGB, scale 1, no
scrollbars, light scheme and reduced motion. Browser images came from the same
local HTML through both `SoftwareRenderer` and `MetalRenderer`.

Chrome's DOM snapshot reported these text advances and line-box heights.

| Sample | Chrome advance | Chrome line box |
| --- | ---: | ---: |
| regular system UI | 79.65625 | 20 |
| bold system UI | 84.359375 | 20 |
| serif | 84.84375 | 22 |
| tracked monospace | 83.53125 | 18 |

CoreText through `FontBook` measured 79.65430, 84.34424, 84.84131 and
83.52686 CSS pixels respectively. The largest absolute difference is 0.01514
CSS pixels. Font selection and shaped advance are therefore not responsible for
the visible placement gap.

## Line metrics and fallback

The first four samples had vertical errors of one or two pixels. The [CSS Fonts shorthand](https://drafts.csswg.org/css-fonts-4/#font-prop) resets omitted properties, including line height. Applying that rule exposed independent differences in rounding and in metrics supplied by legacy macOS fonts.

To isolate the inline baseline, place a one-pixel-wide, zero-height inline block directly after a letter. Compare its top edge relative to the containing block and measure the block height. The initial matrix covered nine families, 19 sizes and four line heights. A second matrix added Courier and expanded the heights to `normal`, `1.2`, `120%`, `19.2px`, `22.4px`, `1.4`, `140%` and `40px`. The measured advances and baselines agreed with the following calculations in all 684 and 1,520 cases respectively.

- Round the ascent, descent and line gap separately at CSS scale.
- For the original macOS Times, Helvetica and Courier families, add 15% of rounded ascent plus descent, rounded to the nearest pixel, to the ascent. This [documented platform compatibility adjustment](https://chromium.googlesource.com/chromium/src/+/0aee4434a4dba42a42abaea9bfbc0cd196a63bc1/third_party/blink/renderer/platform/fonts/font_metrics.cc) compensates for different Mac and Windows metrics. The newer Times New Roman and Courier New faces use their own metrics.
- Round specified lengths and percentages to the nearest 1/64 CSS pixel. Truncate a unitless multiplier applied to the computed font size to the same grid. At 16px, `120%` gives 19.203125 and `1.2` gives 19.1875.
- For the [distribution of leading](https://drafts.csswg.org/css-inline-3/#inline-height), round the half above the text down to a whole CSS pixel. Leave the rest below. The inline block can extend the line when the requested height is particularly small.

The four initial samples now have their best alignment at zero displacement. Additional neutral lines containing inline flex children measure 16, 17.5 and 33px in both engines, including an empty child.

## Rasterization and parallel checks

The original software and Metal samples differed in 421 pixels toward the ends of lines. A fractional texture origin shifted the nearest sample for part of a row. Aligning the texture bounds to device pixels and keeping the fractional baseline inside the bitmap brought the two outputs into agreement. The shared fractional-text test exercises both 1× and 2× backing scales.

Repeated full tests also exposed parallel cold descriptor queries stalled in the macOS font service. Serializing the system descriptor call left page fonts and cached matches independent. Ten consecutive complete suite runs passed after this change.

Chrome still differs in 1,546 pixels across the four samples. The baseline comparison does not establish equivalent shaping, hinting or antialiasing in other fonts.
