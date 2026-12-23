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
| Client certificate (60 to 62) | Ask the user to choose or create an identity. Never create or send one unasked. | Protocol, client certificates |
| Where an identity goes | The host, port and path it was chosen for and the paths below, or the whole server if the user says so. The longest path wins. | Protocol, client certificates |
| Identity over TLS 1.2 | Send nothing and ask first, because TLS 1.2 shows the certificate to the network | Protocol asks clients to warn |
| Proxy | One optional host and port for every address. The address field names it while its page shows. | Protocol, proxies |
| Identity and proxy | Never send an identity through a proxy, which is another server | Ours |
| Undefined status | Use its first digit; reject anything outside 10 to 69 | Protocol, status codes |
| Close without `close_notify` | Show the page with a note that part may be missing; fail a download | Protocol asks clients to notice it |

Gemtext becomes DOM nodes, never markup, and every line stays its own block. HTML served over Gemini gets no scripts, origin or requests.

The known certificates live in the profile's `servers.json`. The list reveals visited hosts, so a damaged file is not archived. Clearing the history leaves it, because forgetting certificates would remove the protection.

An identity is a self-signed P-256 certificate without an expiry, with the name the user typed. The identities, their keys and where each is used live in the profile's `credentials.json`, which only the user can read. The keys are not encrypted and not in the keychain. A damaged file is archived, because a lost key is a lost account. Keys stay out of the network log: a request carries only a name for its connection.

## Left out

- Importing or exporting an identity.
- Waiting and trying again after status 44. The page says that the server asks to slow down.
- Titan uploads, a separate protocol.
- Subscriptions and `robots.txt`, which address other software.

## Unverified

- No live server was reached from the cloud session, and nothing was built on macOS there.
- How `NWConnection` reports a missing `close_notify`. The code expects `errSSLClosedNoNotify`.
- That a server without TLS 1.3 ends the handshake with a TLS error before it shows a certificate. The question about an exposed identity depends on it.
