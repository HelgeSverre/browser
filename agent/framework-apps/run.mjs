#!/usr/bin/env node
// Builds small apps made with common web frameworks and opens them in this browser and in Chrome.
//
//   run.mjs build                     install the pinned packages and build the pages
//   run.mjs check [filter]            open every page once and compare its text
//   run.mjs time [filter]             compare the time until the content is there
//   run.mjs serve                     serve the pages for a browser you open yourself
//
//   --browser <path>                  the Snapshot executable; default .build/release/Snapshot
//   --only browser|chrome             use one of them
//   --rounds <n>                      loads per page and browser for time; default 5
//   --jobs <n>                        pages open at a time for check; default 4
//   --json <file>                     also write every result
//
// The server adds a script to each page. It watches for the expected text and reports the text, the
// errors and the times, so a page needs no debugging protocol and runs the same in any browser.
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, extname, join, normalize, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "../..");
const output = join(root, "agent/output/framework-apps");
const site = join(output, "site");
const chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const { values: options, positionals } = parseArgs({
    allowPositionals: true,
    options: {
        browser: { type: "string", default: join(root, ".build/release/Snapshot") },
        only: { type: "string" },
        rounds: { type: "string", default: "5" },
        jobs: { type: "string", default: "4" },
        json: { type: "string" },
    },
});
const [command, filter = ""] = positionals;

// MARK: Building

function run(program, args, cwd) {
    const env = { ...process.env, NEXT_TELEMETRY_DISABLED: "1", NUXT_TELEMETRY_DISABLED: "1", ASTRO_TELEMETRY_DISABLED: "1", PARCEL_WORKERS: "2" };
    const { status } = spawnSync(program, args, { cwd, env, stdio: "inherit" });
    if (status !== 0) throw Error(`${program} ${args[0]} failed in ${cwd}`);
}

function build() {
    if (+process.versions.node.split(".")[0] < 24) throw Error("Building needs Node 24 or later.");
    for (const part of ["journal", "cases"]) {
        const folder = join(output, part), source = join(here, part), lock = join(folder, "package-lock.json");
        mkdirSync(folder, { recursive: true });
        const installed = existsSync(join(folder, "node_modules")) && existsSync(lock)
            && readFileSync(lock, "utf8") === readFileSync(join(source, "package-lock.json"), "utf8");
        for (const name of ["package.json", "package-lock.json", "build.mjs", "cases.mjs", "alpine-workbench.mjs"]) {
            if (existsSync(join(source, name))) copyFileSync(join(source, name), join(folder, name));
        }
        // Install scripts stay off: a package only provides files here.
        if (!installed) run("npm", ["ci", "--no-fund", "--no-audit", "--ignore-scripts", "--legacy-peer-deps"], folder);
        run(process.execPath, ["build.mjs", join(site, part)], folder);
    }
}

// MARK: Data for the feeds, a pure function of the index

const pick = (list, index) => list[index % list.length];
const adjectives = ["Quiet", "Copper", "Bright", "Narrow", "Silver", "Gentle", "Early", "Steady"];
const nouns = ["Lantern", "Compass", "Kettle", "Notebook", "Lamp", "Bridge", "Chair", "Radio", "Clock"];
const people = ["Ada Moreau", "Kofi Mensah", "Lin Zhao", "Priya Nair", "Ingrid Solberg", "Yusuf Demir", "Mei Tanaka"];
const data = {
    posts: (i) => ({
        id: i + 1,
        title: `${pick(adjectives, i)} ${pick(nouns, i * 2)} and the ${pick(nouns, i * 7 + 3)}`,
        author: pick(people, i * 5),
        body: `A note about the ${pick(nouns, i * 2).toLowerCase()} on the shelf. `.repeat(2 + i % 4),
    }),
    users: (i) => ({ id: i + 1, name: pick(people, i) }),
    stats: (i) => ({ day: i + 1, visits: 200 + (i * 7717) % 900 }),
};

