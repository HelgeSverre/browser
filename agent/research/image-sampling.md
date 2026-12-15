# Downscaled image sampling research

## Objective

Evaluate a generic pure-Swift downscaler for the pinned `cover-640.webp`
fixture, rendered as a 269 × 269 CSS-pixel image at `(38, 70)`, against the
pinned Chrome screenshot. The goal is to improve pixel parity without adding a
site-specific rendering path.

## Sources

🟢 The [CSS Images Level 3 specification](https://www.w3.org/TR/css-images-3/#the-image-rendering)
defines `image-rendering: auto` as user-agent dependent. It permits
nearest-neighbor, bilinear, or higher-quality filtering, so it provides no
single required browser result.

🟢 [Skia's documented filter-quality mapping](https://chromium.googlesource.com/skia/%2B/681287eb67f13e12fbcca96e956dea77c2661583/site/user/api/SkImage_Reference.md)
states that medium quality uses bilinear filtering and mipmaps on reduction.
Chromium's [sampling-options migration](https://chromium.googlesource.com/chromium/src.git/%2B/a2a7e93a214987cae2da1007c2d69806b3f76de5)
maps medium quality to linear filtering with nearest mip levels. This makes a
box-filtered mip chain followed by bilinear sampling a defensible deterministic
approximation for the target.

## Implementation

🟢 `ImageSampling.resize` decodes a source image into premultiplied sRGB RGBA,
creates successive 2× box-filtered levels while both next dimensions remain no
smaller than the destination, then applies bilinear sampling from the final
level. Interpolation remains premultiplied to avoid transparent-edge fringes.

The algorithm bounds source and destination images at 16,777,216 pixels. It
holds only the current and next mip level plus the destination, and has no
global cache. Callers should cache a resized image resource by source identity
and target dimensions, instead of invoking it per frame.

## Measurement

Inputs used the pinned fixture and reference:

* Source `assets/media/my-terminal/cover-640.webp`, 640 × 640
* Reference `reference/chrome-159.0.8154.59-macos15-arm64.png`
* Chrome crop 269 × 269 at `(38, 70)`
* The `HLG-TTY-001` label at the crop's upper-left remains in the reference and
  is excluded in the image-only column because it is not part of the WebP.

| Candidate | Differing pixels, full crop | MAE, full RGBA | Differing pixels, image-only | MAE, image-only RGBA |
| --- | ---: | ---: | ---: | ---: |
| Core Graphics high interpolation | 68,079 | 15.6712 | 65,694 | 16.1438 |
| Pure Swift mipmap plus bilinear | 40,236 | 0.5556 | 39,494 | 0.4132 |

The exact-difference count cannot reach zero from sampling alone because the
reference includes the overlaid label and compositing edges. The 97.4 percent
reduction in image-only mean absolute error shows that the generic sampler is a
meaningful improvement.

## Synthetic verification

🟢 Focused XCTest coverage verifies top-left row order, exact 2× averaged
premultiplied pixels, transparent-edge handling, deterministic 640 → 269
reduction, and oversized-destination rejection. The 2 × 2 synthetic source
reduces to the expected `[128, 128, 128, 255]` opaque average, and a single
opaque red texel plus three transparent texels reduces to `[64, 0, 0, 64]`.

| Synthetic reference | Exact differing pixels | Mean absolute RGBA error |
| --- | ---: | ---: |
| Four opaque primary/white texels, 2 × 2 → 1 × 1 | 0 | 0 |
| One opaque red plus three transparent texels, 2 × 2 → 1 × 1 | 0 | 0 |

These are analytic references for a premultiplied 2× box mip level. They
exercise both colour averaging and alpha correctness without relying on a
platform-specific renderer.

## Integration recommendation

Adopt this utility when an image is substantially downscaled and cache the
result in the renderer's image-resource layer. Keep direct native texture
sampling for equal-size and enlarged images. The utility intentionally has no
homepage coordinates, fixture data, or Chrome-specific branch.
