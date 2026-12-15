# HTML specification inputs

These files are an auditable input snapshot for generator work. They are not
hand-edited. Refresh them with HTTPS, inspect the diff, update this manifest,
and commit the source and generated output together.

| File | Canonical source | Retrieved | SHA-256 | Purpose |
| --- | --- | --- | --- | --- |
| `entities.json` | https://html.spec.whatwg.org/entities.json | 2026-12-15 | `d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6` | Named-character-reference trie/table generation |
| `parsing.html` | https://html.spec.whatwg.org/multipage/parsing.html | 2026-12-15 | `74a855fdd070743b5379f0050f640f2b459ab4c9a829cf4d21d1ae98d65a0fa4` | Parser algorithm review and test traceability |

The snapshot has 2,231 keys in `entities.json`. Its keys include the leading
ampersand and preserve legacy no-semicolon aliases, which the tokenizer must
interpret using the context-sensitive rules in the HTML parsing standard.

The HTML Standard is a WHATWG Living Standard. A fetched date and checksum are
therefore required to make builds and regressions reproducible.