function pages() {
    const read = (part) => JSON.parse(readFileSync(join(site, part, "index.json"), "utf8"));
    const names = { react: "React 19", preact: "Preact", vue: "Vue 3", svelte: "Svelte 5", solid: "Solid", lit: "Lit", jquery: "jQuery", alpine: "Alpine", angular: "Angular", astro: "Astro", next: "Next.js", nuxt: "Nuxt", htmx: "htmx" };
    const journal = read("journal").flatMap((name) => ["latest", "older"].map((tab, page) => ({
        id: `journal/${name}/${tab}`,
        group: names[name],
        path: `/journal/${name}/`,
        hash: `#${tab}`,
        selector: "article",
        width: tab === "latest" ? 1280 : 390,
        expected: Array.from({ length: 6 }, (_, i) => {
            const { title, body, author } = data.posts(page * 6 + i);
            if (name === "htmx") return `${tab} item ${i + 1}`;
            return title + body + (["next", "astro"].includes(name) ? "" : author);
        }),
    })));
    const cases = read("cases").map((page) => ({ ...page, id: `cases/${page.id}`, path: `/cases/${page.id}/`, hash: "", selector: page.selector ?? "#root", width: 1280 }));
    return [...journal, ...cases].filter((page) => page.id.includes(filter) || page.group.toLowerCase().includes(filter.toLowerCase()));
}

// MARK: The script in each page

function observe(run, selector, expected) {
    const errors = [], send = window.fetch.bind(window), wait = window.setTimeout.bind(window);
    addEventListener("error", (event) => errors.push(event.message || `cannot load ${event.target.src || event.target.href}`), true);
    addEventListener("unhandledrejection", (event) => errors.push(`unhandled rejection: ${event.reason}`));
    const text = () => Array.from(document.querySelectorAll(selector), (node) => node.textContent);
    const complete = () => {
        const found = text();
        return found.length === expected.length && found.every((value, index) => value === expected[index]);
    };
    let content = null, frame = null, reported = false;
    const report = () => {
        if (reported) return;
        reported = true;
        const [navigation] = performance.getEntriesByType("navigation");
        send("/report", {
            method: "POST",
            body: JSON.stringify({ run, content, frame, load: navigation?.loadEventStart ?? null, text: text(), errors }),
        });
    };
    const check = () => {
        if (content !== null || !complete()) return;
        content = performance.now();
        performance.mark("content");
        observer.disconnect();
        requestAnimationFrame(() => { frame = performance.now(); });
        wait(report, 300);
    };
    const observer = new MutationObserver(check);
    observer.observe(document, { childList: true, characterData: true, subtree: true });
    addEventListener("load", check);
    wait(report, 8000);
}

// MARK: Server

const types = { ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".mjs": "text/javascript", ".css": "text/css", ".json": "application/json", ".svg": "image/svg+xml" };
const waiting = new Map();
const byPath = new Map();

function respond(response, status, type, body) {
    response.writeHead(status, { "content-type": type, "content-length": Buffer.byteLength(body), "cache-control": "no-store" });
    response.end(body);
}

function serve(request, response) {
    const url = new URL(request.url, "http://localhost");
    if (url.pathname === "/report") {
        let body = "";
        request.on("data", (part) => { body += part; });
        request.on("end", () => {
            const result = JSON.parse(body);
            waiting.get(result.run)?.(result);
            respond(response, 200, "text/plain", "");
        });
        return;
    }
    const api = url.pathname.match(/^\/api\/(\w+)(?:\/(\d+))?$/);
    if (api && data[api[1]]) {
        const make = data[api[1]];
        const limit = +(url.searchParams.get("limit") ?? 20), page = +(url.searchParams.get("page") ?? 1);
        const value = api[2] ? make(api[2] - 1) : { items: Array.from({ length: limit }, (_, i) => make((page - 1) * limit + i)) };
        return respond(response, 200, "application/json", JSON.stringify(value));
    }
    let file = normalize(join(site, decodeURIComponent(url.pathname)));
    if (!file.startsWith(site + sep) || !existsSync(file)) return respond(response, 404, "text/plain", "Not found");
    if (statSync(file).isDirectory()) file = join(file, "index.html");
    if (!existsSync(file)) return respond(response, 404, "text/plain", "Not found");
    let body = readFileSync(file);
    const page = byPath.get(url.pathname);
    if (page && extname(file) === ".html") {
        const tab = url.searchParams.get("page") ?? page[0].id;
        const { selector, expected } = page.find((item) => item.id === tab) ?? page[0];
        const values = [url.searchParams.get("run"), selector, expected].map((value) => JSON.stringify(value).replaceAll("<", "\\u003c"));
        const script = `<script>(${observe})(${values.join(",")})</script>`;
        const html = body.toString();
        body = /<head[^>]*>/i.test(html) ? html.replace(/<head[^>]*>/i, (tag) => tag + script) : html.replace(/<!doctype html>/i, (tag) => tag + script);
    }
    respond(response, 200, types[extname(file)] ?? "application/octet-stream", body);
}

