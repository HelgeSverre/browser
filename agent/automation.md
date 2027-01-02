# Browser automation (CDP, WebDriver BiDi & AppleScript)

Browser exposes a zero-dependency, loopback-only automation server implementing both **Chrome DevTools Protocol (CDP 1.3)** and **W3C WebDriver BiDi** on the same port. Both headless and live GUI modes are supported, with no visual automation indicators in the GUI.

## Launch flags

| Flag | Behavior |
| --- | --- |
| `--remote-debugging-port=<port>` | Starts the loopback HTTP + WebSocket server on `<port>` (`0` selects an ephemeral port). Also accepts space-separated `--remote-debugging-port <port>`. |
| `--remote-debugging-address=<host>` | Loopback bind address (`127.0.0.1`, `localhost`, or `::1`; non-loopback addresses are rejected). |
| `--headless` / `--headless=new` | Runs `HeadlessBrowserHost` without creating AppKit windows or activating the app. |
| `--profile=<directory>` | Stores the profile in this directory. Headless launches use an in-memory profile by default. |
| `--appearance=<mode>` | Overrides the color mode for this launch. Choose `light`, `dark` or `system`. |
| `--jit=<mode>` / `--no-jit` | Sets the JavaScript JIT mode to `auto`, `off` or `force`. The `--no-jit` flag takes precedence and selects `off`. |
| `--ad-blocker[=on\|off]` | Turns the adblocker on or off for this launch. Without it the adblocker is off with `--headless`, with `--remote-debugging-port` and in a profile kept in memory, so that scripts see pages unchanged. `Page.setAdBlockingEnabled` changes it for every tab until Browser quits. |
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

## Driving Browser with Playwright (`playwright-core`)

Start Browser with `--remote-debugging-port=9222` (with or without `--headless`), then connect via `chromium.connectOverCDP`:

```js
import { chromium } from 'playwright-core';

const browser = await chromium.connectOverCDP('http://127.0.0.1:9222');
try {
  const context = browser.contexts()[0] ?? await browser.newContext();
  const page = context.pages()[0] ?? await context.newPage();
  await page.goto('https://example.org', { waitUntil: 'load' });
  await page.fill('#input', 'Playwright');
  await page.click('#submit');
  console.log(await page.title(), await page.locator('#out').textContent());
  await page.screenshot({ path: 'playwright.png' });
} finally {
  await browser.close();
}
```

## Driving Browser with Puppeteer (`puppeteer-core`)

Start Browser with `--remote-debugging-port=9222` (with or without `--headless`), then connect via `puppeteer.connect({ browserURL })`:

```js
import puppeteer from 'puppeteer-core';

const browser = await puppeteer.connect({ browserURL: 'http://127.0.0.1:9222' });
try {
  const page = await browser.newPage();
  await page.goto('https://example.org', { waitUntil: 'load' });
  await page.type('#input', 'Puppeteer');
  await page.click('#submit');
  console.log(await page.title(), await page.$eval('#out', el => el.textContent));
  await page.screenshot({ path: 'puppeteer.png' });
  await page.close();
} finally {
  await browser.disconnect();
}
```

## Endpoints

- **HTTP discovery:** `GET /json/version`, `GET /json`, `GET /json/list`, `PUT /json/new?<url>` (as in Chrome, `GET` does not open a tab), `GET /json/activate/<id>`, `GET /json/close/<id>`, `GET /json/protocol`, `GET /status`
- **CDP WebSockets:** `/devtools/browser/<browserId>` (flat `sessionId` multiplexing) and `/devtools/page/<targetId>` (direct page attach)
- **WebDriver BiDi WebSocket:** `/session` (and `/session/<id>`)

## Access and limits

A normal launch opens no socket and writes no port file. With `--remote-debugging-port`:

- **Port file:** with a profile folder, `DevToolsActivePort` in it holds the port and the path of the browser socket. Only the user can read it, and it goes away when Browser quits. A second instance with the same profile opens it read-only and writes no port file.
- **Web pages are refused** with `403`: every request with an `Origin` header, with a `Sec-Fetch-Site` other than `none`, or with a `Host` that is a name other than `localhost`. Tools send none of these. Any program on this Mac can still connect, so use a separate profile.
- **Limits:** 100 connections, 64 KiB for an HTTP head and for a body, 10 seconds for a request, 100 MiB for a message (close code 1009), 100 MiB of commands in progress, where each also counts as 1 KiB (close code 1008). A client with more than 64 MiB of unread output is disconnected when it reads nothing for 5 seconds, and in any case above 1 GiB.

