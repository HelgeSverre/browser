# JavaScript parser speed (#2231)

Measured on 26 December 2026 with release builds. "Before" is commit 07a0f0334. The pages are those of `agent/framework-apps`. Other work shared the Mac, so cycles and instructions are more reliable than times.

## Design

### Tokens and names

- The lexer reads UTF-8 bytes and produces one token at a time. It keeps no arrays of scalars, tokens or ranges.
- `JSTokenKind` is an integer code with readable case names. Binary operators have a table indexed by code.
- `JSNameTable` interns each name once per source. `JSName` is an integer. The first numbers are the keywords and the other names that the grammar mentions, so a check for `async`, `eval` or `constructor` compares integers. All tables share those names, and each table stores only the names that its source adds.
- All scopes share one stack of names (`JSDeclaredNames`). A block or function allocates no set.
- Offsets in tokens are UTF-8 offsets. `JSParseLocations` turns them into the same lines and columns as before.

### Functions are checked first and built for the first call

- One parser does both jobs. While `isBuilding` is false it consumes the same grammar and reports the same early errors, but makes no nodes.
- A checked function leaves a `JSFunctionSummary` on the `JSCheckedSource`: its range, strictness, use of `arguments`, `this`, `super`, `new.target` and direct `eval`, its `length`, and its range in the list of mentioned names. Private names are checked in the class around it, in the first pass.
- Each checked function adds a name that it mentions once to that list, or once more for a block that declares it. When a scope ends, `JSOpenMentions` marks the mentions of the names that it declares with the depth of its function. The free names of a function are the mentions in its range that are open or declared further out. No name is copied from a function to the one around it.
- `JSInterpreter.requireTree(of:)` builds the tree when the function is first compiled or evaluated. This second pass skips nested functions with their summaries, so each byte is parsed at most twice, whatever the depth.
- A function that starts right behind `(` or a unary operator probably runs at once and is built in the first pass. So is a function made by `new Function`, but not the functions inside it.
- `JSFunctionNames` of an outer function takes the free names of an inner one from its summary. Before, compiling the outermost function walked the trees of all functions inside it.

`JSSourceText` has only the UTF-8 of the source. The functions keep it for `Function.prototype.toString`, as before. Summaries, mentions and the name table are in `JSCheckedSource`, which goes away with the last function that has no tree. The tables of open scopes belong to the interpreter and are used again for each late parse.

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

Median of `navigation.load` in `Benchmarks --page`, old and new builds in turn, two rounds of 14 loads (Angular 5). Instructions include closing the page. Instructions and peak memory are the mean of the two rounds.

The times are the lower median of the two rounds for commit 25aa54ea3. The repair after it (see "Repairs") was measured while other work kept the Mac so busy that times varied by a factor of ten, so only instructions and memory are from the final code. Its instructions are within 1% of those of 25aa54ea3, or lower, on every page.

| Page | Ours at 25aa54ea3, ms | Before, ms | Ratio | Now, M instructions | Before | Now, peak MB | Before |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| astro | 6.9 | 7.0 | 1.01 | 113 | 113 | 48 | 48 |
| lit | 8.2 | 9.5 | 1.16 | 128 | 150 | 48 | 49 |
| preact | 7.5 | 9.2 | 1.23 | 126 | 147 | 47 | 48 |
| solid | 9.7 | 10.5 | 1.08 | 151 | 164 | 48 | 49 |
| htmx | 13.1 | 17.7 | 1.35 | 192 | 257 | 49 | 52 |
| alpine | 13.4 | 17.3 | 1.29 | 198 | 258 | 49 | 52 |
| svelte | 12.9 | 17.7 | 1.37 | 196 | 267 | 49 | 52 |
| nuxt | 12.8 | 26.1 | 2.04 | 195 | 398 | 49 | 55 |
| jquery | 18.0 | 27.9 | 1.55 | 253 | 395 | 50 | 56 |
| react | 19.4 | 39.8 | 2.05 | 269 | 582 | 51 | 60 |
| vue | 29.1 | 47.0 | 1.62 | 406 | 667 | 54 | 62 |
| next | 34.2 | 66.5 | 1.94 | 478 | 923 | 55 | 66 |
| angular | 324.7 | 391.3 | 1.21 | 4298 | 5262 | 102 | 125 |

React and Nuxt load twice as fast, and Next.js 1.9 times. **Vue misses the goal of twice as fast** with 1.6 times. Of its load now, the first parse takes 23%, building trees for called functions 20%, compiling 34% and installing the browser's own objects 18%.

## Parsing alone

`new Function(source)` in the `js` shell. It builds the outer code and checks the functions inside. Medians.

| Source | Size | Ours at 25aa54ea3 | After the first step | Before |
| --- | ---: | ---: | ---: | ---: |
| react `app.js` | 194 KB | 4.3 ms, 45 MB/s | 10.8 ms | 23.3 ms, 8.3 MB/s |
| vue `app.js` | 195 KB | 6.0 ms, 33 MB/s | 12.7 ms | 25.3 ms, 7.7 MB/s |
| angular `app.js` | 1026 KB | 26.1 ms, 39 MB/s | 52.1 ms | 108.8 ms, 9.4 MB/s |

The times are those of commit 25aa54ea3. The final code needs 0.3% more instructions for react and vue.

