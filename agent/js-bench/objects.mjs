// Measures what one object costs in builds of the js shell and prints two tables:
//   node agent/js-bench/objects.mjs new=.build/release/js before=/path/to/js
//
// Instructions: a loop creates each value and drops it again. The count is that of the whole process,
// less the count of the same loop that stores a number, divided by the number of rounds. Counts belong
// to the process, so a busy machine disturbs them little. The lowest of three runs counts.
//
// Bytes: a script keeps many values in an array while /usr/bin/heap counts what the process has
// allocated. The same script that keeps numbers is subtracted. This includes everything that exists
// for each object, such as slots, elements and the entry in the registry of the realm.
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const created = 200_000, kept = 100_000;
const values = {
    "`{}`": "({})",
    "`{x: 1}`": "({x: 1})",
    "`{a, b, c}`": "({a: i, b: i, c: i})",
    "`[i, i + 1]`": "[i, i + 1]",
    "closure": "() => outer",
    "closure with its own scope": "make(i)",
    "literal with one method": "({m() { return 1; }})",
};
const engines = process.argv.slice(2).map((argument) => {
    const [name, ...path] = argument.split("=");
    return { name, path: path.join("=") };
});
if (!engines.length || engines.some(({ path }) => !path)) {
    console.error("usage: node agent/js-bench/objects.mjs name=/path/to/js ...");
    process.exit(64);
}

const folder = mkdtempSync(join(tmpdir(), "js-objects-"));
let files = 0;
let activeChild = null;
const cleanup = () => {
    if (activeChild && activeChild.exitCode === null && activeChild.signalCode === null) {
        activeChild.kill("SIGKILL");
        activeChild = null;
    }
    rmSync(folder, { recursive: true, force: true });
};
for (const signal of ["SIGINT", "SIGTERM"]) {
    process.on(signal, () => {
        cleanup();
        process.exit(128 + (signal === "SIGINT" ? 2 : 15));
    });
}
function stop(child) {
    if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve();
    return new Promise((resolve) => {
        const killTimer = setTimeout(() => { child.kill("SIGKILL"); }, 500);
        killTimer.unref();
        child.once("close", () => { clearTimeout(killTimer); resolve(); });
        child.stdin?.end();
        child.kill("SIGTERM");
    });
}
function script(source) {
    const file = join(folder, `${files++}.js`);
    writeFileSync(file, source);
    return file;
}

function instructions(engine, value) {
    const file = script(`(function (outer) {
        const make = (value) => () => value;
        let last;
        for (let i = 0; i < ${created}; i++) last = ${value};
        return last;
    })(1);`);
    const counts = [0, 1, 2].map(() => {
        const { stderr, status } = spawnSync("/usr/bin/time", ["-l", engine.path, file], { encoding: "utf8" });
        const count = stderr.match(/(\d+)\s+instructions retired/)?.[1];
        if (status !== 0 || !count) throw new Error(`${engine.name}: ${stderr.slice(0, 400)}`);
        return Number(count);
    });
    return Math.min(...counts);
}

function bytes(engine, value) {
    const file = script(`globalThis.kept = (function (outer) {
        const list = [];
        const make = (value) => () => value;
        for (let i = 0; i < ${kept}; i++) list.push(${value});
        return list;
    })(1);
    print("ready");`);
    return new Promise((resolve, reject) => {
        // The interactive shell keeps the realm alive until its input ends.
        const child = spawn(engine.path, ["-i", file], { stdio: ["pipe", "pipe", "inherit"] });
        activeChild = child;
        let measured = false;
        let out = "";
        child.on("error", (error) => {
            if (activeChild === child) activeChild = null;
            if (!measured) reject(error);
        });
        child.stdout.on("data", (data) => {
            if (measured) return;
            out += data.toString();
            if (!out.includes("ready")) return;
            measured = true;
            const { stdout, stderr } = spawnSync("/usr/bin/heap", [String(child.pid)], {
                encoding: "utf8", maxBuffer: 1 << 28,
            });
            const total = stdout.match(/^All zones: \d+ nodes \((\d+) bytes\)/m)?.[1];
            stop(child).then(() => {
                if (total) resolve(Number(total));
                else reject(new Error(`${engine.name}: ${stderr}`));
            });
        });
        child.on("close", () => {
            if (activeChild === child) activeChild = null;
            if (!measured) reject(new Error(`${engine.name} ended early`));
        });
    });
}

async function table(title, count, measure) {
    console.log(`\n${title}\n\n| Value | ${engines.map(({ name }) => name).join(" | ")} |`);
    console.log(`| --- |${" ---: |".repeat(engines.length)}`);
    const loops = [];
    for (const engine of engines) loops.push(await measure(engine, "i"));
    for (const [name, value] of Object.entries(values)) {
        const cells = [];
        for (const [index, engine] of engines.entries()) {
            cells.push(Math.round((await measure(engine, value) - loops[index]) / count));
        }
        console.log(`| ${name} | ${cells.join(" | ")} |`);
    }
}
try {
    await table("Instructions to create and drop one", created, instructions);
    await table("Bytes that one keeps allocated", kept, bytes);
} finally {
    cleanup();
}
