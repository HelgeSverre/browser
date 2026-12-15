# Downscaled image sampling research

## Objective

Evaluate a generic pure-Swift downscaler for the pinned `cover-640.webp`
fixture, rendered as a 269 × 269 CSS-pixel image at `(38, 70)`, against the
pinned Chrome screenshot. The goal is to improve pixel parity without adding a
site-specific rendering path.

## Sources

The [CSS Images Level 3 specification](https://www.w3.org/TR/css-images-3/#the-image-rendering)
defines `image-rendering: auto` as user-agent dependent. It permits
nearest-neighbor, bilinear, or higher-quality filtering, so it provides no
single required browser result.

[Skia's documented filter-quality mapping](https://chromium.googlesource.com/skia/%2B/681287eb67f13e12fbcca96e956dea77c2661583/site/user/api/SkImage_Reference.md)
states that medium quality uses bilinear filtering and mipmaps on reduction.
Chromium's [sampling-options migration](https://chromium.googlesource.com/chromium/src.git/%2B/a2a7e93a214987cae2da1007c2d69806b3f76de5)
maps medium quality to linear filtering with nearest mip levels. This makes a
box-filtered mip chain followed by bilinear sampling a defensible deterministic
approximation for the target.

## Implementation

`ImageSampling` decodes an image into premultiplied sRGB bytes. It uses
successive half-size levels while both next dimensions are still at least
the requested size. An odd axis includes both outer edges with a 1:2:1
kernel. The final bilinear filter samples pixel centers using four fractional
bits on each axis. It discards rather than rounds low channel bits at each
stage. A four-lane UInt16 vector safely holds the maximum sum of 65,280.

The horizontal coordinate steps across each scanline using a single
inverse scale. Each row maps its center independently. This reflects
[scanline sampling](https://github.com/google/skia/blob/main/src/core/SkBitmapProcState_matrixProcs.cpp)
and is one implementation choice for CSS auto filtering. See the earlier
[precision experiment](image-filter-precision.md) for comparisons using
fractional placement.

Source and destination reductions are limited to 16,777,216 pixels. A
32 MiB per-renderer cache holds at most 32 recently used resources keyed by
the retained image identity and reduced dimensions. The software painter
uses a per-paint cache. Metal uploads normalized RGBA bytes directly and
reuses textures across frames. Software constructs a CGImage only when
necessary. Equal-size draws and enlargements keep native sampling.

## Measurements

Chrome 159, sRGB, 1×. The image-only region excludes the small overlay and
covers 69,225 pixels. Channel error is mean absolute error on a 0–255
RGBA scale. All comparisons use exact channel equality.

| Candidate | Different pixels in image-only region | Mean channel error |
| --- | ---: | ---: |
| Core Graphics high interpolation | 38,093 | 0.84214 |
| Initial floating-point mip filter | 39,494 | 0.41318 |
| Truncated levels and four-bit weights | 106 | 0.00125 |
| Scanline sampling, software and Metal | 0 | 0 |

The complete desktop comparison still differed at 146,784 software and
148,343 Metal pixels out of 1,152,000 at this checkpoint. Matching one
image region does not establish whole-page parity.

## Independent checks

A separate generated gallery used eight opaque PNGs with alternating
bands and channel ramps, each at nine integral destination sizes. The four-bit
filter with independent double coordinates differed in 31,703 of 284,205
image pixels, with mean channel error 1.741. Scanline sampling reduced this
to 30,370 and 1.728. For the seven even sources, differing pixels fell from
4,752 to 3,419. The remaining 26,951 differences come from the odd source.
Odd-size mip filtering and fractional destination coverage remain open.

The regression suite uses tiny synthetic inputs for even and odd
premultiplied samples, between-texel interpolation, memory-bounded reuse
and dimension overflow. Whole-page and gallery data stay outside unit tests.
