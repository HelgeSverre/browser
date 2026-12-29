# CSS named-color input

`css-color-4.bs` is the CSS Color Module Level 4 Editor's Draft source pinned
to the revision below. `SpecGen` extracts the opaque named-color table,
validates its 148 distinct entries, and writes gamma-encoded sRGB
`0xRRGGBB` values to `Sources/Platform/NamedColors.swift`.

| File | Canonical source | Pinned revision | SHA-256 |
| --- | --- | --- | --- |
| `css-color-4.bs` | https://github.com/w3c/csswg-drafts/blob/11ad09909ce77d4c535424b3ed7b0d3dc1082747/css-color-4/Overview.bs | `11ad09909ce77d4c535424b3ed7b0d3dc1082747` | `8811abbb84708bf3e66ef97270c50d7a36517ff1cd5fbaecad75cde087580873` |
| `LICENSE.md` | https://github.com/w3c/csswg-drafts/blob/11ad09909ce77d4c535424b3ed7b0d3dc1082747/LICENSE.md | `11ad09909ce77d4c535424b3ed7b0d3dc1082747` | `232da9c6c2b9f7e19e5d85cc7cf43760d80b7c4174406ac6404fa2c1b51d531b` |

The upstream repository states that its documents use the
[W3C Software and Document License](https://www.w3.org/Consortium/Legal/copyright-software).
The source and notice are retained verbatim. `SpecGen` verifies the source
checksum and checks the opaque names against the pinned Webref `named-color` syntax. `transparent` has its own alpha value. Generation and `--check` both work offline.
