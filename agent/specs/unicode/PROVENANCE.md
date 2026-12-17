# Unicode property inputs

These Unicode 17.0.0 files provide ECMAScript identifier classification and
regular expression properties of characters and strings.

| File | Canonical source | Retrieved | SHA-256 |
| --- | --- | --- | --- |
| `DerivedCoreProperties-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/DerivedCoreProperties.txt | 2026-12-15 | `24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08` |
| `PropertyValueAliases-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/PropertyValueAliases.txt | 2026-12-17 | `64e9a5f76f7a1e8b5a47d6a1f9a26522a251208f5276bdfa1559dac7cf2e827a` |
| `Scripts-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/Scripts.txt | 2026-12-17 | `9f5e50d3abaee7d6ce09480f325c706f485ae3240912527e651954d2d6b035bf` |
| `ScriptExtensions-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/ScriptExtensions.txt | 2026-12-17 | `ec2107e58825a1586acee8e0911ce18260394ac8b87e535ca325f1ccbeb06bc6` |
| `emoji-data-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/ucd/emoji/emoji-data.txt | 2026-12-17 | `2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b` |
| `emoji-sequences-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/emoji/emoji-sequences.txt | 2026-12-17 | `12cc8267dc33cbd11ed32bcf6fc5dc2ad9c7a77bae1bdfba2f41b1b9b3ead8dd` |
| `emoji-zwj-sequences-17.0.0.txt` | https://www.unicode.org/Public/17.0.0/emoji/emoji-zwj-sequences.txt | 2026-12-17 | `5b25441daed2322b068c5e70cda522946a4f0274df864445a1965a92e5fc5cad` |
| `LICENSE-UNICODE-3.0.txt` | https://www.unicode.org/license.txt | 2026-12-15 | `e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96` |

The data files retain their Unicode headers, [terms of use](https://www.unicode.org/terms_of_use.html)
and bundled Unicode License V3. `SpecGen` checks each input checksum before parsing it.
It emits `ID_Start` and `ID_Continue` into `Sources/JavaScript/UnicodeIdentifierProperties.swift`.
The script aliases, inclusive ranges and explicit extension sets go into
`Sources/JavaScript/UnicodeScriptData.swift`. The defaults follow [Unicode Standard Annex #24](https://www.unicode.org/reports/tr24/#Script_Extensions).
`Sources/JavaScript/UnicodeRegExpData.swift` contains the case folding and case mapping
change sets, emoji character properties and sequences from [Unicode Technical Standard #51](https://www.unicode.org/reports/tr51/).

No build or check command downloads Unicode data. Refreshes are an explicit
source update that must update this provenance, the checksums in `SpecGen` and
the generated files together.
