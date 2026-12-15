# crescat.io homepage fixture

This is a self-contained, server-rendered fixture of `https://crescat.io/` collected on 2026-12-15. It is the Milestone 2 (`M2 · crescat.io`) visual compatibility target for the macOS browser across desktop and mobile viewports.

`source.html` preserves the fetched SSR document with the per-request Laravel Livewire CSRF token redacted (`[REDACTED]`); transient `Set-Cookie` headers (`XSRF-TOKEN`, `crescat_session`) were never written to disk.

`index.html` retains the static SSR document structure while making offline rendering deterministic:

* All `<script>` elements, analytics tags, and non-render favicon/manifest `<link>` tags were removed.
* A restrictive CSP (`script-src 'none'; connect-src 'none'; child-src 'none'; frame-src 'none'; object-src 'none'`) prohibits scripting, network access, frames, and plugins.
* First-party CSS (`fonts.css`, `app-C7AXnBQB.css`, `app-CMfZ-1HT.css`), 7 self-hosted Inter variable WOFF2 subsets, all 33 images, and both video poster frames are pinned under `assets/`.
* The external Storylane demo `<iframe>` is kept inert (`src` removed and recorded in `data-inert-src`), preserving its layout box without loading remote content.
* A `@media (prefers-reduced-motion: reduce)` rule freezes CSS animations and transitions so Tailwind's unconditional `.animate-bounce` does not drift between captures.

The full URL map, licenses, SHA-256 hashes, omitted resources, and deferred interactive features are recorded in `provenance.json`.

## Chrome references

Both references were captured in Google Chrome 159.0.8154.59 on macOS 15.6 (`24G84`) arm64 with device scale factor 1, light color scheme, reduced motion, sRGB output, and all external network access blocked (`--proxy-server=http://127.0.0.1:9`, `--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1`). Each capture was verified bit-identical across two independent fresh Chrome profiles.

* Desktop (`1280 × 900` CSS pixels): `reference/chrome-159.0.8154.59-macos15-arm64-desktop.png`
* Mobile (`390 × 844` CSS pixels): `reference/chrome-159.0.8154.59-macos15-arm64-mobile.png`

Note: The mobile reference uses CDP `Emulation.setDeviceMetricsOverride` (`390 × 844`, `mobile: false`, `deviceScaleFactor: 1`) rather than `--window-size=390,844` because macOS enforces a minimum headless browser window width (~500 px) that otherwise clips `--screenshot` output.

## Comparing a browser render

Compile and run the repository snapshot and pixel-difference utilities for each viewport:

```sh
swift run Snapshot agent/fixtures/crescat/index.html /tmp/crescat-desktop.png 1280 900
swift run Snapshot agent/fixtures/crescat/index.html /tmp/crescat-mobile.png 390 844
swiftc Sources/PixelTest/PixelDifference.swift agent/compare.swift -o /tmp/browser-compare
/tmp/browser-compare agent/fixtures/crescat/reference/chrome-159.0.8154.59-macos15-arm64-desktop.png /tmp/crescat-desktop.png /tmp/crescat-desktop-diff.png
/tmp/browser-compare agent/fixtures/crescat/reference/chrome-159.0.8154.59-macos15-arm64-mobile.png /tmp/crescat-mobile.png /tmp/crescat-mobile-diff.png
```

The comparison has zero tolerance. Any differing RGBA component marks a pixel as failing.

## Licenses

* **HTML, first-party CSS, product screenshots, blog images, and video posters**: Proprietary — Crescat AS (all rights reserved; pinned solely for local visual compatibility testing).
* **Web fonts (`Inter` variable WOFF2 subsets)**: SIL Open Font License 1.1 (`OFL-1.1`).
* **Inline SVG icons**: Font Awesome Pro 7.3.1 (Commercial License, Copyright 2026 Fonticons, Inc.), embedded in the upstream SSR HTML.
* **Customer logos (`assets/assets/logos/dark/*.webp`)**: Trademarks/logos of their respective organizations as displayed on `https://crescat.io/`.

When the live site changes, create a new fixture revision rather than silently overwriting this baseline.
