# Driving the built shell

These files repeat the live run of [issue 422](https://github.com/HelgeSverre/browser/issues/422): the debug build on a temporary profile, against pages served from this directory, driven through the accessibility tree and with real pointer and key events. Captures and the compiled driver go to the ignored `agent/output/qa/`. Nothing here is loaded by the browser.

* `pages/` holds self-authored test pages: links (relative, absolute, `mailto:`, in an iframe, in the bottom corner), a long page, a console page (every level, a timer, an uncaught error, an object with a getter that would change the title), a network page (style sheet, script, image, a `fetch` that succeeds and one that gets a 404 with a JSON body) and a page whose title changes.
* `serve` builds the Swift server and serves them on `127.0.0.1:8422`.
* `launch` runs the build on a profile directory. The binary runs as a copy named `ShellUnderTest`.
* `qa` runs the driver, `shellqa.swift`, against that process and builds it when it changed.
* `try` repeats a burst of real input until it runs through, and `shot` captures a window.

## A run

```sh
agent/build --product Browser
agent/qa/serve &                       # as a background task
agent/qa/launch /tmp/qa-profile &      # as a background task; the same directory again restores the session
agent/qa/qa tree                       # the accessibility tree of every window
agent/qa/qa set address-field http://127.0.0.1:8422/console.html
agent/qa/qa act address-field Confirm
agent/qa/qa audit                      # every element has a role, a name and an identifier of its own
agent/qa/shot console
agent/qa/qa menu ShellUnderTest "Quit Browser"
```

The driver needs the accessibility and screen recording permissions for the terminal it runs in. The identifiers are listed under "Shell automation" in [the engineering notes](../README.md).

## The driver

Accessibility commands never move the pointer and work while another application is in front:

* `tree [id] [--depth N]`, `get id`, `has id`, `wait id [--gone]`, `focused`, `audit`, `windows`.
* `press id`, `act id <action>` (`ShowMenu`, `Confirm`, `Increment`, or a custom action such as `Pin`), `set id value`, `focus id`.
* `menu <Menu> <Item>` presses an item of the menu bar; `window zoom|minimize|restore|fullscreen|state`; `frame <window> x y w h`; `close-window <title>`; `raise <window>`.
* `key combo…` and `type text` post keys to the process alone. Plain keys arrive whether or not the application is in front. A key with Command, and the items of the menu bar, need it in front.

An identifier may be narrowed: `w2/tab-1` looks in the second window, `t:Long/tab-1` in the window whose title starts with "Long", and `console-prompt:AXTextField` takes the element with that role.

`burst step…` is the one way to send real pointer input. It waits until the pointer and the application in front have been still for a moment, brings the build forward, runs the steps and then puts the pointer and the application that was in front back. It stops at once, releasing any button, when someone else moves the pointer or another application comes forward. The steps are `move P`, `click P [right|middle] [ctrl|cmd|shift] [double]`, `down P`, `to P`, `up`, `wheel P lines`, `sleep ms`, `key combo`, `type text`, `ax id` (print the element), `press id` and `win path [index]` (capture a window). A point `P` is `x,y` on the screen, an identifier (its centre), `id@0.2,0.5` (a fraction of its frame) or `id~10,-4` (an offset from its centre).

```sh
agent/qa/try 8 "down tab-1" "to tab-2@0.85,0.5" "up" "sleep 300" "ax tab-1"      # drag a tab past the next
agent/qa/try 8 "move reload" "sleep 1500" "ax tooltip.text"                      # a tooltip after the delay
agent/qa/try 8 "click tab-3 middle" "sleep 300" "ax tab-3"                       # a middle click closes it
```

### Check focus restoration

On an idle desktop, leave the test window behind another application. Run these together from the foreground terminal.

```sh
agent/qa/qa front
agent/qa/qa burst "move page-container@0.5,0.5" "ax page-container"
agent/qa/qa front
```

The burst should print the page element and return the pointer to its starting point. Both `front` calls should name the same application. To check interruption, run `agent/qa/qa burst "sleep 3000" "ax page-container"` and switch away from the test window during the sleep. The driver should abort before printing the element and leave the newly selected app in front.

## What cannot be read from the tree

The address of a hovered link, the picture of a dragged tab and the start page's dot grids are not in the accessibility tree by design: judge them from a capture taken inside the burst (`win path`). What VoiceOver says cannot be captured; the `audit` command checks what it would be given to say.

## Sharing the machine

Keep bursts to a few seconds. Change the system appearance only for the "Match system" check, record the value first and restore it in a `trap`. Quit the build and stop the server when done, and check `pgrep -fl ShellUnderTest`.

## Public CAPTCHA widget compatibility checks

`widget-compat.mjs` serves isolated local pages for Google reCAPTCHA v2 and hCaptcha using the providers' published test keys. It does not use production credentials, submit a real form or log response tokens. The browser must have network access to the provider's API. These pages test widget initialization, the success or error callback, response-field installation and server-side verification.

```sh
node --test agent/qa/widget-compat.test.mjs
node agent/qa/widget-compat.mjs --provider google
node agent/qa/widget-compat.mjs --provider hcaptcha
```

Open `http://127.0.0.1:18464/` for reCAPTCHA and `http://localtest.me:18465/` for hCaptcha. `localtest.me` must resolve to loopback. It is required because hCaptcha excludes `localhost` and literal IP addresses. The Checkbox page requires a person to click it. The Invisible page calls the provider API after it initializes. A successful run prints `callback`, `field-ok` and `Siteverify 200 success=true`. The event log includes elapsed milliseconds from page creation, which supports Browser and Chrome comparisons. It omits the response token. A loaded frame alone does not establish compatibility.

Use `--port N` to avoid a local port already used by another QA run. Substitute that port in the local URL.
