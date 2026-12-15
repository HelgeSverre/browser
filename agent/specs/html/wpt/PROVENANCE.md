# WPT tree-construction pilot

This directory contains a deliberately small, pinned conformance pilot for the
HTML parser. The original files are from
[`web-platform-tests/wpt`](https://github.com/web-platform-tests/wpt/tree/7950d0a36080a72e2a4398f55f8d33a8e39fd503/html/syntax/parsing/resources)
commit `7950d0a36080a72e2a4398f55f8d33a8e39fd503`, retrieved on 2026-12-15.
They use the [3-Clause BSD License](LICENSE.md), copied verbatim here.

The test harness consumes the upstream `.dat` document trees directly. It
intentionally omits WPT's `<!DOCTYPE html>` expected line because the first
DOM model has no document-type node. `pilot.json` lists each selected upstream
case by fixture and zero-based occurrence of `#data`.

| Input | SHA-256 |
| --- | --- |
| `blocks.dat` | `e3b7da1b57a4ec6991443dfc7ab3270f41d0f5959092a49be3e0edca0dae2104` |
| `comments01.dat` | `c2f3a5ab4baf24f360ee14272aad18c33deffb9a56c2d5964777b1b6e0b8e3c1` |
| `entities01.dat` | `b73605caac5aed5656184ab8db3f08edff5457ac3186cb04afa28384bca955e3` |
| `scriptdata01.dat` | `e32ea3adc3d68c90e62ea50b3a41bf80369d1491958532bf00787b3509667322` |
| `tables01.dat` | `bfd4a53246e3acc527c8bb214cc743082e19260e72365001aad3f1d8f4bd08dc` |
| `adoption01.dat` | `b2aba05bd1d832f73a0c6103b3c8b151b283bab7c56887274d81f3a062c4963e` |
| `noscript01.dat` | `e82449304a6371c14ed490384b6d814b7b1eeb1022dbc5caa2045fc8400655d7` |
| `LICENSE.md` | `5fac07febb0e2a97fb0d7b0def149ec08b642e1ba4b9c345283ab1cbd2af6570` |

The tracked `knownUnsupported` cases are expected to differ today. Their test
will fail when the implementation starts matching WPT, forcing the case to be
promoted to `implemented` rather than silently disappearing from reporting.
