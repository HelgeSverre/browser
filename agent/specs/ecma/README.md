# ECMAScript sources

These are pinned input references for the Swift JavaScript engine. They are
reference material and conformance fixtures, never a runtime dependency.

| File | Upstream | Revision or retrieval | SHA-256 | Purpose |
| --- | --- | --- | --- | --- |
| `ecma262.html` | <https://tc39.es/ecma262/> | retrieved 2026-12-15 from the living draft, whose source revision was `7cff4afe1dd8ee44d877de8dd7e6853f71cf1fd1` | `466862a0aa3de913ef688a136f87957f7fa42e5c61b59cd10e8be758aaa5d7a0` | normative semantic and grammar reference |
| `proposal-temporal.html` | <https://tc39.es/proposal-temporal/> | retrieved 2026-12-28 (`tc39/proposal-temporal` commit `b22a34546251139a9782f1bbd898687660b28f00`) | `e5423493d52ef5a4902e8d7a7770094d97ccb173669e9e6bd822d93ae063ff17` | normative Temporal specification reference |
| `ECMA262-LICENSE.md` | <https://github.com/tc39/ecma262> | `7cff4afe1dd8ee44d877de8dd7e6853f71cf1fd1` | `484d4a9e3e4bab42e5e2f8703c34ed46e861fb62662e1818b4534d1e34584967` | upstream licence notice |
| `test262/` | <https://github.com/tc39/test262> | `e4a5a93b463b02653ce963c58c9fabbfaec528d3` | `test262/SHA256SUMS` | upstream conformance tests and harness |

## Test262 files

`test262/` holds files copied byte for byte from the pinned Test262 revision. They retain their upstream
BSD licence in `test262/LICENSE`. The TC39 specification uses the Ecma licence published with its source.

| Path | Content |
| --- | --- |
| `test262/harness/` | Upstream harness files: `assert.js`, `sta.js` and the includes the pinned tests name |
| `test262/selected/test/` | Complete upstream test directories. [`selected/README.md`](test262/selected/README.md) lists them |
| `test262/SHA256SUMS` | SHA-256 of every pinned `.js` file, in `shasum -a 256` format |
| `test262/expectations.tsv` | Generated. Scenarios that fail, with a failure category |
| `test262/STATUS.md` | Generated. Pass, skip and fail counts per directory |

## Update process

1. Record the new immutable upstream Git commit.
2. Download source inputs with HTTPS. Copy whole upstream directories unchanged.
3. Regenerate the digests from `test262/`:
   `find harness selected/test -name '*.js' | LC_ALL=C sort | xargs shasum -a 256 > SHA256SUMS`
4. Review edition or proposal changes and update the supported features in the test runner.
5. Run `TEST262_RECORD=1 swift test --filter Test262ConformanceTests` and review the changes to
   `expectations.tsv` and `STATUS.md` together with the input change.
