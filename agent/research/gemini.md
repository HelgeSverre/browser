# Gemini support

Reviewed on 2026-12-23. The [pinned specifications](../specs/gemini/SOURCE.md) are version 0.24.1 of the protocol and of gemtext. Tracked in [#1594](https://github.com/HelgeSverre/browser/issues/1594).

A client opens a TLS connection, sends the address on one line, and reads a status line and a body until the server closes. That is [Gopher](gopher.md) with encryption and a status, so both use `LineProtocol`, the same document policy and the same rule that only a tab may load them.

## Decisions

| Topic | Rule | Source |
| --- | --- | --- |
| Address | Reject a user name and anything over 1024 bytes. Drop the fragment; send `/` for an empty path. | Protocol, requests |
| Encryption | TLS 1.2 or later | Protocol, TLS |
| Server identity | Trust the first certificate seen for a host and port, and remember its SHA-256 digest until it expires | Protocol, TOFU |
| Changed certificate | Refuse before sending anything, unless macOS trusts the new one for that host. The user can accept it. | Protocol leaves the response to the client |
| Input (10, 11) | Show the prompt with a field. The answer replaces the query. Code 11 hides the typing. | Protocol, input |
| Hidden answers | Keep them out of history, bookmarks, the address field and the saved session, although the address holds them | Ours |
| Success (20) | Show text, images, JSON and XML; download the rest. Text without a charset is UTF-8. | Protocol, success |
| Redirect (30, 31) | Follow at most five, within Gemini. Show a link for any other protocol. | Protocol, redirection |
| Failure (40 to 59) | Show our words for the status and the server's message | Protocol, failure |
| Client certificate (60 to 62) | Show the message. Certificates are not supported yet. | Protocol, client certificates |
| Undefined status | Use its first digit; reject anything outside 10 to 69 | Protocol, status codes |
| Close without `close_notify` | Show the page; fail a download, which may be cut short | Protocol asks clients to notice it |

Gemtext becomes DOM nodes, never markup, and every line stays its own block. HTML served over Gemini gets no scripts, origin or requests.

The known certificates live in the profile's `servers.json`. The list reveals visited hosts, so a damaged file is not archived. Clearing the history leaves it, because forgetting certificates would remove the protection.

## Left out

- Client certificates. They need storage, a way to choose one and limits per path.
- Proxies, and a warning about TLS 1.2 or a missing `close_notify`.
- Subscriptions and `robots.txt`, which address other software.

## Unverified

- No live server was reached from the cloud session, and nothing was built on macOS there.
- How `NWConnection` reports a missing `close_notify`. The code expects `errSSLClosedNoNotify`.
