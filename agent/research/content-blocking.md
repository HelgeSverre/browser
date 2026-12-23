# Content blocking

Plan for a Swift content blocker that uses existing filter lists and keeps them current in the profile. Tracked in [issue 1606](https://github.com/HelgeSverre/browser/issues/1606).

- [Filter list syntax](filter-list-syntax.md) says how to parse the lists.
- [Content blocking engines](content-blocking-engines.md) describes `adblock-rust`, uBlock Origin and Ladybird.

## Recommendation

1. Write our own parser and matcher in a new `ContentBlocking` target. Plain host rules go in a dictionary, everything else in token buckets.
2. Check each request in `BrowserSession`, before a connection opens and again after each redirect.
3. Hide elements with a shared rule index in a new **user** cascade origin. Do not generate a style sheet for each page.
4. Keep raw lists in `<profile>/adblocker/` and compile them at launch. A compiled cache is not needed until a measurement says so.
5. Ship network blocking, updates and plain hiding rules first. They cover about 97% of the rules in the measured lists.

## What the lists contain

Ten lists downloaded on 24 December 2026: EasyList, EasyPrivacy, EasyList Cookie, five uBlock Origin lists (filters, privacy, badware, unbreak, quick fixes), a Nordic list and Peter Lowe's hosts file. Together they hold 203,893 lines and 6.2 MB. The counts include every `!#if` branch and do not follow `!#include`.

| Rule kind | Count | Share | Phase |
| --- | ---: | ---: | --- |
| Network rules | 129,829 | 68.6% | 1 |
| Hosts file entries | 3,580 | 1.9% | 1 |
| Generic hiding | 29,252 | 15.5% | 3 |
| Site-specific hiding | 21,475 | 11.3% | 3 |
| Hiding exceptions | 860 | 0.5% | 3 |
| Scriptlets, including exceptions | 3,338 | 1.8% | Later |
| Procedural hiding | 606 | 0.3% | Later |
| Hiding with an action, such as `:style()` | about 270 | 0.1% | 3 or later |
| HTML and response header filters | 74 | under 0.1% | Not planned |
| All rules | 189,271 | | |

Some procedural rules also have an action, so the rows overlap slightly.

Facts that shape the engine:

- **84% of network rules are only `||host^`** with or without options (108,838), and 82% of network rules have no options at all (106,894).
- 20,684 network rules need pattern matching. Under the least-used token of each rule they fill 13,761 buckets. The median bucket holds one rule and the largest 161.
- 617 pattern rules have no usable token. All but 283 of them can be indexed by `domain=` or `to=`.
- 308 rules are regular expressions. `NSRegularExpression` accepts all of them. Swift's `Regex` rejects one.
- 94% of generic hiding rules are one class or one id (27,547). All but one are distinct.
- 1,196 hiding rules use `:has()`, which our selector engine already parses.
- 23 rules contain a later `$` that is not the option separator. Splitting at the last `$` breaks them.
- One list starts with a byte order mark.

The most used options are `third-party` (6,668), `document` (4,045), `domain` (3,757), `script` (3,185), `popup` (2,839), `image` (1,569), `all` (1,517) and `xmlhttprequest` (802). The most used modifiers are `redirect` (505), `removeparam` (234), `urlskip` (218) and `redirect-rule` (181).

## Feasibility in Swift

A throwaway release build read all ten files, sorted network rules into a host table and token buckets, and looked up 20,000 synthetic URLs. Apple M2 Max, macOS 15.6, three runs, one thread.

| Measurement | Result |
| --- | --- |
| Read and index all ten lists | 82 to 89 ms |
| Added resident memory | 15 MB, including the raw text |
| Lookup per URL | 1.9 to 2.2 µs |
| Candidates per URL | 65, plus the unindexed rules |
| Compile all 308 regular expressions | 10.5 ms |

This probe did not parse options, evaluate candidates or index hiding rules. It shows that the approach fits, not what the finished engine will cost.

### Budget to measure against

Use EasyList and EasyPrivacy in a release build.

| Cost | Target |
| --- | --- |
| Compile at launch, off the main thread | under 150 ms |
| Decision for one request, median | under 20 µs |
| Decision for one request, 99th percentile | under 200 µs |
| Memory for compiled rules | under 40 MB |
| Style time added to a page with no matching rule | under 3% |

## Architecture

```text
Browser      settings, menu, blocked page, list catalogue, update schedule
  │
Web          document context for each request, hiding rules for each page
  │
Networking   BrowserSession asks the filter before each hop
  │
ContentBlocking   parser, matcher, hiding index, update decisions (no I/O)
  │
Platform     PrivateFile, public suffix rules
```

`ContentBlocking` has no network or file access, so tests pass it text and read decisions. `PublicSuffixRules.generated.swift` is internal to Networking today. Move it to `Platform`, because the matcher needs it for party checks and `name.*` domains.

### Main types

```swift
/// Immutable after compilation and shared by every tab.
package final class FilterEngine: Sendable {
    package init(lists: [FilterList], environment: PreprocessorEnvironment)
    package func decision(for request: FilterRequest) -> FilterDecision
    package func hidingRules(for document: FilterDocument) -> HidingRules
    package let summary: CompilationSummary  // applied and skipped rules, by list and reason
}

package struct FilterRequest: Sendable {
    let url: FilterURL            // lowercased bytes, original bytes, host range
    let source: FilterHost?       // the document that made the request
    let type: FilterResourceType
    let method: String
    let isThirdParty: Bool
}

package enum FilterDecision: Sendable {
    case allow
    case block(RuleReference)
    case allowedByException(RuleReference, wouldBlock: RuleReference)
}
```

`RuleReference` holds a list number and a byte range, so the developer panel can show the exact line without keeping a string for each rule.

### Compiled rules

| Store | Contents |
| --- | --- |
| Host table | Host to flags or rule numbers, for `\|\|host^` and hosts entries |
| Token buckets | Token hash to rule numbers |
| Source host buckets | Host hash to rule numbers, for tokenless rules with `domain=` |
| Target host buckets | Host hash to rule numbers, for tokenless rules with `to=` |
| Unindexed | The few rules that every request must test |
| Rule arrays | Type mask, party, flags, pattern range, option index |

Keep one set for blocking, one for exceptions, one for `important` rules and one for each modifier. Keep rules in flat arrays and refer to them by `UInt32`. An object for each of 130,000 rules would spend most of its time on reference counting.

Compare the stored bytes after a hash match. A collision in an exception table would let a request through.

### Matching one request

1. Allow at once when blocking is off, the top-level site is excluded, or the scheme is not `http`, `https`, `ws` or `wss`.
2. Walk the host suffixes (`a.b.example`, `b.example`, `example`) through the host table.
3. Hash the URL's tokens once. Test each candidate's cheap fields first: type, party, method, domains, then the pattern.
4. On a match among `important` rules, block.
5. On a match among ordinary rules, look for an exception. With none, block.
6. Apply modifiers in later phases.

Exceptions are only looked up after a block matches, so an ordinary request pays for one pass.

## Integration points

Line numbers are from `c37328dfa`.

### Network

Every production load goes through `BrowserSession`. Two places already stop URLs that automation blocks, and the filter belongs beside them:

| Place | Covers |
| --- | --- |
| `BrowserSession.request`, [line 874](../../Sources/Networking/BrowserSession.swift) | Navigations, frames, subresources, `fetch()`, beacons, media, workers. Runs for every redirect hop |
| `BrowserSession.openWebSocket`, [line 384](../../Sources/Networking/BrowserSession.swift) | WebSocket connections |

Work needed there:

1. **Pass the document and type explicitly.** `RequestOptions.initiator` is not the document for a font or import that a style sheet requests. `Resources` passes the sheet's URL as the referrer, and `fetch` uses that as the initiator. `domain=` rules would then match the wrong host. Add a `FilterContext` with the document URL, top-level URL and resource type.
2. **Fill gaps in the type.** `RequestDestination` has no value for beacons, event sources or `fetch()`; all arrive as `.empty`. `fetchMediaRange` always says `.video`, which is fine because audio and video share the `media` type.
3. **Check before the preflight.** Line 874 already runs before CORS, cookies and headers. A blocked request must not send an `OPTIONS` request.
4. **Name the failure.** `NetworkLog.fail` has no case for `blockedByClient`, so a blocked request shows as "Network error" ([line 289](../../Sources/Networking/NetworkLog.swift)). Add `.blocked("Content blocker")` with the list and rule.
5. **Look like a network failure to the page.** `fetch()` rejects with `TypeError`, an image fires `error`, a frame stays empty.
6. **Apply changes on reload.** The check runs before the session's HTTP cache, so a cached file is checked again. An open page keeps what it already loaded until the user reloads it.

| Our request | List type |
| --- | --- |
| Top-level navigation | `document` |
| Frame | `subdocument` |
| Embedded object | `object` |
| Script, worker | `script` |
| Style sheet | `stylesheet` |
| Image, icon | `image` |
| Font | `font` |
| Audio, video | `media` |
| `fetch()`, XHR, event source | `xmlhttprequest` |
| Beacon | `ping` |
| WebSocket | `websocket` |
| Window opened by script | `popup`, and `document` |
| Anything else | `other` |

A blocked top-level document needs a page that names the rule and offers to continue. A silent failure would look like a broken site.

### Hiding elements

`Origin` has no user level ([line 1888](../../Sources/CSS/CSS.swift)):

```swift
enum Origin: Int, Sendable { case userAgent, presentation, author }
```

Insert `user` between `userAgent` and `presentation`. `Candidate.precedes` already reverses origins for important declarations, so an important user rule then beats every author rule, as [CSS Cascade 5 §6.1](https://www.w3.org/TR/css-cascade-5/#cascade-sort) requires. `revert` in an author sheet has to roll back to the user origin as well as the user agent's. The code at line 1913 accepts only the user agent.

**Share the generic rules between pages.** Ladybird and uBlock Origin collect a page's classes and ids, ask the engine for matching selectors, and build a style sheet. They do that because rules and pages live in different processes. Our style engine looks up each element's id, classes and tag in `RuleBuckets` ([line 1475](../../Sources/CSS/CSS.swift)). It can consult one shared, immutable index the same way:

- No page survey and no rebuild when a class changes.
- Selectors are stored as text and parsed at the first lookup that hits. Few of the 29,252 are ever needed.
- A page adds only its site-specific rules, its exceptions and the 680 generic rules without a class or id.

Do not add the generic rules to each `StyleSheet`. `attributeSelectorNames` ([line 32](../../Sources/CSS/CSS.swift)) and other methods visit every rule in a sheet, so 27,000 extra rules would slow every page. Give `StyleSheet` a separate reference to the shared index with its aggregates computed once.

Other rules:

- A single class or id never hides `html` or `body`.
- An invalid selector drops that rule only, never its neighbours.
- `generichide` turns off generic rules, `specifichide` the site's own and `elemhide` both.
- Apply site-specific rules before the first paint. Hiding later moves the page under the reader.

### Profile and settings

| Need | Existing code |
| --- | --- |
| Profile folder | `UserProfile.storageDirectory`, which IndexedDB already uses for a folder of its own |
| Private folders and atomic replacement | `PrivateFile.ensurePrivateDirectory` and `PrivateFile.write` |
| Read-only profile in a second process | `UserProfile.isReadOnly` |
| On or off, lists, excluded sites | A profile store named `content-blocking` |
| Settings | `SettingsPage+Privacy.swift` |
| Per-site switch | The "…" menu and a shortcut, without a new toolbar button |

Keep the blocker off for headless and automation sessions unless a flag enables it. Otherwise conformance runs and page comparisons would depend on that day's lists. `Page.setAdBlockingEnabled` accepts the command and does nothing today ([line 175](../../Sources/Automation/CDP/CDPPageAndEmulation.swift)). Chrome defines it as a switch for its own ad filter, so connect it to the session's filter.

## Lists on disk

```text
<profile>/
├── content-blocking.json      user choices: on or off, lists, excluded sites
└── adblocker/
    ├── state.json             update state for each list
    ├── my-filters.txt         the user's own rules
    └── lists/
        ├── easylist.txt       bytes as downloaded
        ├── nordic.txt
        └── nordic/            included files of one list
            └── <sha256 of the relative path>.txt
```

- User choices stay outside `adblocker/`. Deleting the folder then costs one download and loses only `my-filters.txt`. If that is not acceptable, move that file beside the choices.
- Store the bytes as received. A new parser version can then reread them without a download.
- Name files from our own list id or a hash, never from a path in a list.
- For a custom subscription the id is a hash of its URL.
- A read-only profile reads the folder and never updates it. A memory profile keeps lists in memory.

`state.json` uses the `{value, version}` envelope of other profile files:

```json
{
  "version": 1,
  "value": {
    "easylist": {
      "url": "https://easylist.to/easylist/easylist.txt",
      "etag": "W/\"6b2c5709-21de3d\"",
      "lastModified": "Wed, 23 Dec 2026 23:18:00 GMT",
      "title": "EasyList",
      "checkedAt": "2026-12-24T00:26:00Z",
      "changedAt": "2026-12-24T00:26:00Z",
      "expiresAfter": 345600,
      "failures": 0,
      "sha256": "…",
      "parts": []
    }
  }
}
```

If the hash does not match the file, treat the list as missing and download it without conditional headers.

## Updates

### When

- A list is due when `checkedAt + expiresAfter + spread` has passed.
- `expiresAfter` comes from `! Expires:`. Without it use 7 days, as uBlock Origin does. Never go below 4 hours, which protects the list servers.
- `spread` is a random 0 to 10% of the interval, chosen at each check, so that clients do not arrive together.
- Look for due lists two minutes after launch, every hour after that, and after the Mac wakes. Download one list at a time.
- **Update now** ignores the due time and keeps the conditional headers.

### How

1. Request over HTTPS with `If-None-Match` and `If-Modified-Since`. Use a session of its own without cookies, referrer or the page cache, and do not filter it.
2. On `304`, set `checkedAt` and stop.
3. On `200`, decode as UTF-8 with replacement. Reject an empty body and a body that starts with `<` and ends with `>`, which is an error page.
4. Fetch each `!#include` that the preprocessor keeps. If one fails, fail the whole list. A list with a missing part can block more than its author intended.
5. Reject a copy whose `! Last modified:` is older than the stored one. A stale mirror must not undo an update.
6. Compile in the background. Reject a list that yields no rules.
7. Write the parts, then the main file, then `state.json`.
8. After all due lists, replace the engine once. Requests in progress keep the old one.

A failure leaves the old files and rules in place. Retry after 1 hour, doubling to at most 24 hours, and honour `Retry-After`. Settings shows the last success and the last error.

| Server, 24 December 2026 | Size | Compressed | `ETag` | `Last-Modified` |
| --- | ---: | ---: | --- | --- |
| EasyList | 2,219,581 | 786,376 | `304` | `304` |
| uBlock filters, source | 455,137 | 114,962 | `304` | `304` |
| uBlock filters, combined | 1,947,666 | 560,815 | `304` | `304` |
| Peter Lowe | 95,949 | not compressed | none sent | `304` |

Send both headers because one server has no `ETag`. The combined uBlock file already contains its included files, so it needs one request instead of eleven.

uBlock Origin also publishes patches between versions. Skip them at first. A full EasyList download costs 0.8 MB every four days, and patches add a second format, checksums and a fallback path. The format is described in [filter list syntax](filter-list-syntax.md#incremental-updates).

### First run

There are no lists until the first download finishes. Do not hold up browsing for it. On later launches the lists are on disk, so let the first navigation wait for compilation. Otherwise the restored tabs load unfiltered.

### Catalogue

| List | Address | Suggested |
| --- | --- | --- |
| EasyList | `https://easylist.to/easylist/easylist.txt` | On |
| EasyPrivacy | `https://easylist.to/easylist/easyprivacy.txt` | On |
| uBlock filters | `https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt` | On |
| uBlock privacy, badware, unbreak, quick fixes | Same folder: `privacy`, `badware`, `unbreak`, `quick-fixes` | On |
| Peter Lowe | `https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext` | Off |
| EasyList Cookie | `https://secure.fanboy.co.nz/fanboy-cookiemonster.txt` | Off |
| Nordic | [DandelionSprout/adfilt](https://github.com/DandelionSprout/adfilt) | Offer when a preferred language is Nordic |

The unbreak list repairs sites that the other uBlock lists break, so enable them together. The catalogue is data in the Browser target. Users can add any HTTPS address.

## Licences

| Source | Licence | Consequence |
| --- | --- | --- |
| `adblock-rust` | MPL-2.0 | Reference only |
| uBlock Origin code and scriptlets | GPL-3.0 | Reference only |
| uBlock lists | GPL-3.0 | Download at run time |
| EasyList, EasyPrivacy | GPL-3.0 or CC BY-SA 3.0 | Download at run time |
| Peter Lowe | Own licence, non-commercial | Off by default, download at run time |

Our code is MIT. Describe behaviour and implement it from these notes, without copying source. Do not commit or bundle list files. Tests use small rules written for the test with reserved names such as `ads.example`.

Replacement files for `redirect=` must be our own: an empty script, a transparent pixel, an empty document, silence. uBlock Origin also ships stand-ins for named vendor scripts. Those are GPL, and naming vendors in engine code conflicts with the source independence rule. They need a separate decision.

## Risks

| Risk | Handling |
| --- | --- |
| A list breaks a site | Per-site switch, the rule shown in the developer panel, updates every few days |
| A misread rule blocks too much | Drop any rule with an unknown option, and count it |
| A dropped exception blocks too much | Report skipped exceptions separately. Treat them as defects |
| A hostile custom list | No scriptlets, `replace` or `urlskip` from custom lists. CSS values cannot load URLs |
| A slow regular expression | Compile at first use, test cheap options first, record time per rule in debug builds |
| A site detects blocking | Out of scope until redirect stand-ins and scriptlets exist |

## Phases

Each phase works on its own and gets its own issue.

| Phase | Contents | Acceptance check |
| --- | --- | --- |
| 1. Network | Parser, preprocessor, matcher, `FilterContext`, session check, developer panel reason | A local page has a script, image, frame, font, beacon and socket blocked, and an exception lets one through |
| 2. Lists | `adblocker/`, catalogue, updates, on or off, per-site switch | A local server sees one full download, then a `304`. A cut or failed download leaves the old rules working |
| 3. Hiding | User origin, shared index, exceptions, `:style()` | An author rule with `!important` cannot show a hidden element |
| 4. Documents and windows | Blocked page with a way to continue, `popup` | A blocked navigation names its rule and can continue |
| 5. Modifiers | `redirect`, `redirect-rule`, `removeparam`, `csp`, `permissions` | Each has a precedence test |
| 6. Later | Procedural hiding, scriptlets | Decide after measuring what phases 1 to 5 miss |

Until phase 4, do not block top-level documents.

### Tests

- **Parser:** a table of lines and expected results, including the difficult lines in [filter list syntax](filter-list-syntax.md#difficult-lines).
- **Matcher:** one case for each option and precedence rule. Check the index against a second implementation that tests every rule in turn. Both must agree on generated rules and URLs.
- **Updates:** a fake clock and server cover `200`, `304`, a failed include, an HTML error page, an older copy and a read-only profile.
- **Real lists:** a tool outside `swift test` compiles downloaded lists and reports skipped rules, time and memory. Compare its decisions with `adblock-rust` on a set of URLs and explain each difference.

## Decisions for Helge

1. **On by default?** Suggested: on, with the seven lists above.
2. **What does the per-site switch cover?** Suggested: the registrable domain, so `www.example.com` and `example.com` agree. Ladybird uses the exact host.
3. **Should `@@…$document` turn off blocking on a page?** Adblock Plus does. uBlock Origin only lets the document itself load. Suggested: follow uBlock Origin.
