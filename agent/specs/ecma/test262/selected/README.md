# Pinned Test262 directories

Every `.js` file below `test/` is copied byte for byte from
[`tc39/test262`](https://github.com/tc39/test262) commit
`e4a5a93b463b02653ce963c58c9fabbfaec528d3`. The files retain their copyright notices. The governing BSD
licence is in [`../LICENSE`](../LICENSE). Digests are in [`../SHA256SUMS`](../SHA256SUMS).

Each directory is complete: no file of an upstream directory is left out because it fails. The pinned
directories of `test/` are:

| Parent | Directories |
| --- | --- |
| `language/` | `arguments-object`, `asi`, `block-scope`, `comments`, `computed-property-names`, `destructuring`, `directive-prologue`, `eval-code`, `function-code`, `future-reserved-words`, `global-code`, `identifier-resolution`, `identifiers`, `keywords`, `line-terminators`, `punctuators`, `reserved-words`, `rest-parameters`, `source-text`, `statementList`, `types`, `white-space` |
| `language/literals/` | `boolean`, `null`, `numeric`, `string` |
| `language/expressions/` | `addition`, `array`, `arrow-function`, `assignment`, `assignmenttargettype`, `bitwise-and`, `bitwise-not`, `bitwise-or`, `bitwise-xor`, `call`, `class`, `coalesce`, `comma`, `compound-assignment`, `concatenation`, `conditional`, `delete`, `division`, `does-not-equals`, `equals`, `exponentiation`, `function`, `greater-than`, `greater-than-or-equal`, `grouping`, `in`, `instanceof`, `left-shift`, `less-than`, `less-than-or-equal`, `logical-and`, `logical-assignment`, `logical-not`, `logical-or`, `member-expression`, `modulus`, `multiplication`, `new`, `new.target`, `object`, `optional-chaining`, `postfix-decrement`, `postfix-increment`, `prefix-decrement`, `prefix-increment`, `property-accessors`, `relational`, `right-shift`, `strict-does-not-equals`, `strict-equals`, `subtraction`, `super`, `tagged-template`, `template-literal`, `this`, `typeof`, `unary-minus`, `unary-plus`, `unsigned-right-shift`, `void` |
| `language/statements/` | `block`, `break`, `class`, `const`, `continue`, `debugger`, `do-while`, `empty`, `expression`, `for`, `for-in`, `for-of`, `function`, `if`, `labeled`, `let`, `return`, `switch`, `throw`, `try`, `variable`, `while`, `with` |
| `built-ins/` | `ArrayIteratorPrototype`, `Boolean`, `Date`, `Error`, `Function`, `Infinity`, `JSON`, `Map`, `MapIteratorPrototype`, `Math`, `NaN`, `NativeErrors`, `Number`, `Reflect`, `Set`, `SetIteratorPrototype`, `StringIteratorPrototype`, `Symbol`, `WeakMap`, `WeakSet`, `decodeURI`, `decodeURIComponent`, `encodeURI`, `encodeURIComponent`, `eval`, `global`, `isFinite`, `isNaN`, `parseFloat`, `parseInt`, `undefined` |

## How the tests run

The runner in `Tests/JavaScriptTests/Test262/` follows Test262's `INTERPRETING.md`:

- **Harness.** Each scenario gets a new context. `assert.js`, `sta.js` and the files named by `includes`
  are evaluated unchanged before the test. A `raw` test runs without them.
- **Modes.** A test runs once as written and once with `"use strict";` prepended. `onlyStrict` selects
  the strict run. `noStrict` and `raw` select the non-strict run.
- **Negative tests.** `phase: parse` passes only if the parser rejects the source with the named error
  type before any code runs. `phase: runtime` passes only if evaluation throws an error whose
  constructor has the named type.
- **Features.** A test that names a feature outside the runner's supported set is skipped. So is a test
  with the `module`, `async`, `CanBlockIsFalse` or `CanBlockIsTrue` flag.
- **Host data.** The engine classifies identifier characters with the Unicode data of the operating
  system. The `language/identifiers` tests for a Unicode version newer than 16 are skipped, because
  their result depends on the host.
- **Limits.** Tests run under the engine's default `JSExecutionLimits`. A test that exhausts them fails
  in the `limit` category.

## Outcomes

Each scenario ends in one of three states, counted separately in [`../STATUS.md`](../STATUS.md):

| State | Meaning |
| --- | --- |
| pass | The engine produced the required result |
| skip | The test needs an unsupported feature, flag or include. The reason is recorded |
| fail | The engine ran the test and produced the wrong result |

[`../expectations.tsv`](../expectations.tsv) lists every failing scenario. The test suite fails when a
scenario fails without being listed, and when a listed scenario stops failing. Syntax that the parser
recognises and does not implement fails as `unsupported-syntax`, including in negative tests, so a
missing feature never counts as a correct rejection.
