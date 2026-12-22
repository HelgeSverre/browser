# Shell UI plan: custom chrome, UI kit and browser model (synthesis, revision 2)

## Status and decisions

- Tracked by [#203](https://github.com/HelgeSverre/browser/issues/203); one issue per slice in section 9 (M0 is #204).
- The approved design is the canvas copied to `agent/design/shell-kit/` (14 artboards and `canvas.json`). Colour and size values are in each file's script block and inline styles. The kit was checked against `agent/fixtures/site-markers.txt` before it was committed.
- The owner approved the plan as written on 2026-12-16, so every decision in section 12 takes its recommendation, and the owner items in section 10 are resolved as listed there. D20 has no default and stays open until the M6 spike reports.
- Tab groups use the line style: a tinted label chip (hue at alpha 2E) and a 2 px line under the group (hue at alpha 8C). The filled and folder-tab variants were dropped. A collapsed group shows its chip only, with no line (owner, 2026-12-16); the kit's `Main.dc.html` and `Tabs.dc.html` still draw one and are superseded on this point.
- The shell must be easy to automate through the accessibility tree (owner, 2026-12-16). Every kit component and shell view is a deliberate accessibility element with a correct role, a label, a value where it has one, its actions, children in visual order and a stable `accessibilityIdentifier`; decorative layers are hidden from the tree. Each slice ships a test that walks the tree of what it built. This applies from M7 and M8 on, and M17d becomes a final audit, not the first pass.
- The start page follows `agent/design/shell-kit/StartPage.dc.html` (owner, 2026-12-16, revised the same day), not the start page drawn inside `Main.dc.html`: one large search field, a single row of eight favorite tiles, tab group chips, a Customize button, and a corner motif of two fading dot grids. The bottom-left grid is 13 by 13 dots, spacing 22, radius 1.4, in `text3`, with opacity falling off with distance from the corner; the top-right grid is the same grid rotated 180 degrees. No bands, rings, coloured dots or other shapes. The grids show only when the page is at least 1080 wide and no dot would come within 24 of the centre column or the Customize button; with the side panel open in a 1280 window the page is 1044 wide and they are hidden.
- Tab polish (#220) also covers middle-click to close a tab (owner, 2026-12-16).
- The shell follows established Swift practice in folder and file structure and idiomatic Swift where sensible (owner, 2026-12-16). New code is written that way now; a cleanup and refactoring sweep with no behaviour change runs alone at the end, before the PR merges (#323).
- Popup menus are kit-drawn from M17a (#222, D4): `MenuView` is one menu on a `ListPanel`, and `PopupMenu` shows it in a passive `PopoverPanel` and opens the menus of its items in panels beside them. No menu panel takes key status, so the window keeps its key look and its first responder, and a menu can open from a row of a folder's passive list without closing that list; while a menu is open a local key monitor gives it every key press. The shell still describes each popup menu as an `NSMenu` (target, action, represented object, `validateMenuItem`), which `KitMenu` reads when the menu opens, so a command has one table and one enabling rule for the menu bar and the popups. The menu bar stays native. A press that closes a menu is not swallowed: it also reaches the view under it.
- Kit tokens are a self-authored design system. They are not values chosen to match a reference page, so the rule against hardcoded colours and metrics does not apply to them. No default bookmark, tile, gallery board or test names a real site.
- The Console tool reads the engine's document console through `ConsoleFeed` (#352). `ConsoleFeed+Page.swift` makes a feed from a `PageConsole` and the viewport showing its document, copying each entry field for field. After every committed navigation the tab reads the console of the loaded page from its `Content` actor and replaces the feed only when that console is another object, so a fragment navigation keeps the rows; an internal page and a closed tab have no feed. No engine signature changed.
- Code from the prompt runs through `Viewport.evaluate` on the `Content` actor, in turn with the document's own tasks. Its `Page.TaskUpdate` goes through the same `Viewport.apply` as theirs (repaint, title and navigation to the tab), and the task loop is woken for the timers and requests it started. The run belongs to the task that waits for it, so the panel stops it by cancelling that task. Whether a document may run scripts is not readable from the shell, so the prompt is on for every document.

Nothing was built or run. Repo facts below were read from the working tree at `748c01c1`. AppKit title-bar, child-panel and offscreen-layer behaviour is from memory and is gated by the spike (M6) and by the M5 acceptance check.

## Title bar and panel spike (M6, #211)

Run on macOS 15.6 with a throwaway AppKit binary, real `CGEvent` input and screen captures. macOS 26 was not available and nothing here is verified there.

**Outcome, binding for M7 and M8**
- Title bar: option (b), an empty `.unifiedCompact` toolbar, with `window.isMovable = false`. The strip height is measured (38 on macOS 15, not the kit's 40) and passed to `ChromeLayout`. D20 is not triggered.
- Dragging: `performDrag(with:)` from empty strip and toolbar space is the primary design, not a fallback. A double-click on empty space reads the system preference and zooms or miniaturizes; on a tab it does nothing.
- Right clicks in the strip are routed from a `sendEvent` override on the window, because the toolbar view swallows them.
- Tab dragging uses a tracking loop inside `mouseDown`; `mouseDragged` overrides lose `mouseUp` when the pointer leaves the bar.
- Full screen returns `[.fullScreen, .autoHideMenuBar, .autoHideToolbar]` from the delegate; the strip stays beneath the system overlay.
- Interactive child panels turn the parent's traffic lights grey on macOS 15. The shell uses public API only, so this is accepted; the strip itself follows main status and keeps its active look. The private key-state override is not used.
- Interactive panels dismiss on their own `didResignKey`.
- Rendered probes use `layer.render(in:)` with the view hosted in an unshown window, which returns exact sRGB values.

### M6 spike handoff: title bar and child panels (macOS 15 only)

Tested on macOS 15.6 (24G84), Swift 6.2.4, two 1920x1200 @1x displays, with a throwaway `swiftc` AppKit binary (not committed). Windows were really shown; input was real `CGEvent` mouse events posted at the HID tap (Accessibility granted) plus `window.sendEvent` with synthetic `NSEvent`s; looks were read from `screencapture` pixels. **macOS 26 was not tested at all** (no such machine in this session), and nothing was tested at 2x.

Options: (a) `[.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`, transparent title bar, hidden title, `standardWindowButton` frames re-set by hand; (b) the same plus an empty `.unifiedCompact` `NSToolbar`.

**Recommendation: option (b)**, with `window.isMovable = false` and all window moves through `performDrag(with:)`. D20 is not triggered: both options can be made to work on macOS 15.

#### Results

| Behaviour | (a) re-set button frames | (b) empty unifiedCompact toolbar | How tested | Confidence |
|---|---|---|---|---|
| Title-bar height (`frame.height - contentLayoutRect.height`) | 28 | 38 (not 40) | measured, shown window | high |
| Traffic-light frames in `NSTitlebarView` | default (7,6) (27,6) (47,6), 14x16; centred in a 40 pt strip they sit at y=0, the lowest position the 28 pt container allows | (12,11) (32,11) (52,11), 14x16, system-centred | measured | high |
| Frames after `setFrame`, animated `setFrame`, title change, real live resize, `zoom`, full-screen exit | RESET to default every time | kept (0 resets) | frames read after each step; live resize by real drag | high |
| Frames after miniaturize/deminiaturize, key/main change, orderOut/orderFront, appearance change | kept | kept | same | high |
| Re-placement from a run-loop `beforeWaiting` observer | end state always right, but lights were visible at the default position in 3 of 6 screenshots during an animated `setFrame` | not needed | screenshots from a background thread | medium |
| Hover glyphs | tracking rect stays at the old place until `updateTrackingAreas()` is called on the buttons' superview; then correct | correct | pointer glide + pixels | high |
| Content-view strip gets `mouseDown`/`mouseDragged`/`mouseUp` | yes | yes for horizontal drags; when the pointer leaves the bar downward the `mouseUp` (sometimes `mouseDragged`) never reaches the view (3 of 3 runs). A tracking loop in `mouseDown` (`nextEvent(matching:)`) gets everything (5 of 5) | real events, window-level `sendEvent` spy | high |
| `rightMouseDown` | delivered | never delivered: hit-testing returns `NSToolbarView` for right clicks. Routing it from an `NSWindow.sendEvent` override works | real + synthetic | high |
| Window moves while dragging a tab (`mouseDownCanMoveWindow == false`, `isMovable == true`) | yes in the top 28 pt, no in the lower 12 pt | yes in all 38 pt | real drag | high |
| Same with `isMovable = false` | no move anywhere | no move anywhere | real drag | high |
| `performDrag(with:)` from empty strip | works, also with `isMovable = false`; returns at once, `mouseUp` still arrives | same | real drag, window delta checked | high |
| Double-click | never zooms by itself; view sees `clickCount == 2` | with `isMovable == true` the system zooms even on a tab and swallows the second `mouseUp`; with `isMovable = false` it does nothing and the view sees `clickCount == 2` | real double-clicks, pref "Maximize" | high |
| Strip inside `NSTitlebarView` or an accessory controller | honours `mouseDownCanMoveWindow`, but is clipped to 28 pt | honours it, 38 pt; right click still lost | real events | high |
| Full screen, idle | title-bar height 0, nothing covers the content | an opaque 38 pt bar stays over the content unless the delegate returns `.autoHideToolbar`; then height 0 and nothing covers | measured + screenshots | high |
| Full screen, menu-bar reveal | menu bar 24 + opaque 28 pt bar cover the top 52 pt; no layout signal | menu bar 24 + 38 pt bar cover the top 62 pt; no layout signal | pointer to screen top + screenshots | medium |
| Minimum size 480x600 | held by a real resize | `minSize` read back as 480x610 and the window grew to 610 | real resize | medium |
| Clicks on the lights with a content strip beneath | hit the buttons | hit the buttons | real click (miniaturize, zoom to full screen) | high |

Child panels (same for both options, run on (a)):

| Behaviour | Result | Confidence |
|---|---|---|
| Passive, borderless child `NSPanel`, `canBecomeKey == false` | parent stays key and main, no notifications, field editor keeps typed keys, clicks reach the panel's views without a key change, panel follows the parent. `.nonactivatingPanel` made no difference inside the app | high |
| Interactive, `canBecomeKey == true`, after `makeKey()` | parent `isMainWindow` stays true; only `didResignKey` fires (no `didResignMain`); typing goes to the panel | high |
| Parent traffic lights while the interactive panel is key | **grey (inactive)**. The plan's "lights follow main status" is wrong on macOS 15: they follow key appearance | high |
| Ways to keep the lights active | `NSPopover` (parent stays key); overriding private `_sharesParentKeyState` on the panel; overriding private `_hasKeyAppearance` on the parent; an in-window overlay view instead of a panel (public API) | high |
| Dismissal | a click in the parent makes it key and leaves the panel visible, so dismiss on the panel's `didResignKey`; `orderOut` returns key to the parent with its first responder intact | high |

Offscreen capture of layer-backed views (`CALayer` fill, `borderWidth`, `cornerRadius`, `CAShapeLayer` sublayer, a `draw(_:)` subview, an `updateLayer` subview):

| Method | Result |
|---|---|
| `cacheDisplay(in:to:)` | captures everything with no window, in an unshown window and in a shown one, but colours come back converted (sRGB #ff0000 read as #ff2600, #0000ff as #0433ff) |
| `layer.render(in:)` | exact sRGB values for fills, borders and shape layers in every case; `draw(_:)` and `updateLayer` content only appears when the view is in a window (unshown is enough) and `displayIfNeeded()` ran first |

#### Why (b)
- The system owns the lights: no resets, right hover, no visible jump during animated frame changes. Under (a) the frames are reset by six common operations and the jump was captured in screenshots; I found no hook that prevents it.
- Under (a) a 40 pt strip is exactly the tallest the 28 pt button container allows, so any change in container or button size on another OS version breaks hit-testing of the lights.
- Every problem found under (b) has a workaround that was run: `isMovable = false`, right-click routing in `sendEvent`, tracking loops for tab drags, `.autoHideToolbar`.
- Cost: the strip is 38 pt, not 40, and three kinds of events are intercepted by the private toolbar view.

#### Still unverified
- Everything on macOS 26: heights, button frames and sizes, whether an empty toolbar draws its own backdrop, toolbar hit-testing, full-screen overlay, panel key appearance, the private selectors.
- Window tiling and Stage Manager: both are off on this machine and no tiling menu items appeared in a bare Window menu; drag-to-edge tiling with `performDrag` was not exercised.
- 2x displays, the notch, right-to-left layout, drag-and-drop destinations and accessibility hit-testing under the toolbar view.
- Whether the lights jump in (a) is visible to the eye (seen only in screenshots), and why (b) loses `mouseUp` on vertical drags (cause not isolated; the tracking loop avoids it).
- Whether `cacheDisplay` colours can be made exact by drawing into an sRGB bitmap.

#### Decision for the owner
Interactive popovers grey out the parent's traffic lights. Choose between the private `_sharesParentKeyState` override on the panel, in-window overlay views for popovers that take text input, or accepting grey lights while such a popover is open.

No commit, branch or PR: the probe lives outside the checkout and was not merged. The findings still need to be written into `agent/research/shell.md` by the integrator, and the macOS 26 column filled in by hand.

## 0. Verified facts and corrections to the inputs

| Claim in the inputs | Finding |
|---|---|
| Uncommitted work in `Sources/CSS` and `Sources/Web` (Map 2, Plans 1 and 3) | Stale. `git status` at `748c01c1` shows `Tests/WebTests/PageTests.swift` and `agent/specs/wpt/MANIFEST.json` modified and four untracked files under `agent/specs/wpt/tests/css/css-syntax/`. No plan slice touches them. |
| `Tools/Bundle.swift` copies no resource bundles | True. It copies the binary (`Tools/Bundle.swift:39-42`) and the icon (`:56-59`), and writes the plist (`:43-51`). Tokens and icons must be code. |
| The bundle id literal is banned in `Sources/` | True. `helgesverre` is line 2 of `agent/fixtures/site-markers.txt`, and the scan reads every file under `Sources` and `Tests` (`Tests/SourceIndependenceTests/SourceIndependenceTests.swift`). |
| Debug and installed bundles share one bundle id | True. One `identifier` serves both (`Tools/Bundle.swift:5`, `:44`), and CI asserts it for the development bundle (`.github/workflows/ci.yml:48`). See section 4. |
| A `--profile=<dir>` flag will not be read as an address | True. `initialAddress` skips arguments starting with `-` (`Sources/Browser/App/Browser.swift:32-34`). |
| "About 20" title assertions to migrate | 15 `window?.title` uses in `Tests/BrowserTests/Viewport/ViewportTests.swift`. The tests also use `tab.window` for events and first responder (`:283`, `:301`, `:398`, `:459`), `tab.close()` (`:150` and 9 more, including `:390`, `:453`, `:490`), `tabGroup` (`:464`), `selectTab` (`:476`, `:482`), `browser.tabs ==` (`:405`, `:493`) and `window.title` after a tab close (`:495`). |
| Tests build the app delegate directly | True. `makeBrowser()` calls `Browser(session:)` (`ViewportTests.swift:140-145`, `Browser.swift:10`). |
| Hidden viewports keep loading and drawing | True. `requestFrame` checks only `hasPage` and a non-zero size, and falls back to scale 1 with no window (`Sources/Browser/Viewport/Viewport.swift:551-556`). There is no `viewDidHide` or `viewDidMoveToWindow` handling. |
| The engine HTML parser can be used for bookmark import (Plan 1) | Possible. `HTMLParser.parse(_:scriptingEnabled:)` is public (`Sources/HTML/HTMLParser.swift:10`), handles `dt`/`dd` (`:658`) and materialises the input as `[Character]` (`:30`). |
| `PixelTest.PixelDifference` exists | True, and it is exact per channel with no tolerance (`Sources/PixelTest/PixelDifference.swift:11-16`). Unsuitable for text or antialiased edges. |
| The kit is still in the scratchpad | True at the time of the first draft: 14 `.dc.html` files and `canvas.json`. A reboot clears it. |
| A `Commands` target already exists | True (`Package.swift:14`, `Sources/Commands/`). The shell's command table is therefore named `MenuCommands`. |
| **Not raised by any plan:** per-tab page focus | `Viewport.resignFirstResponder` calls `clearFocus()`, which sends `.focus(nil)` to the page (`Viewport.swift:372-376`, `:642-648`). With one window, every tab switch blurs the old tab's focused element. Owned by M3b. |
| **Not raised by any plan:** window side effects in the navigation pipeline | `navigate` makes the viewport first responder (`BrowserTab.swift:179`), writes the address field (`:181`) and beeps (`:174`); `onFocusExit` focuses the field (`:85`). Harmless with one window per tab, wrong for a background tab in a shared window (`:115-121`, `:131-134`). Owned by M4. |
| Page-initiated navigation cannot reach a non-web URL | True today. `Web` rejects non-web destinations (`Sources/Web/DocumentLocation.swift:95`). |
| `viewport.stop()` can unload a page and be reused | Likely. It resets state and closes the page (`Viewport.swift:234-254`, `:76-81`); `startPage()` resets again (`:256-263`). M9 confirms with a test. |
| `NSWindow` swallows `selectNextTab(_:)` before a window controller sees it (Plans 2 and 3) | Not checkable in the repo. Treated as true; the new actions get distinct names. |

## 1. Decision summary

**Base: Plan 3 (risk-first, programmatic AppKit).** It separates the tab-model change from the visual change. It grafts Plan 1's rendering and layout approach and Plan 2's preview and test ideas.

| Plan | Fidelity | Separation | Kit reuse | Testability | Risk | Effort |
|---|---|---|---|---|---|---|
| 1 Pure AppKit | Highest (custom everything) | Good | Good | Good | Big-bang C1, custom menus early | Highest |
| 2 SwiftUI chrome | Good for static views; native context menus and the title-bar band deviate | Good | Good | `ImageRenderer` skips `NSViewRepresentable` content | Highest: window drag, two focus systems, no hand-off from `DragGesture` to a drag session, SwiftUI new to the repo | Medium |
| 3 Risk-first AppKit | Good; kit-drawn menus late | Good | Good | Best (pure style functions) | Lowest | Medium |

| Surface | Choice | Reason |
|---|---|---|
| Chrome, kit, start page, settings | Programmatic AppKit, layer-backed | The viewport focus hand-off is `NSResponder`-based (`BrowserTab.swift:137-149`, `:179`); one technology gives one token representation. |
| Chrome layout | Hand-applied frames from a pure function (Plan 1) | Exact pixels and a windowless test against the kit's page sizes. |
| Kit rendering | Layer fills, `borderWidth` rings and `CAShapeLayer` icons (Plan 1), driven by pure `Style.resolve(state, theme)` functions (Plan 3) | Layer properties map directly to the kit's CSS; the pure functions are tested without a window. |
| Controls | `NSControl` subclasses with a cleared cell where target-action and key handling are inherited; plain `NSView` elsewhere (section 5 table) | Custom drawing replaces the cell, so accessibility is explicit either way. |
| Text input | Borderless `NSTextField` in a kit-drawn container | IME, undo and the nil-target Edit menu (`Browser.swift:91-95`) keep working. |
| Static labels | `NSTextField` labels by default; a CoreText layer only where a measured metric cannot be met | Truncation, right-to-left and accessibility text come with `NSTextField`. |
| Menu bar | Native `NSMenu`, built from one command table (Plan 1) | Free keyboard and accessibility; one source for shortcuts. |
| Suggestions, folder popover, dropdown | Custom borderless child `NSPanel`, in two modes (section 6) | `NSPopover` cannot match radius 10, the 1px ring and the shadow. |
| Toolbar menu, tab and bookmark context menus | Native `NSMenu` first, kit-drawn in M17 | The kit draws them, so they are owed for fidelity, but cascading custom menus are the costliest part. |
| Model observation | Closure tokens with (old, new) values | `@Observable` is unused in the repo and fits AppKit redraws poorly. |
| Persistence | Versioned JSON files, injected | Small whole-document data, no dependencies. |
| Internal pages | Native kit views in the tab's content slot | An engine-rendered page needs a privileged page-to-shell bridge inside `Web`, which breaks the hard constraint. |

## 2. Module layout

| Target | Kind | Imports | Responsibility |
|---|---|---|---|
| `Interface` | library | AppKit, QuartzCore, CoreText | Tokens, theme, icons, components. No URL, bookmark or tab types. |
| `Workspace` | library | Foundation | One window's tab strip: order, groups, selection, invariants. |
| `Profile` | library | Foundation | Bookmarks, favorites, settings, generic versioned `Store`, file I/O. |
| `Gallery` | executable | Interface | Every component in every state and both schemes; `--render <dir>` and `--probe <dir>`. Not bundled, no justfile recipe. |
| `Browser` | executable (existing) | adds Interface, Workspace, Profile, HTML | Windows, chrome, commands, internal pages, import. |
| `InterfaceTests`, `WorkspaceTests`, `ProfileTests` | tests | their target | |

- **Two model targets, not one.** The strip model needs no persistence and `Store` needs no tab types; `Browser` instantiates the session store itself.
- **Dependencies:** `Browser` depends on the three libraries and the engine, and gains one new engine edge, `HTML`, for bookmark import (today: `Web`, `Rendering`, `Networking`, `Layout`, `DOM`, `Package.swift:35-38`). The integrator adds it in M0. The three libraries depend on nothing in the package. No engine target gains an edge.
- **Enforcement:** one parameterised case in `Tests/SourceIndependenceTests/SourceIndependenceTests.swift` scans import lines as an allowlist.
  - Only `Sources/Browser`, `Sources/Gallery`, `Tests/BrowserTests` and each library's own test directory may import `Interface`, `Workspace` or `Profile`.
  - Every other directory under `Sources` fails on those imports and on `SwiftUI`. This covers `Graphics`, `Commands`, `PixelTest`, `Snapshot`, `SpecGen`, `JavaScriptShell`, `JavaScriptTesting` and any target added later.
  - `Sources/Interface`: no package modules.
  - `Sources/Workspace` and `Sources/Profile`: no AppKit and no package modules.
  - `Sources/Gallery`: `Interface` only.
- **`Hue` is declared three times** (`Interface.Hue`, `Workspace.GroupColor`, `Profile.Settings.Accent`) because no library may import another. `Sources/Browser/App/ThemeBridge.swift` maps them with exhaustive switches, and a test checks every case maps one to one.
- **Untouched:** `ViewportInput.swift`, `ViewportScroller.swift`, `KeyboardNavigation.swift`, `NavigationHistory.swift`. `Viewport.swift` changes only in M3b.
- **Changed:**
  - `BrowserTab.swift` loses `NSWindowController`, the toolbar and `window.title` as storage.
  - It keeps the loading sequence (`:177-204`: cancel, pause, load, commit, start), but every window-touching side effect moves to `BrowserWindow` (section 6, Step A).
  - `Browser.swift` keeps `@main`, `init(session:)` and `initialAddress`, and gains `windows` and `profile`.
- **New files in `Sources/Browser`:** grouped by feature since #323, see "Source layout and conventions" below.
- **Command registration:** `MenuCommands.swift` holds the table type and the menu builder. Each feature file contributes its commands through a static list in its own file, so M10, M11 and M12 do not edit one shared file.
- Nothing moves into the engine. Favicon, load progress, find and zoom are separate engine issues.

### Source layout and conventions (#323)

The targets stay as in the table. Folders inside a target only group its files.

- **Folders by feature:**
  - `Sources/Browser`: `App` (entry point, menus, theme bridge), `Window` (window, chrome, page container), `Tabs`, `Address`, `Bookmarks`, `Pages` (start page, settings, favorites), `Developer` (console and network tools), `Session`, `Viewport` (the web view: content actor, input, scrolling, selection, keyboard navigation, history, link status).
  - `Sources/Interface`: `Tokens`, `Foundation` (`KitView`, `InteractiveView`, `KitControl`, theme root), `Controls`, `Lists`, `Panels`, `Menus`, `Tabs`, `Developer`.
  - `Workspace`, `Profile` and `Gallery` stay flat, with 5 to 14 files each.
  - Test targets mirror the source folders, and keep their shared helpers in `Support/`. `SourceIndependenceTests.swift` stays at the root of its own target, `Tests/SourceIndependenceTests`, because it finds the repository from `#filePath`. That target depends on no package module, so the check runs without building the engine or `Browser`.
- **One primary type per file, named after it:**
  - Every public or internal class, actor and protocol has its own file, and so does a value type with tests of its own.
  - A kit component keeps its `XState`, `XAppearance` and `XStyle` with it. A type also keeps its small model types and the private helpers only it uses.
  - Each design token type has its own file.
- **`BrowserWindow`:** `Window/BrowserWindow.swift` holds the window, its tabs and its delegate methods. Each feature adds its commands and wiring in `BrowserWindow+Feature.swift`, in that feature's folder.
- **Access:** a member that only one file uses is `private`. `fileprivate` is used only when another type in the same file needs the member.
- **Shared rules live with their owner:**
  - `String.asciiWhitespaceCollapsed` in `DOM` (Infra's "strip and collapse ASCII whitespace") serves document titles and bookmark import.
  - `BookmarksBar.popoverEdge` decides which way the bar's panels open.
  - `BookmarkLook.hue(for:)` is the one stable hash of a host.
- **Shared state:** state that more than one thread uses sits in a `Mutex`, so the compiler checks `Sendable`. The shell has no `@unchecked Sendable`.
- **Accessibility identifiers** stay string literals, at the one place each is set. Tests and the QA driver match the literal strings, and that is the contract. A table of constants would be read once per identifier, and tests that used it would no longer notice a renamed identifier.

## 3. Domain model

**Workspace** (pure, `Sendable`, `Codable`):

```swift
public struct TabID: Hashable, Codable, Sendable { public let raw: UUID }
public struct GroupID: Hashable, Codable, Sendable { public let raw: UUID }
public enum GroupColor: String, Codable, CaseIterable, Sendable { case blue, orange, green, purple, pink, teal }
public enum NewTabPlacement: String, Codable, Sendable { case sameGroup, endOfStrip }

public struct TabGroup: Identifiable, Codable, Sendable, Equatable {
    public let id: GroupID
    public var name: String
    public var color: GroupColor
    public var isCollapsed: Bool
}
public struct TabEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: TabID
    public internal(set) var group: GroupID?
    public internal(set) var isPinned: Bool           // encoded only when true; missing reads as false
}
public struct TabStrip: Codable, Sendable, Equatable {
    public private(set) var tabs: [TabEntry]          // strip order
    public private(set) var groups: [TabGroup]        // order follows first member
    public private(set) var selected: TabID?
    public enum Run: Equatable { case pinned([TabID]), loose([TabID]), group(TabGroup, [TabID]) }
    public var runs: [Run] { get }                    // what the strip draws
    public init(from decoder: Decoder) throws         // decodes, then repairs (below)

    public mutating func insert(_ id: TabID, after: TabID?, select: Bool, placement: NewTabPlacement)
    public mutating func close(_ id: TabID) -> TabID?           // new selection; nil when empty
    public mutating func select(_ id: TabID)
    public mutating func selectAdjacent(_ offset: Int)          // wraps
    public mutating func select(ordinal: Int)                   // 1...8, 9 = last (BrowserTab.swift:92-97)
    public mutating func move(_ id: TabID, to index: Int, joining: GroupID?)
    public mutating func moveGroup(_ id: GroupID, before: TabID?)
    public mutating func group(_ ids: [TabID], name: String, color: GroupColor) -> GroupID
    public mutating func ungroup(_ id: GroupID)
    public mutating func update(_ id: GroupID, name: String?, color: GroupColor?)
    public mutating func setCollapsed(_ id: GroupID, _ value: Bool) -> Bool   // false = refused
    public mutating func remove(_ id: TabID) -> TabEntry?       // for a move to another window
    public func isPinned(_ id: TabID) -> Bool
    public mutating func pin(_ id: TabID)                       // leaves its group; ends the pinned run
    public mutating func unpin(_ id: TabID)                     // first tab after the pinned run, loose
}
public struct SavedTab: Codable, Sendable, Equatable { public var id: TabID; public var url: URL?; public var title: String }
public struct WindowSnapshot: Codable, Sendable, Equatable { public var strip: TabStrip; public var pages: [SavedTab]; public var frame: [Double]? }
```

Invariants, tested after every mutation:
- Pinned tabs come first, as one run, and are never in a group (#302).
- Group members are contiguous; an empty group is removed.
- `selected` is nil only when `tabs` is empty.
- Closing the selected tab selects the right neighbour, else the left.
- Collapsing the selected tab's group moves selection to the nearest tab outside it; with none, the collapse is refused.

Decoding:
- The synthesized `init(from:)` would bypass `private(set)` and accept a non-contiguous group, an unknown group id or a dangling `selected`. `TabStrip` therefore decodes a private raw form and repairs it.
- Repair rules: drop group ids with no `TabGroup`, split non-contiguous members into the first run, drop empty groups, reselect the first tab when `selected` is missing.
- `pages` is an array, not `[TabID: SavedPage]`. Swift encodes a dictionary with non-string keys as an unkeyed alternating array in hash order, which is not diff-stable.
- Pinning (#302): only `pin` and `unpin` cross the end of the pinned run. Every other insertion or move is clamped to the tab's own side: a new tab, or a tab opened from a pinned one, goes after the run; a pinned tab moves within the run and joins no group; a group anchored in the run lands right after it; `group` skips pinned tabs. The decoder unpins a pinned tab that follows an unpinned one and takes a pinned tab out of its group.

**Profile:**

```swift
public struct BookmarkID: Hashable, Codable, Sendable { public let raw: UUID }
public struct Bookmark: Identifiable, Codable, Sendable, Equatable {
    public enum Kind: Codable, Sendable, Equatable { case link(URL), folder([BookmarkID]) }
    public let id: BookmarkID
    public var title: String
    public var kind: Kind
    public var added: Date
}
public struct ImportedBookmark: Sendable, Equatable { public var title: String; public var url: URL?; public var children: [ImportedBookmark]; public var isBar: Bool }

public struct BookmarkTree: Codable, Sendable, Equatable {       // order = position in parent's list
    public let bar: BookmarkID, other: BookmarkID                // fixed roots
    public private(set) var nodes: [Bookmark]                    // encoded as an array sorted by id; indexed on load
    public init(from decoder: Decoder) throws                    // drops orphans, dangling child ids and cycles
    public func node(_ id: BookmarkID) -> Bookmark?
    public func children(of: BookmarkID) -> [Bookmark]
    public func parent(of: BookmarkID) -> BookmarkID?
    public func ids(for url: URL) -> [BookmarkID]                // star state
    public mutating func add(_ node: Bookmark, to: BookmarkID, at: Int?) throws
    public mutating func move(_ id: BookmarkID, to: BookmarkID, at: Int) throws   // rejects roots and own subtree
    public mutating func moveWithinParent(_ id: BookmarkID, by offset: Int) -> Bool // Move Up/Down; false at an end
    public mutating func remove(_ id: BookmarkID)                // removes the subtree
    public mutating func rename(_ id: BookmarkID, _ title: String)
    public mutating func setURL(_ id: BookmarkID, _ url: URL) throws
    public mutating func merge(_ imported: [ImportedBookmark], into: BookmarkID, now: Date)
}
public struct Favorites: Codable, Sendable, Equatable {
    public var pinned: [Favorite]                                // manual, ordered
    public func tiles(limit: Int) -> [Favorite]
}
public struct Settings: Codable, Sendable, Equatable {           // decodeIfPresent for every key
    public enum ColorMode: String, Codable, Sendable { case light, dark, system }
    public enum BookmarksPosition: String, Codable, Sendable { case top, side, bottom, hidden }
    public enum Accent: String, Codable, Sendable, CaseIterable { case blue, orange, green, purple, pink, teal }
    public var colorMode = ColorMode.system
    public var accent = Accent.blue
    public var bookmarksPosition = BookmarksPosition.top
    public var showsFullAddress = true, compactTabs = false, showsGroupLabels = true
    public var newTabOpensInSameGroup = true
    public var sidePanelWidth = 236.0
    public var searchTemplate: String?                           // nil = no search fallback
}
public protocol WriteScheduler: Sendable {                       // injected; tests fire it by hand
    func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable
}
@MainActor public final class Store<Value: Codable & Sendable & Equatable> {
    public private(set) var value: Value
    public private(set) var failure: StoreFailure?               // .corrupt, .newerVersion, .write, .locked
    public func update(_ change: (inout Value) throws -> Void) rethrows
    public func observe(_ handler: @escaping @MainActor (_ old: Value, _ new: Value) -> Void) -> Observation
    public func flush()                                          // synchronous, same writer as coalesced writes
}
public enum ProfileLocation: Sendable, Equatable { case memory, directory(URL) }
@MainActor public final class UserProfile {
    public let location: ProfileLocation
    public let bookmarks: Store<BookmarkTree>, favorites: Store<Favorites>, settings: Store<Settings>
    public init(location: ProfileLocation = .memory, scheduler: any WriteScheduler = .delayed(milliseconds: 300))
    public func store<Value: Codable & Sendable & Equatable>(_ name: String, default: Value) -> Store<Value>
}
```

**Browser** (main actor):

```swift
@MainActor protocol TabHost: AnyObject {              // implemented by BrowserWindow
    func tab(_ tab: BrowserTab, changed: BrowserTab.Change)
    func tab(_ tab: BrowserTab, opensTabFor url: URL, from: URL, selected: Bool)
    func tabRejectedInput(_ tab: BrowserTab)          // beeps only when the tab is selected
}
@MainActor final class BrowserTab: Hashable {
    let id: TabID
    let viewport: Viewport
    weak var host: TabHost?
    private(set) var title = "New Tab"            // replaces window.title (BrowserTab.swift:28,113,180,190,199)
    var addressText = ""                          // per-tab draft of the single window field
    enum Load: Equatable { case idle, loading, failed(String) }
    private(set) var load = Load.idle             // viewport.onError lands here (BrowserTab.swift:78)
    private(set) var page: InternalPage?          // nil = web page
    var focus: FocusTarget = .address             // .address or .page; applied by the window when selected
    private(set) var loading: Task<Void, Never>?
    var current: URL? { get }
    var canGoBack: Bool { get }; var canGoForward: Bool { get }
    enum Change { case title, load, address, history, focus }
    func go(); func previous(); func next(); func reload(); func close()
    nonisolated static func == (a: BrowserTab, b: BrowserTab) -> Bool   // identity; no NSObject to inherit it from
    nonisolated func hash(into: inout Hasher)                           // ObjectIdentifier
}
@MainActor final class BrowserWindow: NSWindowController, NSWindowDelegate, NSMenuItemValidation, TabHost {
    private(set) var strip = TabStrip()
    private(set) var tabs: [TabID: BrowserTab]
    var selectedTab: BrowserTab? { get }
    func openTab(beside: BrowserTab?, selected: Bool) -> BrowserTab
    func close(_ tab: BrowserTab)
    func detach(_ tab: BrowserTab) -> BrowserTab      // removes without teardown; keeps Viewport and history
    func adopt(_ tab: BrowserTab, at index: Int, select: Bool)
    var snapshot: WindowSnapshot { get }
}
```

- `BrowserTab` never reads or writes `window`. It mutates its own state and reports a `Change`; the window decides whether anything on screen moves.
- `Browser.tabs: Set<BrowserTab>` stays as a computed union, so `browser.tabs == [tab]` (`ViewportTests.swift:405`, `:493`) still compiles.
- `Browser.init(session:profile:)` takes `profile: UserProfile = UserProfile()`, which is in memory. Only `static main()` resolves a directory. Nothing inside the initializer reads `Bundle.main`.

Where the plans disagreed:
- **Bookmark storage: flat node table** (Plans 1 and 2), not a nested enum (Plan 3). Lookup by id, parent lookup and drag moves need no tree walk.
- **Favorites: pinned only at first** (Plan 3). Frequency ranking writes a visit log to disk, which is a privacy decision for the owner (D6).
- **`StoreFailure` on the store** (Plan 2), so the UI can show one notice without a side channel.

## 4. Persistence

- **Location:** resolved only in `Browser.main()` (`Browser.swift:14-20`), in this order.
  1. `--profile=<dir>`.
  2. `Application Support/<Bundle.main.bundleIdentifier><suffix>/`, where the suffix is `-dev` under `#if DEBUG` and empty otherwise.
  3. `.memory` when there is no bundle identifier (`swift run`).
- **Dev and installed builds are separate profiles.** `just dev` builds debug (`justfile:10-12`, `:22-23`) and `just install` builds release (`:38-40`), so the suffix splits them with no justfile or bundle-id change, and `ci.yml:48` still holds. Owner decision D19.
- **Tests never touch disk by accident.** `Browser(session:)` defaults to a memory profile. A test asserts that a default-constructed `Browser` has `profile.location == .memory`. Whether `Bundle.main` has an identifier under `swift test` was not verified, and the design no longer depends on it.
- **Files:** `settings.json`, `bookmarks.json`, `favorites.json`, `session.json`. Envelope `{"version": N, "value": …}`, sorted keys, ISO 8601 dates, no dictionaries with non-string keys.
- **Versioning:** additive keys need no bump. A breaking change adds one `Data -> Data` migration per version. A file newer than the build loads read-only and is never written.
- **Writes: one writer, one path.**
  - `ProfileFiles` is a lock-protected `final class` (`@unchecked Sendable`), not an actor, with a serial background queue.
  - Each file has a monotonically increasing generation. `update` encodes on the main actor, takes the next generation and asks the injected `WriteScheduler` to enqueue the write.
  - The writer holds the lock while writing and drops any write whose generation is not newer than the last one written. It writes atomically and rotates one `.bak` only after a successful write.
  - `flush()` cancels the scheduled work, encodes the current value with a new generation and writes synchronously under the same lock. A late queued write is then older and is dropped.
  - Tests inject a manual scheduler and fire it explicitly. No test sleeps.
- **Quit:** `flush()` in `applicationWillTerminate` and in `windowWillClose`. Plan 2's `.terminateLater` is not needed for files this small.
- **Failures:** an undecodable file is renamed `<name>.corrupt-<timestamp>.json`, then `.bak` is tried, then defaults. A write failure keeps memory state and retries on the next change. Both set `failure`; nothing crashes.
- **Two processes on one profile:** `open -n` can start a second instance of the same build (`justfile:23`).
  - `flock(LOCK_EX | LOCK_NB)` on an open descriptor for `profile.lock`. The lock is per open file description, so the test opens the file twice in one process.
  - The loser runs read-only and says so (Plan 3). Plan 1's in-memory fallback would silently hide the user's bookmarks.
- **Session store** (`Sources/Browser/Session/WindowSession.swift`, `Store<[WindowSnapshot]>` named `session`):
  - Each `BrowserWindow` writes its snapshot into the store on every strip change, committed navigation, title change and frame change. The store is never derived from live windows at quit.
  - `applicationShouldTerminate` sets `isTerminating`. While it is set, closing windows does not change the store.
  - `windowWillClose`, before the per-tab teardown: when other windows remain and the app is not terminating, the window's snapshot is removed. When it is the last window, the snapshot is kept, because that close quits the app (`Browser.swift:36`).
  - Closing the last tab with Cmd-W first removes that tab from the snapshot, so the next launch opens one start tab.
  - Restore creates tabs with their saved title and URL and loads only the selected tab of each window. Others load on first selection.
- **Import:** Netscape bookmark HTML through `NSOpenPanel`.
  - `Sources/Browser/Bookmarks/BookmarkImport.swift` parses with `HTMLParser.parse` and walks the DOM into `[ImportedBookmark]`; `BookmarkTree.merge` stays pure in `Profile`.
  - Chosen over a hand-written scanner in `Profile` (Plans 2 and 3) because the repo already owns a tolerant parser with entity decoding, and AGENTS.md asks to share behaviour at the owning layer. The cost is the `Browser -> HTML` edge.
  - The read, parse and walk run in a detached task and return `Sendable` values. Files over 20 MB are refused with a message, because the parser copies the input into `[Character]` (`HTMLParser.swift:30`).
  - The walk does not assume a nesting shape. It reads `H3` as a folder title, the next `DL` in document order as its contents and `A[href]` as a link, wherever the parser placed the `DT` and `P` elements.
  - Only web URLs are kept. A `PERSONAL_TOOLBAR_FOLDER` folder fills the bar when the bar is empty; the rest goes to "Imported <date>" under `other`, as one `update`.
  - Chromium JSON import and reading other browsers' profiles are deferred.

## 5. UI kit (`Interface`)

**Tokens** (code only):

```swift
public struct RGBA: Hashable, Sendable { public init(_ hex: UInt32, alpha: Double = 1) }
public enum Scheme: Sendable { case dark, light }
public enum Hue: CaseIterable, Sendable { case blue, orange, green, purple, pink, teal }
public struct HueColors: Sendable { public let solid, ink, tint, line: RGBA }   // tint = solid@2E, line = solid@8C
public struct Palette: Sendable, Equatable {
    public let window, page, surface, raised, field, tile, card, hover, border, outline: RGBA
    public let text, text2, text3, textMenu, accent, onAccent, glow, danger, onDanger, track, disabled: RGBA
}
public struct Theme: Sendable, Equatable {
    public let scheme: Scheme; public let palette: Palette
    public func hue(_ hue: Hue) -> HueColors
    public static func resolve(scheme: Scheme, accent: Hue) -> Theme            // accent changes accent and glow only
}
public enum Radius { /* item 6, tab 7, control 8, field 9, menu 10, card 12, plus 3, 4, 5, 11 */ }
public enum Height { /* chip 22, barItem 24, row 28, toolButton 30, control 32, plus 18, 26, 38, 44, 56, 84 */ }
public enum Space { /* 2, 4, 6, 8, 10, 12, 14, 16, 20, 24 */ }
public enum TextStyle { case title, heading, body, bodyStrong, label, labelStrong, caption, captionStrong, compact, large }
public enum Elevation { static func popover(_: Theme) -> Shadow; static func tooltip(_: Theme) -> Shadow }
```

**Theme delivery**
- `ThemeBridge` sets `NSApp.appearance` from the colour mode (`.aqua`, `.darkAqua`, nil for system). Windows, child panels, the field editor, traffic lights and menu-bar menus all inherit the application appearance. `window.appearance` is not set.
- Kit views read the scheme from `effectiveAppearance` and the accent from the nearest `ThemeRoot` ancestor.
- A child panel has no `ThemeRoot` ancestor in the parent window. `PopoverPanel.show(relativeTo:)` copies the anchor view's resolved theme into the panel's own `ThemeRoot` content view, and sets `panel.appearance` from the anchor's `effectiveAppearance`. Open panels observe the root and update.
- Because `NSView.appearance` is settable per view, the gallery shows both schemes in one window. The panel copy keeps that working for popovers shown from a gallery board.

**Construction**
- Each component has a pure `XStyle.resolve(state, theme) -> XAppearance` (fill, ink, outline) and an `apply(_ appearance:)` step that sets layer properties.
- `updateLayer()` calls `apply`, and tests call `apply` directly. No test depends on AppKit scheduling a display pass.
- Custom drawing replaces the cell. Each component is one of two kinds:

| Kind | Components | Consequence |
|---|---|---|
| `NSControl` subclass, no cell drawing | `Button`, `IconButton`, `Switch`, `CompactCheckbox`, `SegmentedControl`, `Slider`, `ItemButton`, `StartSearchField`, `FavoriteTile`, `GroupChip`, `StartCustomizeButton` | Inherits target-action, `isEnabled`, key-loop membership. Title, image, focus ring and pressed state are drawn by the kit. Accessibility role, label and value are set explicitly. |
| Plain `NSView` | `TabItem`, `Pill`, `GroupLine`, `LetterTile`, `Spinner`, `Card`, `SettingsRow`, `SectionHeader`, `SettingsColumn`, `StartEmptyState`, `Separator`, `FieldChrome`, `ListPanel` rows, `TreeView` rows, `SwatchPicker` | Implements `NSAccessibilityButton`, `NSAccessibilityRow` or similar by hand, with `accessibilityPerformPress`. Mouse and key handling are local. |

- Labels are non-editable `NSTextField`s with the kit font and a fixed frame from the style. A CoreText layer is used only if the M5 probe shows the 12.5 pt, 1.3 line-height metrics cannot be met, and then it sets its accessibility text and truncation itself.
- `enum Icon` holds one `CGPath` builder per glyph in a 24-unit box, stroked at 1.75 by a `CAShapeLayer`. SF Symbols do not match the kit.
- `InteractionOverride` (hovered, pressed, focused, disabled), grafted from Plan 2, lets the gallery and tests show any state without a pointer.

**Components**

| Group | Components |
|---|---|
| Buttons | `Button` (primary, secondary, quiet, destructive; 32, 28, 24), `IconButton` (rest, hover, on, disabled), `Tooltip` |
| Fields | `FieldChrome` (fill, ring, focus ring, invalid), `TextField`, `SuggestionField` |
| Panels | `PopoverPanel` (passive and interactive), `ListPanel` (accent or hover highlight; rows with icon, title, detail, trailing text, check slot, separator), `Dropdown`, `MenuView` (M17) |
| Toggles | `Switch`, `CompactCheckbox`, `SegmentedControl`, `Slider` |
| Strip | `TabItem`, `Pill` (group chip), `GroupLine`, `LetterTile`, `Spinner` |
| Lists and pages | `ItemButton` (bookmark item), `TreeView`, `SectionHeader`, `Card`, `SettingsRow`, `SettingsColumn`, `SwatchPicker`, `Separator` |
| Start page | `StartSearchField`, `FavoriteTile`, `GroupChip`, `StartCustomizeButton`, `StartEmptyState` |

- Inputs are `String`, `Icon` or `NSImage`, `Hue`, `AnyHashable` ids and closures. The import scan enforces the rest.
- No coloured left-border accents anywhere; the kit draws none.

**Preview and sample data**
- `swift run Gallery` opens boards mirroring the kit files (Tokens, Controls, Menus, Tabs, Settings rows), dark and light side by side. `--render <dir>` writes PNGs; `--probe <dir>` writes the region measurements of section 8.
- `Sources/Gallery` is scanned by `SourceIndependenceTests` like all of `Sources` (`noSiteIdentifiersOrFixturePaths`). Gallery boards, tests, default bookmarks and start-page tiles use neutral names only (`example.org`, "Reading", "Work").
- `agent/design/` is outside the scan. Before the kit is committed there, M0 greps it for every line of `agent/fixtures/site-markers.txt` and for real site names, and replaces hits with neutral names (D2).

## 6. Window chrome

**Step A: one window, many tabs, standard title bar** (M4)
- `tabbingMode = .disallowed` and `NSWindow.allowsAutomaticWindowTabbing = false`.
- Every tab's `Viewport` is a subview of one `PageContainer`, sized to the page rectangle; non-selected ones are hidden. Background loads keep a width and a window (`BrowserTab.swift:182`, `Viewport.swift:556`).
- **Side effects are owned by the window.** The pipeline's window-touching lines are rerouted as follows.

| Today | After M4, tab selected | After M4, tab in background |
|---|---|---|
| `window?.makeFirstResponder(viewport)` (`BrowserTab.swift:179`) | Tab sets `focus = .page`; window makes the viewport first responder | Only `focus = .page` is stored |
| `address.stringValue = …` (`:181`, `:191`, `:200-202`) | Tab sets `addressText`; window writes the field unless the user is editing it | Only `addressText` is stored |
| `window?.title = …` (`:113`, `:180`, `:190`, `:199`) | Tab sets `title`; window updates the strip and `window.title` | Strip label only |
| `NSSound.beep()` (`:174`) | Window beeps | Silent |
| `onFocusExit` → `address.selectText` (`:85`, `:151`) | Tab sets `focus = .address`; window focuses the field | Only `focus = .address` is stored |
| `back`/`forward` enablement (`:188-189`) | Window validates toolbar and menu items from `canGoBack`/`canGoForward` | Nothing |
| `follow` opens a tab (`:131-134`) | `host.tab(_:opensTabFor:from:selected:)` | Same; the new tab is a background tab when `selected` is false |

- A tab switch:
  1. Saves the outgoing tab's `focus` and `addressText`.
  2. Suspends the old viewport's page focus (M3b), calls `windowDidResignKey()` on it and hides it.
  3. Shows the new viewport, calls `windowDidBecomeKey()` (`Viewport.swift:410`, `:420`) and resumes its page focus.
  4. Swaps the address text, restores first responder from `focus` and sets `window.title` for Mission Control and the Window menu.
- Window key and resign-key events are forwarded to the selected tab only.
- Plan 2's rename to `activate()`/`deactivate()` is not adopted; M3b adds two narrow methods instead.
- Actions live on `BrowserWindow` with names `NSWindow` does not implement: `newTab`, `closeTab`, `showNextTab`, `showPreviousTab`, `selectTab`, `moveTabLeft`, `moveTabRight`, `openLocation`, `reload`, `goBack`, `goForward`. `newBrowserWindow` lives on `Browser`.
- Cmd-W closes the tab and Shift-Cmd-W closes the window. Closing the last tab closes the window, which quits when it is the last one (`Browser.swift:36`). `windowWillClose` runs the teardown of `BrowserTab.swift:99-104` for every tab.
- `detach` and `adopt` move a tab between windows without teardown. M4 ships them with a test; drag uses them in M17c.
- `MenuCommands.swift` declares each command once (title, key, selector, validation) and builds the menu bar from the collected lists.
- **Interim gaps against native tabs, accepted until the named slice:**

| Lost at M4 | Interim | Returns |
|---|---|---|
| Drag to reorder | Move Tab Left and Move Tab Right commands | M15 |
| Drag a tab out to a new window | "Move Tab to New Window" command, using `detach`/`adopt` | M17c |
| Several windows | New Window (Cmd-N), plain, lands in M4 | M16 adds restore |
| System tab overview | None | M15 "Search tabs" |

**Step B: custom title bar** (M6 spike, then M7)
- Style mask `[.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`, `titlebarAppearsTransparent = true`, `titleVisibility = .hidden`. A borderless window is rejected: it loses traffic lights, corners, tiling and full screen.
- **Traffic lights:** the spike compares (a) re-setting the `standardWindowButton` frames after layout, resize and full-screen exit with (b) an empty `.unifiedCompact` `NSToolbar`.
- **Measured inputs, no literals.** `WindowChrome` measures the title-bar height (`frame.height - contentLayoutRect.height`) and the leading inset (zoom button `frame.maxX + 8`) from the window and passes both to `ChromeLayout`. Under option (b) the strip height is the system title-bar height, which is not 40 and may differ on macOS 26; tab height and vertical centring then derive from it.
- **Dragging:** tabs, chips and buttons return `mouseDownCanMoveWindow = false`. Empty strip and toolbar space call `window.performDrag(with:)`; a double-click on empty strip follows the system preference; a double-click on a tab does nothing to the window. Fallback: `window.isMovable = false` with all moves through `performDrag`.
- **Full screen:** the leading inset collapses to 10. The system title-bar overlay that appears with the menu bar covers the top of the content; the spike decides whether the strip shifts down by the overlay height or stays beneath it.
- **Inactive window:** the strip uses the `text2` tab ink (D16) and follows `windowDidResignMain`.
- **Layout:** `ChromeLayout.frames(size:stripHeight:leadingInset:position:panelWidth:fullScreen:)` returns the strip, toolbar 44, top bar 32, bottom bar 34, panel 236 and the page rectangle. `bookmarksPosition = .side` falls back to `.top` until M12. Minimum window size becomes 480x600.
- **Fallback if neither option holds:** the strip sits below a standard title bar. This fails the design, so it needs owner sign-off (D20) before M7 starts.

**Tab strip**
- `TabStripLayout.frames(width:runs:selected:compact:)` is pure. Tabs shrink equally from 184 to a minimum (proposed 72); with "Compact tabs" on they then drop to 34 icon-only; after that the strip scrolls and keeps the selected tab visible. Chips never shrink.
- Close shows on the selected tab, and on hover at 72 or wider.
- "Search tabs" opens an interactive `PopoverPanel` holding a filter field and a `ListPanel`.
- Reorder is in-window mouse tracking with a 4 pt threshold and live frames, committed with `strip.move(_:to:joining:)`. Chips drag whole groups. The spike confirms tracking works under the title bar.
- Cross-window drag and tear-off (M17c, #224) extend the strip's tracking loop; `NSDraggingSession` is not used. The loop already receives every drag and the release wherever the pointer goes, takes its events from a source that tests replace, and reads Escape; a dragging session would need a pasteboard type, a second code path beside the in-strip drag and real system input to exercise. `TabDrop.destination` decides, from the pointer on the screen and the windows front to back, between the tab's own strip, a place that took it (the bookmarks bar), another window's strip and a window of its own. A tab is torn off once the pointer is more than a strip's height above or below its strip; the only tab of a window is never torn off. A pinned tab arrives unpinned. A group dragged by its chip stays in its strip: the model has no operation that takes a group into another strip, and the gap and the picture would need drawing of their own.

**Focus and keyboard**
- `initialFirstResponder` stays the address field. The Tab hand-off (`BrowserTab.swift:137-149`) moves to `AddressField` and targets the selected viewport.
- Suggestions never take key status; arrows, Return and Escape arrive through `control(_:textView:doCommandBy:)`.
- Chrome buttons join the key loop only under Full Keyboard Access and then draw the kit focus ring.
- New shortcuts: Cmd-N, Cmd-D, Opt-Cmd-G, Cmd-comma, Shift-Cmd-B.

**Menus and popovers**
- Menu bar adds View, Bookmarks (built on open from the tree), Tab, plus New Window and Settings.
- `PopoverPanel` is a borderless child panel with two modes.

| Mode | Used by | Key status | Dismissal |
|---|---|---|---|
| Passive | Suggestions, tooltip, folder popover | Never key. `.nonactivatingPanel`, `canBecomeKey = false`. Keys are forwarded from the parent's field. | Outside click, Escape in the parent, parent resign-key, parent move |
| Interactive | Search tabs, group rename, `Dropdown`, `SwatchPicker` popover | `canBecomeKey = true`; becomes key and takes text input. The parent stays main. | Outside click, Escape, or when neither the panel nor its parent is key. Parent resign-key alone does not dismiss, because showing the panel causes it. On dismiss, focus returns to the saved first responder. |

- Both modes flip at screen edges and copy the anchor's theme (section 5).
- The folder popover cascades as child panels anchored to the clicked item, with hover highlight as the kit draws it.
- The parent's inactive look must not show while an interactive panel is key. The strip and traffic lights follow main status, not key status; the spike confirms this.

## 7. Internal pages

- `enum InternalPage { case start, settings(SettingsSection) }` with `InternalPage(url:)` for a shell-only scheme (D15).
- **Entry points.** Internal URLs are accepted only from user-initiated paths, through a separate `BrowserTab.show(_ page:)`.
  - Accepted from: the address field (`go()`), commands (New Tab, Settings), history traversal (`previous`, `next`, `reload`), session restore and bookmarks.
  - Never from `apply(update)` (`BrowserTab.swift:110-122`) or `follow` (`:124-135`). Those keep calling the web-only `navigate`, which keeps the `isWebAddress` guard at `:173`. `Web` already rejects such destinations (`DocumentLocation.swift:95`); the shell does not rely on it.
- **Address resolution lands with internal pages.**
  - `go()` today prefixes anything without `://` with `https://` (`BrowserTab.swift:155`), which would mangle the internal scheme.
  - M9 adds `AddressInput.resolve(_:) -> Destination` with the cases `.internal(InternalPage)`, `.web(URL)` and `.invalid`. M14 extends it with search and suggestions.
- **Showing an internal page from a web page:**
  1. Cancels `loading` and sets `load = .idle`.
  2. Unloads the document with `viewport.stop()` (`Viewport.swift:234-237`), so page tasks and timers end and `onDocumentUpdate` can no longer rewrite the title.
  3. Hides the viewport, keeps it in the container so the next web navigation has a real width, and shows the kit view.
  4. Commits the internal URL to `NavigationHistory`, and sets `title` and `addressText` (empty for the start page).
- **Back to a web entry** reloads it through `navigate(entry.url, replacing: entry)`, as `previous()` already does (`BrowserTab.swift:158-160`). Page state is not preserved; this is the stated cost.
- A late `onDocumentUpdate` or `onError` is ignored while `page != nil`.
- **Start page:** 560 column in an `NSScrollView`.
  - The search box forwards focus to the address field, as its ⌘L hint implies.
  - One row of eight `FavoriteTile`s, from the revised start page design; `GroupChip`s from the window's strip.
  - `StartEmptyState` with Import on a fresh profile.
  - `LetterTile` hue comes from a stable hash of the host (not `Hasher`, which is seeded per process).
- **Settings:** opens as a tab; Cmd-comma selects an existing one. Nav fixed at 200 wide, content up to 720. Only Appearance, Tabs and Bookmarks are built, since those are the rows the kit draws. The bookmarks position control offers "side" only from M12.
- **Cost:** page zoom and find do not apply to internal pages.

## 8. Testing and fidelity checks

| Layer | Tests |
|---|---|
| `WorkspaceTests` | Every invariant, parameterised over operation sequences; selection after close; ordinal 9; `Codable` round trip; decoding a non-contiguous group, an unknown group id and a dangling `selected` yields a repaired strip; `remove` then `insert` keeps group rules |
| `ProfileTests` | Tree add, move, `moveWithinParent`, rename, `setURL`, cycle rejection, subtree removal; decode with orphans; missing-key decode; migration; corrupt quarantine; `.bak` fallback; newer-version read-only; coalescing with the manual scheduler (three updates, one write); `flush()` followed by a late queued write leaves the newest data and a correct `.bak`; `flock` contention through two descriptors; byte-identical output for equal values |
| `InterfaceTests` | Token table equals the transcribed kit values for both schemes and six hues; every `XStyle.resolve` state table; WCAG contrast of text-on-fill pairs (Plan 2); fitting sizes (tab 28, button 32, switch 36x22, row 28); every kit control reports an accessibility role and a non-empty label, parameterised over the component list |
| `InterfaceTests`, rendered | See "Rendered probes" below |
| `BrowserTests`, pure | `ChromeLayout` gives page 1280x683, 1044x715, 1280x681, 1280x715 at 1280x800 with strip height 40 as input, and a second strip height to prove it is not a constant; `.side` falls back to `.top` before M12; `TabStripLayout`; `AddressInput.resolve` (internal, web, invalid); `Suggestions.rank`; import walk; `ThemeBridge` hue mappings are exhaustive and one to one; the import scan |
| `BrowserTests`, AppKit (serialized) | Listed below |

**AppKit cases**
- Migrated tab tests, with `strip.selected` assertions replacing `ViewportTests.swift:464-483`.
- A default-constructed `Browser` has a memory profile.
- A background tab loads with a non-zero width.
- **Background navigation isolation:** tab A is selected with a focused page control and a draft in the address field. Tab B, in the background, navigates by user call, by script navigation and by reload. First responder, the field text and A's `focusedTargetID` are unchanged, and A's page receives no blur.
- A background `onFocusExit` and a rejected background navigation do not move focus or beep.
- **Focus survives a tab switch (M3b):** a focused control in A is still `document.activeElement` and `focusedTargetID` after switching to B and back, and its blur handler did not run. The focus ring is hidden while A is hidden and shown again after.
- Cmd-W closes one tab of two; per-tab address draft; New Window opens a second `BrowserWindow`; Move Tab Left and Right.
- `detach` and `adopt`: a tab keeps its `Viewport` instance, history and title after moving between two `BrowserWindow`s.
- Bookmarks position changes the page frame.
- **Theme reaches panels:** with `colorMode = .dark` and a light system appearance, a shown `PopoverPanel`'s content resolves the dark palette and the chosen accent. `NSApp.appearance` follows the setting.
- Interactive panel: showing it does not dismiss it, typing reaches its field, Escape restores the saved first responder.
- Internal pages:
  - Web page to settings ends page tasks, and a later timer cannot change the tab title.
  - Back reloads the web entry.
  - A script navigation to the internal scheme is rejected.
  - Typing the internal URL in the field opens the page.
- Import: nested folders, entities in titles, an unclosed `<DT>` and `<p>` structure, and an over-size file refused. The file is self-authored and inline in the test.
- Session:
  - Two windows, close one: one snapshot remains.
  - Close the last window by its close button: the snapshot is kept.
  - Terminate with two windows open: both are kept.
  - Each case is driven through the delegate methods with a temp-directory profile, then a second `Browser` restores from it.

**Rendered probes**
- The view is hosted in an offscreen borderless `NSWindow` (never ordered front), `apply` is called through `displayIfNeeded()`, and the bitmap comes from `bitmapImageRepForCachingDisplay` plus `cacheDisplay` at 1x.
- Probes sample only interior flat-fill points at computed offsets, at least 3 pt from any edge, corner or text. For example, the active tab's centre-left equals `surface`.
- Masks, corner clipping and shadows are not probed; they are covered by the style tables and by the local audit.
- M5 acceptance includes running these on macOS 15 locally and macOS 26 in CI. If `cacheDisplay` proves unreliable for sublayers, the fallback is `layer.render(in:)` on the same hosted view, decided in M5 and recorded.
- No images are committed.

**Fidelity audit (local, not a CI gate)**
- Raw `PixelDifference` counts are not used. Text and antialiased edges differ everywhere between CoreText and a browser render.
- Kit artboards are exported at 1x device scale as one PNG per board into the ignored `agent/output/`. The export tool is chosen in M0 and recorded, with the board sizes, in `agent/research/shell.md`. `agent/capture-chrome-cdp.swift` is the candidate.
- `Gallery --probe` and a matching script in `agent/` measure the same named regions on both images: fill colour at interior points, border colour, element width and height by edge scan, and corner radius by a diagonal scan.
- The report lists each region with both values and the delta. Colour deltas above 2 per channel and size deltas above 1 px are listed as findings on the issue. The measuring code lives in `agent/` and `Sources/Gallery`, not in `PixelTest` or the engine.

**Budget and routine**
- CI budget: 8 minutes with `--no-parallel` (`.github/workflows/ci.yml:19`, `:35`). New AppKit suites stay few; kit tests are mostly windowless; no test sleeps.
- Every slice runs `swift test --filter SourceIndependenceTests` plus the affected suite.

## 9. Milestones

Each is one issue under one umbrella issue, with an area label, milestone and acceptance check on the board before any edit (AGENTS.md).

| # | Scope | Files | Acceptance check | Depends on | Parallel |
|---|---|---|---|---|---|
| M0 | Integrator: stub targets, `Browser -> HTML` edge, allowlist import scan, kit checked for markers and moved somewhere durable, artboard export recorded, decisions note with section 10 and D1 to D20 resolved | `Package.swift`, `Tests/BrowserTests/SourceIndependenceTests.swift`, `agent/research/shell.md`, `agent/design/` | `swift build` passes; the scan fails when a non-shell directory imports `Interface` | none | first |
| M1 | `TabStrip`, groups, repairing decoder, `remove` | `Sources/Workspace/*`, `Tests/WorkspaceTests/*` | Invariant and repair tests pass | M0 | M2, M3, M5 |
| M2 | `Store`, `ProfileFiles` with generations, `WriteScheduler`, `flock` lock, `Settings`, `BookmarkTree`, `Favorites` | `Sources/Profile/*`, `Tests/ProfileTests/*` | Corrupt, newer-version, flush-ordering, lock and tree tests pass with no sleeps | M0 | M1, M3, M5 |
| M3 | Tab state off the window, still native tabs: `title`, `addressText`, `load`; window title and field mirror them; tests move off `tab.window?.title` and `tab.address.stringValue` | `Sources/Browser/Tabs/BrowserTab.swift`, `Tests/BrowserTests/Viewport/ViewportTests.swift` | Full `BrowserTests` pass; the app behaves as before | none | M1, M2, M5 |
| M3b | Viewport focus suspend and resume: a deselected viewport gives up first responder without sending `.focus(nil)`, hides its focus overlay and restores it on resume | `Sources/Browser/Viewport/Viewport.swift`, `ViewportTests.swift` | Focus-survival test passes at the viewport level: no blur event, `focusedTargetID` kept; existing blur-on-real-resign test (`ViewportTests.swift:383`) still passes | M3 (shared test file) | M1, M2, M5 |
| M4 | One window, many tabs: `BrowserWindow`, `TabHost`, `PageContainer`, plain interim strip, `MenuCommands`, new selectors, side-effect routing, New Window, Move Tab Left and Right, `detach`/`adopt`. Test churn: `BrowserTab.close()`, tests reach the window through `viewport.window`, explicit `==`/`hash`, `:464-483` replaced | `Browser.swift`, `BrowserTab.swift`, `BrowserWindow.swift`, `MenuCommands.swift`, `ViewportTests.swift` | Migrated tests, background-isolation, focus-across-switch and detach/adopt cases pass; no `tabGroup`, `addTabbedWindow` or `toggleTabBar` left in `Sources` | M1, M3, M3b | M5 |
| M5 | Kit foundation: tokens, `Theme`, `ThemeRoot`, `Icon`, labels, `Button`, `IconButton`, `TabItem`, `Pill`, `ItemButton`, `Gallery` | `Sources/Interface/*`, `Sources/Gallery/*`, `Tests/InterfaceTests/*` | Token, style and accessibility tests pass; hosted-window probes pass on macOS 15 and in CI on 26; the probe mechanism is recorded; the gallery shows both schemes | M0 | M1 to M4 |
| M6 | Spike, not merged. On macOS 15 and 26, for options (a) and (b): measured title-bar height; traffic-light frames after resize and full-screen exit; full-screen menu-bar reveal over the strip; tab mouse-tracking drag and right-click menu under the title bar; double-click on a tab against empty strip; inactive window; window tiling and Stage Manager; passive and interactive child panels (key status, dismissal, parent look) | throwaway branch; findings in `agent/research/shell.md` | The note has a row per behaviour per option per OS, names the chosen option and the drag fallback, and records D20 if neither holds | none | any |
| M7 | Custom chrome: `ChromeLayout` with measured inputs, `WindowChrome`, kit strip in the title bar, `ToolbarView` (downloads button present and disabled, D13), `AddressField`, `ThemeBridge` with hue mapping | those files plus `BrowserWindow.swift` | Layout and mapping tests pass; the M6 behaviour list rechecked by hand on both systems; Shell board probe report attached | M4, M5, M6 | M8 |
| M8 | Kit controls: `TextField`, toggles, `SegmentedControl`, `Slider`, `PopoverPanel` (both modes, theme copy), `ListPanel`, `Dropdown`, `Tooltip`, `TreeView`, `Card`, `SettingsRow`, `Tile`, `EmptyState`, `SwatchPicker` | `Sources/Interface/*` | State, probe and accessibility tests pass; interactive-panel and theme-in-panel tests pass; Controls and Menus boards probed | M5, M6 | M7 |
| M9 | Profile wiring and settings page: `UserProfile` injected, location resolved in `main()` with the debug suffix and `--profile`, `NSApp.appearance` and accent applied, `InternalPage`, minimal `AddressInput.resolve`, unload on show, `SettingsPage` (position offers top, bottom, hidden) | `Browser.swift`, `BrowserTab.swift`, `InternalPage.swift`, `AddressInput.swift`, `SettingsPage.swift`, `ThemeBridge.swift` | A setting survives a relaunch with `--profile=<tmp>`; default `Browser` is in memory; appearance, internal-page entry, unload and back-reload tests pass | M2, M7, M8 | none |
| M10 | Bookmarks bar top and bottom: star and Cmd-D, folder popover, empty state, import, Bookmarks menu. Management through a native context menu and the Bookmarks menu: Edit (title and URL), Rename, Delete, New Folder, Move Up, Move Down | `BookmarksBar.swift`, `BookmarkImport.swift`, `AddressField.swift` | Add, relaunch, still present; the import test file imports; position moves the bar and the page frame; each management action changes the tree as its `BookmarkTree` test specifies and is reachable from the keyboard | M9 | M11 |
| M11 | Tab groups: chip, line, collapse, new group, add to group, rename (interactive panel), colour, ungroup; honours `showsGroupLabels` and `newTabOpensInSameGroup` | `TabStripView.swift`, `TabStripLayout.swift` | Collapse selects an outside tab; the line spans chip and tabs; layout tests cover runs; both settings change behaviour | M8, M9 | M10 |
| M12 | Side panel: tree with the M10 management actions, add folder, toolbar toggle, "side" enabled in settings and `ChromeLayout`; "Open all in a tab group" on bookmark folders | `BookmarksPanel.swift`, `ChromeLayout.swift`, `SettingsPage.swift` | Page is 1044 wide at 1280; the toggle and the setting stay consistent; opening a folder creates one group with its links | M10, M11 | M13 |
| M13 | Start page: favorites, group cards, empty state, search forwarding | `StartPage.swift` | A new tab shows it; the empty state shows on a fresh profile | M9, M11 | M12 |
| M14 | Suggestions and full `AddressInput`. Sources: bookmarks, open tabs in all windows, and the typed text as a URL; a "Search" row only when `searchTemplate` is set. No history source | `Suggestions.swift`, `AddressInput.swift`, `AddressField.swift` | Ranking tests pass over those three sources; arrows, Return and Escape work without losing field focus | M10 | M12, M13 |
| M15 | Overflow, compact tabs, tab search, in-window drag reorder | `TabStripView.swift`, `TabStripLayout.swift` | Layout tests pass; 40 tabs stay usable; reorder into and out of a group commits the expected `strip.move` | M11 | M14 |
| M16 | Session store and restore, window frame; README update | `Session.swift`, `Browser.swift`, `BrowserWindow.swift`, `README.md` | The three session tests pass; by hand, both Cmd-Q and the red close button restore windows, tabs and groups from a temp profile; a hand-edited invalid strip loads repaired | M9, M11 | M14, M15 |
| M17a | Kit-drawn menus: `MenuView` with submenu, check, shortcut and disabled states; replaces native `NSMenu` for the toolbar menu and the tab and bookmark context menus | `Sources/Interface/Menus/MenuView.swift`, callers | `MenuView` state-table tests; keyboard navigation test (arrows, Return, Escape, type-to-select); Menus board probe report | M8, M10, M11 | M17b, M17c |
| M17b | Bookmark reorder by drag in the bar and the side panel; drag a tab to the bar to bookmark it | `BookmarksBar.swift`, `BookmarksPanel.swift`, `TabDrag.swift` | A drop computes the same `BookmarkTree.move` as the tested pure drop-target function; a tab drop adds one link | M12, M15 | M17a |
| M17c | Cross-window tab drag and tear-off in the strip's tracking loop, using `detach`/`adopt` | `TabDrag.swift`, `TabStripView.swift`, `TabTransfer.swift` | The M4 detach/adopt test still passes; a pure drop-target test covers strip, other window and empty space; by hand, a torn-off tab keeps its page and scroll | M15, M16 | M17a |
| M17d | Accessibility audit of the shell views | shell view files | The parameterised role-and-label test is extended to every shell view (`TabStripView`, `ToolbarView`, `BookmarksBar`, `BookmarksPanel`, `StartPage`, `SettingsPage`) and passes; a VoiceOver walk-through is recorded on the issue | M12, M13, M15 | M17a to M17c |

- **Shippable after every merged slice, with the interim gaps of section 6 Step A listed on the M4 issue.** M4 does not regress page focus, because M3b lands first.
- M4 is the only slice that changes tab behaviour without the new look. It lands alone, after M3 and M3b have removed most of the test churn.
- `Browser.swift`, `BrowserTab.swift`, `BrowserWindow.swift` and `ViewportTests.swift` have one owner through M3, M3b, M4, M7 and M9. Later slices each own their view file and register commands from it.
- M10 and M11 run in parallel only because neither edits `MenuCommands.swift`.

## 10. Design-kit inconsistencies to resolve

Resolved once in the token table and recorded in `agent/research/shell.md`. Items marked "owner" need sign-off.

| # | Conflict | Resolution |
|---|---|---|
| 1 | Dark border #34373E against #3D4048 | Two tokens: `border` #34373E, `outline` #3D4048 (popover and tooltip ring) |
| 2 | Light hover #DCDEE3 against #E1E3E8 | #DCDEE3 |
| 3 | Light page #FFFFFF against #F3F4F6 in Settings | `page` is #FFFFFF; the settings page uses `tile` as background (owner) |
| 4 | Settings card is not a token | `card` token: dark equals tile, light equals surface |
| 5 | Shadow `pop` has two values | `Elevation.popover` and `Elevation.tooltip` |
| 6 | Menu secondary text | `textMenu` token |
| 7 | Accent blue against group blue | Accent picker uses the accent value for blue; group hues never change with the accent |
| 8 | Missing inks for purple, pink, teal | Derive with the same shift as the three defined inks (owner) |
| 9 | Toolbar "on" ink | Accent, following Controls (owner) |
| 10 | Disabled toolbar ink | `disabled`, following Controls (owner) |
| 11 | Address field 32 against 34 | 32 at rest and focused, with the ring (owner) |
| 12 | Tab metrics and close button | Main metrics (padding 0 6 0 8, max 184); close on hover and on the active tab |
| 13 | Row highlight | Hover in the folder popover, accent in menus, dropdown and suggestions |
| 14 | Segment padding | 12 |
| 15 | Incomplete scales | Add the used values to `Radius`, `Height`, `Space`, `TextStyle` |
| 16 | Knob colours | As drawn: on-knob `onAccent`, off-knob and slider thumb white |
| 17 | Address text | System font 13 in `text`; monospace not used |
| 18 | Favicon fallback | `LetterTile` in the light hues, white letter, both schemes |
| 20 | Collapsed count in the label string | Name plus count in one chip, count in the same style |
| 21 | Settings nav width | Fixed 200 |
| 22 | Line height | 1.3 everywhere |

Item 19 (a board title mismatch) is a kit-file fix, not a code decision.

## 11. Risks

- **R1 Title bar.** Traffic-light placement, hit-testing, full-screen reveal and the title-bar height under a transparent title bar are unverified and may differ between macOS 15 and 26. M6 settles this before M7. The fallback needs D20.
- **R2 M4 size.** It rewrites the tab tests around `ViewportTests.swift:452-496` and reroutes every window side effect. M3 and M3b land first to shrink it.
- **R3 Page focus on tab switch.** Resolved by M3b. Residual risk: AppKit may move first responder off a view when it becomes hidden, before the window's own switch code runs. M3b's suspend call therefore precedes hiding, and the M4 test covers the full switch.
- **R4 Background tabs keep rendering.** Hidden viewports keep a Metal layer and running page tasks, as native tabs do today. Throttling is a later `Viewport` change.
- **R5 White flash.** The viewport background is hardcoded white (`Viewport.swift:205`); in dark mode it shows between the start page and the first frame.
- **R6 Kit location.** The kit is in a scratchpad a reboot clears. M0 must move it.
- **R7 No engine API** for favicon, load progress, audio, downloads, find, zoom or history. The matching UI is a placeholder (letter tile, spinner from `loading`, disabled downloads button) or left out.
- **R8 Accessibility** is hand-written for every kit component, since custom drawing replaces the cell. The role-and-label test runs from M5; M17d extends it to shell views.
- **R9 CI budget** is 8 minutes; CI is macOS 26 and local is macOS 15, so check CI after local passes. Hosted-window probes are the most likely source of a difference.
- **R10 Token rule.** AGENTS.md bans hardcoded colours and metrics "to match a screenshot". Kit tokens are a self-authored design system, not page matching; the decisions note should say so. No default bookmark, tile, gallery board or test may name a real site.
- **R11 Child panels.** Key-status and dismissal behaviour of borderless child panels is from memory. M6 covers both modes before M8 builds them.
- **R12 Internal page unload.** Reusing a viewport after `stop()` is read from the code, not run. If it fails, M9 adds an explicit `unload()` to `Viewport.swift`, which widens that slice.
- **R13 Debug profile suffix.** CI's retry builds the development bundle in release (`ci.yml:21`, `:46`), so that bundle would use the real profile path. CI never launches it; the note records this.

## 12. Open decisions for the owner

| # | Decision | Recommendation |
|---|---|---|
| D1 | Target names | `Interface`, `Workspace`, `Profile`, `Gallery` |
| D2 | Kit location | Commit it under `agent/design/` after the marker and site-name check; otherwise keep it outside the checkout |
| D3 | Icons | Transcribe the kit's paths into `Icon.swift`, after confirming the glyph set's origin and licence |
| D4 | Popup menus | Native `NSMenu` until M17a, then kit-drawn |
| D5 | The focus change in `Viewport.swift` | Required. It is M3b and blocks M4; the decision is only whether its API is two methods or a single `isActive` property |
| D6 | Favorites | Pinned only first; frequency ranking later, because it stores visit counts on disk |
| D7 | Star and Cmd-D | Star means bookmark; favorites are pinned from the tile's context menu |
| D8 | Search provider | None by default (`searchTemplate` nil, "Search" suggestions hidden), since a default names a site in production code |
| D9 | Settings surface | A tab, not a separate window |
| D10 | Last tab closed | Close the window; quit when it was the last window, as today |
| D11 | Session restore | In scope (M16); without it groups vanish at quit and the start page's group cards are always empty |
| D12 | Second running instance on one profile | Read-only profile with a notice |
| D13 | Undesigned items | Downloads button: shown, disabled, with a tooltip, so the toolbar matches the design. History, Find and Zoom: omitted until the features exist. History is out of scope, so suggestions have no history source |
| D14 | Overflow numbers | Minimum 72, compact 34, then scroll; chips never shrink |
| D15 | Internal URL scheme | `about:start` and `about:settings` |
| D16 | Undrawn states | `hover` fill for all hovers, `text2` for inactive-window tab text, 120 to 160 ms ease-out transitions |
| D17 | Window corner radius | Accept the native radius instead of the kit's 10 |
| D18 | The owner items in section 10 (3, 8, 9, 10, 11) | As listed there |
| D19 | Dev and installed profile separation | Debug builds use `<bundle id>-dev`; `--profile` overrides. Alternative: `just dev` passes `--profile=agent/output/profile`, which changes the justfile |
| D20 | Title-bar fallback if M6 finds no working option | Owner chooses between the strip below a standard title bar and pausing M7; no default |
| D21 | Tab pinning | Built in #302 after all: a pinned run at the start of the strip, drawn as marks 34 wide. Close Tab, Command-W and a middle click still close a pinned tab; Close Other Tabs keeps pinned tabs; a tab moved to another window or duplicated arrives unpinned |

## Review notes

All 20 issues were checked against the tree at `748c01c1`. All were applied; the notes below record where the applied fix differs from the proposed one or where a claim could not be confirmed.

- **Baseline (minor, section 0):** applied with a correction. The review says the tree is clean at `de28b434`. HEAD is `748c01c1` and the tree has two modified and four untracked files, none under `Sources/Browser`. The `resignFirstResponder` reference is `:372-376`, as the review says; the old plan's `:373-377` was off by one.
- **Enforcement scan (minor):** the allowlist was applied. The clause "only Sources/Browser may import SwiftUI-free shell code" was not, because it does not describe a checkable rule. `SwiftUI` is banned in every non-shell directory instead.
- **Profile under `swift test` (major):** the claim that the test host may carry a bundle identifier was not verified, since nothing was run. The fix was applied anyway because it removes the dependency on the answer.
- **Internal pages (major):** `viewport.stop()` was chosen over a new unload method after reading `Viewport.swift:234-263`. It was not run, hence R12.
- **Pinning (major, goal coverage):** dropped, not justified. The kit files are in a scratchpad and were not readable in this pass, so "pinned tabs" in the earlier draft could not be traced to the kit. D21 records it.
- **Downloads button (major, goal coverage):** the relayed request does not name a downloads button; the claim that the design shows one was taken from the review and the earlier D13 wording. It is kept as a disabled button pending D13.
- **Rendered probes (major):** the proposed mechanism was applied with one addition. `cacheDisplay` is named as the primary capture and `layer.render(in:)` as the fallback, decided in M5, because which one captures sublayers reliably on both OS versions is not known without running it.
- **Fidelity audit (major):** region probes were chosen over a tolerance metric. The measuring code sits in `agent/` and `Sources/Gallery`, so `PixelTest` is unchanged and `Gallery` no longer depends on it.
- **CoreText labels (minor):** changed further than asked. `NSTextField` labels are now the default and CoreText the exception, since the review's cost list (truncation, right-to-left, accessibility) applies to every label.
- **`BookmarkTree.nodes` (minor, extended):** the review flagged only `WindowSnapshot.pages`. `BookmarkTree.nodes: [BookmarkID: Bookmark]` has the same non-string-key encoding problem, so it is stored as a sorted array too.
- **"Open all in a tab group" (major, dependencies):** moved to M12, which depends on M10 and M11.
- **CI line reference:** the bundle-id assertion is `.github/workflows/ci.yml:48`; `:47` is the `codesign` line.