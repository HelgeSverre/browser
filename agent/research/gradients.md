# Background geometry and gradient sampling

## Positioning and clipping

The [background positioning area](https://www.w3.org/TR/css-backgrounds-3/#background-origin) defaults to the padding box. The [painting area](https://www.w3.org/TR/css-backgrounds-3/#background-clip) defaults to the border box. The color uses the bottom layer's clip. Shorter lists of layer properties cycle to match the image count.

Compare a 129 × 73 box with a transparent 5px border against the same box without a border. Draw a sharp horizontal gradient with a stop 21px from the start. In Chrome the transition moved by 5px. A second example adds 9px of padding and uses the content box for both positioning and clipping. The earlier renderer used the border box for all three cases.

Use the independently snapped edges of the positioning and painting boxes. A control with fractional coordinates and no border got worse when we kept the positioning area fractional. Snapping in device pixels restored alignment at 1× and reduced average 2× channel error in the bordered scene from 1.77 to 0.047. Resolve the stops themselves with the full precision of their CSS values.

## Radial gradients

[CSS Images](https://www.w3.org/TR/css-images-3/#radial-gradients) defines the default as an ellipse extending to the farthest corner. Start with the horizontal and vertical distances to the chosen sides. For a corner, multiply both radii by √2 so the corner lies on the ellipse. Use the horizontal radius to resolve percentage stops and scale the vertical displacement by the ratio of the radii before measuring distance.

For a 143 × 71 box with a center at 23% 68%, compare a default radial gradient, an explicit farthest-corner ellipse and an explicit circle. Chrome agreed on the first two. After the change, the maximum difference across all three samples was one intensity level per channel.

## Repetition

[CSS Backgrounds](https://www.w3.org/TR/css-backgrounds-3/#background-repeat) determines image placement independently of repeating stops within one gradient. With `round`, two 3px tiles fit a 5px positioning area by becoming 2.5px wide. Use a red-to-blue discontinuity at 50%. Chrome's middle pixel is an even blend across the seam, RGB(128, 0, 128).

The independent software and Metal samplers emulate an integral texture grid over the fractional period and interpolate across the wrap boundary. In `space` mode the uncovered part of an edge texel stays transparent. Both paths evaluate only visible output and avoid enumerating extremely small tiles.

A separate six-box check covered explicit offsets, percentages, axis-specific repeats, multiple layers, ellipse radii and both repeat modes. It used 93 × 43 border boxes with a 3px transparent border, 6px padding and 55% hard stops. Both renderers matched all 120,000 Chrome pixels at 2×. At 1×, 72 of 30,000 pixels differed by one channel level. Rounded corners need separate measurements. Whole-page comparisons remain in the acceptance suite.

## Fractional translations

[CSS Transforms](https://www.w3.org/TR/css-transforms-1/#transform-rendering) applies transforms after layout. The [individual translate property](https://www.w3.org/TR/css-transforms-2/#individual-transforms) supplies offsets relative to the reference box. Keep those offsets separate from layout coordinates through descendants. The exact pixel snapping and sampling decisions below come from independent Chrome captures.

Compare a box at a fractional left against a box placed at the same location via translation. Use a repeating circular gradient with hard stops to see whether its center moves. At 1× Chrome snaps the untransformed box edge to a pixel, then applies the translation at full precision. The link rectangle retains its unsnapped position. The much smaller paint check uses a single two-pixel red and blue gradient translated by three quarters of a pixel. On white the leading pixel is one quarter red and the trailing pixel is three quarters blue. A second identical clip squares the coverage. A tiled gradient can incorrectly sample the opposite end beyond an outer edge.

In the 160 × 410 comparison the mean absolute channel error fell from 2.35 to below 0.004 at 1× and from 1.92 to 0.013 or less at 2× in both renderers. At 2× the two translated variants differed by at most one channel level. The untranslated control still differed at 29 hard-stop samples. This measures a flat translation. It does not establish support for arbitrary transform matrices, transformed containing blocks or three-dimensional rendering.
