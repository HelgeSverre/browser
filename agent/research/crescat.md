# crescat.io Chrome target report

Captured 2026-12-15 on macOS 15.6 (`24G84`) arm64 with Google Chrome 159.0.8154.59. This report documents the baseline contract, asset inventory, privacy audit, missing resources, interactive features, and offline verification for [issue #12](https://github.com/HelgeSverre/browser/issues/12) (`M2 · crescat.io`).

## Overview 🟢

`https://crescat.io/` returned a 278,427-byte Laravel / Livewire / Tailwind CSS server-rendered HTML document (`HTTP 200`, `Content-Type: text/html; charset=utf-8`, `Cache-Control: no-cache, private`). The page uses responsive Tailwind v4 utility layout, self-hosted variable web fonts (`Inter`), 93 inline SVG elements (including Font Awesome Pro 7.3.1 icons and the Crescat wordmark), 33 raster images (WebP and JPEG), two `<video>` elements, and two `<iframe>` elements.

Unlike the table-based `helgesver.re` baseline, `crescat.io` exercises modern responsive flexbox/grid layout, CSS custom properties, `aspect-ratio`, `rounded-*`, `shadow-*`, `oklch()` colors, responsive visibility breakpoints (`hidden md:block` vs `block md:hidden`), and variable WOFF2 web fonts across both desktop and mobile viewports.

## Privacy and transient data audit 🟢

The live unauthenticated GET request to `https://crescat.io/` returned two transient response artifacts that must not be committed:

1. **HTTP `Set-Cookie` headers**: `XSRF-TOKEN` and `crescat_session` (ephemeral Laravel session cookies). Discarded immediately and never written to disk.
2. **Inline Livewire CSRF token**: `window.livewireScriptConfig = {"csrf":"<40-char token>",...}` inside `<script data-navigate-once="true">`. Redacted to `"csrf":"[REDACTED]"` in `agent/output/sites/crescat/source.html` (raw response SHA-256 `154755d965267d4882311ecd359d128e264c7e90733b308e9f34b80aad71bea3`; sanitized `source.html` SHA-256 `9e1e76ddf368fac8547b825f69b15d2eb95bad3bb5824837ace35284e120b591`).

In `agent/output/sites/crescat/index.html`, all 11 `<script>` elements (including Livewire config, GTM, PostHog, Paddle, OpenAI ads pixel, Storylane, and HubSpot) and the `openai-ads-pixel-id` meta tag are stripped. No user credentials, session tokens, or private data exist in the local capture. The only email address in the document is the public company contact `contact@crescat.no` in the `source.html` JSON-LD block (removed with `<script>` tags in `index.html`).

## Pinned assets and licenses 🟢

Forty-five local assets are pinned under `agent/output/sites/crescat/assets/` with full SHA-256 digests and MIME types in `agent/output/sites/crescat/provenance.json`:

| Category | Count | Details | License |
| --- | --- | --- | --- |
| First-party CSS | 3 | `fonts.css` (2,640 B source / 2,262 B rewritten), `app-C7AXnBQB.css` (150,504 B), `app-CMfZ-1HT.css` (5,824 B) | Proprietary — Crescat AS (`fonts.css` declares OFL-1.1 Inter) |
| Web fonts | 7 | Self-hosted `Inter` variable WOFF2 subsets (`cyrillic-ext`, `cyrillic`, `greek-ext`, `greek`, `vietnamese`, `latin-ext`, `latin`) | SIL Open Font License 1.1 (`OFL-1.1`) |
| Customer logos | 27 | `assets/logos/dark/*.webp` (all HTTP 200) | Respective third-party rights holders |
| Product & blog images | 6 | 3 product WebPs (`event`, `festival`, `venue`), 1 storage WebP, 2 blog post JPEGs (all HTTP 200) | Proprietary — Crescat AS |
| Video poster frames | 2 | `assets/poster.webp` (74,202 B, pinned directly) and `assets/hero-v3-min-poster.png` (230,773 B, 1920 × 1080 `t=0s` frame extracted via macOS `AVAssetImageGenerator` from `hero-v3-min.mp4`) | Proprietary — Crescat AS |

Inline SVGs in the HTML document carry `Font Awesome Pro 7.3.1` commercial license notices (`Copyright 2026 Fonticons, Inc.`).

## Capture evidence and determinism 🟢

Initial desktop `--screenshot` runs (`1280 × 900`, `--force-prefers-reduced-motion`) differed by 4 pixels at `(639, 526)`, `(640, 526)`, `(639, 542)`, `(640, 542)` — the tip of the hero "Explore our products" down arrow (`<svg class="inline-block size-4 animate-bounce opacity-50">`). Tailwind's `.animate-bounce` rule in `app-C7AXnBQB.css` is not gated on `prefers-reduced-motion`, so Chrome continued animating it. Adding a single `@media (prefers-reduced-motion: reduce)` rule in `index.html` (`animation: none !important; transition: none !important`) froze the bounce without mutating the pinned CSS bytes.

For mobile (`390 × 844`), Chrome's `--window-size=390,844` flag on macOS hit the platform minimum window width (~500 px), clipping the right edge of the page. Using Chrome DevTools Protocol (`Emulation.setDeviceMetricsOverride` with `width: 390, height: 844, deviceScaleFactor: 1, mobile: false` and `Emulation.setEmulatedMedia` for `prefers-reduced-motion: reduce` and `prefers-color-scheme: light`) produced exact 1:1 CSS-pixel layout (`window.innerWidth === 390`, `window.innerHeight === 844`, `scrollHeight === 11334`).

Both references are bit-identical across two independent fresh Chrome profiles:

* **Desktop (`1280 × 900`, 58,558 B)**: `5fe6e4905937906dd7da5b1637cad315cf3978483a5ecbeae11bcbce37b30352` (also bit-identical to `--screenshot` CLI output; `scrollHeight: 7880`)
* **Mobile (`390 × 844`, 59,278 B)**: `9e37fc0c87b9da487b5fe15838c72f61deda66db025b5483f884b011113e2e8a` (`scrollHeight: 11334`)

On desktop (`md:block`), the hero showcase renders the inert Storylane embed container (`aspect-video`). On mobile (`block md:hidden`), the hero showcase switches to the `<video>` element displaying the pinned `hero-v3-min-poster.png` (`358 × 201.375` CSS px) with its play-button overlay.

## Offline verification 🟢

Verified in headless Chrome via Swift CDP tooling with all network access severed (`--proxy-server=http://127.0.0.1:9`, `--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1`) and CSP `script-src 'none'; connect-src 'none'; child-src 'none'; frame-src 'none'; object-src 'none'`:

* **Total local `file://` requests**: 44 (HTML, 3 stylesheets, 1 active `Inter` latin WOFF2 subset, 33 images after forcing eager decode of `loading="lazy"` images, 2 video posters, plus CSS/SVG data handling)
* **Remote `http://` or `https://` requests**: `0`
* **Failed network requests (`Network.loadingFailed`)**: `0`
* **Decoded `<img>` elements**: `33 / 33` (`brokenImgs: []`)
* **Loaded web font families**: `["Inter"]`
* **Inert `<iframe>` elements**: `1` (`src: null`, `data-inert-src: "https://app.storylane.io/demo/9hhwfoeuf8mf?embed=inline"`)

## Missing or omitted resources 🟡

Recorded separately from visual pixel diffs:

1. **`https://js.storylane.io/css/v2/storylane.css`**: Returned **HTTP 403 AccessDenied** (S3 XML error) on the live site on 2026-12-15; removed from `index.html`.
2. **`https://app.storylane.io/demo/9hhwfoeuf8mf?embed=inline`**: External interactive Storylane iframe; kept inert (`src` removed, preserved as `data-inert-src`) and blocked by CSP.
3. **`https://crescat.io/assets/hero-v3-min.mp4` (331,907 B)**: Omitted as a live video stream; its `t=0s` frame is pinned as `assets/assets/hero-v3-min-poster.png`.
4. **`https://crescat.io/assets/Crescat-x-USF-Verftet_16x9-HD.mp4` (72,103,921 B)**: Large video stream omitted; its existing `poster.webp` is pinned locally.
5. **First-party ES module (`https://crescat.io/build/assets/app-DP5oew5y.js`)**: Omitted for static SSR comparison.
6. **Third-party scripts and tracking**: Google Tag Manager (`gtm.js` and `ns.html` noscript iframe), PostHog (`eu.i.posthog.com`), Paddle (`paddle.js`), OpenAI ads pixel (`oaiq.min.js`), Storylane (`storylane.js`), and HubSpot (`hs-scripts.com/3970754.js`).
7. **Favicons and web manifest (`/assets/favicons/*`, `/favicon.png`)**: Non-viewport browser chrome links stripped from `index.html` to avoid offline requests.

## Interactive features deferred 🟡

Because scripts are disabled in the static SSR baseline, the following live behaviors are deferred to later milestones and tracked separately from static layout/paint parity:

* Alpine.js desktop navigation mega-menus (`Solutions`, `Features`, `Resources`) and mobile navigation drawer (hidden via `[x-cloak]` in static SSR).
* Dismissible announcement banner (`$persist`) and cookie consent banner (`$persist`).
* Hero video click-to-play/pause toggle on mobile (`x-on:click="toggle"`).
* Interactive Storylane product demo inside the desktop hero iframe.
* Product tab switcher (`Event` / `Festival` / `Venue`) controlled by `x-data="{ tab: 'Event' }"`.
* Disclosure / testimonial / FAQ toggles controlled by Alpine.js.
* HubSpot chat widget lazy initialization and Livewire server updates (`/livewire-89671733/update`).
* Continuous CSS bounce animation (`.animate-bounce`) on the hero explore arrow, frozen under `prefers-reduced-motion: reduce`.

## Sources 🟢

* [https://crescat.io/](https://crescat.io/) (captured 2026-12-15T14:09:24Z)
* [Chrome DevTools Protocol Emulation domain](https://chromedevtools.github.io/devtools-protocol/tot/Emulation/)
* [Chrome DevTools Protocol Page domain](https://chromedevtools.github.io/devtools-protocol/tot/Page/)
* [CSS Media Queries Level 5 — `prefers-reduced-motion`](https://www.w3.org/TR/mediaqueries-5/#prefers-reduced-motion)
* [SIL Open Font License 1.1](https://openfontlicense.org/)
