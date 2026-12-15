# CSS Values and Color research report

## Overview 🟢

[CSS Values and Units Level 4](https://www.w3.org/TR/css-values-4/) defines the common numeric types and units. [CSS Color Level 4](https://www.w3.org/TR/css-color-4/) defines CSS color syntax and conversion. Both link their WPT suites from the specification.

## Glossary 🟢

| Spec term | Browser model |
| --- | --- |
| `<length>` | A physical, viewport, or font-relative distance resolved during layout. |
| `<percentage>` | A fraction with property-specific reference size. |
| `<length-percentage>` | A value accepted where a property permits either. |
| computed value | The normalized value passed into layout. |
| specified value | The declaration text after cascade. |

## Data model 🟢

```mermaid
flowchart LR
 Declaration --> ValueParser
 ValueParser --> Computed[CSSLength + Color]
 Basis[Containing block] --> Computed
 Font[Font metrics] --> Computed
 Viewport --> Computed
 Computed --> Layout
```

## Implementation workflow 🟢

1. Cascade keeps declaration text and resolves `var()`.
2. `CSSLength` evaluates numbers, units and arithmetic using a supplied percentage basis.
3. Property layout supplies the correct basis, for example containing-block inline size for width.
4. `parseColor` creates straight sRGB components for the display list.

## Strengths and limitations 🟡

`Values.swift` handles the units and compact functional syntax used by the first target, including `calc`, `min`, `max`, `clamp`, hex, rgb, hsl, hwb and `color(srgb ...)`. It deliberately does not yet implement every named color, relative colors, `lab`, `lch`, `oklab`, `light-dark`, container query units, `attr`, or context-sensitive root metrics. Those require typed specified values and property-aware computed-value processing. `currentColor` remains unresolved because it depends on the property cascade.

## Sources 🟢

* [CSS Values and Units Module Level 4](https://www.w3.org/TR/css-values-4/)
* [CSS Color Module Level 4](https://www.w3.org/TR/css-color-4/)
* [CSS Values tests](https://wpt.fyi/results/css/css-values/)
* [CSS Color tests](https://wpt.fyi/results/css/css-color/)
