# Content blocking engines

How three implementations work, and what we take from each. All were read, none was built or run. The [plan](content-blocking.md) applies these findings.

| Engine | Version read | Licence |
| --- | --- | --- |
| [adblock-rust](https://github.com/brave/adblock-rust) | 0.14.0 | MPL-2.0 |
| [uBlock Origin](https://github.com/gorhill/uBlock) | `1b6e0e0`, 23 December 2026 | GPL-3.0 |
| [Ladybird](https://github.com/LadybirdBrowser/ladybird) | `c532d036`, 24 December 2026 | BSD-2-Clause |

## What we take

| Idea | From | Our version |
| --- | --- | --- |
| Index each rule by its least-used token | Both engines | Same |
| Plain hosts in their own table | uBlock Origin | Same. 84% of network rules |
| Look for exceptions only after a block | Both | Same |
| Lazy regular expressions | adblock-rust | Same |
| Find options by looking for a valid name after `$` | uBlock Origin | Same |
| Generic hiding indexed by a class or id | Both | A shared index read by the style engine, keyed by the last compound instead of the first |
| User style sheet for hiding | Ladybird | A user cascade origin |
| Compiled rules in shared memory | Ladybird | Not needed in one process |
| Serialized engine | adblock-rust | Only if compiling at launch proves slow |

## adblock-rust

### Flow

```text
list text ─ parse ─ NetworkFilter ─ Blocker ──────── check(request) ─ BlockerResult
                  └ CosmeticFilter ─ CosmeticCache ─ selectors for a host, class or id
resources ────────────────────────── stand-ins and scriptlets by name
```

`FilterSet` collects lists and `Engine` compiles them. After compilation an engine is read only, except for tags and its regular expression cache. It has no network, file or DOM access. The caller supplies the request type and source URL, and applies every result.

### Parsing

- Splits options at the **last** `$` and then at every comma, without escapes. This misreads values that contain either.
- Rejects a rule with any unknown option.
- Does not evaluate `!#if` or `!#include`.
- Reads `Expires` in hours or days, from 1 hour to 14 days.
- Stores a rule as a 32-bit mask of types and flags, feature flags for modifiers, patterns, a host name, and domain hashes.

Not supported: `strict1p`, `strict3p`, `denyallow`, `header`, `ipaddress`, `permissions`, `replace`, `urlskip`, `uritransform`, `popunder`, `elemhide`, `specifichide`, `top`, and regular expressions in `domain=`.

### Index

A **token** is a run of at least two letters or digits. A run beside `*` or at an open end of the pattern may be part of a longer word in the URL, so it is not used.

1. Count how often each token occurs.
2. Store each rule once, under its rarest token. Very common tokens carry a penalty.
3. A rule without a token goes under each `domain=` host, or each `to=` host.
4. Everything else goes in bucket 0, which every request tests.

A request makes one hash per token and one per host suffix, then reads those buckets.

An optimizer joins bucket 0 rules that have the same options into one rule with many patterns. It skips rules with domains, a host anchor or a modifier.

### Decision

Rules are kept in separate lists: `important`, ordinary, exceptions, redirects, `removeparam`, `csp` and `generichide`.

1. Only `http`, `https`, `ws` and `wss` are checked.
2. Test `important` rules.
3. If none matched, test ordinary rules.
4. If an ordinary rule matched, test exceptions.
5. Find the redirect with the highest priority that no exception cancels.
6. Unless an `important` rule matched, apply `removeparam`.

The result can name a redirect although nothing blocked. The caller must check `matched` first.

`badfilter` compares a hash of the parsed rule. It covers the mask, modifier, domains, pattern and host.

### Matching a pattern

| Rule | Method |
| --- | --- |
| `\|\|host^` | Host equals the name or ends with it at a label boundary |
| `\|\|host` and a path | Find the host at a label boundary, then compare what follows |
| Plain text | Substring, prefix or suffix |
| With `*` or `^` | Converted to a regular expression at first use |
| `/regex/` | Compiled at first use |

An invalid expression never matches. The cache is swept every 30 seconds and drops an expression that has been idle for 180 seconds.

### Hiding

| Group | Lookup |
| --- | --- |
| A single class or id | Set |
| Starts with a class or id | Map from the first one to selectors |
| Other generic selectors | Always returned |
| Site-specific | Map from host hash to selectors |

The caller first asks for a host. It gets site-specific selectors, exceptions, scriptlets, procedural actions and a `generichide` flag. As the page grows, it asks again with new classes and ids, and passes the exceptions back.

### Serialized form

A FlatBuffer with a header: 4 magic bytes, a format version, a checksum and the crate version. A different format version is rejected, so the cache has to be rebuilt from the lists after an upgrade. Keep the lists.

## uBlock Origin

### Rule storage

Rules are compiled to numbers in one `Int32Array`. Chains of small tests share storage, and large host sets use a trie in WebAssembly. This avoids JavaScript objects. A flat Swift array gives us the same benefit without the machinery.

Tokens are cut to seven characters. Rules are divided by action, party and type before the token lookup. Plain hosts and match-everything rules have buckets of their own.

### Decision

1. Test block rules.
2. After a match, test exceptions.
3. After an exception, test `important` rules.

The order differs from `adblock-rust` and the result is the same.

A top-level document is tested twice: once for rules with `document`, then for rules without a type. The second kind counts only when the match ends where the host ends.

### Hiding

- Generic rules are grouped as in `adblock-rust`, by a class or id anywhere at the end or start of the selector.
- A content script watches the page and reports new classes and ids in batches.
- A single class or id never hides `body`.
- Generic rules do not reach into shadow trees.

### Stand-ins

There are 51 files. Most `redirect=` rules use a few neutral ones: `noopjs`, `1x1.gif`, `nooptext`, `noopmp3-0.1s`, `noopmp4-1s`, `noopframe`. The rest imitate named vendor scripts, such as an advertising SDK, so that pages keep working. `google-ima.js` alone has 108 uses.

### Updates

| Step | Behaviour |
| --- | --- |
| Interval | `Expires`, else 7 days |
| Pace | One list at a time, 120 seconds apart, oldest first |
| Source | A random mirror first for automatic updates, the origin first for manual ones |
| Timeout | 30 seconds without progress, not in total |
| Rejects | Empty text, HTML, a copy older than the stored one |
| Included files | One failure fails the list |
| Finish | Compile once, after the last list |

## Ladybird

Ladybird links `adblock-rust` and adds what a browser needs around it.

- The request check sits in Fetch, before the CORS preflight and the cache. It runs again just before the network load, because rules can change in between.
- A `file:` page is given a placeholder host, because the crate only accepts web URLs. A `blob:` source uses the URL inside it.
- Each document collects its classes and ids, including those in shadow trees, and builds a user style sheet. A changed class rebuilds it only when that name occurs in a generic rule and has not been seen before.
- Lists are stored in `ContentBlocking/Lists/<id>.txt` in the profile. It checks at launch and every 24 hours, with a 30 second timeout, and replaces files atomically.
- All 27 lists are off at first. A switch on the welcome page enables EasyList, EasyPrivacy and updates.
- Sites are excluded by exact host.
- Rules are compiled once and mapped into each web process. One change reported that private memory in a web process fell from 12.3 MB to 5.6 MB, with 6.5 MB shared.

It does not run scriptlets or procedural rules. [Issue 15497](https://github.com/LadybirdBrowser/ladybird/issues/15497) tracks the gaps.

## Differences to remember

| Case | uBlock Origin | adblock-rust | Ours |
| --- | --- | --- | --- |
| Two names on one hosts line | Skipped | Skipped | Both used |
| Line with only a host name | `\|\|host^` | Substring | `\|\|host^` |
| `$` in an option value | Handled | Misread | Handled |
| `!#if`, `!#include` | Handled | Ignored | Handled |
| `@@…$document` | Only lets the document load | Exception for the document | Open decision |
| Regular expression in `domain=` | Yes | Dropped | Yes |
| Tokenless rule with a broad `to=` | Kept | Dropped | Kept |
| `removeparam` with a regular expression | Yes | Rejected | Phase 5 |
