# Filter list syntax

How to read Adblock Plus and uBlock Origin lists. The reference is uBlock Origin's [parser](https://github.com/gorhill/uBlock/blob/master/src/js/static-filtering-parser.js) at `1b6e0e0` (23 December 2026) and its [wiki](https://github.com/gorhill/uBlock/wiki/Static-filter-syntax). There is no formal standard. Where the implementations differ, this page says which one to follow. The [plan](content-blocking.md) says which rules each phase applies.

## Read a list

1. Decode as UTF-8 with replacement and drop a byte order mark.
2. Split on LF or CRLF and trim whitespace.
3. Read metadata from the opening comments.
4. Evaluate `!#if` and `!#include`.
5. Classify each remaining line, then parse it.

A bad line drops only itself. Record a reason, so that a report can count skipped rules.

### Metadata

Comments near the top hold `! Key: value` pairs. uBlock Origin looks at the first 1,024 characters. Read keys without regard to case.

| Key | Use |
| --- | --- |
| `Title`, `Homepage`, `Licence` | Shown in settings. Text is in the list's own language |
| `Expires` | Update interval: `4 days (update frequency)`, `18 hours`, `5 days` |
| `Last modified` | Detects a mirror that serves an older copy |
| `Diff-Path`, `Diff-Expires`, `Diff-Name` | [Incremental updates](#incremental-updates) |

Read `Expires` as a number and an optional unit: `w`, `d`, `h` or `m`, with days as the default. Ignore a value that starts with `%`, which is an unfilled template.

### Classify a line

Test in this order:

| Order | Line | Kind |
| --- | --- | --- |
| 1 | Starts with `!`, `[Adblock`, `####` or `#` and a space | Comment |
| 2 | Contains `##`, `#@#`, `#?#`, `#@?#`, `#$#`, `#$?#`, `#%#` or their `@` forms, with text after it | Cosmetic family |
| 3 | Starts with any other `#` | Comment |
| 4 | Address, whitespace, host | Hosts entry |
| 5 | Anything else | Network rule |

Remove a trailing comment (whitespace, then `#`) from network and hosts lines only. In a cosmetic rule the same characters can belong to a selector.

### Preprocessor

```text
!#if env_firefox && !env_mobile
…
!#else
…
!#endif
!#include filters-2026.txt
```

- Conditions use `!`, `&&` and `||`, evaluated from left to right with equal precedence. One pair of outer parentheses is allowed.
- Blocks nest. Keep a stack.
- **Keep** a block whose condition has an unknown name. An unknown name that starts with `cap_` is false.

| Name | Our value | Reason |
| --- | --- | --- |
| `ext_ublock` | true | We follow uBlock Origin syntax |
| `env_chromium`, `env_firefox`, `env_safari`, `env_edge`, `env_mobile`, `env_mv3` | false | Those sections work around other browsers |
| `ext_ubol`, `ext_abp`, `ext_devbuild`, `adguard` and `adguard_*` | false | Other products |
| `cap_user_stylesheet` | true from phase 3 | We have a user origin. uBlock Origin's parser no longer knows the name and reads it as false |
| `cap_html_filtering`, `cap_ipaddress` | false | Not supported |
| `false` | false | |

`env_chromium` deserves a check during phase 1. Some sections use `!#if !env_chromium` for Firefox alone. The measured lists contain it 11 times in total.

`!#include` takes a path relative to the file that contains it. Reject an absolute URL and any path with `..`. Load each file once, allow nesting, and skip an include inside a dropped block. The measured lists have 18 of them, two lists more than others: uBlock filters with 10 and the Nordic list with 6.

`adblock-rust` ignores all of these directives and would parse both sides of a condition. Its callers must evaluate them first.

## Network rules

```text
[@@] pattern [$ option, option=value, …]
```

`@@` makes an exception.

### Find the options

Splitting at the last `$` is wrong, because values can contain one:

```text
||www.*.example^$doc,ipaddress=/^(13\.227\.254\.\d{2})$/
```

Search for `$` from the right. Accept the first one that is followed by a known option name, with an optional `~`, at a word boundary. If no `$` qualifies, the whole line is the pattern. 23 rules in the measured lists need this.

### Split the options

A comma ends an option only when what follows looks like another option: an optional `~`, a name, then `=`, `,` or the end. Otherwise it belongs to the value, as in a regular expression such as `{2,4}`. `\,` is a literal comma. A value in quotes ends at the matching quote.

Drop the whole rule for an unknown option, a repeated option, a missing value or an invalid combination.

### Patterns

| Pattern | Meaning |
| --- | --- |
| `ads/banner` | Substring anywhere in the URL |
| `\|https://` | Start of the URL |
| `.swf\|` | End of the URL |
| `\|\|example.com` | Start of the host or of any label in it |
| `*` | Any characters, including none |
| `^` | One separator, or the end of the URL |
| `/regex/` | Regular expression, when longer than two characters |
| empty or `*` | Every URL |

- A separator is any character except a letter, a digit, `_`, `-`, `.` and `%`.
- `||example.com^` matches `example.com` and `ads.example.com`, not `notexample.com` or `example.com.test`.
- `||example.com` without `^` also matches `example.community`.
- `||` anchors only inside the host, never in a user name or path. A host with a trailing dot, `example.com.`, matches too.
- Matching ignores ASCII case unless `match-case` is present, and that option needs a regular expression.
- Convert an international host to Punycode. Percent-encode other non-ASCII characters.
- Remove `*` at either end, unless the rest would then look like a regular expression.
- A pattern with whitespace is invalid.
- **A line that is only a host name means `||host^`.** Adblock Plus reads it as a substring. Follow uBlock Origin. The measured lists have three, all with options.

A pattern that starts and ends with `/` is always a regular expression. Authors who want a path write `/path/*`.

Use `NSRegularExpression` with case folding. JavaScript allows `\/`, look-ahead and back-references, and so does ICU. All 308 expressions in the measured lists compile.

### Request type options

| Option | Other names |
| --- | --- |
| `script` | |
| `image` | |
| `stylesheet` | `css` |
| `subdocument` | `frame` |
| `document` | `doc` |
| `xmlhttprequest` | `xhr` |
| `media`, `font`, `object`, `websocket`, `other` | `object-subrequest` for `object` |
| `ping` | `beacon` |
| `popup`, `popunder` | |
| `all` | Every type, including `document` and `popup`, but not `popunder` |

- With no type option, a rule covers every type except `document` and `popup`.
- With only negated types, it covers those same defaults minus the negated ones. It never blocks a top-level document.
- `inline-script` and `inline-font` do not match requests. They add a content security policy.

Whether a rule without a type can block a **top-level document** differs:

| | Behaviour |
| --- | --- |
| uBlock Origin | Blocks when the match ends where the host ends, as `\|\|host^` does |
| `adblock-rust` | Blocks for a plain `\|\|host^` rule |

Both agree on plain host rules. An exception without a type also applies to the document.

### Party and domain options

| Option | Meaning |
| --- | --- |
| `third-party`, `3p` | Registrable domains differ |
| `first-party`, `1p`, `~third-party` | Registrable domains are the same |
| `strict3p`, `strict1p` | Compares full host names. Long forms are `strict-third-party` and `strict-first-party` |
| `domain=`, `from=` | Host of the document that makes the request |
| `to=` | Host of the request |
| `denyallow=` | Request hosts the rule skips. Needs `domain=` |
| `method=` | `get`, `post` and others |
| `top=` | Host of the tab |

Values are separated by `|`. A domain covers its subdomains.

| Value | Meaning |
| --- | --- |
| `~example.com` | Not this domain |
| `example.*` | This name under any public suffix |
| `/regex/` | Regular expression on the host. It can contain `\|` |

When both kinds appear, a document must match a positive value and no negative one. A list of only negative values matches every other document, and also a request with no known document.

Party uses the public suffix list. A request with no known source counts as third-party. A top-level navigation is its own source, so it is first-party.

### Other options

| Option | Meaning | Phase |
| --- | --- | --- |
| `important` | Beats exceptions. Not allowed on one | 1 |
| `badfilter` | Removes the rule that is identical apart from this option | 1 |
| `match-case` | Regular expressions only | 1 |
| `_`, `__` | Ignored. Separates parts for readability | 1 |
| `reason=` | Text for the blocked page | 1, ignored |
| `generichide`, `ghide` | No generic hiding on the matching page | 3 |
| `specifichide`, `shide` | No site-specific hiding | 3 |
| `elemhide`, `ehide` | No hiding | 3 |
| `redirect=`, `rewrite=` | Blocks, and answers with a named stand-in | 1, for neutral stand-ins |
| `redirect-rule=` | Names a stand-in if another rule blocks | 5 |
| `empty`, `mp4` | Old forms of `redirect=empty` and `redirect=noopmp4-1s` | 1 |
| `removeparam=`, `queryprune=` | Removes query parameters | 5 |
| `csp=`, `permissions=` | Adds a response header to a document | 5 |
| `header=`, `responseheader=`, `requestheader=`, `ipaddress=`, `cname` | Need headers or DNS | Skip |
| `replace=`, `urlskip=`, `uritransform=` | Rewrite bodies or URLs. Trusted lists only | Skip |
| `genericblock`, `webrtc` | Not supported by uBlock Origin either | Skip |

Skip a `redirect=` rule when we lack its stand-in. A plain block in its place [breaks the sites it repairs](content-blocking.md#stand-ins). `redirect-rule=` blocks nothing alone, so phase 1 skips it.

**Compare parsed rules for `badfilter`, not text.** `$script,3p` and `$third-party,script` are the same rule. The order of options and the order of domains do not count.

`removeparam` values:

| Value | Removes |
| --- | --- |
| none | Every parameter |
| `name` | Parameters with exactly this name |
| `/regex/` | Parameters whose `name=value` matches |
| `~name` | Every other parameter |

It applies to documents, frames and XHR by default. Of 234 uses, 218 give a plain name.

### Precedence

Highest first:

1. `important` block
2. Exception
3. Block
4. Allow

List order does not matter. For modifiers, an exception with the same option and value cancels that value, and an exception with an empty value cancels all of them:

```text
||example.com^$csp=script-src 'none'
@@||example.com/app^$csp
```

Several `csp` and `removeparam` rules can apply together. Only one `redirect` wins. It has the highest priority, written as `redirect=noopjs:10`, with 0 as the default.

### Hosts files

```text
0.0.0.0 ads.example tracker.example
127.0.0.1 localhost
```

Treat each name after the address as `||name^`. The hosts format allows several names on a line, although uBlock Origin accepts one. Skip local names: `localhost`, `localhost.localdomain`, `local`, `broadcasthost`, `0.0.0.0` and names that start with `ip6-`.

## Cosmetic rules

```text
[domains] separator body
```

| Separator | Meaning |
| --- | --- |
| `##` | Hide, or a body with an action |
| `#@#` | Exception |
| `#?#`, `#@?#` | Procedural selector |
| `#$#`, `#$?#` | AdGuard style rule |
| `#%#` | AdGuard script rule |
| `##+js(…)` | Scriptlet |
| `##^…` | HTML or response header filter |

### Domains

They are separated by commas, with `~` for negation. `example.*` and `/regex/` work as in network rules.

| Form | Scope |
| --- | --- |
| `##.ad` | Generic |
| `~example.com##.ad` | Generic, except on `example.com` |
| `example.com##.ad` | `example.com` and its subdomains |
| `example.com,~shop.example.com##.ad` | As above, without `shop` |
| `*##.ad` | Every site, applied without the class and id index |
| `example.com#@#.ad` | Cancels this selector on `example.com` |
| `#@#.ad` | Cancels this selector everywhere |
| `example.com>>##.ad` | Frames inside a page on `example.com` |

A comma can appear inside `/regex/`, so split with care. The cancelled selector must match the original text after normalization.

### Selectors

- A body can be a selector list. Parse it as a whole. If one part is invalid, drop the rule.
- `:has()`, `:is()`, `:not()` and `:where()` are ordinary CSS.
- Use our own CSS parser to validate. Do not guess with a pattern.
- `[-abp-has="…"]` and `:-abp-has(…)` mean `:has(…)`. `:-abp-contains(…)` means `:has-text(…)`.

### Actions

| Action | Effect |
| --- | --- |
| none | `display: none !important` |
| `:style(…)` | These declarations as written. Most lists add `!important` themselves |
| `:remove()` | Removes the element |
| `:remove-attr(…)`, `:remove-class(…)` | Removes attributes or classes |

An action needs a site. Reject `:style()` that contains `url(`, `image-set(`, a backslash, `//` or a comment. Otherwise a list could load a tracking image.

### Procedural operators

These need script-like evaluation over the DOM: `:has-text`, `:matches-attr`, `:matches-css`, `:matches-css-before`, `:matches-css-after`, `:matches-media`, `:matches-path`, `:matches-prop`, `:min-text-length`, `:others`, `:upward`, `:watch-attr`, `:xpath`.

A selector is procedural when it contains one of them at any depth, including inside `:has()` or `:not()`. Skip the whole rule when one of its operators is not supported. Dropping only the operator would hide far too much. [Content blocking](content-blocking.md#procedural-hiding) lists the supported ones.

### Scriptlets

```text
example.com##+js(set-constant, adsEnabled, false)
```

The first argument names a script and the rest are its arguments. Commas separate them, `\,` is a literal comma, and quotes group text. The most used are `aopr` (633), `set` (571), `acs` (355) and `aeld` (206). Each is a small program that changes page behaviour, and some are allowed only for trusted lists.

## Difficult lines

Use these shapes, with neutral names, as parser cases.

| Line | Expected |
| --- | --- |
| `\|\|a.example^$doc,ipaddress=/^1\.2$/` | Options start at the first `$` |
| `/^https:\/\/a\.example\/[a-z]{2,4}$/$script,3p` | Regular expression, two options |
| `\|\|a.example^$removeparam=/^utm_[a-z]{2,3}=/` | One option, comma in its value |
| `/ads/*` | Path, not a regular expression |
| `a.example` | `\|\|a.example^` |
| `*$script,domain=a.example` | Indexed by document host |
| `\|\|a.example^$~image` | Every default type except images |
| `@@\|\|a.example^$important` | Invalid |
| `\|\|a.example^$3p,script,badfilter` | Cancels `\|\|a.example^$script,3p` |
| `##.ad # note` | The selector is `.ad # note`, which is invalid |
| `\|\|a.example^ # note` | The comment is removed |
| `#@#.ad` | Exception, not a comment |
| `#ad` | Comment |
| `##.a:has(> .b:has-text(x))` | Procedural, although `:has()` is CSS |
| `a.example##div:style(background: url(x))` | Rejected |
| `a.example##+js(set, a, b\,c)` | The last argument is `b,c` |
| `~a.example##.ad` | Generic with an exception |
| `0.0.0.0 a.example b.example` | Two host rules |

## Incremental updates

uBlock Origin's combined lists publish patches. The first phases do not need them.

- `! Diff-Path: ../patches/2026.12.23.1212.patch#ublock-filters` names the next patch. The part after `#` selects a list, because one patch file serves several.
- The time in the name plus `Diff-Expires` says when to ask. A `404` means it has not been published yet.
- Each block starts with `diff name:… lines:… checksum:…`, followed by RCS commands. `d3 2` deletes two lines from line 3. `a5 1` adds the next line after line 5. Line numbers refer to the old file.
- The checksum is the start of the SHA-1 of the result. Without a match, discard it and download the full list.
