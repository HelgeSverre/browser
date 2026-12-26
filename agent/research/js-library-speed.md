# JavaScript library speed

How the built-in functions reach their speed, what they cost next to QuickJS and what limits the rest. The engine below them is described in [js-engine-speed.md](js-engine-speed.md). Paths are relative to `Sources/JavaScript/`.

All figures are CPU cycles or retired instructions on one M-series Mac, measured with `agent/js-bench/compare.mjs --cycles` and small kernels. Differences below 5% are noise.

## 1. Regular expressions

### 1.1 Design

| File | Content |
|---|---|
| `RegExpSyntax.swift`, `RegExpProperty.swift` | The parser and its tree |
| `RegExpProgram.swift` | The compiler: tree to `Int32` code, then an analysis of what can follow each choice |
| `RegExpCharacters.swift` | Character sets and case folding |
| `RegExpMatcher.swift` | The input, the reused memory and the matching loop |
| `RegExpOperations.swift` | `exec`, `test`, `match`, `matchAll`, `replace`, `search` and `split` on the matcher |
| `JSTextBuffer.swift` | Builds strings as bytes, and as code units from the first character that is not ASCII |

**Program.** One word per instruction, followed by its operands. It is a backtracking machine with an explicit stack, so neither the depth of a pattern nor the length of an input uses native stack. The compiler takes the tree with a work list for the same reason.

**Memory.** Each context keeps one workspace with the registers and the stack. A replacer that searches while its caller still uses the workspace gets one of its own. A choice on the stack is followed by the old values of the registers that change after it, so making a choice copies nothing.

**Input.** The matcher reads the bytes or code units of a string where they are (section 2.1). Strings that live inside of a value are copied to the workspace.

**Sets.** Two words hold the ASCII members. Everything above is all, nothing, all but line ends, or a table that the matcher fills when a character is first tested. A program owns its tables.

**Fewer choices.** After compiling, an analysis finds for each point in the code which characters can come next:
- A split whose two sides cannot start with the same character becomes a test of one character.
- A repeated set takes all it can and keeps no choice if what follows starts with none of its members (`runPossessive`).
- A repeated set that has to give characters back stops only where what follows can start.
- A choice between single characters is one set.
- The start of a search skips to a character that a match can start with. If the pattern starts with a greedy run and fails behind it, the search goes on after the run.

**Loops.** An iteration that consumes nothing is refused, as the specification says. If the body can never consume anything, one iteration stands for all of them.

**Step limits.** `maximumSteps` counts one step for each start that is ruled out and one for every 16 instructions or repeated characters. The same tick observes cancellation.

**Operations.** The specification describes `replace`, `match`, `split` and `matchAll` with calls of `exec`, reads of `flags` and accesses of `lastIndex` that a script can observe. `JSRegExpIntrinsics` holds the original methods, getters and `Symbol.species`, and compares them by identity with what the prototypes have now. As long as nothing differs and the pattern object has no properties of its own, the operation runs directly on the matcher and creates strings only for its result. Otherwise the general path runs step by step. A replacer can change any of this, so the general rules decide again where the specification reads again.

**Results.** An array for a match is created only once there is one. Its shape is fixed, and its element storage comes from a list of storage that earlier results gave back (`JSThreadHeap.takeElements`). A list grows only when a result misses it.

### 1.2 Measurements

Sections, thousand cycles:

| Section | New | Before | QuickJS |
|---|---:|---:|---:|
| strings/regexp | 126 | 1631 | 152 |
| newer/regexp-unicode-sets | 48 | 213 | 75 |

Kernels in one function, million cycles with the start of the shell (13 new, 7 QuickJS):

