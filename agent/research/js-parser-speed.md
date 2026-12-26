# JavaScript parser speed (#2231)

Measured on 26 December 2026 with release builds. "Before" is commit 07a0f0334. The pages are those of `agent/framework-apps`. Other work shared the Mac, so cycles and instructions are more reliable than times.

## Design

### Tokens and names

- The lexer reads UTF-8 bytes and produces one token at a time. It keeps no arrays of scalars, tokens or ranges.
- `JSTokenKind` is an integer code with readable case names. Binary operators have a table indexed by code.
- `JSNameTable` interns each name once per source. `JSName` is an integer. The first numbers are the keywords and the other names that the grammar mentions, so a check for `async`, `eval` or `constructor` compares integers.
- All scopes share one stack of names (`JSDeclaredNames`). A block or function allocates no set.
- Offsets in tokens are UTF-8 offsets. `JSParseLocations` turns them into the same lines and columns as before.

### Functions are checked first and built for the first call

- One parser does both jobs. While `isBuilding` is false it consumes the same grammar and reports the same early errors, but makes no nodes.
- A checked function leaves a `JSFunctionSummary` on the `JSSourceText`: its range, strictness, use of `arguments`, `this`, `super`, `new.target` and direct `eval`, its `length`, and the names that it uses without declaring them. Private names are checked in the class around it, in the first pass.
- `JSInterpreter.requireTree(of:)` builds the tree when the function is first compiled or evaluated. This second pass skips nested functions with their summaries, so each byte is parsed at most twice, whatever the depth.
- A function that starts right behind `(` or a unary operator probably runs at once and is built in the first pass. So is a function made by `new Function`, but not the functions inside it.
- `JSFunctionNames` of an outer function takes the free names of an inner one from its summary. Before, compiling the outermost function walked the trees of all functions inside it.

The source text has to stay in memory as long as one of its functions is unbuilt. `Function.prototype.toString` needed it before too.

### Why this design

Checking the three app bundles takes 40 to 50% of the time that building all trees took after the first step (see "Parsing alone"), and most functions never run while the page loads:

| Page | Functions checked | Built later | Never built |
| --- | ---: | ---: | ---: |
| react | 771 | 166 | 78% |
| vue | 1597 | 372 | 77% |
| next | 1747 | 485 | 72% |
| angular | 6773 | 1709 | 75% |

Rejected:

- **A separate checker written by hand:** two grammars would drift apart, and every early error would exist twice.
- **A parser that is generic over a tree builder:** it needs two specializations of the whole parser. One flag that is tested where a node is made was simpler and gave enough. The generic version was not measured.
- **Trees in an arena:** cheaper nodes still cost time for functions that never run, and every reader of the tree would change.
- **Skipping braces without a check:** early errors in functions that are never called would be lost.
- **Room reserved in the arrays of `JSBytecodeAssembler`:** 0.6% fewer instructions on Angular, 1 to 3% on Vue and none on React, for about 1 MB more memory. It also conflicts with `claude/js-coverage`.

## Page load

Median of `navigation.load` in `Benchmarks --page`, old and new builds in turn, two rounds of 14 loads (Angular 5). The table has the lower median of the two rounds. Instructions and peak memory are the mean of the two. Instructions include closing the page.

| Page | Ours now, ms | Before, ms | Ratio | Now, M instructions | Before | Now, peak MB | Before |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| astro | 6.9 | 7.0 | 1.01 | 114 | 116 | 46 | 46 |
| lit | 8.2 | 9.5 | 1.16 | 132 | 152 | 47 | 47 |
| preact | 7.5 | 9.2 | 1.23 | 128 | 148 | 46 | 47 |
| solid | 9.7 | 10.5 | 1.08 | 152 | 166 | 47 | 48 |
| htmx | 13.1 | 17.7 | 1.35 | 193 | 260 | 48 | 49 |
| alpine | 13.4 | 17.3 | 1.29 | 199 | 260 | 48 | 49 |
| svelte | 12.9 | 17.7 | 1.37 | 198 | 268 | 48 | 50 |
| nuxt | 12.8 | 26.1 | 2.04 | 196 | 402 | 48 | 49 |
| jquery | 18.0 | 27.9 | 1.55 | 255 | 398 | 49 | 52 |
| react | 19.4 | 39.8 | 2.05 | 270 | 584 | 49 | 57 |
| vue | 29.1 | 47.0 | 1.62 | 408 | 667 | 53 | 55 |
| next | 34.2 | 66.5 | 1.94 | 478 | 925 | 53 | 63 |
| angular | 324.7 | 391.3 | 1.21 | 4266 | 5229 | 99 | 123 |

React and Nuxt load twice as fast, and Next.js 1.9 times. **Vue misses the goal of twice as fast** with 1.6 times. Of its load now, the first parse takes 23%, building trees for called functions 20%, compiling 34% and installing the browser's own objects 18%.

## Parsing alone

`new Function(source)` in the `js` shell. It builds the outer code and checks the functions inside. Medians.

| Source | Size | Ours now | After the first step | Before |
| --- | ---: | ---: | ---: | ---: |
| react `app.js` | 194 KB | 4.3 ms, 45 MB/s | 10.8 ms | 23.3 ms, 8.3 MB/s |
| vue `app.js` | 195 KB | 6.0 ms, 33 MB/s | 12.7 ms | 25.3 ms, 7.7 MB/s |
| angular `app.js` | 1026 KB | 26.1 ms, 39 MB/s | 52.1 ms | 108.8 ms, 9.4 MB/s |

The cost depends on the size of the text and not on the depth. 540 KB in 1, 8 or 128 nested functions take 14.1, 13.6 and 13.6 ms to check. A chain in which every function calls the next one, so that each level is built later, takes 74, 83 and 92 ms with compilation.

Nesting is still limited by the native stack and ends with the same `RangeError`:

| Nested | Now | Before |
| --- | ---: | ---: |
| Function declarations | 13945 | 9922 |
| Function expressions | 4867 | 3224 |
| Arrow functions | 7587 | 6069 |
| Parentheses | 15174 | 11215 |
| Classes | 7937 | 5999 |
| Default parameters | 6972 | 7477 |
| Object literals | 3372 | 4094 |

## What is left

Compiling is now the largest part. These changes belong in files that `claude/js-coverage` rewrites, so they are not made here:

- `BytecodeCompiler.swift` keeps names in dictionaries and sets of `JSString` per function and scope, and hashes the text each time. Interned names would make the key an integer. `JSIdentifier` could carry the number.
- `JSFunctionNames.captured` makes a set for each scope. The free names of a source are already in one array, so sorted ranges of numbers would do.
- `JSUnparsedFunction.names` makes a `Set<JSString>` for each unbuilt function that the analysis meets. The analysis could walk the range in `source.freeNames`.
- The arrays of the assembler grow step by step for each function.

When the two branches meet, `JSFunctionNames` of an unbuilt function needs two more facts. `assigned` can be all free names, which is safe but keeps some of them out of registers; a flag per free name is exact. `callsSuper` needs a flag in `JSFunctionSummary`, as `super()` in an arrow function belongs to the constructor around it.