The cost of checking depends on the size of the text and not on the depth. 540 KB in 1, 8 or 128 nested functions take 14.1, 13.6 and 13.6 ms to check. This also holds when every function uses names of its own: 6,000 nested functions with two new globals each peak at 15 MB, against 23 MB before.

Building every level later is not free of the depth. Each call collects the free names of the functions directly inside, and those of an outer function include all names further in. When 500, 1,000 and 2,000 nested functions with two globals each are all called, that takes 151, 762 and 2,206 ms, against 91, 521 and 1,785 ms before, with 5, 10 and 17 MB against 20, 67 and 230 MB.

Nesting is still limited by the native stack and ends with the same `RangeError`:

| Nested | Now | Before |
| --- | ---: | ---: |
| Function declarations | 13577 | 9922 |
| Function expressions | 4690 | 3224 |
| Arrow functions | 7370 | 6069 |
| Parentheses | 14740 | 11215 |
| Classes | 7700 | 5999 |
| Default parameters | 7165 | 7477 |
| Object literals | 3328 | 4094 |

## Memory of small sources

Peak memory of the `js` shell, the middle one of three runs:

| Input | Ours now, MB | 25aa54ea3 | Before |
| --- | ---: | ---: | ---: |
| 30,000 times `new Function('data', 'return function () { … }')`, never called | 57.6 | 198.6 | 56.4 |
| The same, outer and inner function called | 82.3 | 293.8 | 82.3 |
| 60,000 times `eval` of a function, dropped at once | 3.0 | 3.1 | 2.9 |

The first input takes 2% more than before, about 40 bytes for each source of 35 bytes. The gain starts at sources of about 100 bytes: 20,000 functions with 60 bytes more in the inner body take 47 MB against 101 MB when never called, and 124 MB against 129 MB when called.

## Repairs

A review of commit 25aa54ea3 found four faults:

- A function as the body of an `if` statement left its block open when the parser only checked. The names after it were then wrong.
- The names that functions mention were in the same table as declarations, so `export` accepted a name that only a function mentions.
- Every source copied the whole table of known names and kept its own tables of scopes, 5 to 7 KB each.
- Every function copied the free names of the functions inside it, so deep nesting took quadratic memory.

Putting the key and the text of a name into one array element made parsing 15 to 19% slower in instructions, because each lookup then counted references of the text. The name table keeps its names in memory that it manages itself for that reason.

## What is left

- Exact `assigned` flags per free name in `JSFunctionSummary` require recording assignment, update, destructuring and `for-in`/`for-of` targets inside `Parser+Expressions.swift` and `Parser+Statements.swift` (deferred while #2264 modifies the parser). The safe `assigned: free` fallback remains in place.
- The `sample` profile of Vue now shows parsing and ARC (`JSParser.parseProgram()`, `JSLexer`, `JSNameTable.intern`, `swift_release`/`swift_retain`) dominating over bytecode compilation.

## Compiler speed pass (`agy/js-compiler-speed-2231`)

Measured on 27 December 2026 with release `Benchmarks --page` (interleaved 2 rounds, 10 samples + 2 warmups for React/Vue/Next and 4 samples + 1 warmup for Angular) against commit `10f0962ea`. Instructions and peak MB are the mean total process values of the 2 rounds; load ms is the lower median.

Changes:

- Added `JSNameID` (`Int32`) and `JSLocalNameTable` (open-addressed `PackedASCII` table with `JSString` fallback for long/non-ASCII names and pre-registered `argumentsID = 0`) in `FunctionNames.swift`.
- Replaced per-scope `Set<JSString>` allocations in `JSNameAnalysis` with a single flat stack (`ScopeEntry` + `innermost` array) and packed `JSFunctionNames.captured` into `capturedRanges: [ObjectIdentifier: Range<Int>]` + `capturedIDs: [JSNameID]`. `free` and `assigned` materialize lazily; `Syntax.swift` calls `containsFree(_:)`.
- Walked `source.mentions` directly for unparsed nested functions in `JSNameAnalysis.visit(unparsed:node:)` using a generation-stamped deduplication array and cached `JSName` -> `JSNameID` mapping per `JSCheckedSource`, avoiding `JSFunctionNames` and `Set<JSString>` allocations.
- Replaced per-scope `[JSString: Name]` and per-record `[JSString: Variable]` dictionaries in `JSBytecodeCompiler` with flat stacks indexed by `JSNameID`, generation-stamped `capturedMarks`, and `[JSNameID]` loop labels.
- Added fixed-arity `emit` overloads (0–5 operands) in `JSBytecodeAssembler` to avoid variadic array overhead and switched `strings`/`names` deduplication past `searchLimit` to `FastStringMap` (with `PackedASCII` comparison before `searchLimit`).

| Page | `10f0962ea` M ins | Branch M ins | Delta | `10f0962ea` peak MB | Branch peak MB | `10f0962ea` load ms | Branch load ms | Ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| react | 2879.3 | 2703.7 | -6.10% | 98.0 | 95.6 | 17.15 | 15.84 | 1.08× |
| vue | 4133.8 | 3926.5 | -5.02% | 111.4 | 102.3 | 26.08 | 24.80 | 1.05× |
| next | 4960.1 | 4693.7 | -5.37% | 104.4 | 102.9 | 31.21 | 29.24 | 1.07× |
| angular | 10775.3 | 10496.9 | -2.58% | 146.6 | 148.7 | 169.83 | 167.88 | 1.01× |
