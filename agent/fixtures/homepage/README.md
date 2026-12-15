# helgesver.re homepage fixture

This is a self-contained, server-rendered fixture of `https://helgesver.re/` collected on 2026-12-15. It is the first visual compatibility target for the macOS browser.

`index.html` retains the fetched SSR document content. Hydration scripts were removed and a restrictive CSP prohibits scripts, network access, and external asset retrieval. Local replacements for the render-relevant CSS, fonts, and images are in `assets/`. The URL map and SHA-256 values are in `provenance.json`.

The reference is `reference/chrome-159.0.8154.59-macos15-arm64.png`. It was created in Google Chrome 159.0.8154.59 on macOS 15 arm64 with a 1280 by 900 CSS-pixel viewport, device scale factor one, light mode, reduced motion, and sRGB output. It represents the static SSR state only. Its hash is recorded in the provenance file.

To compare a browser render, run the Snapshot executable supplied by this repository, then compile and run the comparison utility.

```sh
swift run Snapshot agent/fixtures/homepage/index.html /tmp/homepage.png 1280 900
swiftc Sources/PixelTest/PixelDifference.swift agent/compare.swift -o /tmp/browser-compare
/tmp/browser-compare agent/fixtures/homepage/reference/chrome-159.0.8154.59-macos15-arm64.png /tmp/homepage.png /tmp/homepage-diff.png
```

The comparison has no tolerance. Any differing RGBA component makes a pixel fail. The diff PNG is transparent at matching pixels and stores the absolute component delta for every mismatching pixel.

For a diagnostic capture outside the browser runtime, use the bundled CDP utility. It controls a temporary headless Chrome through the DevTools Protocol and writes both a PNG and a JSON layout and DOM frame dump. The utility blocks HTTP and HTTPS requests, waits for fonts and image decoding, and skips pending offscreen lazy images. Chrome uses one raster thread and completes compositing before drawing. The utility pauses animations one second into their timelines and waits two frames before capture. The protocol connection has a 25-second timeout. Chrome is used only for development comparisons.

```sh
mkdir -p agent/output
swiftc -swift-version 6 -parse-as-library agent/capture-chrome-cdp.swift -o agent/output/chrome-cdp
agent/output/chrome-cdp agent/fixtures/homepage/index.html agent/output/chrome.png agent/output/frames.json
agent/output/chrome-cdp agent/fixtures/homepage/index.html agent/output/mobile.png agent/output/mobile.json 390 844
```

When the live page changes, create a new fixture directory or an explicit revision. Do not silently refresh this baseline.
