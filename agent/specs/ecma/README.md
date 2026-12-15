# ECMAScript sources

These are pinned input references for the Swift JavaScript engine. They are
reference material and conformance fixtures, never a runtime dependency.

| File | Upstream | Revision or retrieval | SHA-256 | Purpose |
| --- | --- | --- | --- | --- |
| `ecma262.html` | <https://tc39.es/ecma262/> | retrieved 2026-12-15 from the living draft, whose source revision was `7cff4afe1dd8ee44d877de8dd7e6853f71cf1fd1` | `466862a0aa3de913ef688a136f87957f7fa42e5c61b59cd10e8be758aaa5d7a0` | normative semantic and grammar reference |
| `ECMA262-LICENSE.md` | <https://github.com/tc39/ecma262> | `7cff4afe1dd8ee44d877de8dd7e6853f71cf1fd1` | `484d4a9e3e4bab42e5e2f8703c34ed46e861fb62662e1818b4534d1e34584967` | upstream licence notice |
| `test262/` | <https://github.com/tc39/test262> | `e4a5a93b463b02653ce963c58c9fabbfaec528d3` | per-file values below | upstream conformance-harness pilot |

## Test262 pilot files

| File | SHA-256 |
| --- | --- |
| `test262/LICENSE` | `4dd9244dfe8197c75348c4b24ab53d29d3b1cfad143ac76b5a3d8942aa354ce0` |
| `test262/assert.js` | `206e274ca325eb8a652e3911c3fbd090e2480d11ed7579dc17a5d17a2360ed48` |
| `test262/sta.js` | `1930c54af79455c484799f43e9a28e2b2f15c40d0917c9941ca54e26db243f35` |
| `test262/addition-smoke.js` | `e19b6800a638faf54237a41ab7b772d65176ed29b5d9284fcb6f0bfc38b1dd92` |

The Test262 files retain their upstream BSD licence in `test262/LICENSE`.
The TC39 specification uses the Ecma licence published with its source.

`test262/selected/` is the first executable Test262 slice. Its own provenance,
copyright, immutable revision, and per-file checksums are recorded in its
[`README`](test262/selected/README.md).

## Update process

1. Record the new immutable upstream Git commit.
2. Download source inputs with HTTPS and record SHA-256 digests here.
3. Review edition or proposal changes and update the supported-feature ledger.
4. Run the selected tests through the in-tree Test262 adapter, followed by the
   full suite in release-validation CI once the adapter exists.