Attaching and enabling domains change nothing that the page or the user can see (`AutomationPassiveTests` compares the window). What a client sets ends when it disconnects, detaches or ends its session: viewport, media, user agent, touch, geolocation, offline, cache, headers, blocked URLs, permissions, download choices and preload scripts.

## MIDI permissions

Use `Browser.setPermission` in CDP or `permissions.setPermission` in WebDriver BiDi. The same descriptor works for both. Omitting `sysex` requests ordinary MIDI. A System Exclusive grant also permits ordinary messages. An ordinary denial blocks both strengths.

```jsonl
{"id":1,"method":"Browser.setPermission","params":{"origin":"https://example.test","permission":{"name":"midi","sysex":true},"setting":"granted"}}
{"id":2,"method":"permissions.setPermission","params":{"origin":"https://example.test","descriptor":{"name":"midi","sysex":true},"state":"prompt"}}
```

Use `granted`, `denied` or `prompt` for each strength. To address a delegated frame, pass the top-level origin as `origin` and the requesting origin as `embeddedOrigin`. The page must still delegate MIDI through Permissions Policy. `Browser.resetPermissions` clears all overrides. Automation leaves the saved site permissions unchanged.

## Supported protocol surface

### CDP 1.3 (`Sources/Automation/CDP/`)

| Domain | Methods |
| --- | --- |
| `Browser` | `getVersion`, `close`, `getWindowForTarget`, `getWindowBounds`, `setWindowBounds`, `grantPermissions`, `setPermission`, `resetPermissions`, `setDownloadBehavior`, `cancelDownload` |
| `Target` | `getTargets`, `getTargetInfo`, `createTarget`, `closeTarget`, `activateTarget`, `attachToTarget` (`flatten: true`), `detachFromTarget`, `setAutoAttach`, `setDiscoverTargets`, `createBrowserContext`, `disposeBrowserContext`, `getBrowserContexts` |
| `Page` | `enable`, `disable`, `navigate`, `reload`, `stopLoading`, `getNavigationHistory`, `navigateToHistoryEntry`, `getFrameTree`, `getResourceTree`, `getLayoutMetrics`, `captureScreenshot`, `addScriptToEvaluateOnNewDocument`, `removeScriptToEvaluateOnNewDocument`, `handleJavaScriptDialog`, `bringToFront`, `setLifecycleEventsEnabled`, `createIsolatedWorld`, `setDownloadBehavior`, `setAdBlockingEnabled` |
| `Runtime` | `enable`, `disable`, `evaluate`, `callFunctionOn`, `getProperties`, `releaseObject`, `releaseObjectGroup` |
| `DOM` | `enable`, `disable`, `getDocument`, `describeNode`, `querySelector`, `querySelectorAll`, `getOuterHTML`, `setOuterHTML`, `getAttributes`, `setAttributeValue`, `removeAttribute`, `getBoxModel`, `getContentQuads`, `resolveNode`, `requestNode`, `requestChildNodes`, `focus`, `scrollIntoViewIfNeeded`, `setFileInputFiles`, `getNodeForLocation` |
| `Accessibility` | `enable`, `disable`, `getFullAXTree`, `getPartialAXTree`, `queryAXTree` |
| `Input` | `dispatchMouseEvent`, `dispatchKeyEvent`, `insertText` |
| `Emulation` | `setDeviceMetricsOverride`, `clearDeviceMetricsOverride`, `setEmulatedMedia`, `setUserAgentOverride`, `setTouchEmulationEnabled`, `setGeolocationOverride`, `clearGeolocationOverride` |
| `Network` | `enable`, `disable`, cookies, `setExtraHTTPHeaders`, `setCacheDisabled`, `emulateNetworkConditions` (`offline`), `setBlockedURLs`, `getResponseBody`, `setUserAgentOverride` |
| `Storage`, `Log` | `getCookies`, `setCookies`, `clearCookies`; `enable`, `disable`, `clear` |

**Answered without an effect**, because common clients send them:

- `Page`: `setInterceptFileChooserDialog`, `setBypassCSP`, `setFontFamilies`, `setFontSizes`, `setWebLifecycleState`, `stopScreencast`, `produceCompilationCache`
- `Emulation`: locale, time zone, focus, background color, CPU throttling, scrollbars, idle state, page scale and virtual time
- `Runtime`: `addBinding`, `removeBinding`, `runIfWaitingForDebugger`, `discardConsoleEntries`
- `Network`: `setBypassServiceWorker`
- `Security`, `Debugger`, `CSS`, `Overlay`, `Fetch.disable`, `ServiceWorker`, `Inspector`

