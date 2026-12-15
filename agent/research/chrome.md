# helgesver.re Chrome target report

Captured 2026-12-15 on macOS with Chrome 159.0.8154.59. This report records
the baseline contract for the first visual milestone. It is evidence for the
test harness, rather than a claim that a live web page has a single immutable
pixel result.

## Overview 🟢

`https://helgesver.re/` returned a 39,326-byte Next.js document with build ID
`D69jeUIAiNHs7-Yd4nW5K`. Its initial server-rendered body selects
`theme-kde`. The page uses table layout, SVG, raster images, CSS gradients,
custom properties, `clamp()`, media queries, CSS animations, and a large
stylesheet. The target is deliberately broad enough to exercise parsing,
style cascade, table layout, replaced elements, font fallback, gradients and
painting.

The server response has Vercel caching and an ETag. Content and the Next.js
build can change independently of this repository.

## Capture evidence 🟢

The following command produced 1,440 × 1,200 RGB PNGs with an isolated Chrome
profile.

```sh
/Applications/Google\ Chrome.app/Contents/MacOS/Google\ Chrome \
  --headless=new --disable-gpu --hide-scrollbars --force-color-profile=srgb \
  --force-device-scale-factor=1 --window-size=1440,1200 \
  --user-data-dir=<fresh-directory> --virtual-time-budget=5000 \
  --screenshot=reference.png https://helgesver.re/
```

Three fresh runs had different PNG hashes. Comparing the first two found
11,125 changed pixels of 1,728,000, or 0.644%, with changes spanning the
viewport. Reusing a warmed profile did not stabilize the files. A baseline
test must therefore store a content-addressed fixture and use fixed font files
and deterministic time. It must never fetch the live page in CI.

## Assets and fonts 🟢

The document preconnects to Google Fonts and loads `IBM Plex Mono` in weights
400 and 700. Google returned TrueType resources in this capture. It also loads
`/terminal/fonts/ObelMono-VF.woff2`, `cartoon` through the Next image endpoint,
`/media/my-terminal/cover-640.webp`, and `/terminal/app-icon.png`.

The stylesheet is `/_next/static/css/b4183c86a765d451.css`, 181,965 bytes at
capture. It contains `@font-face`, `@keyframes`, gradients, transforms,
filters, `oklch()`, `color-mix()`, `clip-path`, viewport units, table styles,
and rules for many selectable themes. The initial body class was `theme-kde`.

## Dynamic behaviour 🟢

The document includes analytics resources from Ahrefs, Umami, and Google
Analytics. Its stylesheet contains continuous and event-driven animations,
including a ticker, cursor blink, 3-D tilt mode, matrix canvas, and effects
for interactive controls. The rendered DOM contains theme controls and a
server-provided article list whose dates and content will change.

The milestone fixture should block analytics and external network requests,
install local copies of every selected asset before navigation, use a fresh
cookie jar, force `prefers-reduced-motion: reduce`, freeze wall-clock and
monotonic time, seed randomness, and capture only after explicit font and
image readiness. It should capture one declared viewport, colour space,
scale factor, user-agent and locale.

## Typography and pixel parity 🟡

Visual identity depends on text shaping, font metrics, sub-pixel positioning,
glyph rasterisation and compositing. Blink's layout and raster decisions are
not fully specified by CSS. A pure Metal renderer can reach a useful strict
pixel test only after the fixture pins font bytes and the browser defines a
matching text-rendering profile. On macOS, CoreText is a platform facility
available for shaping and glyph access. The Graphics layer should retain glyph
positions as floating-point CSS pixels and Metal should composite a stable
atlas in sRGB.

An exact equality assertion is appropriate for a fixed local fixture on one
declared macOS version and renderer profile. It is not a sound assertion
against a changing network page or across OS releases. The product claim should
state this test contract explicitly.

## First vertical slice 🟢

1. Archive the selected HTML, CSS, scripts, image files and both font files
   under a versioned fixture manifest with URL, SHA-256, MIME type and license.
2. Make the snapshot runner accept a `file:` fixture URL, 1440 × 1200 viewport,
   1× scale, sRGB, fixed time and reduced motion.
3. Start with the static `theme-kde` homepage, blocking analytics and all
   interaction effects. Record one Chrome image as the golden output.
4. Compare the browser output in linear or sRGB bytes and emit a heatmap and
   structural statistics. Require zero differences only when the renderer
   profile is fully pinned.
5. Grow the fixture by capability. HTML tree and tables, CSS cascade and
   inherited custom properties, fixed-size image decoding, then typography,
   gradients and shadows.

## Sources 🟢

- [Chrome Headless documentation](https://developer.chrome.com/docs/chromium/headless)
- [Chrome DevTools Protocol Page domain](https://chromedevtools.github.io/devtools-protocol/tot/Page/)
- [CSS Font Loading Module Level 3](https://www.w3.org/TR/css-font-loading-3/)
- [CSS Color Module Level 4](https://www.w3.org/TR/css-color-4/)
- [CSS Animations Level 1](https://www.w3.org/TR/css-animations-1/)
- [the captured page](https://helgesver.re/)
