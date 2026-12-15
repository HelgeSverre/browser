# Cookie and resource request policy

The loader checks each URL before opening a connection. An HTTPS document cannot load an HTTP subresource, including through a redirect. Navigating directly to HTTP remains possible. Web handles local files and data URLs separately. The remaining [mixed-content rules](https://www.w3.org/TR/mixed-content/#should-block-fetch) include destination-specific upgrades, trustworthy local origins and response checks.

## SameSite across redirects

A request starts with the scheme and registrable domain of its initiating site. For a direct navigation the initial URL supplies that site. Browser link activation and script navigation pass their current document as the initiator. For a subresource the top-level document supplies it. The pinned public suffix list handles multi-part and private suffixes. Crossing sites at any hop affects all later hops, even if the final URL returns to the original host.

| Context for a GET | Sent on matching paths and domains | Accepted from the response |
| --- | --- | --- |
| Same site throughout | All eligible cookies | All eligible cookies |
| Cross-site top-level navigation | Lax, default and None | All eligible cookies |
| Cross-site subresource | None only | None only |

`SameSite=None` requires `Secure`. Script assignments cannot create, replace or expire `HttpOnly` cookies. The script cookie snapshot and the network store use the same parser and storage rules.

Compare [Fetch's same-site mode](https://fetch.spec.whatwg.org/#determine-the-same-site-mode), [cookie storage](https://www.ietf.org/archive/id/draft-ietf-httpbis-rfc6265bis-22.html#name-storage-model) and the upstream cases for [subresource fetches](https://github.com/web-platform-tests/wpt/blob/master/cookies/samesite/fetch.https.html) and [top-level GET navigation](https://github.com/web-platform-tests/wpt/blob/master/cookies/samesite/form-get-blank.https.html). Run `swift test --filter BrowserSessionTests` to exercise these distinctions with in-memory responses and no network traffic.

## Reloads

A browser user-interface reload carries the committed document's SameSite result. A document reached through a cross-site redirect chain therefore remains cross-site for a toolbar or keyboard reload, even when its final URL would appear same-site in isolation. Script-triggered reloads start as same-site top-level navigations. Redirects still update the request context as they are followed. This follows [RFC 6265bis §8.8.5](https://www.ietf.org/archive/id/draft-ietf-httpbis-rfc6265bis-22.html#name-reload-navigations) and [Fetch's same-site mode](https://fetch.spec.whatwg.org/#determine-the-same-site-mode).

## External classic scripts

[HTML classic script fetching](https://html.spec.whatwg.org/multipage/webappapis.html#fetch-a-classic-script) uses
a [potential-CORS request](https://html.spec.whatwg.org/multipage/urls-and-fetching.html#create-a-potential-cors-request).
An ordinary script without a CORS attribute can come from another HTTP(S) origin.
The document's [script source list](https://www.w3.org/TR/CSP3/#directive-script-src-elem)
applies to its URL and to each redirect target. A same-origin source expression
blocks a redirect to a different origin before that host can set a cookie.
SameSite compares the scheme and registrable site independently of the port.

The Web policy checks [CORP](https://fetch.spec.whatwg.org/#cross-origin-resource-policy-check)
before following a redirect. A cross-origin `same-site` response needs a matching
registrable site and must satisfy Fetch's scheme condition. A document using
`require-corp` requires an explicit compatible policy on cross-origin responses.
The current implementation keeps `credentialless`, CORS-mode and integrity-bound
scripts on the same origin until their missing algorithms are available.

The [MIME type and nosniff checks](https://fetch.spec.whatwg.org/#should-response-to-request-be-blocked-due-to-nosniff?)
use the [JavaScript MIME type list](https://mimesniff.spec.whatwg.org/#javascript-mime-type).
As a conservative limit, cross-origin scripts require an explicit recognized
JavaScript type. Full opaque response blocking and embedder policy reporting
remain open. The offline navigation fixture exercises same-origin, same-site
and cross-site responses, including an intermediate restricted redirect.

## Limits

This loader currently assumes GET. History traversal retains direct-navigation behavior. Nested frames will need ancestor-derived cookie sites. Other open work includes cookie prefixes, partitioning, storage and eviction policy, internationalized host names, date parsing and method-dependent Lax rules.

Before exposing script-visible requests, Web needs a request model that carries origin, destination, method, credentials mode, redirect mode and CORS policy. Enforce preflight, origin and response filtering there. Keep transport response headers private until then. Cross-origin module scripts will also need CORS-aware fetching. Classic script loading cannot serve as a general-purpose request API.
