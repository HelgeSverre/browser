# Individual glyph coverage

Issue #80 follows the earlier neutral mask sweep with one glyph per sample.
The purpose is to distinguish text-mask coverage from font selection and
placement. It does not use page layout or page-specific reference geometry.

## Method

The local harness in `agent/output/glyphs80/` contains only `p` (and a system
UI `H` control), repeated at CSS x origins `.00`, `.25`, `.50`, and `.75`.
Each origin appears once on light and once on dark backgrounds. Chrome's CDP
capture and the existing Snapshot binary were compared at 1× and 2×. Bounds,
per-sample absolute coverage error, and the best integer-pixel translation
were measured. The latter prevents a coverage conclusion from hiding a simple
placement error.

## Controls

The following rendered with zero differing pixels at both scales and both
contrasting colors.

| Face/path | Glyphs | Fractional origins | CPU | Metal |
| --- | --- | --- | --- | --- |
| `system-ui` | `p`, `H` | all four | exact | exact |
| `serif` | `p` | all four | exact | n/a |
| `sans-serif` | `p` | all four | exact | n/a |
| `monospace` | `p` | all four | exact | n/a |
| `system-ui` in an overflow clip | `p` | all four | exact | exact |

This rules out an inherent Core Text coverage, fractional-origin, clipping, or
Metal-texture discrepancy for these controlled inputs. There is no translation
to apply. Every sample's best shift is `(0, 0)`.

## Page-font result

Two local page faces were first referenced through paths outside the document
directory. Snapshot reported `Resource load failure`. Both faces fell back,
producing substantial apparent glyph differences (for the variable WOFF2
face: 676 changed pixels / 1.75875 channel MAE at 1× and 1,680 / 1.38867 at
2×). The strict file-resource policy intentionally resolves symlinks and
permits only regular files beneath the page directory, so those references are
not valid local test input.

The identical font bytes were then made available beneath the local document
directory and captured again.

| Page font format | 1× | 2× | Finding |
| --- | --- | --- | --- |
| Static TrueType | 57 changed pixels, max channel delta 1 (dark text only) | 170, max delta 1 (dark text only) | Light text masks and all positions exact with negligible color-rounding residue. |
| Variable WOFF2 | 0 changed pixels | 0 changed pixels | Exact at every position and both colors. |

All nonzero TrueType pixels are one-channel-unit dark-background rounding
differences. Their bounds and the light-background masks are exact. The
variable WOFF2 control is fully exact, including the `wght` range at CSS weight
400.

## Conclusion

There is no evidence for a glyph-rasterizer or position fix from this issue.
The prior custom-font mismatch came from a failed font request. Keep the current Core Text and
Metal paths. Local visual fixtures that exercise `@font-face` must place their
font bytes below the document directory or use an HTTP fixture origin. Keep the file-resource boundary intact. Future font investigations should first run Snapshot diagnostics and
separate resource-load failures from rendering deltas.
