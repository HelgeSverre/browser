# Repeated Metal text rendering

## Workload

A local Swift harness builds a 512 by 512 CSS-pixel display list with 120
opaque Helvetica text draws in a grid. It reuses one `MetalRenderer` at 1×.
Each sample measures 16 frames after a warm-up frame. One workload repeats
five labels across 24 rows. The second has 120 distinct labels with shorter
text. Five samples per implementation ran in debug builds on the same Apple
Silicon host. The timing harness stays under ignored `agent/output/render-perf/`.

| Text workload | Before in ms | Cached in ms | Median change |
| --- | --- | --- | --- |
| Five repeated strings | 95, 96, 96, 96, 94 | 18, 17, 15, 16, 16 | 96 → 16 ms |
| 120 distinct strings | 73, 72, 74, 76, 76 | 16, 16, 16, 16, 16 | 74 → 16 ms |

Frame bytes matched the warm-up hash in each sample. Across builds the
repeated workload had FNV-1a hash `14597427562431759653` and the distinct
workload had `7242741439457313007`. These synthetic timings cover redraws
with a warm cache. They exclude page loading and layout.

## Change

Previously the compositor measured, rasterized and uploaded each text run on
every frame. It now stores the Metal texture and its bounds relative to the
integral device-pixel origin. Fractional origins stay in the key with the
text, color, tracking, scale and identity of the retained Core Text font.
Scrolling by a whole device pixel only changes where the texture is drawn.
Clip rectangles are applied when drawing and remain independent of the cache.

The same bounded least-recently-used cache implementation serves image and
text resources. Each compositor can retain up to 512 text runs with a 32 MiB
budget for Metal allocations and UTF-8 key bytes. Font and dictionary overhead
are additional. Images keep their own budget and 32-entry limit. An oversized
entry is drawn once and left uncached. Metal command buffers retain resources
through completion.

## Verification

The fractional text coverage test reuses one renderer across frames at both
backing scales, varying position, string, ink and letter spacing independently.
Each frame is compared with software output. The complete pinned desktop image
before and after this change was also identical in each rendering mode.
The existing image budget test exercises reuse and eviction.
