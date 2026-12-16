# WebAssembly Core binary test inputs

The files in this directory are byte-for-byte copies from the upstream
[WebAssembly/spec](https://github.com/WebAssembly/spec) test suite at commit
`c92c47aa986f7e88a1bf355a17aaeeaa401f23ca` (retrieved 2026-12-16).

| File | Upstream path | SHA-256 | Selected coverage |
| --- | --- | --- | --- |
| `binary.wast` | `test/core/binary.wast` | `4c5c5ff0a23fdeae9ca860b6f0525a86db452088bf619329ba15a0ef14937f16` | Module preamble, version and section identifiers |
| `binary-leb128.wast` | `test/core/binary-leb128.wast` | `785c4cbd50e3076200a8e7571cb6dc9cacd37009276fcfee633a7454368b6f61` | Canonical and malformed integer encodings |
| `LICENSE.md` | `test/LICENSE` | `c6596eb7be8581c18be736c846fb9173b69eccf6ef94c5135893ec56bd92ba08` | Apache License 2.0 notice |

These Core tests use the spec interpreter's S-expression script format. The
Swift suite parses every top-level binary declaration and its enclosing
assertion. It runs direct modules and malformed cases whose expected failure is
in the bounded binary framing implemented here, then derives and reports the
remaining skipped count from the pinned input. It does not parse payload
grammar, validate instructions, instantiate modules, or execute assertions;
those remain unsupported rather than silently treated as passes.

The upstream `test/` tree is Apache License 2.0; its verbatim notice is in
[`LICENSE.md`](LICENSE.md).
