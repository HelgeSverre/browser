# Gopher support

Reviewed on 2026-12-23 against `0979c73f`. No Gopher code exists yet. The [pinned specifications](../specs/gopher/SOURCE.md) are RFC 1436 (protocol), RFC 4266 (URLs) and the Gopher+ memo.

The protocol is small: connect, send one line, read until the server closes. The work lies in three places. The response carries no status, type or length. The browser accepts only `http` and `https` in many separate checks. A Gopher address also lets a web page choose text sent to a TCP port, so navigation needs its own rules.

## What the specifications require

| Topic | Rule | Source |
| --- | --- | --- |
| Request | Selector, then CR LF. A search sends selector, tab, words. | RFC 1436 §2, §3.7 |
| Port | 70 unless the address or menu line names another | RFC 4266 §2.1 |
| Address | `gopher://host:port/<type><selector>`, then optionally `%09<search>` and `%09<gopher+>`. An empty path means type `1`. | RFC 4266 §2.1 |
| Selector | Opaque; send it unmodified. It cannot contain tab, CR or LF. | RFC 1436 §2, RFC 4266 §2.1 |
| Reserved characters | None in the Gopher path, so `?` belongs to the selector | RFC 4266 §2.1 |
| Menu line | Type and name, selector, host, port, separated by tabs. Ignore further fields. | RFC 1436 §2 |
| End of text and menus | A line with only `.`. Be ready for the server to close without it. | RFC 1436 appendix |
| Leading periods | Servers double them; clients strip the extra one | RFC 1436 appendix |
| Binary | Types `5` and `9` end when the connection closes and have no final period | RFC 1436 §3.8 |
| Encoding | ISO Latin-1 for eight-bit characters in menu names; nothing for text files | RFC 1436 appendix |
| Unknown types | Hide the item or show it as unknown | RFC 1436 §3.5 |

