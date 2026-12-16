# WebAssembly Core test inputs

The inputs come from the upstream
[WebAssembly/spec](https://github.com/WebAssembly/spec) test suite at commit
`c92c47aa986f7e88a1bf355a17aaeeaa401f23ca` (retrieved 2026-12-16).
The binary scripts and license are complete verbatim copies. The arithmetic
script preserves two ranges of original lines.

| File | Upstream path | SHA-256 | Selected coverage |
| --- | --- | --- | --- |
| `binary.wast` | `test/core/binary.wast` | `4c5c5ff0a23fdeae9ca860b6f0525a86db452088bf619329ba15a0ef14937f16` | Module preamble, version and section identifiers |
| `binary-leb128.wast` | `test/core/binary-leb128.wast` | `785c4cbd50e3076200a8e7571cb6dc9cacd37009276fcfee633a7454368b6f61` | Canonical and malformed integer encodings |
| `i32-arithmetic.wast` | [`test/core/i32.wast`](https://github.com/WebAssembly/spec/blob/c92c47aa986f7e88a1bf355a17aaeeaa401f23ca/test/core/i32.wast) lines 1–10 and 35–138 | `8f9ee657338f32ff79465337ce2d9023a3e5de69a7c6a4d6d44ad24c879d52ab` | Arithmetic results, divide by zero and overflow |
| `LICENSE.md` | `test/LICENSE` | `c6596eb7be8581c18be736c846fb9173b69eccf6ef94c5135893ec56bd92ba08` | Apache License 2.0 notice |

The Swift harness reads every declaration and assertion in the two binary scripts.
It validates 53 modules, checks the rejection of 166 malformed binaries during
framing or payload decoding, and verifies that one invalid module refers to an
unknown type. These cases cover decoding and validation without instantiation
or execution.

To reproduce the arithmetic subset, verify the complete upstream `i32.wast`
has SHA-256 `f3b7e8fd641893ea0989a8ab801fce0654d276d27b5cad9cf482291a422cffe8`
and run `sed -n '1,10p;35,138p' i32.wast > i32-arithmetic.wast`. This selects
the seven arithmetic exports and their full groups of assertions. The Swift
harness checks the declarations before encoding each as a pair of local reads
and its arithmetic instruction. It validates and instantiates the module once,
then checks all 96 invocations in order, including 86 returns, nine divisions
or remainders by zero and one signed division overflow.

The upstream `test/` tree is Apache License 2.0. Its verbatim notice is in
[`LICENSE.md`](LICENSE.md).
