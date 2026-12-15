# Border-style research (#74)

## Standard requirements

CSS Backgrounds and Borders Level 3 defines `dotted` as a series of round dots
and `dashed` as a series of square-ended dashes. It deliberately leaves dash
length and spacing to the implementation, while encouraging spacing that makes
corners symmetrical. Border styles follow rounded-corner curves. Adjacent-style
transition details are intentionally under-specified.

Sources

- [CSS Backgrounds and Borders 3, border styles](https://www.w3.org/TR/css-backgrounds-3/#border-style)
- [CSS Backgrounds and Borders 3, rounded corners](https://www.w3.org/TR/css-backgrounds-3/#border-radius)

## Reproduction

Use a 110 × 110 viewport with a white body and zero body margins. Place five empty blocks, each 101px wide by 17px high with border-box sizing and margins of 4px vertically and 2px horizontally. Apply only a top border. Use 1px dotted, 1px dashed, 4px dotted, 4px dashed and 4px dashed respectively. Set the last box to 29px wide. Render at 1× and 2×, keeping the same CSS viewport. Check a row through the center of each band. An extra sample covers mixed sides and rounded corners.

Chrome 159 at 1× paints the 1px dotted top edge as alternating painted and
empty device pixels. Its 4px dotted edge contains round anti-aliased dots with
empty gaps. The 4px dashed edge contains square-ended segments and gaps. The
101px and 29px examples use different final spacing, supporting the standard's
intent that a renderer distributes the pattern over each edge rather than
hardcoding a global phase.

Before #76 the browser emitted continuous solid rectangles for each input. The
focused fixture differs from Chrome at 612 of 12,100 pixels at 1× and 2,102 of
48,400 pixels at 2×. The mixed and rounded fixture differs at 1,899 of 22,000
pixels in the software renderer at 1× and 6,573 of 88,000 at 2×. Metal shows
the same missing pattern, within its existing edge-coverage variation.

## Cause

The cascade preserved the style of each side. Painting previously considered only widths and colors, which turned all nonzero edges into solid bands.

## Implementation and measurements

[CSS Values 4](https://www.w3.org/TR/css-values-4/#snap-a-length-as-a-border-width) defines device-space snapping of nonzero widths. Layout resolves each edge in backing pixels and keeps thin visible lines at least one device pixel wide.

Layout calculates visible segments arithmetically. It sends existing fill commands with rounded or square corners to both renderers. Thin dots keep a regular pitch with whole-pixel gaps. Larger dots spread remaining space between the end caps. Short dashes may shrink to keep both ends painted. The solid stroke path remains shared and unchanged for uniform solid edges.

On the five-edge sample 274 software pixels and 260 Metal pixels differed at 1×, down from 612. At 2× those counts were 510 and 499, down from 2,102. A separate 98-case sample covered seven lengths, seven widths and both patterns. Its mean absolute channel error stayed under 0.38 at 1× and 0.30 at 2× on both renderers.

A rounded outer clip is only an approximation for patterned corners. Following the arcs, joining dissimilar sides without overdraw and painting the relief and double styles remain open.

## Focused regression coverage

Use a single neutral case with independently styled horizontal and vertical borders. Check painted and unpainted pixels through the middle of each strip at two scales. Check that larger dots are rounded and that dashes have square ends. Avoid assertions about exact segment counts or paint command sequences.