// MARK: Browsers

let runs = 0;

function address(page, origin, run) {
    return `${origin}${page.path}?page=${encodeURIComponent(page.id)}&run=${run}${page.hash}`;
}

async function open(name, page, origin) {
    const run = `${name}-${++runs}`;
    const url = address(page, origin, run);
    const folder = mkdtempSync(join(tmpdir(), "framework-apps-"));
    const [program, args] = name === "chrome"
        ? [chromePath, ["--headless=new", `--user-data-dir=${folder}/profile`, `--window-size=${page.width},900`, "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-background-networking", "--disable-component-update", "--disable-sync", "--disable-extensions", "--remote-debugging-port=0", url]]
        : [options.browser, [url, join(folder, "page.png"), String(page.width), "900", "--wait", "9000"]];
    const child = spawn(program, args, { stdio: ["ignore", "ignore", "pipe"] });
    let messages = "";
    child.stderr.on("data", (part) => { messages += part; });
    try {
        return await new Promise((resolve) => {
            const fail = (reason) => resolve({ content: null, text: [], errors: [reason] });
            waiting.set(run, resolve);
            child.on("error", (error) => fail(String(error)));
            child.on("exit", (code, signal) => setTimeout(fail, 200, `ended with ${signal ?? code}: ${messages.trim().split("\n").at(-1)}`));
            setTimeout(fail, 20000, "no report within 20 seconds");
        });
    } finally {
        waiting.delete(run);
        if (child.exitCode === null && child.signalCode === null) {
            const ended = new Promise((resolve) => child.once("exit", resolve));
            child.kill("SIGKILL");
            await ended;
        }
        rmSync(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    }
}

/** One Chrome tab that stays open. A new process would spend about 100 ms on its first text, whatever
    the page. The server forbids caching, so every load still fetches and compiles everything. */
async function startChrome(origin) {
    const folder = mkdtempSync(join(tmpdir(), "framework-apps-"));
    const child = spawn(chromePath, ["--headless=new", `--user-data-dir=${folder}/profile`, "--window-size=1280,900", "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-background-networking", "--disable-component-update", "--disable-sync", "--disable-extensions", "--remote-debugging-port=0", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
    const endpoint = await new Promise((resolve, reject) => {
        let messages = "";
        child.stderr.on("data", (part) => {
            messages += part;
            const found = messages.match(/DevTools listening on (ws:\S+)/);
            if (found) resolve(found[1]);
        });
        child.on("error", reject);
        child.on("exit", () => reject(Error(`Chrome did not start: ${messages}`)));
    });
    const socket = new WebSocket(endpoint), replies = new Map();
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    socket.onmessage = ({ data }) => {
        const { id, result, error } = JSON.parse(data);
        if (error) replies.get(id)?.reject(Error(error.message)); else replies.get(id)?.resolve(result);
        replies.delete(id);
    };
    let calls = 0;
    const call = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
        replies.set(++calls, { resolve, reject });
        socket.send(JSON.stringify({ id: calls, method, params, sessionId }));
    });
    const { targetId } = await call("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await call("Target.attachToTarget", { targetId, flatten: true });
    return {
        async open(page) {
            const run = `chrome-${++runs}`;
            const report = new Promise((resolve) => {
                waiting.set(run, resolve);
                setTimeout(resolve, 20000, { content: null, text: [], errors: ["no report within 20 seconds"] }).unref();
            });
            await call("Emulation.setDeviceMetricsOverride", { width: page.width, height: 900, deviceScaleFactor: 1, mobile: false }, sessionId);
            await call("Page.navigate", { url: address(page, origin, run) }, sessionId);
            const result = await report;
            waiting.delete(run);
            return result;
        },
        async close() {
            const ended = new Promise((resolve) => child.once("exit", resolve));
            child.kill("SIGKILL");
            await ended;
            rmSync(folder, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
        },
    };
}

const correct = (page, result) => result.content !== null && result.errors.length === 0 && JSON.stringify(result.text) === JSON.stringify(page.expected);
const median = (values) => values.toSorted((a, b) => a - b)[values.length >> 1];
const names = ["browser", "chrome"].filter((name) => !options.only || options.only === name);

async function check(list, origin) {
    const rows = [], queue = [...list.entries()];
    const work = async () => {
        const next = queue.shift();
        if (!next) return;
        const [index, page] = next;
        const row = { id: page.id, group: page.group, expected: page.expected };
        const results = await Promise.all(names.map((name) => open(name, page, origin)));
        names.forEach((name, index) => { row[name] = { ...results[index], pass: correct(page, results[index]) }; });
        rows[index] = row;
        for (const name of names.filter((name) => !row[name].pass)) {
            const { errors, text } = row[name];
            console.log(`FAIL ${name} ${page.id}: ${(errors[0] ?? JSON.stringify(text)).split("\n")[0].slice(0, 200)}`);
        }
        return work();
    };
    await Promise.all(Array.from({ length: +options.jobs }, work));
    console.log(`\n| Framework or feature | ${names.join(" | ")} |\n| --- |${" ---: |".repeat(names.length)}`);
    const passed = (list, name) => `${list.filter((row) => row[name].pass).length}/${list.length}`;
    for (const [group, list] of Object.entries(Object.groupBy(rows, (row) => row.group))) {
        console.log(`| ${group} | ${names.map((name) => passed(list, name)).join(" | ")} |`);
    }
    console.log(`| **All** | ${names.map((name) => passed(rows, name)).join(" | ")} |`);
    if (rows.some((row) => names.some((name) => !row[name].pass))) process.exitCode = 1;
    return rows;
}

async function time(list, origin) {
    const rows = list.map((page) => ({ id: page.id, group: page.group, ...Object.fromEntries(names.map((name) => [name, []])) }));
    const chrome = names.includes("chrome") ? await startChrome(origin) : null;
    for (const page of chrome ? list : []) await chrome.open(page);
    // Rounds and browsers alternate, so load on the machine affects all pages alike.
    for (let round = 0; round < +options.rounds; round++) {
        for (const [index, page] of list.entries()) {
            for (const name of round % 2 ? names.toReversed() : names) {
                const result = await (name === "chrome" ? chrome.open(page) : open(name, page, origin));
                if (correct(page, result)) rows[index][name].push(result);
                else console.log(`FAIL ${name} ${page.id}: ${result.errors[0] ?? "wrong text"}`);
            }
        }
    }
    await chrome?.close();
    const value = (row, name, key) => row[name].length ? median(row[name].map((result) => result[key])) : null;
    const show = (number) => number === null ? "–" : number.toFixed(0);
    console.log(`\nMedian of ${options.rounds} loads with empty caches, ms. This browser starts a new process for each load; Chrome reuses one tab.\n\n| Page | ${names.map((name) => `Content, ${name}`).join(" | ")} | ${names.map((name) => `Load, ${name}`).join(" | ")} |\n| --- |${" ---: |".repeat(2 * names.length)}`);
    for (const row of rows) {
        console.log(`| ${row.id} | ${names.map((name) => show(value(row, name, "content"))).join(" | ")} | ${names.map((name) => show(value(row, name, "load"))).join(" | ")} |`);
    }
    return rows;
}

// MARK: Commands

if (command === "build") {
    build();
} else if (["check", "time", "serve"].includes(command)) {
    if (!existsSync(join(site, "cases/index.json"))) throw Error("Run the build command first.");
    if (names.includes("browser") && command !== "serve" && !existsSync(options.browser)) {
        throw Error(`No executable at ${options.browser}. Run: swift build -c release --product Snapshot`);
    }
    const list = pages();
    if (!list.length) throw Error(`No page matches ${filter}.`);
    const missing = list.filter((page) => !existsSync(join(site, page.path, "index.html")));
    if (missing.length) throw Error(`Not built: ${missing.map((page) => page.id).join(", ")}`);
    for (const page of list) byPath.set(page.path, [...(byPath.get(page.path) ?? []), page]);
    const server = createServer(serve);
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const origin = `http://127.0.0.1:${server.address().port}`;
    if (command === "serve") {
        for (const page of list) console.log(`${origin}${page.path}?page=${encodeURIComponent(page.id)}${page.hash}`);
    } else {
        const rows = await (command === "check" ? check : time)(list, origin);
        if (options.json) writeFileSync(options.json, JSON.stringify(rows, null, 2));
        server.closeAllConnections();
        server.close();
    }
} else {
    console.log("Usage: run.mjs build | check [filter] | time [filter] | serve");
    process.exitCode = 2;
}