**Differences from Chrome:** an isolated world has its own context ID but shares the globals of the page. `Runtime.getProperties` reads accessor properties, so it runs their getters. Windows have one browser context, so `Target.createBrowserContext` needs `--headless`.

| Error code | Meaning |
| --- | --- |
| `-32700`, `-32600` | The message is not JSON, or not a command |
| `-32601` | Unknown method |
| `-32602` | A parameter is missing or wrong |
| `-32001` | Unknown session |
| `-32000` | The command failed, for example on a closed page or an old execution context |

### WebDriver BiDi (`Sources/Automation/BiDi/`)

| Module | Commands |
| --- | --- |
| `session` | `status`, `new`, `end`, `subscribe`, `unsubscribe` |
| `browser` | `close`, `getUserContexts`, `createUserContext`, `removeUserContext`, `setDownloadBehavior` |
| `browsingContext` | `getTree`, `create`, `close`, `activate`, `navigate`, `reload`, `traverseHistory`, `captureScreenshot`, `setViewport`, `handleUserPrompt`, `locateNodes` |
| `script` | `evaluate`, `callFunction`, `addPreloadScript`, `removePreloadScript`, `disown`, `getRealms` |
| `input` | `performActions`, `releaseActions`, `setFiles` |
| `storage` | `getCookies`, `setCookie`, `deleteCookies` |
| `network` | `setCacheBehavior`, `addDataCollector`, `removeDataCollector`, `getData` |
| `permissions` | `setPermission` |
| `emulation` | `setGeolocationOverride`, `setMediaFeaturesOverride`, `setColorSchemeOverride`, `setReducedMotionOverride`, `setNetworkConditions`, `setUserAgentOverride` |

Errors use the names of the specification: `invalid argument`, `unknown command`, `no such frame`, `no such node`, `no such handle`, `no such user context`, `no such alert`, `unknown error`.

### Checked clients

| Client | Version | Headless | Windows |
| --- | --- | --- | --- |
| `agent/check-remote-control.swift`, also run against Chrome 159 | | Yes | Yes |
| Playwright (`playwright-core`) | 1.64.1 | Yes | Yes |
| `agent-browser` | 0.45.0 | Yes | |
| `browse` (WebDriver BiDi) | 0.5.1 | Yes | |

### Checks

- **Protocol and window tests** run with the other suites in the CI workflow: `agent/test -p AutomationTests` and `agent/test AutomationLaunchTests AutomationPassiveTests`.
- **The real app:** `Tools/RemoteControl.sh` drives `dist/Browser.app` with windows and headless, using `agent/check-remote-control.swift`, and checks that a normal launch opens no port. The release workflow runs it for every tag, before signing.

## Downloads

A navigation or a clicked link that leads to a file no tab can show starts a download. `Page.navigate` then answers with `errorText: "net::ERR_ABORTED"` and `isDownload: true`, and the tab keeps its page.

- `Browser.setDownloadBehavior` takes `allow` or `allowAndName` with an absolute `downloadPath`, `deny`, or `default` (the folder in Settings). It holds for one browser context, the default one without `browserContextId`. `Page.setDownloadBehavior` means the context of the page.
- `eventsEnabled` turns on `Browser.downloadWillBegin` and `Browser.downloadProgress` for that connection or session. `Browser.cancelDownload` takes the `guid` from these events.
- WebDriver BiDi: `browser.setDownloadBehavior` takes `allowed` with an absolute `destinationFolder`, `denied`, or `null` to end an earlier choice. Without `userContexts` it holds for every context that has no choice of its own. `browsingContext.downloadWillBegin` and `browsingContext.downloadEnd` carry the navigation ID that `browsingContext.navigate` returned.
- A choice ends when the client that made it disconnects.
- A clicked link to a file inside a frame downloads it, and the events name the frame. A script that sends a frame to a file still shows the file in the frame.

## Architecture

