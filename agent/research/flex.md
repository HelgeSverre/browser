# Flexbox research report

## Overview 🟢

[CSS Flexible Box Layout Level 1](https://www.w3.org/TR/css-flexbox-1/) defines
one-dimensional layout. A flex formatting context orders in-flow children into
lines, resolves each line’s main sizes, then aligns those lines and items in the
cross axis. The homepage uses it for navigation, button groups, badges, and the
release component.

## Glossary 🟢

| Specification term | Engine representation |
| --- | --- |
| flex container | `Box` whose `display` is `flex` or `inline-flex` |
| flex item | in-flow child `Box` |
| flex base size | `Item.base` before free-space resolution |
| hypothetical main size | base clamped by min/max main size |
| flex line | `[Item]` after wrapping |
| main/cross axis | `row` x/y and `column` y/x, adjusted for reverse |

## Data model 🟢

```mermaid
flowchart LR
  Box --> Line
  Line --> Item
  Item --> FlexBasis
  Item --> GrowShrink
  Line --> MainDistribution
  Line --> CrossAlignment
```

The implementation reads CSS values from a cascaded `Box.style`, calls the
shared layout engine for each child at its resolved dimensions, then assigns
frames relative to the container content origin.

## Algorithm and workflow 🟢

1. Exclude out-of-flow boxes and sort items by stable `order`.
2. Resolve `flex-basis`, then the hypothetical main size with min/max limits.
3. Form lines against the available main size when wrapping.
4. For each line, distribute positive free space by grow factor or negative
   free space by scaled shrink factor. Freeze items that clamp to min/max and
   repeat.
5. Lay out each item with its resulting content constraint.
6. Resolve line cross sizes, `align-content`, `justify-content`, and per-item
   `align-self` / `align-items`, including `stretch`.

This follows [the normative flex layout algorithm](https://www.w3.org/TR/css-flexbox-1/#layout-algorithm).
The distribution keywords come from [CSS Box Alignment](https://www.w3.org/TR/css-align-3/#distribution-values).

## Strengths and limitations 🟢

The first implementation covers row and column directions, reverse directions,
wrapping, order, gaps, flex factors, min/max clamping, auto margins, and all
common alignment keywords. Baseline sharing, aspect-ratio transfer, intrinsic
min-content sizing, definite-percent edge cases, fragmentation, and writing
modes remain explicitly unsupported. Those require the rest of the CSS sizing
and inline formatting work and must enter as WPT-backed follow-up work.

## Verification 🟢

Tests cover grow and shrink distribution, wrap, reverse order, gaps, main-axis
distribution, cross-axis alignment, column direction, min/max freeze behavior,
and stable `order`. Browser parity remains assessed through pinned reference
captures and WPT cases, described in `agent/research/wpt.md`.

## Sources

* [CSS Flexible Box Layout Module Level 1](https://www.w3.org/TR/css-flexbox-1/)
* [CSS Box Alignment Module Level 3](https://www.w3.org/TR/css-align-3/)
* [WPT Flexbox dashboard](https://wpt.fyi/results/css/css-flexbox)
