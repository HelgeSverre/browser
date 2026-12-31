<div align="center">

# Browser

A macOS browser written from scratch in Swift, with its own HTML, CSS, JavaScript, layout and Metal rendering engine.

[![CI](https://github.com/HelgeSverre/browser/actions/workflows/ci.yml/badge.svg)](https://github.com/HelgeSverre/browser/actions/workflows/ci.yml)
[![Swift release toolchain](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2FHelgeSverre%2Fbrowser%2Fmain%2F.swift-version&query=%24&label=Swift&color=F05138&logo=swift&logoColor=white)](.swift-version)
![macOS 15 or later](https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey?logo=apple)
[![MIT licence](https://img.shields.io/badge/licence-MIT-blue)](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="agent/design/screenshots/shell-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="agent/design/screenshots/shell-light.png">
  <img src="agent/design/screenshots/shell-dark.png" alt="A Browser window showing the tab strip with two tab groups, the toolbar, the bookmarks bar and the start page" width="880">
</picture>

</div>

Browser is experimental. Web standards support is incomplete. The engine uses Swift and macOS frameworks, with [static OpenSSL](agent/openssl.md) for WebRTC DTLS. It embeds no WebKit, Chromium or system JavaScript engine.

## Build and run

Use macOS 15 or later and Xcode. The [package manifest](Package.swift) sets the minimum Swift tools version to 6.2. For a direct SwiftPM build, use the [Swift version pinned for releases](.swift-version). Run the OpenSSL script once after cloning or running `swift package reset`.

```sh
Tools/BuildWebRTCOpenSSL.sh
swift run Browser                     # Launch without a saved profile
```

For the app bundle, install [just](https://just.systems/) and the [Swift 6.5 development snapshot](agent/README.md). The app recipes select that toolchain and prepare OpenSSL automatically. Use one toolchain per checkout to avoid sharing incompatible build artifacts.

```sh
just dev                              # Build and open the development app
just dev https://example.com/         # Open a URL
just screenshot https://example.com/  # Save and open a full-page PNG
```

`just build` creates `dist/Browser.app`. `just run` builds and opens an optimized version. Use `just install` to install or update `~/Applications/Browser.app` and `just uninstall` to remove it.

Choose **Browser → Set as Default Browser…** in the installed app to open links from other applications in it. macOS asks you to confirm.

## Screenshots

<table>
  <tr>
    <td width="50%" align="center">
      <a href="agent/design/screenshots/settings.png"><img src="agent/design/screenshots/settings.png" alt="Appearance settings with dark mode selected and a row of accent colors"></a><br>
      <strong>Settings</strong>
    </td>
    <td width="50%" align="center">
      <a href="agent/design/screenshots/gopher.png"><img src="agent/design/screenshots/gopher.png" alt="A Gopher menu with an ASCII coastline and links to field notes, maps and a search form"></a><br>
      <strong>Gopher menu</strong>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="agent/design/screenshots/ftp.png"><img src="agent/design/screenshots/ftp.png" alt="An FTP directory with a PDF selected and its details open"></a><br>
      <strong>FTP client</strong>
    </td>
    <td width="50%" align="center">
      <a href="agent/design/screenshots/terminal.png"><img src="agent/design/screenshots/terminal.png" alt="A terminal tab showing a shell script’s color chart of sample tide levels"></a><br>
      <strong>Built-in terminal</strong>
    </td>
  </tr>
</table>

Enter `about:terminal` in the address bar to open your login shell in the [built-in terminal](https://github.com/HelgeSverre/terminal). Press ⌘F to search the output or ⌘+ and ⌘− to change the font size.

## Gopher, Gemini and file transfers

Open `gopher://` and `gemini://` addresses directly in the address bar. For file servers, use `ftp://`, `ftpes://` (explicit TLS), `ftps://` (implicit TLS) or `sftp://`. Browser asks for a login when the server needs one.

Local folders and remote directories open in the same file browser. Press ⌘F to search, ⌘I to show details or ⌘↑ to go up a folder. To download files, select them and click **Download**. Press ⌘U to upload files when the server allows it.

Browser encrypts saved passwords and Gemini private keys in `credentials.enc` with a per-profile key in the macOS Keychain. Copying the profile alone cannot restore them. Pre-release plaintext files are ignored and left untouched.

FTPS requires a certificate trusted by macOS for the host. SFTP verifies the SSH exchange signature. Both ask you to check the fingerprint on first use and whenever it changes, before sending a login. Plain FTP sends passwords without encryption.

To open Gopher, Gemini, FTP and SFTP links from other applications here, choose **Set as Default…** under **Settings → Advanced**.

## Profiles

A profile stores windows, tabs, bookmarks, history and settings. Tabs share cookies.
With a profile directory, unexpired persistent cookies survive relaunch. Session cookies expire when you quit.

| Launch | Default profile |
| --- | --- |
| Installed app or `just run` | `~/Library/Application Support/no.helgesverre.browser` |
| `just dev` | `~/Library/Application Support/no.helgesverre.browser-dev` |
| `swift run Browser` or `--headless` | In memory |

Pass `--profile=<directory>` to keep a separate profile.

```sh
just dev --profile="$HOME/Browser Profiles/Testing"
```

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Focus address bar · Reload | ⌘L · ⌘R |
| Back · Forward | ⌘← · ⌘→ |
| New window · New tab · Close tab | ⌘N · ⌘T · ⌘W |
| Reopen closed tab | ⇧⌘T |
| Next tab · Previous tab | ⌃Tab · ⌃⇧Tab |
| Select tab by position · Last tab | ⌘1–8 · ⌘9 |
| Search tabs · Bookmark page | ⇧⌘A · ⌘D |
| Split right · Split below · Focus other pane | ⌃⌘S · ⌃⇧⌘S · ⌃⌘O |
| Swap panes · Stack or place side by side | ⌃⌘X · ⌃⌘R |
| Move divider · Equalize panes | ⌃⌘ arrows · ⌃⌘E |
| Separate into tabs · Close both panes | ⌃⌘U · ⌥⌘W |
| Find · Next match · Previous match | ⌘F · ⌘G · ⇧⌘G |
| Zoom in · Zoom out · Reset | ⌘+ · ⌘− · ⌘0 |
| History · Downloads | ⌘Y · ⌥⌘L |
| Toggle ad blocking for this site | ⇧⌘E |
| Developer tools · Settings | ⌥⌘J · ⌘, |

## Development

See the [automation guide](agent/automation.md) for headless browsing, CDP, WebDriver BiDi and AppleScript.

The [JavaScript engine](Sources/JavaScript) runs independently of the browser. Use the same engine from the command line or run a [JavaScript test](Tests/JavaScriptTests/Runtime) in isolation.

```sh
swift run js                            # Interactive shell
swift run js -p '6 * 7'                 # Evaluate an expression
swift run js --test Tests/JavaScriptTests/Runtime/built-ins/promise.js
```

| Check | Command |
| --- | --- |
| Full suite | `swift test` |
| One suite, for example the built-in pages | `agent/test InternalPageTests` |
| All suites except Test262 | `swift test --skip Test262ConformanceTests` |
| [Web Platform Tests](agent/specs/wpt/PROVENANCE.md) | `agent/test -p WebPlatformTests` |
| [Upstream WPT by category](agent/qa/wpt/README.md) | `agent/qa/wpt/build` and the manifest runner |
| Visual Acid1, Acid2 and Acid3 comparison | `just acid` |
| Generated Swift and pinned inputs | `swift run SpecGen --check` |
| [Web API inventory](https://github.com/HelgeSverre/browser/issues/903) · writes `agent/output/web-apis/report/index.html` | `swift run WebAPIInventory --download` |
| Coverage and cost of downloaded [filter lists](agent/research/content-blocking.md) | `FILTER_LISTS=<folder> agent/test FilterListReport` |
| Benchmarks | `swift run -c release Benchmarks --help` |
| [Language benchmark](agent/js-bench/compare.mjs) in this and other JavaScript engines | `node agent/js-bench/compare.mjs --engine ours=.build/release/js` |
| [Framework apps](agent/framework-apps/README.md) in this browser and Chrome | `node agent/framework-apps/run.mjs check` |
| Instructions and bytes for one [object, array or closure](agent/js-bench/objects.mjs) | `node agent/js-bench/objects.mjs ours=.build/release/js` |

[CI](.github/workflows/ci.yml) runs on demand. The [release workflow](.github/workflows/release.yml) runs the full suite on version tags.

See the [project board](https://github.com/users/HelgeSverre/projects/3), [engineering notes](agent/README.md) and [release guide](agent/release.md). [Contributions](CONTRIBUTING.md) are closed for now.

## License

[MIT](LICENSE). Vendored specifications, tests and fonts retain their own licenses alongside the files.
