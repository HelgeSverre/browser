// Runs language.js on every engine it finds and prints a table: node agent/js-bench/compare.mjs
//
//   --engine name="/path/to/js --flag"   add an engine, with optional flags (repeatable)
//   --only node,jsc             use only these engines
//   --rounds 3                  runs per engine, interleaved so that load affects all alike
//   --baseline name             show how much faster each engine is than this one
//   --cycles                    measure CPU cycles and instructions from outside instead of time,
//                               in one process per section; use this on a busy machine
//   --show file                 print the results of an earlier --json file and measure nothing
//   --json file                 also write the raw results
//   any other argument          a section or group for language.js, or ms=<n>
//
// LADYBIRD_JS=/path/to/js adds Ladybird. The table holds the best sample of all rounds in microseconds. Engines share the machine with
// other work, which only ever adds time, so the best sample is closest to the cost of the code.
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("language.js", import.meta.url));
const jsc = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc";
const engines = new Map();
const own = [];
const add = (name, command, options = {}) => engines.set(name, { command, ...options });
const found = (command) => command.includes("/") ? existsSync(command) : spawnSync("which", [command]).status === 0;
function parseCommand(spec) {
    const trimmed = spec.trim();
    if (!trimmed) return [];
    if (existsSync(trimmed)) return [trimmed];
    const tokens = [];
    let current = "", inToken = false, quote = null;
    for (let i = 0; i < trimmed.length; i++) {
        const ch = trimmed[i];
        if (quote) {
            if (ch === "\\" && quote === '"' && i + 1 < trimmed.length) {
                const next = trimmed[i + 1];
                if (next === '"' || next === "\\") {
                    current += next;
                    i++;
                    continue;
                }
            }
            if (ch === quote) quote = null;
            else current += ch;
        } else if (ch === "'" || ch === '"') {
            quote = ch;
            inToken = true;
        } else if (/\s/.test(ch)) {
            if (inToken) {
                tokens.push(current);
                current = "";
                inToken = false;
            }
        } else {
            current += ch;
            inToken = true;
        }
    }
    if (quote) {
        console.error(`compare.mjs: unterminated quote in --engine command: ${spec}`);
        process.exit(1);
    }
    if (inToken) tokens.push(current);
    return tokens;
}
add("node", ["node"]);
add("node-jitless", ["node", "--jitless", "--no-warnings"]);
add("bun", ["bun"]);
add("jsc", [jsc], { separator: true });
add("jsc-no-jit", [jsc], { separator: true, env: { JSC_useJIT: "0" } });
add("quickjs", ["qjs"]);
// Ladybird's shell passes no arguments to a script, so a script that runs first defines them.
if (process.env.LADYBIRD_JS) add("ladybird", [process.env.LADYBIRD_JS, "-r", "-i"], { prelude: true });

let cycles = false, only = null, rounds = 3, baseline = null, json = null, show = null;
const rest = [];
for (let args = process.argv.slice(2), i = 0; i < args.length; i++) {
    if (args[i] === "--engine") {
        const raw = args[++i] ?? "";
        const eq = raw.indexOf("=");
        if (eq <= 0 || eq === raw.length - 1) {
            console.error(`compare.mjs: --engine expects name=command (got ${JSON.stringify(raw)})`);
            process.exit(1);
        }
        const name = raw.slice(0, eq);
        const command = parseCommand(raw.slice(eq + 1));
        if (!command.length) {
            console.error(`compare.mjs: --engine ${name}: empty command`);
            process.exit(1);
        }
        add(name, command, { separator: true });
        own.push(name);
    } else if (args[i] === "--only") only = args[++i].split(",");
    else if (args[i] === "--rounds") rounds = Number(args[++i]);
    else if (args[i] === "--baseline") baseline = args[++i];
    else if (args[i] === "--cycles") cycles = true;
    else if (args[i] === "--show") show = args[++i];
    else if (args[i] === "--json") json = args[++i];
    else rest.push(args[i]);
}
for (const [name, engine] of engines) {
    if (only && !only.includes(name)) {
        engines.delete(name);
    } else if (!found(engine.command[0])) {
        if (own.includes(name)) {
            console.error(`compare.mjs: --engine ${name}: executable not found: ${engine.command[0]}`);
            process.exit(1);
        }
        engines.delete(name);
    }
}

