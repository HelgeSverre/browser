# CSS Fonts research report

## Overview 🟢

[CSS Fonts Level 4](https://www.w3.org/TR/css-fonts-4/) defines a prioritized
`font-family` list, matching a family and its faces against style, weight and
width. It separates the author-visible face-selection algorithm from text
shaping. macOS CoreText supplies the native face database, glyph fallback and
OpenType shaping backend for this project. The browser owns CSS parsing,
resource loading, matching order and layout metrics.

## Glossary 🟢

| CSS term | Browser model | Description |
| --- | --- | --- |
| family list | `FontBook.cssFamilyList` | Ordered CSS names, including generics |
| font face | `CTFont` | One selectable face at a point size |
| `@font-face` resource | `Data` input | Downloaded immutable font bytes associated with a family |
| fallback | ordered resolution | Try each CSS family then a stable native generic |
| variable font | CoreText descriptor | Weight and italic traits passed to CoreText for axis selection |

## Data model 🟢

```mermaid
classDiagram
  class FontBook { +font(family, size, weight, italic) CTFont }
  class PageFace { CSS family; Data; CGFont; CTFont }
  class NativeFace { CoreText descriptor }
  FontBook --> PageFace : registers and selects
  FontBook --> NativeFace : resolves fallback
```

`FontBook` is page-owned. It accepts an explicit map of family names to bytes so
the resource loader remains outside layout. CoreText creates descriptors directly
from the immutable data, then selects an instance through its descriptor. This
supports the target site's downloaded `Obel Mono` WOFF2 bytes where CoreText can
decode the container. A decoding failure leaves the next CSS family available.

## Resolution workflow 🟢

```mermaid
flowchart LR
  A[CSS font-family] --> B[split quoted comma list]
  B --> C{page font exists?}
  C -->|yes| D[CoreText descriptor with traits]
  C -->|no| E{native or generic family exists?}
  E -->|yes| D
  E -->|no| F[next requested family]
  F --> C
  D --> G[CTFont for shaping and metrics]
```

## Evidence and decisions 🟢

CSS Fonts defines `font-family` as inherited and computed as an ordered list,
and specifies that family, style and weight choose a particular face.
The W3C spec also covers `@font-face`, resource selection, variation settings
and fallback cluster matching. [CoreText's graphics-font registration
API](https://developer.apple.com/documentation/coretext/ctfontmanagerregistergraphicsfont(_:_:))
documents the underlying graphics-font registration route. The implementation
uses the newer CoreText data-descriptor route to keep resources page-local. It keeps
all policy in Swift and makes CoreText a font data, shaping and rasterization
backend.

## Limitations 🟡

CoreText may not decode every web-font container, including a WOFF2 resource on
some OS releases. The first pixel-parity fixture records exact downloaded font
bytes and fails its preflight if the host cannot load them. `unicode-range`,
font loading events, full variation settings, synthesized-face controls and
cluster fallback are scheduled after the first layout vertical slice.

## Sources

* [CSS Fonts Module Level 4](https://www.w3.org/TR/css-fonts-4/)
* [CSS Fonts family matching section](https://www.w3.org/TR/css-fonts-4/#font-family-prop)
* [CoreText graphics font registration](https://developer.apple.com/documentation/coretext/ctfontmanagerregistergraphicsfont(_:_:))
* [CoreText font descriptor creation](https://developer.apple.com/documentation/coretext/ctfontcreatewithfontdescriptor(_:_:_:))
