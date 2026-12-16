# Unicode identifier-property input

`DerivedCoreProperties-17.0.0.txt` is the Unicode Character Database
DerivedCoreProperties file for Unicode 17.0.0. It is a pinned generator input
for ECMAScript identifier classification.

| File | Canonical source | Retrieved | SHA-256 |
| --- | --- | --- | --- |
| `DerivedCoreProperties-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/DerivedCoreProperties.txt | 2026-12-15 | `24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08` |
| `LICENSE-UNICODE-3.0.txt` | https://www.unicode.org/license.txt | 2026-12-15 | `e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96` |

The data carries the Unicode 17.0.0 header dated 2025-07-30 and links to the
[Unicode Terms of Use](https://www.unicode.org/terms_of_use.html). The bundled
Unicode License V3 is retained with this copy. `SpecGen` verifies the data
checksum before reading it, parses only `ID_Start` and `ID_Continue`, and emits
compact inclusive scalar ranges into `Sources/JavaScript/UnicodeIdentifierProperties.swift`.

No build or check command downloads Unicode data. Refreshes are an explicit
source update that must update this provenance, the checksum in `SpecGen`, and
the generated file together.