| Kernel | New | Before | QuickJS |
|---|---:|---:|---:|
| `match` with `/[\w.]+@[\w.]+/g` | 32 | 541 | 81 |
| `split` with `/;\s*/` | 31 | 2206 | 131 |
| `replace` with a function | 36 | 448 | 66 |
| `replace` with a template | 28 | 429 | 40 |
| case folding | 32 | 274 | 71 |
| `v` sets | 116 | 580 | 231 |
| search in a long text | 153 | 1095 | 224 |
| nested groups | 76 | 467 | 87 |
| `matchAll` with named groups | 92 | 512 | 89 |
| `exec` of a new literal | 43 | 174 | 34 |
| `exec` of a new literal with a lookbehind | 66 | 203 | 37 |
| `test` of a new literal with a lazy loop | 33 | 165 | 25 |
| sticky `exec` loop | 82 | 354 | 41 |

### 1.3 What limits the rest

The matcher itself is 12% of `strings/regexp`. Reference counting is 32%, allocating and freeing 27%, and the interpreter with the call of the native function 16%.

- The kernels that stay behind QuickJS create objects for next to no matching: a pattern object per iteration, or an array of two strings per word. A result needs an object, element storage, a slot buffer and up to two strings. Only the storage and the slot buffer are used again. Reusing the objects themselves belongs to the work on object allocation.
- A native call passes its arguments in an array and its receiver and result as retained values.

### 1.4 The tokenizer program

`programs/tokenizer-parser-interpreter` contains no regular expression, so nothing here changes it (1165 new, 1167 before, 838 QuickJS). Its time goes to the bytecode interpreter, copies of values and small objects.

### 1.5 Checking a change

- Compare generated patterns and inputs with QuickJS and Node. Both have quirks: Node may start a Unicode search between two surrogates, and QuickJS misses empty members of class strings inside of a lookbehind. Check a difference against the specification.
- `built-ins/RegExp` of Test262 covers the rules of backtracking and captures.
- A search has to stay linear where it was: a missing first character over a long text, and a failing greedy run at the start.

## 2. Strings, dates, URIs, JSON, BigInt and Math

### 2.1 Strings

| File | Content |
|---|---|
| `JSString.swift` | The value and its four forms, concatenation, comparison and parts |
| `JSTextStorage.swift` | The memory of a string that does not fit into a value |
| `JSTextView.swift` | Reads the characters of any form, and searches them |
| `JSTextBuffer.swift` | Builds a string from parts |
| `JSString+Operations.swift` | Trimming, padding, replacing, splitting, case and normalization |
| `Intrinsics+String.swift` | The functions of `String.prototype` |
| `JSCharacterMap.swift` | Tables of case mappings and decompositions, filled 64 characters at a time |
| `JSCollationTable.swift` | The order of ASCII for a collator |

**Forms.** A string is one of these, and equal texts always have the same form:

| Form | Text | Place |
|---|---|---|
| `packed` | up to 16 ASCII characters | in the value |
| `short` | up to 8 code units, one of them not ASCII | in the value |
| `narrow` | longer ASCII | a storage with one byte for each character |
| `wide` | any other | a storage with code units, whose surrogates may be unpaired |

The value stays 24 bytes. No string is transcoded or cached for a function, and none becomes a Swift `String` unless a system function needs one.

**Adding.** The first concatenation makes a storage of the exact size, because most strings are complete then. The next one makes twice the room. A string that ends where the used part of its storage ends grows in place. An atomic mark decides who may write there, because strings are shared between threads.

**Building.** `JSTextBuffer.build` starts with 512 bytes on the stack and allocates only the string. A function that knows the length of its result writes into the storage of the string at once.

**Collation.** `localeCompare` and `Intl.Collator` compare ASCII by two weights per character, which are read from the collator's sort keys after its first 1000 comparisons, because reading them takes as long as thousands of comparisons. Characters that a locale contracts, like `ch`, and all others go to the library.

**Iteration.** `for of` and spread read the characters of a string without an iterator as long as `String.prototype[Symbol.iterator]` and `next` are the original ones (`JSPropertyGuard`).

### 2.2 Other functions

