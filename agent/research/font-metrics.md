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

To isolate the inline baseline, place a one-pixel-wide, zero-height inline block directly after a letter. Compare its top edge relative to the containing block and measure the block height. The initial matrix covered nine families, 19 sizes and four line heights. A second matrix added Courier and expanded the heights to `normal`, `1.2`, `120%`, `19.2px`, `22.4px`, `1.4`, `140%` and `40px`. The expanded matrix reproduced the measured heights and baselines in all 1,520 cases at each of 1× and 2×. Calculate in device pixels and return the result in CSS pixels.

- Round the ascent, descent and line gap separately at the backing scale.
- For the original macOS Times, Helvetica and Courier families, add 15% of rounded ascent plus descent, rounded to the nearest pixel, to the ascent. This [documented platform compatibility adjustment](https://chromium.googlesource.com/chromium/src/+/0aee4434a4dba42a42abaea9bfbc0cd196a63bc1/third_party/blink/renderer/platform/fonts/font_metrics.cc) compensates for different Mac and Windows metrics. The newer Times New Roman and Courier New faces use their own metrics.
- Round specified lengths and percentages to the nearest 1/64 device pixel. Truncate a unitless multiplier applied to the computed font size to the same grid. At 16px and 1×, `120%` gives 19.203125 and `1.2` gives 19.1875.
- For the [distribution of leading](https://drafts.csswg.org/css-inline-3/#inline-height), round the half above the text down to a whole device pixel. Leave the rest below. The inline block can extend the line when the requested height is particularly small.

The four initial samples now have their best alignment at zero displacement. Additional neutral lines containing inline flex children measure 16, 17.5 and 33px in both engines, including an empty child.

## Rasterization and parallel checks

The original software and Metal samples differed in 421 pixels toward the ends of lines. A fractional texture origin shifted the nearest sample for part of a row. Aligning the texture bounds to device pixels and keeping the fractional baseline inside the bitmap brought the two outputs into agreement. The shared fractional-text test exercises both 1× and 2× backing scales.

Repeated full tests also exposed parallel cold descriptor queries stalled in the macOS font service. Serializing the system descriptor call left page fonts and cached matches independent. Ten consecutive complete suite runs passed after this change.

Before the coverage sweep, Chrome still differed in 1,546 pixels across the four samples. The baseline comparison does not establish equivalent shaping, hinting or antialiasing in other fonts.

### Matching the capture scale

For a 2× comparison pass `--scale 2` to both `Snapshot` and the Chrome capture tool.
The tool sets the process scale and the emulated viewport scale together. The viewport
dimensions are in CSS pixels. Chrome's DOM snapshot bounds in this configuration are in
backing pixels. Divide them by the recorded scale before comparing with a CSS trace.

For [#879](https://github.com/HelgeSverre/browser/issues/879), a zero-height inline block
after the text in a 24px line gave these baseline offsets in CSS pixels. The Mac's
displays reported 1×. The 2× run used a forced 2× scale in headless Chrome.

| Font | 1× | 2× | 1× process with only the viewport emulated at 2× |
| --- | ---: | ---: | ---: |
| 13px Menlo | 16 | 16.5 | 16 |
| 19px Menlo | 19 | 18.5 | 19 |

Emulating only the viewport scales the already rounded baseline. The resulting shift
is one backing pixel in opposite directions for these two sizes. With the scales
matched, Browser and Chrome agree on baselines for both plain and span-wrapped text
at 13, 14, 16 and 19px in Menlo, Arial and Verdana.

## Glyph coverage sweep

A separate 220 × 112 CSS pixel probe draws `Hpxq0` in 17px regular system UI at integral and fractional origins, with light text on a dark background and under a clip. Capture it as above, setting both the emulated and forced device scale factors to the requested scale. Compare the sum of the absolute differences in each RGB channel. At 1× the original error was 133,533. Enabling subpixel positioning and disabling subpixel quantization and smoothing reduced it to 65,298.

### Distinguishing layout and paint

Use four independent lines with the same foreground and background, a 20px line height and the tops below. Sweep the text origin vertically in quarter-pixel increments, keeping x fractional. For this face, the inline baseline above is 16 CSS pixels from the top at 1× and 16.5 at 2×. The best raster origins are the nearest device pixel to that baseline, with ties rounded toward increasing y.

| CSS top | Best y at 1× in CSS pixels | Best y at 2× in CSS pixels |
| ---: | ---: | ---: |
| 7.25 | 23 | 24 |
| 32.50 | 49 | 49 |
| 58.75 | 75 | 75.5 |
| 84.00 | 100 | 100.5 |

Every uncropped line in the sweep had the same residual error at its best origin, 5,274 at 1× and 20,430 at 2×. The half-pixel shift from the layout calculation matters even before painting. A change in display scale can therefore require fresh layout even if the CSS viewport stays the same.

For the original mixed probe, software and Metal now produce identical pixels. Against Chrome the 1× image differs in 867 of 24,640 pixels with a total RGB error of 19,689. The 2× image differs in 1,900 of 98,560 pixels with a total error of 75,213. The residual coverage differences need separate investigation.
