# Content blocking

How the Swift content blocker uses existing filter lists and keeps them current in the profile, and why it works this way. Tracked in [issue 1606](https://github.com/HelgeSverre/browser/issues/1606).

- [Filter list syntax](filter-list-syntax.md) says how to parse the lists.
- [Content blocking engines](content-blocking-engines.md) describes `adblock-rust`, uBlock Origin and Ladybird.

## Where things are

| Part | Source |
| --- | --- |
| Parser, matcher, stand-ins, scriptlets | `Sources/ContentBlocking`. No network or file access |
| The check for each request | `ContentBlocker` and `BrowserSession` in `Sources/Networking` |
| Storage and updates | `Sources/Networking/FilterLists` |
| Hiding in the cascade | `HidingIndex` and `UserStyles` in `Sources/CSS` |
| Procedural hiding, scriptlets and collapsed elements in a page | `Sources/Web` |
| Settings, menu, blocked page, list catalogue | `Sources/Browser/AdBlocker` |

- **Turned on** by default in a normal window. Off with `--headless`, with `--remote-debugging-port` and for a profile in memory, so that tests and page comparisons do not depend on the day's lists. `--ad-blocker=on` or `off` decides for one launch, and `Page.setAdBlockingEnabled` for a remote session.
- **`FilterContext`** travels with `ResourceRequestPolicy`. It holds the document, the tab and, for a new window, the page that opened it. A frame without a host, such as `srcdoc`, follows the rules of its parent.
- **Rules apply on reload.** An open page keeps what it already loaded.

### Differences from the plan below

The rest of this document is the plan as it was reviewed. The result differs here:

| Plan | Result |
| --- | --- |
| Modifiers in phase 5 | Built with the matcher in phase 1, because they share its index |
| Version folders named by date | Named by UUID |
| Check for updates after the Mac wakes | A continuous clock, which counts the time asleep |
| Blocked page in the tab | A question on the window, with the rule and its list |
| `popup` rules | Close a window that a script opened. Our scripts can only open windows on their own origin, so these rules seldom matter. `popunder` and the exemption for a link that the user just clicked are not implemented |
| Blocked images and frames keep their space | They take no space |
| Procedural hiding and scriptlets later | Implemented, see below |
| Exact lines of a list with `!#if` | An unknown condition keeps both branches, as in uBlock Origin |

An animation that starts on a hidden element never runs, because the animation code passes over `display: none`.

### Procedural hiding

`ProceduralSelector` turns a selector such as `.card:has(span:has-text(Sponsored))` into steps. `ProceduralHiding` runs them once before each layout of the page, so many script changes cost one run.

- Supported: `has-text`, `min-text-length`, `matches-attr`, `matches-css` and its `before` and `after` forms, `matches-path`, `upward`, `watch-attr`, `remove`, `remove-attr`, `remove-class`, and `has` and `not` around any of them. `xpath` works only for `..` paths.
- A rule must name its sites. No generic rule in the measured lists needs steps.
- `html` and `body` are never hidden or removed.
- An element hidden because of its style stays hidden. Hiding it changes the style that the rule reads, so it would otherwise flicker.

### Scriptlets

`ScriptletLibrary` holds our own implementations, written from the public documentation of the syntax. A page evaluates the ones it needs before its own scripts, in the page's world.

| Trust | Lists | May use |
| --- | --- | --- |
| None | Lists that the user adds by address | No scriptlets |
| Scriptlets | EasyList, EasyPrivacy and other catalogue lists, and the user's own rules | Scriptlets whose arguments are limited to harmless values |
| Full | uBlock lists | Also `trusted-` scriptlets, which put any value into a page |

An `elemhide` exception does not stop scriptlets. `example.com#@#+js()` does.

### Status in Settings

Each list in use shows one status beside its switch: "Downloading", then "Preparing" until its rules are counted, then the number of rules. After a failed update the number stays, with a warning mark, because the old copy still works. "Not downloaded" in the error colour means that the list does nothing. The reason goes on a line of its own under the description.

### Cookie and consent popups

Two optional lists, both off by default, in a group of their own in Settings:

| List | Handles |
| --- | --- |
| EasyList Cookie | Notices in the page, and the script of common consent providers on the sites it names |
| Consent and accept-or-pay walls | Full-window popups that the first list leaves, and the scroll lock behind them |

- **We maintain the second list** in [a repository of its own](https://github.com/HelgeSverre/browser-filter-lists). Site names stay out of this one, and a corrected rule reaches users without a release.
- **They never accept tracking.** Lists in this group have no trust, so the engine drops every scriptlet, and with it every rule that could click a button or write a cookie.
- **uBlock's own cookie list is left out.** It clicks "Accept" on some sites. Without scriptlets it hides some popups whose page then stays locked.
- **Scrolling** needs a rule for each site: `html.locked > body:style(position: static !important; overflow: auto !important)`.
- **An exception in any list cancels an equal selector in all lists.** The Nordic list does this to one common spelling, so check a new rule with that list on.

## What the lists contain

Ten lists downloaded on 24 December 2026: EasyList, EasyPrivacy, EasyList Cookie, five uBlock Origin lists (filters, privacy, badware, unbreak, quick fixes), a Nordic list and Peter Lowe's hosts file. Together they hold 203,893 lines and 6.2 MB. The counts include every `!#if` branch and do not follow `!#include`.

| Rule kind | Count | Share | Phase |
| --- | ---: | ---: | --- |
| Network rules | 129,829 | 68.6% | 1 |
| Hosts file entries | 3,580 | 1.9% | 1 |
| Generic hiding | 29,252 | 15.5% | 3 |
| Site-specific hiding | 21,475 | 11.3% | 3 |
| Hiding exceptions | 860 | 0.5% | 3 |
| Scriptlets, including exceptions | 3,338 | 1.8% | 6 |
| Procedural hiding | 606 | 0.3% | 6 |
| Hiding with an action, such as `:style()` | about 270 | 0.1% | 3 or later |
| HTML and response header filters | 74 | under 0.1% | Not planned |
| All rules | 189,271 | | |

Some procedural rules also have an action, so the rows overlap slightly.

Phases 1 and 3 together apply about 93% of all rules. Of the network rules, 6,589 cover only documents or popups and wait for phase 4. Another 1,476 carry a modifier that comes later or never. Two thirds of the badware list waits for phase 4.

Facts that shape the engine:

- **84% of network rules are only `||host^`** with or without options (108,838), and 82% of network rules have no options at all (106,894).
- 20,684 network rules need pattern matching. Under the least-used token of each rule they fill 13,761 buckets. The median bucket holds one rule and the largest 161.
- 617 pattern rules have no usable token. All but about 300 of them can be indexed by `domain=` or `to=`.
- 308 rules are regular expressions. `NSRegularExpression` accepts all of them. Swift's `Regex` rejects one. 303 contain a literal token that can index them.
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
| Run the 47 expressions without a domain on one URL | 47 µs |
| Run all 308 on one URL | 270 to 350 µs |

This probe did not parse options, evaluate candidates or index hiding rules. It shows that the approach fits, not what the finished engine will cost.

The last two rows rule out testing every expression on every request. Index them by a literal token, like other rules.

### Budget to measure against

Use a release build. The time to compile is for the seven suggested lists, the rest is for a page load with them.

| Cost | Target |
| --- | --- |
| Compile at launch, off the main thread | under 300 ms |
| Decision for one request, median | under 20 µs |
| Decision for one request, 99th percentile | under 200 µs |
| Memory for compiled rules | under 40 MB |
| Style time added to a page with no matching rule | under 3% |

A debug build runs byte loops many times slower. Compile `ContentBlocking` with `-O` in debug, as `Package.swift` already does for `VP8`.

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

`ContentBlocking` has no network or file access, so tests pass it text and read decisions. `PublicSuffixRules.generated.swift` is internal to Networking today. Move it to `Platform`, because the matcher needs it for party checks and `name.*` domains. Its lookup functions are `fileprivate` in `BrowserSession.swift` (line 1845) and move with it.

### Main types

```swift
/// Immutable after compilation and shared by every tab.
package final class FilterEngine: Sendable {
    package init(lists: [FilterList], environment: PreprocessorEnvironment)
    package func decision(for request: FilterRequest) -> FilterDecision
    package func hidingRules(for document: FilterDocument) -> HidingRules  // selector text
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

`ContentBlocking` cannot see the CSS parser. It returns selectors as text, Web passes them on, and CSS validates and indexes them. Invalid selectors are therefore counted in CSS and added to the summary by Web.

`RuleReference` holds a list number and a byte range, so the developer panel can show the exact line without keeping a string for each rule.

### Compiled rules

| Store | Contents |
| --- | --- |
| Host table | Host to flags or rule numbers, for `\|\|host^` and hosts entries |
| Token buckets | Token hash to rule numbers. Regular expressions use a literal token that every match must contain |
| Source host buckets | Host hash to rule numbers, for tokenless rules with `domain=` |
| Target host buckets | Host hash to rule numbers, for tokenless rules with `to=` |
| Unindexed | The few rules that every request must test. Measure this group, because it sets the cost of each request |
| Rule arrays | Type mask, party, flags, pattern range, option index |

Keep one set for blocking, one for exceptions, one for `important` rules and one for each modifier. Keep rules in flat arrays and refer to them by `UInt32`. An object for each of 130,000 rules would spend most of its time on reference counting.

Compare the stored bytes after a hash match. A collision in an exception table would let a request through.

### Matching one request

1. Allow at once when blocking is off, the top-level site is excluded, or the scheme is not `http`, `https`, `ws` or `wss`.
2. Walk the host suffixes (`a.b.example`, `b.example`, `example`) through the host table.
3. Hash the URL's tokens once. Test each candidate's cheap fields first: type, party, method, domains, then the pattern. Run a regular expression last.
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

1. **Pass the document and type explicitly.** `RequestOptions.initiator` is not the document for a font or import that a style sheet requests. `Resources` passes the sheet's URL as the referrer, and `fetch` uses that as the initiator. `domain=` rules would then match the wrong host. `RequestOptions.topLevel` is not the tab either: `Resources` passes the frame's own URL ([line 383](../../Sources/Web/Resources.swift)). Add a `FilterContext` with the document URL, the tab's URL and the resource type. The per-site switch uses the tab's URL, or an excluded site would still have its frames filtered.
2. **Fill gaps in the type.** `RequestDestination` has no value for beacons, event sources or `fetch()`; all arrive as `.empty`. `fetchMediaRange` always says `.video`, which is fine because audio and video share the `media` type.
3. **Check before the preflight.** Line 874 already runs before CORS, cookies and headers. A blocked request must not send an `OPTIONS` request.
4. **Name the failure.** `NetworkLog.fail` has no case for `blockedByClient`, so a blocked request shows as "Network error" ([line 289](../../Sources/Networking/NetworkLog.swift)). Add `.blocked("Content blocker")` with the list and rule.
5. **Use the target as the source of a top-level navigation.** Without a source it counts as third-party, and 5,662 rules are exactly `||host^$third-party`. Typing such an address would open the blocked page.
6. **Look like a network failure to the page.** `fetch()` rejects with `TypeError`, an image fires `error`, a frame stays empty.
7. **Apply changes on reload.** The check runs before the session's HTTP cache, so a cached file is checked again. An open page keeps what it already loaded until the user reloads it.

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

`BrowserSession+LineProtocol.swift` has a third automation check, for Gopher and similar schemes. Lists do not cover those, so it needs no filter.

A blocked top-level document needs a page that names the rule and offers to continue. A silent failure would look like a broken site.

#### Stand-ins

A `redirect=` rule blocks a request and answers with a harmless file. **Do not turn it into a plain block.** The lists use such rules to repair sites. EasyList blocks an advertising script and excepts the sites that need it. The unbreak list then blocks it again on those sites with `important`, because it supplies a replacement. Without the replacement, the site breaks and EasyList alone would have been better.

- Phase 1 ships neutral stand-ins: `noop.js`, `noop.txt`, `noop.css`, `noop.html`, `noop.json`, `1x1.gif`, `2x2.png`, `noop-0.1s.mp3`, `noop-1s.mp4` and `empty`, with aliases such as `noopjs`.
- Skip and count a `redirect=` rule whose stand-in we lack. 108 rules ask for one vendor's video advertising script.
- An exception with `redirect=` cancels only the replacement, never the block.

### Hiding elements

`Origin` has no user level ([line 1888](../../Sources/CSS/CSS.swift)):

```swift
enum Origin: Int, Sendable { case userAgent, presentation, author }
```

Insert `user` between `userAgent` and `presentation`. `Candidate.precedes` already reverses origins for important declarations, so an important user rule then beats every author rule, as [CSS Cascade 5 §6.1](https://www.w3.org/TR/css-cascade-5/#cascade-sort) requires. `revert` in an author sheet has to roll back to the user origin as well as the user agent's. The code at line 1913 accepts only the user agent.

**Share the generic rules between pages.** Ladybird and uBlock Origin collect a page's classes and ids, ask the engine for matching selectors, and build a style sheet. They do that because rules and pages live in different processes. Our style engine looks up each element's id, classes and tag in `RuleBuckets` ([line 1475](../../Sources/CSS/CSS.swift)). It can consult one shared, immutable `HidingIndex` in CSS the same way, with no page survey and no rebuild when a class changes.

| Rules | Count | Handling |
| --- | ---: | --- |
| Generic, one class or id | 27,547 | Two sets of names. No parsing |
| Other generic | about 1,700 selectors | Parsed when the index is built |
| Site-specific | 21,475 | Parsed for a page that needs them |
| `:style()` and pseudo-elements | few | Ordinary user-origin rules in the page's sheet |

Four details of our style code matter:

1. **Key by the subject.** Use `Selector.bucketKey`, which comes from the last compound. The engines above use the first class or id, which suits a page survey. In 87 generic selectors, such as `#app > .notice`, the two differ, and 15 have a class or id only on an ancestor. Keyed by the first one, they would never match here.
2. **Record the result as a flag.** Every hiding rule has the same effect, so give `MatchedRules` one `isHidden` value. Include it in `matchesSameRules` ([line 607](../../Sources/CSS/CSS.swift)), which lets siblings share a style when their rule numbers agree. Rule numbers from a second index would collide with the page's and could show a hidden element or hide a visible one.
3. **Add the flag in both cascades.** `style(for:)` picks the winner, and the animation code at line 532 separately collects important properties. Without the second, a page animation of `display` could show the element.
4. **Publish the attributes and user actions of parsed rules.** `attributeSelectorNames` decides whether a changed `data-*` attribute causes a restyle, and the generic rules use 125 such attributes. `userActions` does the same for hover. Compute both once for the index. Single class and id rules add nothing to either.

Do not add the generic rules to each `StyleSheet`. `attributeSelectorNames` ([line 32](../../Sources/CSS/CSS.swift)) and other methods visit every rule in a sheet, so 27,000 extra rules would slow every page.

A class or id change already rebuilds all matches, so `:has()` and sibling selectors need nothing more. Shadow trees use only their own sheets, so generic rules stay out of them, as in uBlock Origin.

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
        └── nordic/
            └── <version>/     one complete download, never changed
                ├── main.txt   bytes as downloaded
                └── <sha256 of the relative path>.txt   an included file
```

- User choices stay outside `adblocker/`. Deleting the folder then costs one download and loses only `my-filters.txt`. If that is not acceptable, move that file beside the choices.
- Store the bytes as received. A new parser version can then reread them without a download.
- Name files from our own list id or a hash, never from a path in a list.
- For a custom subscription the id is a hash of its URL.
- `state.json` names the current version of each list. Writing it is the only step that switches a list.
- Remove a version once nothing refers to it and its successor has loaded. Remove unknown folders and `.tmp` files at launch.
- A read-only profile reads the folder and never updates it. If a file disappears while it reads, it reads `state.json` again. A memory profile keeps lists in memory.

`state.json` uses the `{value, version}` envelope of other profile files:

```json
{
  "version": 1,
  "value": {
    "easylist": {
      "url": "https://easylist.to/easylist/easylist.txt",
      "current": "20261224T002600Z",
      "title": "EasyList",
      "modified": "2026-12-23T23:18:00Z",
      "checkedAt": "2026-12-24T00:26:00Z",
      "nextCheckAt": "2026-12-28T04:10:00Z",
      "failures": 0,
      "lastError": null,
      "files": {
        "main.txt": {
          "etag": "W/\"6b2c5709-21de3d\"",
          "lastModified": "Wed, 23 Dec 2026 23:18:00 GMT",
          "sha256": "…"
        }
      }
    }
  }
}
```

If a hash does not match its file, treat the list as missing and download all of it without conditional headers.

## Updates

### When

- A list is due when `nextCheckAt` has passed. After a successful check, set it to the interval plus a random 0 to 10%, so that clients do not arrive together. Store it, so that neither a relaunch nor the hourly check rolls again.
- The interval comes from `! Expires:`. Without it use 7 days, as uBlock Origin does. Never go below 4 hours, which protects the list servers.
- A list is also due when `checkedAt` is in the future, because the clock has changed, or when an included file that we now need is missing.
- Look for due lists two minutes after launch, every hour after that, and after the Mac wakes. Download one list at a time.
- **Update now** ignores the due time and keeps the conditional headers.

### How

1. Request the main file over HTTPS with `If-None-Match` and `If-Modified-Since`. Use a session of its own without cookies, referrer or `URLCache`, and do not filter it. A cache would turn a `304` into a `200`.
2. On `200`, decode as UTF-8 with replacement. Reject an empty body and a body that starts with `<` and ends with `>`, which is an error page.
3. Request each file that a kept `!#include` names, also with its own conditional headers. **Do this after a `304` for the main file too.** Included files change on their own, and a new browser version can keep an `!#if` section that the last one dropped.
4. If one file fails, fail the whole list. A list with a missing part can block more than its author intended.
5. If every file answered `304`, set the times and stop.
6. Reject a main file that is older than the stored one, since a stale mirror must not undo an update. Compare `! Last modified:` only when both dates parse and the stored one is not in the future. The measured lists use four formats, one of them `21December2026v1`. **Update now** skips this check.
7. Compile in the background. Reject a list that yields no rules.
8. Write all files, changed or not, to a new version folder. Then write `state.json`.
9. After all due lists, replace the engine once. Requests in progress keep the old one.

A failure leaves the old version in use. Set `nextCheckAt` to 1 hour later, doubling to at most 24 hours, or later if `Retry-After` says so. Because it is stored, a relaunch does not retry early. Settings shows the last success and the last error.

| Server, 24 December 2026 | Size | Compressed | `ETag` | `Last-Modified` |
| --- | ---: | ---: | --- | --- |
| EasyList | 2,219,581 | 786,376 | `304` | `304` |
| uBlock filters, source | 455,137 | 114,962 | `304` | `304` |
| uBlock filters, combined | 1,947,666 | 560,815 | `304` | `304` |
| Peter Lowe | 95,949 | not compressed | none sent | `304` |

Send both headers because one server has no `ETag`. The combined uBlock file already contains its included files, so it needs one request instead of eleven.

uBlock Origin also publishes patches between versions. Skip them at first. A full EasyList download costs 0.8 MB every four days, and patches add a second format, checksums and a fallback path. The format is described in [filter list syntax](filter-list-syntax.md#incremental-updates).

### First run

There are no lists until the first download finishes. Do not hold up browsing for it. On later launches the lists are on disk, so let the first navigation wait for compilation. Otherwise the restored tabs load unfiltered. Wait at most two seconds, so that a slow disk or a damaged list cannot stop the browser from opening a page.

### Catalogue

| List | Address | Suggested |
| --- | --- | --- |
| EasyList | `https://easylist.to/easylist/easylist.txt` | On |
| EasyPrivacy | `https://easylist.to/easylist/easyprivacy.txt` | On |
| uBlock filters | `https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt` | On |
| uBlock privacy, badware, unbreak, quick fixes | Same folder: `privacy`, `badware`, `unbreak`, `quick-fixes` | On |
| Peter Lowe | `https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext` | Off |
| EasyList Cookie | `https://secure.fanboy.co.nz/fanboy-cookiemonster.txt` | Off |
| Consent and accept-or-pay walls | `https://raw.githubusercontent.com/HelgeSverre/browser-filter-lists/main/consent-walls.txt` | Off |
| Nordic | [DandelionSprout/adfilt](https://github.com/DandelionSprout/adfilt) | On when a preferred language is one it covers |

The unbreak list repairs sites that the other uBlock lists break, so enable them together. They rely on stand-ins, so do not suggest them before phase 1 has those. The catalogue is data in the Browser target. Users can add any HTTPS address.

## Licences

| Source | Licence | Consequence |
| --- | --- | --- |
| `adblock-rust` | MPL-2.0 | Reference only |
| uBlock Origin code and scriptlets | GPL-3.0 | Reference only |
| uBlock lists | GPL-3.0 | Download at run time |
| EasyList, EasyPrivacy | GPL-3.0 or CC BY-SA 3.0 | Download at run time |
| Peter Lowe | Own licence, non-commercial | Off by default, download at run time |

Our code is MIT. Describe behaviour and implement it from these notes, without copying source. Do not commit or bundle list files. Tests use small rules written for the test with reserved names such as `ads.example`.

Stand-ins must be our own files: an empty script, a transparent pixel, an empty document, silence. uBlock Origin also ships stand-ins for named vendor scripts. Those are GPL, and naming vendors in engine code conflicts with the source independence rule. They need a separate decision.

## Risks

| Risk | Handling |
| --- | --- |
| A list breaks a site | Per-site switch, the rule shown in the developer panel, updates every few days |
| A misread rule blocks too much | Drop any rule with an unknown option, and count it |
| A dropped exception blocks too much | Report skipped exceptions separately. Treat them as defects |
| A hostile custom list | No scriptlets, `replace` or `urlskip` from custom lists. CSS values cannot load URLs |
| A slow regular expression | Compile at first use, test cheap options first, record time per rule in debug builds |
| A site detects blocking | Scriptlets from the uBlock lists |

## Phases

Each phase works on its own and gets its own issue.

| Phase | Contents | Acceptance check |
| --- | --- | --- |
| 1. Network | Parser, preprocessor, matcher, `FilterContext`, session check, neutral stand-ins, developer panel reason | A local page has a script, image, frame, font, beacon and socket blocked, an exception lets one through, and a stand-in script runs its `load` event |
| 2. Lists | `adblocker/`, catalogue, updates, on or off, per-site switch | A local server sees one full download, then a `304`. A changed included file arrives although the main file answers `304`. A cut download, or a crash between any two writes, leaves the old rules working |
| 3. Hiding | User origin, shared index, exceptions, `:style()` | An author rule with `!important` or an animation cannot show a hidden element. A changed `data-*` attribute can hide one |
| 4. Documents and windows | Blocked page with a way to continue, `popup` | A blocked navigation names its rule and can continue |
| 5. Modifiers | `redirect-rule`, `removeparam`, `csp`, `permissions` | Each has a precedence test |
| 6. Page programs | Procedural hiding, scriptlets | A page shows the effect of each scriptlet and each kind of step |

### Tests

- **Parser:** a table of lines and expected results, including the difficult lines in [filter list syntax](filter-list-syntax.md#difficult-lines).
- **Matcher:** one case for each option and precedence rule. Check the index against a second implementation that tests every rule in turn. Both must agree on generated rules and URLs.
- **Updates:** a fake clock and server cover `200`, `304`, a changed include, a failed include, an HTML error page, an older copy, dates that do not parse, a clock set back, a stop after each write and a read-only profile.
- **Real lists:** a tool outside `swift test` compiles downloaded lists and reports skipped rules, time and memory. Compare its decisions with `adblock-rust` on a set of URLs and explain each difference.

## Decisions for Helge

1. **On by default?** Suggested: on, with the seven lists above.
2. **What does the per-site switch cover?** Suggested: the registrable domain, so `www.example.com` and `example.com` agree. Ladybird uses the exact host.
3. **Should `@@…$document` turn off blocking on a page?** Adblock Plus does. uBlock Origin only lets the document itself load. Suggested: follow uBlock Origin.
