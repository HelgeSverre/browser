# Test262 conformance slice

This directory contains an intentionally small, directly vendored Test262
conformance slice. Every `.js` file is byte-for-byte copied from
[`tc39/test262`](https://github.com/tc39/test262) commit
`e4a5a93b463b02653ce963c58c9fabbfaec528d3` on 2026-12-15. The files retain
their copyright notices. The governing BSD licence is in
[`../LICENSE`](../LICENSE).

The Swift test harness reads the source unchanged and installs only the
Test262 `assert.sameValue` host hook. It deliberately does not transform,
preprocess, or reimplement test assertions. This slice executes 17 upstream
test programs containing 96 direct upstream checks, including 55 calls to
`assert.sameValue`.

| Upstream path | SHA-256 |
| --- | --- |
| `expressions/addition/S11.6.1_A2.4_T1.js` | `d9300490fb738560396341a4885a55c313dcdbef98dcc9160e8d9071fa43b178` |
| `expressions/addition/S11.6.1_A4_T1.js` | `12928eb319dcf0cc785e399580effb0b7495709296dce9c0a58e8408616a959f` |
| `expressions/addition/S11.6.1_A4_T2.js` | `aee914241b607f56a98de04492f2d580e7bc69cca232af679d0c02b7025cc06b` |
| `expressions/equals/S11.9.1_A2.4_T1.js` | `8d1925b61e4f601cf233b9471ea08e26c6aea7f5129517d0cf745474d3bb446f` |
| `expressions/multiplication/S11.5.1_A2.4_T1.js` | `2efffb126d89a11d6372b6dcda7894accc9a5146c9ff0fc90c545264f1a276c0` |
| `expressions/multiplication/S11.5.1_A4_T1.1.js` | `143f65cc5a4b8aa347e19c1884ec777df51e1dd137fb94089e8e0beef7a5a86c` |
| `expressions/strict-equals/S11.9.4_A2.4_T1.js` | `5d52840386a71e17961005aeaa1cdfd19fc41fae3d464752b3b2dae02d4ac2d1` |
| `expressions/strict-equals/S11.9.4_A4.1_T1.js` | `38ff7f466dc921f0ea125d67521ee55d0269b1569d13fdf4a82daa159bcb91a6` |
| `expressions/typeof/boolean.js` | `0371c4c1d78ccf033a3459ef6f750047a610ecfd8817d6998deeddb0e1c1dc83` |
| `expressions/typeof/undefined.js` | `59342d4a6ebaecff6cbe8ac7d36d135bba9bf2c11ce27ee99db5fa017d378834` |
| `expressions/unary-plus/11.4.6-2-1.js` | `d982389acc55bdd907a0d78b10c0c75bd798345e0e5e64ff6d7ac44f045ae28b` |
| `literals/numeric/binary.js` | `330716bc29aa7838975fb751b407823cd10d15ecb81663ba1167c62d97388d57` |
| `literals/numeric/octal.js` | `e809c178578f37126c38aaaa64a44a7b58ea537521e757ec7fbe7749a1dba39c` |
| `literals/string/line-continuation-double.js` | `f72ac256e205028e26f6e818c7a32bb8239c05c1acd9d07fe318045ce9acefdb` |
| `literals/string/line-continuation-single.js` | `2dbecd30f8ce11b2efbc7f6b9a23dd1f62b90b24f96abbe24c4f53dec3d78d78` |
| `statements/if/S12.5_A1.1_T1.js` | `a6a2a4a5dd754230c43491b12022c4e8f7bb8ca505813126f6c74f532439ac04` |
| `statements/while/S12.6.2_A4_T1.js` | `5e6945c3035d331a79c36244c17c9b500852590d679277c4d169f5febb75902e` |

## Deliberate gaps

This is a bootstrap conformance slice. The full Test262 suite remains a
release-validation goal once the harness can process metadata, negative tests,
modules, async tests, includes, realms, garbage collection hooks, and feature
flags. The interpreter does not yet implement regular expressions, BigInt,
Symbol, Proxy, classes, generators, promises, modules, exceptions and
`try`/`catch`, Web IDL conversion, or the browser event loop.

