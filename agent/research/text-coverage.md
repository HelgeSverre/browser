# Neutral text coverage sweep

Issue #66 separates the remaining glyph-mask differences from text geometry.
It uses a local 480 × 180 CSS-pixel fixture containing regular system UI,
Times and Menlo text (`Hpxq0 AV`), horizontal origins at `.00`, `.25`, `.50`
and `.75` CSS pixels, black-on-white and white-on-black pairs, and a tracked
monospace line. Chrome was captured with an isolated CDP profile at 1× and 2×.
The fixture is neutral and independent of any web page.

The current renderer and Chrome both produce grayscale masks. Every pixel in each image has equal red, green and blue components. For each matching black/white system
UI pair, the channel values complement exactly (`light + dark == 255`) after
excluding the fractional element-background edge. This holds at both scales.
Changing the bitmap from device RGB to sRGB did not change a single direct
Core Graphics result. These measurements rule out an LCD-subpixel channel or
transfer-function mismatch in this capture mode.

## Direct Core Text comparison

The direct sweep recreates every neutral cell, compares RGB absolute error to
Chrome, and searches a common horizontal adjustment in 1/16 CSS-pixel steps.
It uses the scale-aware font metrics and baseline snapping established in
`font-metrics.md`. The table reports the lowest total absolute channel error for each path.

| Path or setting | 1× error | 2× error | Best x adjustment |
| --- | ---: | ---: | ---: |
| `CTLineDraw`, position on, quantization off, smoothing off | 151,914 | 447,672 | 0.0000 |
| `CTRunDraw` for each run, same settings | 151,914 | 447,672 | 0.0000 |
| `CTLineDraw`, quantization on | 418,854 | 1,723,236 | 0.1250 / 0.1875 |
| `CTLineDraw`, position off | 754,887 | 1,886,388 | 0.5000 / 0.2500 |
| `CTLineDraw`, smoothing on | 924,123 | 2,644,233 | -0.2500 / 0.0000 |
| `showGlyphs` after extracting the runs | 2,875,215 | 11,458,812 | -0.5000 |

`CTLineDraw` and `CTRunDraw` have identical output, so changing to runs cannot
reduce coverage differences. Extracting and drawing glyphs loses the text
path's positioning/rasterization behavior and is substantially worse. The current combination gives the lowest error at both scales.

The individual system-UI sweeps independently selected `+0.0000` horizontal
adjustment for all four fractional origins at both scales. Their direct errors
were tightly grouped (8,847–9,135 at 1× and 29,583–29,586 at 2×). There is no
evidence for a global or phase-specific x offset.

For context, the integrated renderer's neutral image differs from Chrome by
332,532 RGB units at 1× and 1,464,447 at 2×. At 1× the system, Times and Menlo
subtotals are 72,096, 236,100 and 24,336. At 2× they are 297,876, 1,087,059
and 79,512. This variation by size and family warrants separate mask and hinting measurements. These numbers alone cannot isolate a specific rasterization algorithm.

## Conclusion

Keep `CTLineDraw` with subpixel positions enabled, subpixel quantization and
font smoothing disabled. The sweep found no improvement from an x offset, gamma adjustment, alternate color space or different Core Text drawing call. The next useful comparison is the coverage of individual glyphs with known advances and positions.