- **Direct bodies.** The common string, `Math`, `Date`, `BigInt` and `Number` functions take their arguments from the registers when these have the expected types (`JSDirectBody`). Anything that can run a script goes to the general body.
- **Dates** (`JSTime.swift`) use integer calendar arithmetic with 400-year periods. Foundation is only asked for the offset of the local zone. The ISO text is written digit by digit, and the interchange format is parsed before any other.
- **URIs** are encoded and decoded in one pass with a bitmap of the characters that stay.
- **JSON** (`JSONText.swift`). The parser has no recursion: open containers are on a list, and all values on one stack. It expects each object to have the names of the last one at the same depth, and compares them with the text. A match needs no string, no key and no shape lookup. The writer walks the shape of an ordinary object and writes into one buffer. Both keep their memory for the next call.
- **BigInt** holds up to 128 bits in the value. Longer ones have an array of 64-bit words. Division multiplies by a reciprocal, and decimal text takes 19 digits per step.
- **Global names of more than 16 characters** such as `encodeURIComponent` are read through the cache of the global object like shorter ones.

### 2.3 Measurements

Sections, thousand cycles. All are from one run of the comparison over all sections:

| Section | New | Before | QuickJS |
|---|---:|---:|---:|
| strings/concatenate | 1034 | 1874 | 1262 |
| strings/char-codes | 406 | 506 | 433 |
| strings/unicode | 102 | 478 | 122 |
| strings/json | 1312 | 3777 | 1341 |
| numbers/math-library | 1677 | 3146 | 2068 |
| strings/uri-and-date | 393 | 3152 | 387 |
| strings/library | 727 | 5654 | 585 |
| numbers/bigint | 359 | 555 | 203 |

Kernels in one function, million cycles with the start of the shell (15 new, 6 QuickJS):

| Kernel | New | Before | QuickJS |
|---|---:|---:|---:|
| `trim` | 38 | 890 | 23 |
| `split` | 133 | 401 | 165 |
| `indexOf` | 16 | 138 | 42 |
| `toLowerCase` | 33 | 136 | 96 |
| `replaceAll` | 37 | 189 | 41 |
| `normalize` | 20 | 53 | 53 |
| `localeCompare` | 55 | 352 | 53 |
| template with three parts | 90 | 189 | 66 |
| `join` | 48 | 170 | 50 |
| `for of` over a string that is not ASCII | 81 | 582 | 105 |
| `encodeURIComponent` | 88 | 1905 | 61 |
| `decodeURIComponent` | 52 | 184 | 43 |
| `new Date` with a number | 60 | 87 | 36 |
| `toISOString` | 35 | 182 | 115 |
| `JSON.stringify` | 33 | 852 | 88 |
| `JSON.parse` | 61 | 296 | 80 |
| `JSON.parse` with a reviver | 110 | 218 | 67 |
| BigInt addition | 8 | 59 | 13 |
| BigInt Fibonacci with a variable | 20 | 60 | 16 |
| BigInt Fibonacci with `[a, b] = [b, a + b]` | 101 | 147 | 54 |
| BigInt product of 39 factors | 40 | 192 | 24 |

### 2.4 What limits the rest

The cycles of the sections that stay behind go to the interpreter and to objects:

- **numbers/bigint.** The section swaps two values with `[a, b] = [b, a + b]`, which creates an array and an iteration each time. With a third variable the same loop costs 6% of that above the empty loop. The arithmetic itself is a small part.
- **strings/library.** By profile 41% interpreter and calls, 33% retain and release, 13% allocation and 11% the string functions. Without any string function it would still need most of what QuickJS takes.
- **A string that does not fit into a value** costs about 1000 instructions more than in QuickJS, to allocate and free. The Swift runtime looks up a malloc type for the class and checks the system version on every allocation, which is a seventh of the time of a `trim`. Building a text in one step instead of two saves one such string.
- **A `new Date`** needs about as much as a `new Object`, which is 2.5 times QuickJS.
- **A callback**, as for the reviver of `JSON.parse`, passes its arguments in an array.

### 2.5 Checking a change

- Compare generated texts with Node and QuickJS: empty, long, not ASCII and with unpaired surrogates, for every function. A form that is not canonical shows up as two equal strings that differ.
- Node differs in dates: it uses historical zone offsets and accepts more texts in `Date.parse`.
- Collation has to be checked in locales that contract or reorder letters (`cs`, `sv`, `nb`, `th`).