const folder = mkdtempSync(join(tmpdir(), "js-bench-"));
let preludes = 0;
/// The arguments that make an engine run language.js with `given`.
function commandLine(engine, given) {
    const options = engine.command.slice(1);
    if (!engine.prelude) return [...options, script, ...(engine.separator && given.length ? ["--"] : []), ...given];
    const prelude = join(folder, `arguments-${preludes++}.js`);
    writeFileSync(prelude, `globalThis.scriptArgs = ${JSON.stringify(given)};\n`);
    return [...options, prelude, script];
}
const parse = (output) => {
    const line = output?.split("\n").find((text) => /^"?\{/.test(text));
    if (!line) return null;
    const value = JSON.parse(line);
    return typeof value === "string" ? JSON.parse(value) : value;
};
/// Runs an engine once and adds what the system counted for the whole process.
function counted(engine, given) {
    return new Promise((resolve) => {
        const child = spawn("/usr/bin/time", ["-l", engine.command[0], ...commandLine(engine, given)], {
            env: { ...process.env, ...engine.env },
        });
        let out = "", error = "";
        child.stdout.on("data", (data) => { out += data; });
        child.stderr.on("data", (data) => { error += data; });
        child.on("close", () => {
            const count = (name) => Number(error.match(new RegExp(`(\\d+)\\s+${name}`))?.[1]);
            resolve({ result: parse(out), cycles: count("cycles elapsed"), instructions: count("instructions retired"), error });
        });
    });
}

const geomean = (list) => Math.exp(list.reduce((sum, x) => sum + Math.log(x), 0) / list.length);
const runs = Object.fromEntries([...engines.keys()].map((name) => [name, []]));
async function measureCycles() {
    const all = readFileSync(script, "utf8").matchAll(/^ {4}(?:section|optional)\("(\w+)", "([\w-]+)"/gm);
    const wanted = [...all].map((m) => `${m[1]}/${m[2]}`)
        .filter((name) => !rest.length || rest.some((word) => name === word || name.split("/").includes(word)));
    const jobs = [];
    for (let round = 0; round < rounds; round++) {
        for (const [name] of engines) runs[name][round] = {};
        for (const section of wanted) for (const [name, engine] of engines) jobs.push({ round, section, name, engine });
    }
    const idle = {};
    for (const [name, engine] of engines) {
        idle[name] = (await Promise.all([0, 1, 2].map(() => counted(engine, ["fill=1", "none"])))).sort((a, b) => a.cycles - b.cycles)[0];
    }
    // A few at a time: the counters belong to each process, so neighbors disturb them little.
    await Promise.all([0, 1, 2].map(async () => {
        for (let job; (job = jobs.shift());) {
            const { result, cycles, instructions, error } = await counted(job.engine, ["fill=100", job.section]);
            const entry = result?.[job.section];
            const base = idle[job.name];
            runs[job.name][job.round][job.section] = !entry ? { failed: error.split("\n")[0] } : !entry.runs ? entry : {
                ...entry,
                best: (cycles - base.cycles) / entry.runs / 1000,
                instructions: (instructions - base.instructions) / entry.runs / 1000,
            };
        }
    }));
}
if (show) {
    const saved = JSON.parse(readFileSync(show, "utf8"));
    for (const name of Object.keys(runs)) delete runs[name];
    Object.assign(runs, saved.runs);
    cycles = Object.values(runs).some((list) => Object.values(list[0] ?? {}).some((entry) => entry.instructions));
} else if (cycles) await measureCycles();
else for (let round = 0; round < rounds; round++) {
    for (const [name, engine] of round % 2 ? [...engines].reverse() : engines) {
        const result = spawnSync(engine.command[0], commandLine(engine, rest), {
            env: { ...process.env, ...engine.env }, encoding: "utf8", maxBuffer: 1 << 26,
        });
        const parsed = parse(result.stdout);
        if (parsed) runs[name].push(parsed);
        else console.error(`${name}: ${(result.stderr || result.stdout || result.signal || "no output").slice(0, 400)}`);
    }
}
// The engines given with --engine come first, then the baseline.
const place = (name) => own.includes(name) ? own.indexOf(name) : name === baseline ? own.length : own.length + 1;
const names = Object.keys(runs).filter((name) => runs[name].length).sort((a, b) => place(a) - place(b));
const sections = [...new Set(names.flatMap((name) => Object.keys(runs[name][0])))];
const time = (name, section) => {
    const values = runs[name].map((run) => run[section]?.best).filter((x) => x !== undefined);
    return values.length ? Math.min(...values) : undefined;
};
const format = (value) => value === undefined ? "-" : value < 10 ? value.toFixed(2) : value < 100 ? value.toFixed(1) : value.toFixed(0);
const row = (cells) => console.log(`| ${cells.join(" | ")} |`);
row([cycles ? "Section (thousand cycles)" : "Section (µs)", ...names]);
row(["---", ...names.map(() => "---:")]);
for (const section of sections) row([section, ...names.map((name) => format(time(name, section)))]);

// Totals compare only the sections that every engine ran.
const shared = sections.filter((section) => names.every((name) => time(name, section) > 0));
const reference = names.includes(baseline) ? baseline : names[0];
console.log(`\nSpeed relative to ${reference}, geometric mean (${shared.length} of ${sections.length} sections ran everywhere)\n`);
const groups = [...new Set(shared.map((section) => section.split("/")[0]))];
row(["Group", ...names]);
row(["---", ...names.map(() => "---:")]);
const speed = (name, list) => geomean(list.map((section) => time(reference, section) / time(name, section))).toFixed(2) + "x";
for (const group of groups) row([group, ...names.map((name) => speed(name, shared.filter((s) => s.startsWith(group + "/"))))]);
row(["**all**", ...names.map((name) => speed(name, shared))]);
if (cycles) {
    const instructions = (name, section) => Math.min(...runs[name].map((run) => run[section]?.instructions ?? NaN));
    const fewer = (name) => geomean(shared.map((s) => instructions(reference, s) / instructions(name, s))).toFixed(2) + "x";
    row(["all, by instructions", ...names.map(fewer)]);
}

for (const section of sections) {
    const sums = new Map();
    for (const name of names) {
        const result = runs[name][0][section];
        if (result?.failed) console.log(`\n${section} failed in ${name}: ${result.failed}`);
        else if (result?.unsupported) console.log(`\n${section} is unsupported in ${name}: ${result.unsupported}`);
        else if (result) sums.set(result.sum, [...(sums.get(result.sum) ?? []), name]);
        if (result?.stable === false) console.log(`\n${section} changes its result between runs in ${name}`);
    }
    if (sums.size > 1) console.log(`\n${section} differs: ${[...sums].map(([sum, who]) => `${who.join(", ")} = ${sum}`).join("; ")}`);
}
if (json) writeFileSync(json, JSON.stringify({ rounds, runs }, null, 1));
