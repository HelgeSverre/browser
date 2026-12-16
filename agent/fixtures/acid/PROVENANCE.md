# Fixture provenance

Downloaded on 2026-12-15 from the Web Platform Tests repository at revision
`7950d0a36080a72e2a4398f55f8d33a8e39fd503`.

| File | Upstream path | SHA-256 |
| --- | --- | --- |
| `LICENSE.md` | `LICENSE.md` | `5fac07febb0e2a97fb0d7b0def149ec08b642e1ba4b9c345283ab1cbd2af6570` |
| `acid2/test.html` | `acid/acid2/test.html` | `d67fcd46f17158857f20e803edef646b0465ec3a5a6acd748cd1c174ed2ce860` |
| `acid2/reference.html` | `acid/acid2/reference.html` | `4be7b25bd09d37cef1cb82e7a0fa717caafe24e81097b4095576ac4bc55d2920` |
| `acid2/reference.png` | `acid/acid2/reference.png` | `e2c329b59178c40a12ebc8a2bf5765206dd458a18a5ca49f427bec5d225ee524` |
| `acid1/test.xht` | `css/CSS2/css1/c5526c-display-000.xht` | `88e240973c5233486ad90a187313bc2c45dc88662b1e41e434c636dad0511305` |
| `acid1/reference.png` | `css/CSS2/css1/support/css1test5526c.png` | `0b7bfd24a4d382b9e07cfef8c00caad15e35a3f74438e80de78a7620c234aea0` |

The direct historic Acid2 publication remains available at
`https://acid2.acidtests.org/`. It differs from the WPT-preserved page only in
its introductory comment, a nested object fallback URL and a trailing newline.
The vendored WPT copy makes the external object fallback local and keeps the
fixture offline.

The source page identifies Acid tests as historical browser-vendor tests. WPT
states that they are retained for convenience and should not be used as a
certification program. The W3C CSS test-suite licensing page grants a
3-Clause-BSD option for test-driven software development.

## Acid3

On 2026-12-16 we imported the complete [WPT Acid3 directory](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/acid/acid3)
and its [Ahem font](https://github.com/web-platform-tests/wpt/tree/67800dc28b488f37022d30fcc34dec51121f2398/fonts)
with the accompanying response headers. The file paths in [SHA256SUMS](SHA256SUMS)
map to upstream `acid/acid3/` and `fonts/` respectively. All 26 files retain their
original bytes. The same WPT license applies. The test transport substitutes
the local host in the reference template at request time.
