# Engineering notes

Work from a [GitHub issue](https://github.com/HelgeSverre/browser/issues) with an area label, milestone, acceptance check and owner. Coordinate on [Browser](https://github.com/users/HelgeSverre/projects/3). Keep one owner per file during parallel work. Declare shared interfaces before dependent tasks. The integrator owns Package.swift and resolves interface changes. Update the issue with the test command, observed result and remaining limitations. Keep the root justfile small and user-facing.

* [Research synthesis](research/README.md) links the individual reports.
* [Pinned inputs](specs) carry source links, notices and checksums. Preserve upstream bytes. Review changes to generator inputs and output together.
* Keep website captures and their assets outside Git. Place local comparisons in ignored `agent/output/sites/` or set `ACCEPTANCE_FIXTURES`. The [comparison plan](fixtures/acceptance.json) pins only metadata and manifest hashes. Use tiny self-authored, single-file examples for regressions. Never load reference pixels, recorded Chrome geometry or site-specific rules into the browser.
* [Release procedure](release.md) covers tag checks and signing.

## Regression protocol

1. Isolate the failing standard or interoperable behavior in minimal, unrelated input. Reproduce it before the fix. Follow the [test policy](../AGENTS.md#keep-regression-tests-small-and-behavioral).
2. Check existing coverage first. Prefer extending or combining cases in the owning layer. Keep a new regression only when it catches a distinct failure. Assert a meaningful observable result and try a different input.
3. Run the focused tests, then the complete suite. Verify generated files independently.
4. Compare locally available captures separately with and without Metal. Keep the references, provenance and all diagnostic experiments in ignored `agent/output/`. See the [comparison procedure](release.md).
5. Check the live page separately. Record deployment drift, missing resources and unsupported script syntax separately from RGBA counts.

## Shell automation

UI automation finds the shell by accessibility identifier. Every element a window or its open panels show has a role, a name and an identifier unique in that window. `ShellAccessibilityTests` checks this in each open state. Places count from one. The bookmarks bar and the side panel are never shown together, so they share `bookmarks-empty` and `bookmarks-import`.

* **Window**, in reading order: `tab-strip`, `toolbar`, `bookmarks-bar` or `bookmarks-panel`, then `page-container`. A bar at the bottom follows the page. The system's window buttons have no identifier; find them by subrole.
* **Strip:** `tab-N` by place among the shown tabs, `tab-group-N` by place among the groups, `new-tab` and `tab-search`. A group holds its shown tabs. Its value says whether it is expanded and how many tabs it holds, and its press collapses or expands it. A tab's press selects it, and Show Menu opens `tab-menu`. Its custom actions close, move, reload, duplicate or pin it, or close the others.
* **Toolbar:** `back`, `forward`, `reload`, `address-bar` (holding `address-field` and `bookmark-star`), `downloads`, `bookmarks-panel-toggle` and `menu`.
* **Bookmarks:** bar items are `bookmark-N`, `bookmarks-overflow` and `bookmarks-other`. A row is named by its place in the tree, as `bookmark-row-3-2` or `bookmark-row-other-1`, in the panel's `bookmarks-tree` and in the lists that open from the bar. A list opened from the button or row `X` is the panel `X.menu` holding `X.menu.list`, with the rows `X.open-all` and, for an empty folder, `X.empty`. The panel also holds `bookmarks-add-folder`. The edit panel is `bookmark-editor`, holding `bookmark-title-field`, `bookmark-url-field`, `bookmark-remove`, `bookmark-cancel` and `bookmark-done`.
* **Panels:** `address-suggestions-panel` with the list `address-suggestions` and rows `suggestion-N`. `tab-search-panel` holds `tab-search-field` and `tab-search-list`, whose rows are `tab-search-row-N` or `tab-search-empty`. `group-editor` holds `group-name-field` and `group-color`. The tooltip is `tooltip` with `tooltip.text`.
* **Menus:** `tab-menu`, `tab-group-menu`, `bookmark-menu`, `favorite-menu` and `window-menu`, each holding `<menu>.list`. An item is `<menu>.<title in lower case with dashes>`, with `-2` added for a second item of the same title. The submenu of item `I` is `I.menu` holding `I.menu.list`, and its items continue from `I`.
* **Start page:** `start-page` holds `start-search`, `favorites` (tiles `favorite-N`) or `start-empty` (holding `start-import`), `start-groups` (chips `start-group-N`) and `start-customize`.
* **Settings:** `settings-page` holds `settings-nav` (items `settings-nav-<section>`) and `settings-content`. The content holds `settings-title`, then per group `settings-group-<title>-heading` and `settings-group-<title>`. A row is `<control>-row` around its control, such as `setting-color-mode`. Kit parts take the control's name with a suffix: segments `.0`, `.1`, …; swatches `.<hue>`; and a dropdown's `.panel`, `.list` and `.option.N`.
* **Not in the tree:** the dragged tab's picture, the address of a hovered link at the bottom of the page, the start page's dot grids, drop indicators, rules and group lines.

## Website sequence

On 2026-12-15 [Crescat](https://crescat.io/) delivered server HTML with 93 inline SVG elements, 33 images, two videos, two iframes and a module entry point. [Sema](https://sema-lang.com/) delivered four preformatted samples and two stylesheets with compound link relations. The [playground](https://sema.run/) loads a [module entry](https://sema.run/dist/app.js) importing the Wasm glue and starting a module worker. Recheck live resources before pinning. Only the first site's static reference is currently a release gate.
