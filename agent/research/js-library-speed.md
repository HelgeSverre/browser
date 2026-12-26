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

**Input.** The matcher reads the bytes of an ASCII string where they are. Strings of up to 15 bytes live inside of a value and are copied to the workspace. Other strings are transcoded to UTF-16. The workspace remembers the last such text, so a loop over the matches of one string transcodes it once.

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
- A string above 16 bytes that is not ASCII is transcoded when a search moves to another text.

### 1.4 The tokenizer program

`programs/tokenizer-parser-interpreter` contains no regular expression, so nothing here changes it (1165 new, 1167 before, 838 QuickJS). Its time goes to the bytecode interpreter, copies of values and small objects. The library part is about a tenth: comparing strings with `<` and `includes`, `slice` convert both strings to arrays of code units first, even for one character.

### 1.5 Checking a change

- Compare generated patterns and inputs with QuickJS and Node. Both have quirks: Node may start a Unicode search between two surrogates, and QuickJS misses empty members of class strings inside of a lookbehind. Check a difference against the specification.
- `built-ins/RegExp` of Test262 covers the rules of backtracking and captures.
- A search has to stay linear where it was: a missing first character over a long text, and a failing greedy run at the start.