- **`Sources/Automation/`** is an engine-layer module (cannot import `Interface`, `Workspace`, `Profile`, or `SwiftUI`, enforced by `SourceIndependenceTests`).
  - `Core/`: `JSONValue`, `AutomationTypes`, `AutomationBackend` protocol, `NodeRegistry`, `AutomationDownloads`, `AutomationOverrideClients`, and `HeadlessBrowserHost`.
  - `Server/`: `Network.framework` (`NWListener`) HTTP + RFC 6455 WebSocket server (`AutomationServer`, `HTTPDiscovery`, `WebSocketCodec`).
  - `Accessibility/`: `HTMLAAMRoles`, `AccessibleName`, and `AccessibilityTreeBuilder`.
  - `CDP/` and `BiDi/`: protocol routers operating solely against `AutomationBackend`.
- **`Sources/Web/AutomationBridge.swift`** and **`Sources/Networking/BrowserSession+Automation.swift`**: `package`-scoped hooks for async JS evaluation (`awaitPromise`, `callFunctionOn`, DOM↔JS handles), preload scripts, JS dialog interception, `<input type="file">` assignment, synthetic `DocumentInput`, layout geometry/computed styles, and session cookie/header/cache/offline/URL-blocking/UA controls.
- **`Sources/Browser/Automation/`**: CLI option parsing (`AutomationLaunchOptions`) and the live GUI `BrowserAutomationAdapter` over `Browser`, `BrowserWindow`, `BrowserTab`, and `Viewport`.

## Tests

```sh
agent/test AutomationTests AutomationBridgeTests AutomationLaunchTests SourceIndependenceTests
```

Before a release, also run the separate client. It shares no code with Browser, opens two tabs at once, checks the pixels of a picture, and compares what a page sees before, while and after a client is attached. It also runs against Chrome.

```sh
swiftc -O agent/check-remote-control.swift -o /tmp/check-remote-control
/tmp/check-remote-control 9222
```

## Scripting Browser with AppleScript

Browser has a scripting dictionary for its windows, tabs, bookmarks and the content of pages. Open it in Script Editor with **File > Open Dictionary**. No launch flag is needed. macOS asks once whether an application may control Browser.

Terms and codes that also exist in the Chromium dictionary mean the same here, so many scripts need only another application name.

### Read what is on a page

`visit` opens an address in a background tab and returns the tab when the page has loaded. `extract` reads from a tab, or from the active tab without `from`.

```applescript
tell application "Browser"
    set theTab to visit "https://example.org"
    set theLinks to extract links from theTab
    set theAddresses to extract email addresses from theTab
    set theImages to extract image URLs from theTab
    close theTab
end tell
```

| `extract` | Result |
| --- | --- |
| `links` | The address of every link, except `javascript:` links |
| `web links`, `email links`, `phone links` | Only `http(s):`, `mailto:` or `tel:` links |
| `email addresses`, `phone numbers` | The addresses and numbers in those links, without scheme and parameters |
| `image URLs` | Images, video posters, SVG images and CSS backgrounds |
| `media URLs` | Video and audio |
| `page text` | The text as shown |
| `page source` | The current HTML |

Addresses are absolute, in page order and without repeats. Two options narrow or widen the result:

```applescript
tell application "Browser"
    -- Only inside the elements a CSS selector matches
    extract links from active tab of front window within "main article"
    -- Records with the URL and the title of each link
    repeat with aLink in (extract web links with details)
        log (title of aLink) & ": " & (URL of aLink)
    end repeat
end tell
```

The content of frames is not included.

### Windows, tabs and bookmarks

```applescript
tell application "Browser"
    get URL of every tab of every window
    set URL of active tab of front window to "https://example.org"
    make new tab at end of tabs of window 1 with properties {URL:"https://example.org", pinned:true}
    set active tab index of window 1 to 2
    move tab 3 of window 1 to beginning of tabs of window 1
    close (every tab of window 1 whose URL contains "example.org")
    make new bookmark item at end of bookmark items of bookmarks bar with properties {title:"Example", URL:"https://example.org"}
end tell
```

`reload`, `go back`, `go forward`, `stop` and `duplicate` take a tab.

### Run JavaScript

`execute` is off until the user chooses **View > Allow JavaScript from Apple Events**. It awaits promises, for as long as the script's `with timeout` allows, and the page runs nothing else meanwhile. Objects arrive as records and `null` or `undefined` as `missing value`.

```applescript
tell application "Browser"
    execute active tab of front window javascript "document.querySelectorAll('h2').length"
end tell
```

### JavaScript for Automation

```sh
osascript -l JavaScript -e 'Application("Browser").extract("links", { within: "nav" })'
```