Some common practice is outside the RFCs. Type `i` is information text and `h` is HTML. A selector starting with `URL:` links to a web address, and the client ignores the host and port on that line. The expired [Gopher-II draft](https://www.ietf.org/archive/id/draft-matavka-gopher-ii-03.txt) records these. It also reports that many servers omit the final period.

## Item types

| Type | Meaning | First version |
| --- | --- | --- |
| `0` | Text | Text document |
| `1` | Menu | Generated document |
| `7` | Search | Form, then the result as a menu |
| `i` | Information, not in the RFCs | Text without a link |
| `3` | Error | Error text without a link |
| `h` | HTML, not in the RFCs | HTML with scripts and subresources off; a `URL:` selector links straight to an `http` or `https` address |
| `g`, `I`, `p`, `:` | Images; `p` is not in the RFCs, `:` is Gopher+ | Image document, with the format read from the bytes |
| `4`, `5`, `6`, `9` | BinHex, DOS archive, uuencoded, binary | Download |
| `d`, `s`, `P`, `;`, `<` | Documents, sound, video; mostly informal | Download |
| `+` | Another server for the item above | Link using that item's type |
| `2`, `8`, `T` | Phone book, telnet, tn3270 | Labelled text without a link |
| Other | Unknown | Labelled as unknown, opens as a download |

Sources disagree on `p`: the Gopher-II draft uses it for markup such as TeX, Wikipedia for PNG images. Read the bytes and fall back to a download.

## How it fits the browser

**Request.** `GopherAddress` holds the address and `LineProtocol` the connection, an `NWConnection` behind a `URLProtocol`, shared with [Gemini](gemini.md). That way response collection, downloads, cancellation and the network log work as for HTTP. Dispatch by scheme in [`BrowserSession.navigate`](../../Sources/Networking/BrowserSession.swift), before the HTTP request loop. That loop rejects other schemes, which also stops an HTTP redirect to Gopher. Keep it that way.

**Address.** Take the type and selector from the encoded path plus any `?query`, then percent-decode to bytes, not to a string. Split at the first two tabs. Two traps need tests:

- The URL parser resolves `.` and `..` segments, but a selector must arrive unmodified. When a menu produces an address, encode `?`, `#` and `%`, and encode `/` beside a dot segment as `%2F`.
- The type is part of the path, so relative links between items rarely work ([RFC 1808 §2.3](https://www.rfc-editor.org/rfc/rfc1808) warns of this). Generated menus use absolute addresses.

**Document.** [`NavigatedDocument`](../../Sources/Web/NavigatedDocument.swift) already builds documents for text and images without running script. Add menus there. Build nodes instead of joining HTML strings, so that names cannot inject markup. Give the synthetic response its MIME type from the item type.

- Decode text as UTF-8 when it is valid and as windows-1252 otherwise.
- Remove a final `.` line. Undo doubled periods only when that line was present, because servers that omit it may not double periods either. This is our choice; the RFC does not cover it.
- An image document loads its address a second time through `<img src>`. That request would fail for Gopher, so hand the received bytes to the image.

**Downloads.** [`Download`](../../Sources/Networking/Download.swift) holds a `URLSessionTask`, which the `URLProtocol` provides. Without a length the total stays unknown, and a truncated transfer cannot be told from a complete one.

**Shell.** `URL.isWebAddress` is used in nearly 40 places, including fetch, forms, beacons and content policy. Leave it alone and add a separate check for addresses a tab may open. Use it for the address field, links, script navigation, history, session restore, bookmark import and addresses from other apps. Two `Profile` files repeat the `http`/`https` check instead of calling it: `BrowsingHistory` and `BookmarkTree`.

**System default.** The browser offers to open `gopher` addresses from other apps. Declare the scheme in `CFBundleURLTypes` in `Tools/Bundle.swift` and request it in [`Browser+DefaultBrowser`](../../Sources/Browser/App/Browser+DefaultBrowser.swift). That menu item turns itself off once the browser handles `http` and `https`, so someone who already made it their default needs another way to claim `gopher`. Another app handling Gopher must not make the browser look like it is not the default for the web.

**Search.** An HTML form would send `?name=value`. A Gopher search needs `%09words`, with spaces as `%20`. The menu document's form needs its own submission step.

## Security

RFC 1436 does not discuss security. RFC 4266 warns that everything travels in clear text.

A selector is text the author of a link chooses, sent to a host and port the author also chooses. A page could aim one at a service on the user's machine or network that acts on a single line. The first version should follow these rules:

1. Reject a selector or search that contains CR, LF, tab or NUL after decoding. Only Gopher+ forms need line breaks.
2. Reject the ports in Fetch's [bad port list](https://fetch.spec.whatwg.org/#port-blocking). `HTTPOrigin` holds that list but accepts only `http` and `https`, so share the list. Other ports stay open; RFC 1436's own example uses 9120.
3. Load Gopher for top-level documents only. No frames, images, scripts, `fetch` or redirects from HTTP.
4. Give every Gopher document an opaque origin, and no cookies, storage, permissions or referrer. Run no scripts.
5. Reject addresses with a user name or password, and show Gopher pages as not secure.

Web pages may link to loopback and private addresses, as they can with HTTP. Helge chose this on 2026-12-23 over a block that no specification asks for. The remaining risk is that a followed link, or a script that navigates the tab, sends one chosen line to a local service. The bad port list omits many of those, for example databases that read plain text lines. Rule 1 keeps it to a single line.

## Outside the first version

- **Gopher+**, including `+ASK` forms. RFC 4266 already called it uncommon. Ignoring the fifth menu field is enough, and Gopher+ servers answer plain requests.
- **Gopher over TLS.** None of the pinned specifications defines it.
- **`caps.txt`**, telnet, tn3270 and phone book clients.

## Checking the work

Use a small server in the test process on loopback. It lets a test choose the exact bytes, split writes, omit the final period or close early. Live servers belong in a manual check; list their names in issues, never in engine code or tests.

A cloud session could not reach port 70, so no live server was tried for this review. Claims about server practice come from the draft and [Wikipedia](https://en.wikipedia.org/wiki/Gopher_(protocol)) and need a check from a Mac.
