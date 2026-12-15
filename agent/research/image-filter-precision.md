# Image filter precision experiment

These measurements predate the [integrated sampler](image-sampling.md).

## Purpose

Determine whether the remaining downscale error arises from mip selection,
output rounding, or bilinear interpolation weight precision. This experiment
uses an unrelated generated image and a temporary Chrome profile. It does not
read or modify renderer code.

## Method

Two generated premultiplied-alpha PNGs were captured with the bundled DevTools
utility in a new temporary Chrome profile:

| Fixture | Source dimensions | CSS destination | CSS position |
| --- | ---: | ---: | --- |
| odd | 257 × 193 | 107.5 × 80.5 | 11.25, 13.75 |
| even | 256 × 192 | 107.5 × 80.5 | 145.5, 13.25 |

The source has smooth red and green gradients, alternating blue bands, and a
four-pixel alpha edge. The screenshot composites each image over a fixed opaque
blue-grey background. Metrics use the 108 × 81 rounded destination and exclude
two edge pixels on every side so fractional element coverage does not dominate
an integer-only resize API.

The local candidates were independent copies. They used a floor-selected 2×
mip level, direct bilinear sampling, or a ceiling-selected mip level. Final
channels were rounded or truncated. Fixed-point candidates truncate bilinear
fractions to `floor(fraction × 16) / 16` and
`floor(fraction × 256) / 256`.

## Generated fixture results

| Candidate | Odd source differing pixels | Odd MAE | Even source differing pixels | Even MAE |
| --- | ---: | ---: | ---: | ---: |
| Core Graphics high | 8,008 | 2.8001 | 8,003 | 3.2440 |
| Core Graphics medium | 7,903 | 2.4966 | 8,008 | 3.1996 |
| Initial mipmap path | 7,870 | 2.8026 | 8,008 | 3.2502 |
| Floor mip, float weights, truncate channels | 7,702 | 2.2859 | 7,852 | 2.7204 |
| Floor mip, 4-bit truncated weights, truncate channels | 7,683 | 2.2938 | 7,756 | 2.5749 |
| Floor mip, 8-bit truncated weights, truncate channels | 7,719 | 2.2841 | 7,843 | 2.7074 |
| Direct bilinear | 7,898 | 2.9061 | 8,008 | 3.5491 |

The odd source favours exact or 8-bit weights narrowly. The even source favours
four-bit weights. The fractional CSS bounds prevent exact equality because the
integer-only cached resize is composed at a fractional destination later.

## Cross-check against the pinned crop

The same variants were compared with the existing aligned 640 × 640 to 269 ×
269 reference crop, excluding the top-left label overlay.

| Candidate | Differing pixels | Mean absolute RGBA error |
| --- | ---: | ---: |
| Current mipmap path | 39,494 | 0.41319 |
| Floor mip, float weights, round channels | 38,656 | 0.36691 |
| Floor mip, float weights, truncate channels | 19,260 | 0.17745 |
| Floor mip, 8-bit truncated weights, truncate channels | 19,122 | 0.17128 |
| Floor mip, 4-bit truncated weights, truncate channels | 16,176 | 0.08308 |
| Direct bilinear | 37,713 | 0.86731 |

## Findings

Reducing through a mip level is consistently better than direct bilinear
sampling for the substantial reductions under test.

Channel truncation after the final bilinear stage materially improves both
the pinned image and the unrelated captures.

Four-bit truncated fractions are the closest candidate for the pinned crop
and even source. Exact or eight-bit fractions remain marginally better for the
odd source. This points to source-dimension-aware odd mip generation and
fractional destination compositing as the remaining variables.

## Recommendation

For cached integral downscales, use floor-selected mip reduction, truncate the
final channels, and test a four-bit truncated final bilinear fraction. Preserve
a source-dimension-aware odd mip path. Do not encode fixture dimensions,
positions, colours, or crop data in production. Continue to use the normal GPU
path for final fractional placement and edge coverage.
