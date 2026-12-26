# Framework apps

Small apps made with common web frameworks, opened in this browser and in Chrome. Use them to find framework code that breaks here and to see how long a page takes until its content is there.

- **`journal/`** builds the same feed with 13 frameworks: React 19, Preact, Vue 3, Svelte 5, Solid, Lit, Angular, Alpine, jQuery, htmx, Next.js, Nuxt and Astro. Each feed fetches six posts and opens on two routes.
- **`cases/`** builds 66 smaller pages: routers, state and UI libraries, charts, maps, bundlers, and browser APIs that frameworks rely on.

```sh
node agent/framework-apps/run.mjs build                    # needs Node 24 and about 1 GB
swift build -c release --product Snapshot
node agent/framework-apps/run.mjs check                    # every page once, text and errors
node agent/framework-apps/run.mjs check vue --only browser # pages whose name or group contains "vue"
node agent/framework-apps/run.mjs time journal --rounds 5  # time to content next to Chrome
node agent/framework-apps/run.mjs serve                    # open the pages in any browser yourself
```

A page passes when the text of its elements matches exactly and it reports no uncaught error, unhandled rejection or failed resource. The server adds a script to each page that watches for that text and reports the result, so nothing depends on a debugging protocol. The expected text comes from the data in `run.mjs`, never from a browser.

**Content** is the time from the start of the navigation until the last expected text is in the document. **Load** is the start of the `load` event. `time` alternates between the browsers, and the server forbids caching. Chrome reuses one tab that has opened every page before, because a new Chrome process spends about 100 ms on its first text whatever the page. This browser starts a new process each time. The comparison therefore favors Chrome.

Lock files pin every package. Packages are installed without their install scripts and stay in `agent/output/framework-apps/` with the built pages.

Adapted from the script app gates of [blood-browser](https://github.com/context-dot-dev/blood-browser), under its [MIT license](LICENSE).
