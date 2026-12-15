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

The current browser emits continuous solid rectangles for each input. The
focused fixture differs from Chrome at 612 of 12,100 pixels at 1× and 2,102 of
48,400 pixels at 2×. The mixed and rounded fixture differs at 1,899 of 22,000
pixels in the software renderer at 1× and 6,573 of 88,000 at 2×. Metal shows
the same missing pattern, within its existing edge-coverage variation.

## Cause

The CSS layer preserves `border-*-style`, and layout already makes `none` and
`hidden` zero-width. `Box.paintBorder` only reads width and color. It emits a
single `stroke` for uniform borders or four solid `fill` rectangles for mixed
edges, so every nonzero style paints as solid.

## Recommended bounded implementation

Keep the existing solid fast paths. Add a small pure-Graphics border segment
planner that accepts an edge's snapped rectangle, style, width, orientation and
backing scale. It returns paint rectangles with an optional corner radius.

1. Resolve all four styles in `Box.paintBorder` and skip `none` and `hidden`.
2. For `dotted`, produce square cells of one border-width with radius equal to
   half that width. For `dashed`, produce square-ended cells. Select a nominal
   device-space length and distribute the remaining space evenly across gaps so
   the two ends are symmetric. The exact nominal values are an implementation
   choice permitted by the specification.
3. Convert planned cells back to CSS pixels and emit existing `.fill` commands.
   Both software and Metal renderers already share `.fill` and rounded-rectangle
   coverage, so this avoids duplicate pattern algorithms or a renderer-specific
   branch.
4. Cap planned cells per edge and increase their device-space step when the cap
   is reached. Clip cell rectangles to their edge strip. This bounds work for
   untrusted dimensions while retaining a visible pattern.
5. Treat square corners as independent edge strips. For rounded corners, follow
   up with arc-aware placement and a common border-band clip. The standard does
   not prescribe the style transition between adjoining edges, so the initial
   implementation can define a stable paint order and test it structurally.

`double`, `groove`, `ridge`, `inset` and `outset` should remain separate work.
They need color derivation and nested border bands, whereas dotted and dashed
can reuse the current opaque fill path.

## Focused regression coverage

Use a single neutral case with independently styled horizontal and vertical borders. Check painted and unpainted pixels through the middle of each strip at two scales. Check that larger dots are rounded and that dashes have square ends. Avoid assertions about exact segment counts or paint command sequences.
