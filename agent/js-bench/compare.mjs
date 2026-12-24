// Runs language.js on every engine it finds and prints a table: node agent/js-bench/compare.mjs
//
//   --engine name=/path/to/js   add an engine, such as a build of this one (repeatable)
//   --only node,jsc             use only these engines
//   --rounds 3                  runs per engine, interleaved so that load affects all alike
//   --baseline name             show how much faster each engine is than this one
//   --json file                 also write the raw results
//   any other argument          a section or group for language.js, or ms=<n>
//
// LADYBIRD_JS=/path/to/js adds Ladybird. The table holds the best sample of all rounds in microseconds. Engines share the machine with
// other work, which only ever adds time, so the best sample is closest to the cost of the code.
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("language.js", import.meta.url));
const jsc = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc";
const engines = new Map();
const add = (name, command, options = {}) => engines.set(name, { command, ...options });
const found = (command) => command.includes("/") ? existsSync(command) : spawnSync("which", [command]).status === 0;
add("node", ["node"]);
add("node-jitless", ["node", "--jitless", "--no-warnings"]);
add("bun", ["bun"]);
add("jsc", [jsc], { separator: true });
add("jsc-no-jit", [jsc], { separator: true, env: { JSC_useJIT: "0" } });
add("quickjs", ["qjs"]);
// Ladybird's shell passes no arguments to a script, so a script that runs first defines them.
if (process.env.LADYBIRD_JS) add("ladybird", [process.env.LADYBIRD_JS, "-r", "-i"], { prelude: true });

let only = null, rounds = 3, baseline = null, json = null;
const rest = [];
for (let args = process.argv.slice(2), i = 0; i < args.length; i++) {
    if (args[i] === "--engine") {
        const [name, ...path] = args[++i].split("=");
        add(name, [path.join("=")], { separator: true });
    } else if (args[i] === "--only") only = args[++i].split(",");
    else if (args[i] === "--rounds") rounds = Number(args[++i]);
    else if (args[i] === "--baseline") baseline = args[++i];
    else if (args[i] === "--json") json = args[++i];
    else rest.push(args[i]);
}
for (const [name, engine] of engines) {
    if ((only && !only.includes(name)) || !found(engine.command[0])) engines.delete(name);
}

const prelude = join(mkdtempSync(join(tmpdir(), "js-bench-")), "arguments.js");
writeFileSync(prelude, `globalThis.scriptArgs = ${JSON.stringify(rest)};`);

const geomean = (list) => Math.exp(list.reduce((sum, x) => sum + Math.log(x), 0) / list.length);
const runs = Object.fromEntries([...engines.keys()].map((name) => [name, []]));
for (let round = 0; round < rounds; round++) {
    for (const [name, engine] of round % 2 ? [...engines].reverse() : engines) {
        const options = engine.command.slice(1);
        const args = engine.prelude
            ? [...options, prelude, script]
            : [...options, script, ...(engine.separator && rest.length ? ["--"] : []), ...rest];
        const result = spawnSync(engine.command[0], args, {
            env: { ...process.env, ...engine.env }, encoding: "utf8", maxBuffer: 1 << 26,
        });
        const line = result.stdout?.split("\n").find((text) => text.startsWith("{"));
        if (!line) { console.error(`${name}: ${(result.stderr || result.stdout || result.signal || "no output").slice(0, 400)}`); continue; }
        runs[name].push(JSON.parse(line));
    }
}
const names = Object.keys(runs).filter((name) => runs[name].length);
const sections = [...new Set(names.flatMap((name) => Object.keys(runs[name][0])))];
const time = (name, section) => {
    const values = runs[name].map((run) => run[section]?.best).filter((x) => x !== undefined);
    return values.length ? Math.min(...values) : undefined;
};
const format = (value) => value === undefined ? "-" : value < 10 ? value.toFixed(2) : value < 100 ? value.toFixed(1) : value.toFixed(0);
const row = (cells) => console.log(`| ${cells.join(" | ")} |`);
row(["Section (µs)", ...names]);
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
