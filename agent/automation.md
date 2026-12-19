# Remote browser automation (CDP & WebDriver BiDi)

Browser exposes a zero-dependency, loopback-only automation server implementing both **Chrome DevTools Protocol (CDP 1.3)** and **W3C WebDriver BiDi** on the same port. Both headless and live GUI modes are supported, with no visual automation indicators in the GUI.

## Launch flags

| Flag | Behavior |
| --- | --- |
| `--remote-debugging-port=<port>` | Starts the loopback HTTP + WebSocket server on `<port>` (`0` selects an ephemeral port). Also accepts space-separated `--remote-debugging-port <port>`. |
| `--remote-debugging-address=<host>` | Loopback bind address (`127.0.0.1`, `localhost`, or `::1`; non-loopback addresses are rejected). |
| `--headless` / `--headless=new` | Runs `HeadlessBrowserHost` without creating AppKit windows or activating the app. |
| `--window-size=<w>,<h>` | Sets the initial viewport dimensions in headless mode. |

When started with `--remote-debugging-port`, Browser immediately prints and flushes both WebSocket endpoints to `stderr`:

```text
DevTools listening on ws://127.0.0.1:<port>/devtools/browser/<browserId>
WebDriver BiDi listening on ws://127.0.0.1:<port>/session
```

## Driving Browser with `agent-browser` (CDP)

```sh
# Start Browser headless (or omit --headless to drive live GUI tabs)
Browser --headless --remote-debugging-port=9222

# Attach agent-browser via CDP
agent-browser --cdp 9222 open https://example.org
agent-browser --cdp 9222 snapshot -i
agent-browser --cdp 9222 fill @e2 "value"
agent-browser --cdp 9222 click @e3
agent-browser --cdp 9222 eval "document.title"
agent-browser --cdp 9222 screenshot page.png
agent-browser --cdp 9222 close
```

## Driving Browser with `browse` CLI (WebDriver BiDi)

```sh
# Start Browser headless or live GUI
Browser --headless --remote-debugging-port=9222

# Connect browse over WebDriver BiDi
browse firefox --url ws://127.0.0.1:9222/session
browse navigate https://example.org --browser browser
browse snapshot --tab <tabId>
browse fill e1 "value" --tab <tabId>
browse click e2 --tab <tabId>
browse eval "document.title" --tab <tabId>
browse screenshot --tab <tabId>
browse tabs close --tab <tabId>
```

## Endpoints

- **HTTP discovery:** `GET /json/version`, `GET /json`, `GET /json/list`, `PUT|GET /json/new?<url>`, `GET /json/activate/<id>`, `GET /json/close/<id>`, `GET /json/protocol`, `GET /status`
- **CDP WebSockets:** `/devtools/browser/<browserId>` (flat `sessionId` multiplexing) and `/devtools/page/<targetId>` (direct page attach)
- **WebDriver BiDi WebSocket:** `/session` (and `/session/<id>`)

## Supported protocol surface

- **CDP 1.3 (`Sources/Automation/CDP/`):** `Browser`, `Target`, `Page`, `Runtime`, `DOM`, `Accessibility` (HTML-AAM 1.0 + AccName 1.2 with live form control state and `backendDOMNodeId`), `Input`, `Emulation`, `Network`, `Storage`, `Log`, plus compatibility stubs (`Security`, `Debugger`, `CSS`, `Overlay`, `Fetch.disable`, `ServiceWorker`, `Inspector`).
- **W3C WebDriver BiDi (`Sources/Automation/BiDi/`):** `session`, `browser`, `browsingContext`, `script`, `input`, `storage`, `network`, `log`, `emulation`, and module/event/context-filtered subscriptions.

## Architecture

- **`Sources/Automation/`** is an engine-layer module (cannot import `Interface`, `Workspace`, `Profile`, or `SwiftUI`, enforced by `SourceIndependenceTests`).
  - `Core/`: `JSONValue`, `AutomationTypes`, `AutomationBackend` protocol, `NodeRegistry`, and `HeadlessBrowserHost`.
  - `Server/`: `Network.framework` (`NWListener`) HTTP + RFC 6455 WebSocket server (`AutomationServer`, `HTTPDiscovery`, `WebSocketCodec`).
  - `Accessibility/`: `HTMLAAMRoles`, `AccessibleName`, and `AccessibilityTreeBuilder`.
  - `CDP/` and `BiDi/`: protocol routers operating solely against `AutomationBackend`.
- **`Sources/Web/AutomationBridge.swift`** and **`Sources/Networking/BrowserSession+Automation.swift`**: `package`-scoped hooks for async JS evaluation (`awaitPromise`, `callFunctionOn`, DOM↔JS handles), preload scripts, JS dialog interception, `<input type="file">` assignment, synthetic `DocumentInput`, layout geometry/computed styles, and session cookie/header/cache/offline/URL-blocking/UA controls.
- **`Sources/Browser/Automation/`**: CLI option parsing (`AutomationLaunchOptions`) and the live GUI `BrowserAutomationAdapter` over `Browser`, `BrowserWindow`, `BrowserTab`, and `Viewport`.

## Tests

```sh
swift test --filter "AutomationTests|AutomationBridgeTests|AutomationLaunchTests|SourceIndependenceTests"
```
