#!/usr/bin/env node
// Measures Web Audio, video playback, and WebRTC performance in this browser next to Chrome.
//
//   node agent/media-bench/run.mjs [options]
//
// Options:
//   --browser <path>         Browser executable (default: .build/release/Browser)
//   --chrome <path>          Chrome executable (default: /Applications/Google Chrome.app/Contents/MacOS/Google Chrome)
//   --only browser|chrome    Measure only one browser
//   --section audio|video|rtc|all   Subset to run (default: all; repeatable via comma)
//   --rounds <n>             Measured rounds per workload (default: 3)
//   --json <path>            Write full JSON results
//   --keep-media             Keep generated synthetic inputs under agent/output/media-bench/
//
// All media inputs are generated dynamically in agent/output/media-bench/ (gitignored)
// and in-page with deterministic seeded PRNGs. Nothing external or site-specific is committed.

import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "../..");
function resolveDefaultBrowser() {
    const local = join(root, ".build/release/Browser");
    if (existsSync(local)) return local;
    const probe = spawnSync("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], {
        cwd: root,
        encoding: "utf8",
    });
    if (probe.status === 0) {
        const shared = join(dirname(probe.stdout.trim()), ".build/release/Browser");
        if (existsSync(shared)) return shared;
    }
    return local;
}

const defaultBrowser = resolveDefaultBrowser();
const defaultChrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const workDir = join(root, "agent/output/media-bench");

const { values: opts } = parseArgs({
    options: {
        browser: { type: "string", default: defaultBrowser },
        chrome: { type: "string", default: defaultChrome },
        only: { type: "string" },
        section: { type: "string", default: "all" },
        rounds: { type: "string", default: "3" },
        json: { type: "string" },
        "keep-media": { type: "boolean", default: false },
    },
});

const rounds = Math.max(1, Number.parseInt(opts.rounds, 10) || 3);
const browsers = ["browser", "chrome"].filter((b) => !opts.only || opts.only === b);
const wantedSections = new Set(
    opts.section === "all"
        ? ["audio", "video", "rtc"]
        : opts.section.split(",").map((s) => s.trim()).filter(Boolean)
);

if (!browsers.length) throw new Error(`Invalid --only value: ${opts.only}`);

// MARK: Process-tree CPU & RSS sampler (macOS libproc)

function startCpuSampler() {
    const script = `
import ctypes, json, subprocess, sys

lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")

class MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]

tb = MachTimebaseInfo()
lib.mach_timebase_info(ctypes.byref(tb))
scale = (tb.numer / tb.denom) / 1e6  # ns -> ms

class ProcTaskInfo(ctypes.Structure):
    _fields_ = [
        ("pti_virtual_size", ctypes.c_uint64),
        ("pti_resident_size", ctypes.c_uint64),
        ("pti_total_user", ctypes.c_uint64),
        ("pti_total_system", ctypes.c_uint64),
        ("pti_threads_user", ctypes.c_uint64),
        ("pti_threads_system", ctypes.c_uint64),
        ("pti_policy", ctypes.c_int32),
        ("pti_faults", ctypes.c_int32),
        ("pti_pageins", ctypes.c_int32),
        ("pti_cow_faults", ctypes.c_int32),
        ("pti_messages_sent", ctypes.c_int32),
        ("pti_messages_received", ctypes.c_int32),
        ("pti_syscalls_mach", ctypes.c_int32),
        ("pti_syscalls_unix", ctypes.c_int32),
        ("pti_csw", ctypes.c_int32),
        ("pti_threadnum", ctypes.c_int32),
        ("pti_numrunning", ctypes.c_int32),
        ("pti_priority", ctypes.c_int32),
    ]

ti_size = ctypes.sizeof(ProcTaskInfo)

def tree_pids(root_pid):
    out = subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True)
    children = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2:
            p, pp = int(parts[0]), int(parts[1])
            children.setdefault(pp, []).append(p)
    seen = set()
    stack = [root_pid]
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        stack.extend(children.get(cur, ()))
    return seen

def sample(root_pid):
    ti = ProcTaskInfo()
    cpu_ms = 0.0
    rss_bytes = 0
    count = 0
    for pid in tree_pids(root_pid):
        r = lib.proc_pidinfo(pid, 4, 0, ctypes.byref(ti), ti_size)
        if r == ti_size:
            cpu_ms += (ti.pti_total_user + ti.pti_total_system) * scale
            rss_bytes += ti.pti_resident_size
            count += 1
    return {"cpuMs": round(cpu_ms, 3), "rssMB": round(rss_bytes / 1048576, 2), "procs": count}

for line in sys.stdin:
    pid = int(line.strip())
    print(json.dumps(sample(pid)), flush=True)
`;
    const proc = spawn("python3", ["-u", "-c", script], { stdio: ["pipe", "pipe", "pipe"] });
    const rl = createInterface({ input: proc.stdout });
    const queue = [];
    rl.on("line", (line) => {
        const next = queue.shift();
        if (next) next.resolve(JSON.parse(line));
    });
    proc.on("exit", (code) => {
        while (queue.length) queue.shift().reject(new Error(`CPU sampler exited (${code})`));
    });
    return {
        sample(pid) {
            return new Promise((resolve, reject) => {
                queue.push({ resolve, reject });
                proc.stdin.write(`${pid}\n`);
            });
        },
        close() {
            proc.stdin.end();
            proc.kill("SIGKILL");
        },
    };
}

// MARK: Synthetic media generation

function ffmpegFailure(step, result) {
    if (result.error?.code === "ENOENT") return "ffmpeg not found in PATH";
    const detail = result.error?.message || result.stderr?.trim() || result.stdout?.trim();
    const status = result.signal ?? `exit ${result.status}`;
    return `ffmpeg ${step} failed (${status})${detail ? ": " + detail : ""}`;
}

function generateSyntheticVideo() {
    const outPath = join(workDir, "synthetic-640x360.mp4");
    const probe = spawnSync("ffmpeg", ["-version"], { encoding: "utf8" });
    if (probe.status !== 0) {
        return { path: null, reason: ffmpegFailure("version probe", probe) };
    }
    const args = [
        "-y",
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=6",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
        "-c:v", "libx264", "-profile:v", "baseline", "-level", "3.0",
        "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30",
        "-movflags", "+faststart",
        "-c:a", "aac", "-b:a", "64k",
        "-shortest",
        outPath,
    ];
    mkdirSync(workDir, { recursive: true });
    const res = spawnSync("ffmpeg", args, { encoding: "utf8" });
    if (res.status !== 0) {
        return { path: null, reason: ffmpegFailure("encoding", res) };
    }
    return { path: outPath, bytes: readFileSync(outPath) };
}

// MARK: Local HTTP server (synthetic neutral pages + range-capable video)

function buildCardsHtml() {
    const cards = [];
    for (let i = 0; i < 40; i++) {
        const hue = (i * 37) % 360;
        cards.push(
            `<section class="card" style="background:linear-gradient(135deg,hsl(${hue},35%,94%),hsl(${(hue + 25) % 360},35%,88%))">` +
            `<h3>Synthetic panel ${i + 1}</h3>` +
            `<p>Neutral layout content block used to exercise compositing and scrolling alongside inline video playback.</p>` +
            `</section>`
        );
    }
    return cards.join("\n");
}

function startServer(videoBytes) {
    const blankHtml = `<!doctype html><html><head><meta charset="utf-8"><title>Media Bench</title></head><body><button id="go" style="position:fixed;left:0;top:0;width:240px;height:120px">Start</button></body></html>`;
    const videoHtml = `<!doctype html><html><head><meta charset="utf-8"><title>Video Bench</title>
<style>
  body { margin: 0; font-family: system-ui, sans-serif; background: #f4f5f7; }
  .stage { position: sticky; top: 0; z-index: 2; padding: 12px; background: rgba(255,255,255,0.92); border-bottom: 1px solid #d0d5dd; }
  video { display: block; width: 640px; height: 360px; background: #000; border-radius: 6px; }
  .grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; padding: 16px; }
  .card { padding: 20px; border-radius: 8px; border: 1px solid rgba(0,0,0,0.08); min-height: 110px; }
  canvas { display: block; margin: 16px; border: 1px solid #ccc; }
</style></head><body>
<div class="stage">
  <video id="v" muted playsinline preload="auto" src="/synthetic.mp4" width="640" height="360"></video>
</div>
<div class="grid">${buildCardsHtml()}</div>
</body></html>`;
    const rtcHtml = `<!doctype html><html><head><meta charset="utf-8"><title>RTC Bench</title></head><body>
<canvas id="c" width="320" height="240"></canvas>
<video id="rv" muted playsinline autoplay width="320" height="240"></video>
</body></html>`;

    const server = createServer((req, res) => {
        const url = new URL(req.url, "http://127.0.0.1");
        if (url.pathname === "/synthetic.mp4" && videoBytes) {
            const range = req.headers.range;
            if (range) {
                const [, s, e] = range.match(/bytes=(\d*)-(\d*)/) || [];
                const start = s ? Number(s) : 0;
                const end = e ? Math.min(Number(e), videoBytes.length - 1) : videoBytes.length - 1;
                if (start > end || start >= videoBytes.length) {
                    res.writeHead(416, { "content-range": `bytes */${videoBytes.length}` });
                    res.end();
                    return;
                }
                res.writeHead(206, {
                    "content-type": "video/mp4",
                    "accept-ranges": "bytes",
                    "content-range": `bytes ${start}-${end}/${videoBytes.length}`,
                    "content-length": end - start + 1,
                    "cache-control": "no-store",
                });
                res.end(videoBytes.subarray(start, end + 1));
                return;
            }
            res.writeHead(200, {
                "content-type": "video/mp4",
                "accept-ranges": "bytes",
                "content-length": videoBytes.length,
                "cache-control": "no-store",
            });
            res.end(videoBytes);
            return;
        }
        const body = url.pathname === "/video" ? videoHtml : url.pathname === "/rtc" ? rtcHtml : blankHtml;
        res.writeHead(200, {
            "content-type": "text/html; charset=utf-8",
            "cache-control": "no-store",
        });
        res.end(body);
    });
    return new Promise((resolve) => {
        server.listen(0, "127.0.0.1", () => resolve({ server, origin: `http://127.0.0.1:${server.address().port}` }));
    });
}

// MARK: CDP client wrapper

async function launchBrowser(name) {
    const profileDir = mkdtempSync(join(tmpdir(), `media-bench-${name}-`));
    const bin = name === "chrome" ? opts.chrome : opts.browser;
    if (!existsSync(bin)) throw new Error(`Executable not found for ${name}: ${bin}`);
    const args = name === "chrome"
        ? [
            "--headless=new",
            `--user-data-dir=${profileDir}`,
            "--window-size=1280,900",
            "--no-first-run",
            "--no-default-browser-check",
            "--use-mock-keychain",
            "--disable-background-networking",
            "--disable-component-update",
            "--disable-sync",
            "--disable-extensions",
            "--autoplay-policy=no-user-gesture-required",
            "--remote-debugging-port=0",
            "about:blank",
        ]
        : [
            "--headless",
            "--window-size=1280,900",
            "--remote-debugging-port=0",
        ];
    const child = spawn(bin, args, { stdio: ["ignore", "ignore", "pipe"] });
    let stderr = "";
    const wsUrl = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`${name} startup timeout: ${stderr}`)), 15000);
        child.stderr.on("data", (chunk) => {
            stderr += chunk.toString();
            const match = stderr.match(/DevTools listening on (ws:\S+)/);
            if (match) {
                clearTimeout(timer);
                resolve(match[1]);
            }
        });
        child.on("error", (err) => { clearTimeout(timer); reject(err); });
        child.on("exit", (code) => { clearTimeout(timer); reject(new Error(`${name} exited early (${code}): ${stderr}`)); });
    });
    const ws = new WebSocket(wsUrl);
    await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; });
    let seq = 0;
    const pending = new Map();
    ws.onmessage = ({ data }) => {
        const msg = JSON.parse(data);
        if (msg.id && pending.has(msg.id)) {
            const entry = pending.get(msg.id);
            clearTimeout(entry.timer);
            pending.delete(msg.id);
            if (msg.error) entry.reject(new Error(`${entry.method}: ${JSON.stringify(msg.error)}`));
            else entry.resolve(msg.result);
        }
    };
    const call = (method, params = {}, sessionId, timeoutMs = 45000) => new Promise((resolve, reject) => {
        const id = ++seq;
        const timer = setTimeout(() => {
            pending.delete(id);
            reject(new Error(`CDP timeout after ${timeoutMs}ms: ${method}`));
        }, timeoutMs);
        pending.set(id, { method, resolve, reject, timer });
        ws.send(JSON.stringify({ id, method, params, sessionId }));
    });
    const versionInfo = await call("Browser.getVersion").catch(() => ({}));
    return {
        name,
        pid: child.pid,
        version: versionInfo.product ?? "unknown",
        call,
        async openPage(url) {
            const { targetId } = await call("Target.createTarget", { url });
            const { sessionId } = await call("Target.attachToTarget", { targetId, flatten: true });
            await call("Page.enable", {}, sessionId);
            await call("Runtime.enable", {}, sessionId);
            await call("Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false }, sessionId).catch(() => {});
            await new Promise((r) => setTimeout(r, 400));
            return { targetId, sessionId };
        },
        async closePage(targetId) {
            await call("Target.closeTarget", { targetId }).catch(() => {});
        },
        async eval(sessionId, expression, timeoutMs = 45000) {
            const res = await call("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, sessionId, timeoutMs);
            if (res.exceptionDetails) {
                throw new Error(res.exceptionDetails.exception?.description ?? res.exceptionDetails.text ?? "JS exception");
            }
            return res.result?.value;
        },
        async click(sessionId, x, y) {
            await call("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", clickCount: 1 }, sessionId);
            await call("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", clickCount: 1 }, sessionId);
        },
        async close() {
            ws.close();
            if (child.exitCode === null && child.signalCode === null) {
                const exited = new Promise((r) => child.once("exit", r));
                // Let Chrome shut down its profile writers before removing their files.
                child.kill(name === "chrome" ? "SIGTERM" : "SIGKILL");
                const fallback = setTimeout(() => child.kill("SIGKILL"), 5000);
                await exited;
                clearTimeout(fallback);
            }
            try {
                rmSync(profileDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
            } catch (error) {
                console.error(`WARNING: could not remove ${profileDir}: ${error.message}`);
            }
        },
    };
}

// MARK: Helpers

const median = (values) => {
    const nums = values.filter((v) => typeof v === "number" && Number.isFinite(v)).toSorted((a, b) => a - b);
    if (!nums.length) return null;
    const mid = nums.length >> 1;
    return nums.length % 2 ? nums[mid] : (nums[mid - 1] + nums[mid]) / 2;
};

async function measureCpu(sampler, pid, fn) {
    const before = await sampler.sample(pid);
    const t0 = performance.now();
    const value = await fn();
    const wallMs = performance.now() - t0;
    const after = await sampler.sample(pid);
    return {
        value,
        wallMs: +wallMs.toFixed(2),
        cpuMs: +Math.max(0, after.cpuMs - before.cpuMs).toFixed(2),
        rssMB: after.rssMB,
        procs: after.procs,
    };
}

// MARK: Workloads

function offlineAudioExpr(durationSec, withConvolver, irSec) {
    return `(async () => {
        const sr = 48000;
        const len = sr * ${durationSec};
        const ctx = new OfflineAudioContext(2, len, sr);
        const osc1 = ctx.createOscillator();
        osc1.type = "sawtooth";
        osc1.frequency.value = 110;
        const osc2 = ctx.createOscillator();
        osc2.type = "sine";
        osc2.frequency.value = 220;
        osc2.detune.value = 7;
        const mix = ctx.createGain();
        mix.gain.value = 0.25;
        const flt = ctx.createBiquadFilter();
        flt.type = "lowpass";
        flt.Q.value = 2.0;
        flt.frequency.setValueAtTime(400, 0);
        flt.frequency.linearRampToValueAtTime(3200, ${durationSec});
        const an = ctx.createAnalyser();
        an.fftSize = 2048;

        osc1.connect(mix);
        osc2.connect(mix);
        mix.connect(flt);
        if (${withConvolver}) {
            const conv = ctx.createConvolver();
            const irLen = Math.round(sr * ${irSec});
            const ir = ctx.createBuffer(2, irLen, sr);
            let seed = 0x12345678;
            const rand = () => {
                seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
                return (seed / 0xffffffff) * 2 - 1;
            };
            for (let c = 0; c < 2; c++) {
                const data = ir.getChannelData(c);
                for (let i = 0; i < irLen; i++) {
                    data[i] = rand() * Math.exp(-i / (irLen * 0.25));
                }
            }
            conv.buffer = ir;
            flt.connect(conv);
            conv.connect(an);
        } else {
            flt.connect(an);
        }
        an.connect(ctx.destination);
        osc1.start(0);
        osc2.start(0);
        const t0 = performance.now();
        const rendered = await ctx.startRendering();
        const renderMs = performance.now() - t0;
        const ch0 = rendered.getChannelData(0);
        let peak = 0;
        for (let i = 0; i < ch0.length; i += 64) {
            const a = Math.abs(ch0[i]);
            if (a > peak) peak = a;
        }
        return {
            renderMs: +renderMs.toFixed(2),
            rtf: +((${durationSec} * 1000) / Math.max(renderMs, 0.01)).toFixed(2),
            length: rendered.length,
            peak: +peak.toFixed(4),
        };
    })()`;
}

const liveAudioBusyExpr = `(async () => {
    const ctx = new AudioContext();
    const osc = ctx.createOscillator();
    osc.type = "sawtooth";
    osc.frequency.value = 180;
    const flt = ctx.createBiquadFilter();
    flt.type = "lowpass";
    flt.frequency.value = 1200;
    const gain = ctx.createGain();
    gain.gain.value = 0.0; // silent playback so speakers are quiet
    const an = ctx.createAnalyser();
    an.fftSize = 2048;
    const bins = new Uint8Array(an.frequencyBinCount);
    osc.connect(flt);
    flt.connect(gain);
    gain.connect(an);
    an.connect(ctx.destination);
    osc.start();
    await Promise.race([ctx.resume(), new Promise((r) => setTimeout(r, 1000))]);
    if (ctx.state !== "running") {
        await Promise.race([ctx.close(), new Promise((r) => setTimeout(r, 500))]);
        return { state: ctx.state, skipped: true };
    }
    const targetMs = 16;
    const durationMs = 3000;
    const t0Wall = performance.now();
    const t0Audio = ctx.currentTime;
    let prev = t0Wall;
    const deltas = [];
    let missed = 0;
    let analyserReads = 0;
    let sink = 0;
    let tick = 0;
    await new Promise((resolve) => {
        const id = setInterval(() => {
            const now = performance.now();
            const dt = now - prev;
            prev = now;
            deltas.push(dt);
            if (dt > targetMs * 1.5) missed++;
            // Busy JS burst every 3rd tick (~12 ms synchronous work)
            if (tick % 3 === 0) {
                const spinEnd = performance.now() + 12;
                let x = tick;
                while (performance.now() < spinEnd) {
                    x = (Math.imul(x, 1103515245) + 12345) >>> 0;
                }
                sink ^= x;
            }
            an.getByteFrequencyData(bins);
            analyserReads++;
            tick++;
            if (now - t0Wall >= durationMs) {
                clearInterval(id);
                resolve();
            }
        }, targetMs);
    });
    const wallSec = (performance.now() - t0Wall) / 1000;
    const audioSec = ctx.currentTime - t0Audio;
    const driftMs = (wallSec - audioSec) * 1000;
    const sorted = deltas.slice().sort((a, b) => a - b);
    const p50 = sorted[Math.floor(sorted.length * 0.5)] ?? 0;
    const p95 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))] ?? 0;
    const maxDt = sorted[sorted.length - 1] ?? 0;
    await Promise.race([ctx.close(), new Promise((r) => setTimeout(r, 500))]);
    return {
        state: "running",
        wallMs: +(wallSec * 1000).toFixed(1),
        audioMs: +(audioSec * 1000).toFixed(1),
        driftMs: +driftMs.toFixed(1),
        ticks: deltas.length,
        missed,
        jitterP50Ms: +Math.max(0, p50 - targetMs).toFixed(2),
        jitterP95Ms: +Math.max(0, p95 - targetMs).toFixed(2),
        maxDeltaMs: +maxDt.toFixed(2),
        analyserReads,
        sink,
    };
})()`;

const videoPlaybackExpr = (withScroll) => `(async () => {
    const v = document.getElementById("v");
    v.pause();
    v.currentTime = 0;
    await new Promise((res) => {
        const done = () => res();
        if (v.readyState >= 3 && Math.abs(v.currentTime) < 0.05) return res();
        v.addEventListener("seeked", done, { once: true });
        setTimeout(done, 1500);
    });
    const q0 = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : { totalVideoFrames: 0, droppedVideoFrames: 0 };
    let rvfcCount = 0;
    let rafCount = 0;
    let stopped = false;
    const onFrame = () => {
        rvfcCount++;
        if (!stopped && v.requestVideoFrameCallback) v.requestVideoFrameCallback(onFrame);
    };
    if (v.requestVideoFrameCallback) v.requestVideoFrameCallback(onFrame);
    let scrollDir = 1;
    let scrollY = 0;
    const onRaf = () => {
        rafCount++;
        if (${withScroll}) {
            scrollY += scrollDir * 14;
            if (scrollY > 1400) scrollDir = -1;
            if (scrollY < 0) scrollDir = 1;
            window.scrollTo(0, scrollY);
        }
        if (!stopped) requestAnimationFrame(onRaf);
    };
    requestAnimationFrame(onRaf);
    const t0 = performance.now();
    const ct0 = v.currentTime;
    await v.play();
    await new Promise((r) => setTimeout(r, 3000));
    stopped = true;
    const wallMs = performance.now() - t0;
    const ctDelta = v.currentTime - ct0;
    const q1 = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : { totalVideoFrames: 0, droppedVideoFrames: 0 };
    v.pause();
    window.scrollTo(0, 0);
    const total = q1.totalVideoFrames - q0.totalVideoFrames;
    const dropped = q1.droppedVideoFrames - q0.droppedVideoFrames;
    return {
        wallMs: +wallMs.toFixed(1),
        currentTimeDelta: +ctDelta.toFixed(3),
        totalFrames: total,
        droppedFrames: dropped,
        droppedPct: total > 0 ? +((dropped / total) * 100).toFixed(2) : null,
        rvfcCount,
        rvfcFps: +(rvfcCount / (wallMs / 1000)).toFixed(1),
        rafCount,
        rafFps: +(rafCount / (wallMs / 1000)).toFixed(1),
        videoWidth: v.videoWidth,
    };
})()`;

const videoSeekExpr = `(async () => {
    const v = document.getElementById("v");
    v.pause();
    if (v.readyState < 2) {
        await new Promise((res) => { v.addEventListener("loadeddata", res, { once: true }); setTimeout(res, 2000); });
    }
    const targets = [0.5, 2.3, 4.7, 1.2, 3.8, 5.1, 0.8, 2.9, 4.1, 1.6];
    const times = [];
    for (const target of targets) {
        const clamped = Math.min(target, Math.max(0.1, (v.duration || 6) - 0.2));
        const t0 = performance.now();
        const ok = await new Promise((res) => {
            const timer = setTimeout(() => res(false), 3000);
            v.addEventListener("seeked", () => { clearTimeout(timer); res(true); }, { once: true });
            v.currentTime = clamped;
        });
        if (ok) times.push(+(performance.now() - t0).toFixed(2));
    }
    const sorted = times.slice().sort((a, b) => a - b);
    const mid = sorted.length >> 1;
    const p50 = sorted.length % 2 ? sorted[mid] : ((sorted[mid - 1] ?? 0) + (sorted[mid] ?? 0)) / 2;
    const p95 = sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * 0.95) - 1)] ?? null;
    const max = sorted[sorted.length - 1] ?? null;
    return { count: times.length, p50Ms: +p50.toFixed(2), p95Ms: p95, maxMs: max, times };
})()`;

const rtcLatencyExpr = `(async () => {
    const a = new RTCPeerConnection();
    const b = new RTCPeerConnection();
    a.onicecandidate = (e) => b.addIceCandidate(e.candidate).catch(() => {});
    b.onicecandidate = (e) => a.addIceCandidate(e.candidate).catch(() => {});
    const tConnect0 = performance.now();
    const dcA = a.createDataChannel("ping");
    let dcB = null;
    const opened = new Promise((res, rej) => {
        const timer = setTimeout(() => rej(new Error("dc open timeout")), 5000);
        dcA.onopen = () => { clearTimeout(timer); res(); };
    });
    const pingCount = 200;
    const rtts = [];
    let pendingStart = 0;
    let doneResolve;
    const done = new Promise((res) => { doneResolve = res; });
    const payload = new Uint8Array(64);
    b.ondatachannel = (e) => {
        dcB = e.channel;
        dcB.onmessage = (ev) => dcB.send(ev.data);
    };
    dcA.onmessage = () => {
        rtts.push(performance.now() - pendingStart);
        if (rtts.length >= pingCount) return doneResolve();
        pendingStart = performance.now();
        dcA.send(payload);
    };
    const offer = await a.createOffer();
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(offer);
    const ans = await b.createAnswer();
    await b.setLocalDescription(ans);
    await a.setRemoteDescription(ans);
    await opened;
    const connectMs = performance.now() - tConnect0;
    pendingStart = performance.now();
    dcA.send(payload);
    await Promise.race([done, new Promise((r) => setTimeout(r, 10000))]);
    a.close();
    b.close();
    const sorted = rtts.slice().sort((x, y) => x - y);
    const mid = sorted.length >> 1;
    const p50 = sorted.length % 2 ? sorted[mid] : ((sorted[mid - 1] ?? 0) + (sorted[mid] ?? 0)) / 2;
    const p95 = sorted[Math.min(sorted.length - 1, Math.ceil(sorted.length * 0.95) - 1)] ?? null;
    return {
        connectMs: +connectMs.toFixed(2),
        count: rtts.length,
        rttP50Ms: +p50.toFixed(3),
        rttP95Ms: p95 === null ? null : +p95.toFixed(3),
        rttMaxMs: sorted.length ? +sorted[sorted.length - 1].toFixed(3) : null,
    };
})()`;

const rtcThroughputExpr = `(async () => {
    const a = new RTCPeerConnection();
    const b = new RTCPeerConnection();
    a.onicecandidate = (e) => b.addIceCandidate(e.candidate).catch(() => {});
    b.onicecandidate = (e) => a.addIceCandidate(e.candidate).catch(() => {});
    const dcA = a.createDataChannel("bulk");
    dcA.binaryType = "arraybuffer";
    dcA.bufferedAmountLowThreshold = 256 * 1024;
    const totalBytes = 4 * 1024 * 1024;
    const chunkSize = 16 * 1024;
    const chunk = new Uint8Array(chunkSize);
    for (let i = 0; i < chunkSize; i++) chunk[i] = i & 0xff;
    let recvBytes = 0;
    let recvDone;
    const finished = new Promise((r) => { recvDone = r; });
    b.ondatachannel = (e) => {
        e.channel.binaryType = "arraybuffer";
        e.channel.onmessage = (ev) => {
            recvBytes += ev.data.byteLength ?? ev.data.length ?? 0;
            if (recvBytes >= totalBytes) recvDone();
        };
    };
    const opened = new Promise((res, rej) => {
        const timer = setTimeout(() => rej(new Error("dc open timeout")), 5000);
        dcA.onopen = () => { clearTimeout(timer); res(); };
    });
    const offer = await a.createOffer();
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(offer);
    const ans = await b.createAnswer();
    await b.setLocalDescription(ans);
    await a.setRemoteDescription(ans);
    await opened;
    const t0 = performance.now();
    let sent = 0;
    let stopped = false;
    let pumpTimer = null;
    const pump = () => {
        if (stopped) return;
        while (sent < totalBytes && dcA.bufferedAmount < 1024 * 1024) {
            dcA.send(chunk);
            sent += chunkSize;
        }
        if (sent < totalBytes) {
            pumpTimer = setTimeout(pump, 1);
        }
    };
    dcA.onbufferedamountlow = pump;
    pump();
    await Promise.race([finished, new Promise((r) => setTimeout(r, 15000))]);
    stopped = true;
    if (pumpTimer !== null) clearTimeout(pumpTimer);
    dcA.onbufferedamountlow = null;
    const elapsedMs = performance.now() - t0;
    a.close();
    b.close();
    const mbps = (recvBytes / (1024 * 1024)) / (elapsedMs / 1000);
    return {
        sentBytes: sent,
        recvBytes,
        elapsedMs: +elapsedMs.toFixed(1),
        throughputMBs: +mbps.toFixed(2),
    };
})()`;

const rtcVideoCallExpr = `(async () => {
    const c = document.getElementById("c");
    const ctx = c.getContext("2d");
    const rv = document.getElementById("rv");
    let frame = 0;
    const draw = () => {
        ctx.fillStyle = frame % 2 ? "#1e5aa8" : "#b8441e";
        ctx.fillRect(0, 0, c.width, c.height);
        ctx.fillStyle = "#ffffff";
        ctx.fillRect((frame * 9) % (c.width - 40), 90, 40, 40);
        frame++;
    };
    draw();
    const iv = setInterval(draw, 33);
    const stream = c.captureStream(30);
    const track = stream.getVideoTracks()[0];
    const a = new RTCPeerConnection();
    const b = new RTCPeerConnection();
    a.onicecandidate = (e) => b.addIceCandidate(e.candidate).catch(() => {});
    b.onicecandidate = (e) => a.addIceCandidate(e.candidate).catch(() => {});
    let gotTrack = false;
    b.ontrack = (e) => {
        gotTrack = true;
        rv.srcObject = e.streams[0] || new MediaStream([e.track]);
        rv.play?.().catch(() => {});
    };
    a.addTrack(track, stream);
    const offer = await a.createOffer();
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(offer);
    const ans = await b.createAnswer();
    await b.setLocalDescription(ans);
    await a.setRemoteDescription(ans);
    await new Promise((r) => setTimeout(r, 2000));
    clearInterval(iv);
    let framesEncoded = 0, framesSent = 0, framesDecoded = 0, framesReceived = 0, bytesReceived = 0;
    if (a.getStats) {
        const s = await Promise.race([a.getStats(), new Promise((r) => setTimeout(() => r(null), 1000))]);
        s?.forEach?.((x) => { if (x.type === "outbound-rtp" && x.kind === "video") { framesEncoded += x.framesEncoded ?? 0; framesSent += x.framesSent ?? 0; } });
    }
    if (b.getStats) {
        const s = await Promise.race([b.getStats(), new Promise((r) => setTimeout(() => r(null), 1000))]);
        s?.forEach?.((x) => { if (x.type === "inbound-rtp" && x.kind === "video") { framesDecoded += x.framesDecoded ?? 0; framesReceived += x.framesReceived ?? 0; bytesReceived += x.bytesReceived ?? 0; } });
    }
    const q = rv.getVideoPlaybackQuality ? rv.getVideoPlaybackQuality() : { totalVideoFrames: 0, droppedVideoFrames: 0 };
    const out = {
        connState: a.connectionState + "/" + b.connectionState,
        gotTrack,
        drawFrames: frame,
        framesEncoded,
        framesSent,
        framesReceived,
        framesDecoded,
        bytesReceived,
        remoteWidth: rv.videoWidth,
        remoteTotalFrames: q.totalVideoFrames,
        remoteDroppedFrames: q.droppedVideoFrames,
        remoteCurrentTime: +rv.currentTime.toFixed(3),
    };
    track.stop();
    a.close();
    b.close();
    return out;
})()`;

// MARK: Suite runner

async function runSuite() {
    let videoInfo = { path: null, reason: "section skipped" };
    if (wantedSections.has("video")) {
        console.error("Generating synthetic 640x360@30fps H.264/AAC MP4 with ffmpeg...");
        videoInfo = generateSyntheticVideo();
        if (!videoInfo.path && opts.section !== "all") throw new Error(videoInfo.reason);
        if (!videoInfo.path) console.error(`SKIP video: ${videoInfo.reason}`);
        else console.error(`Generated ${videoInfo.path} (${(videoInfo.bytes.length / 1024).toFixed(1)} KiB)`);
    }
    const { server, origin } = await startServer(videoInfo.bytes ?? null);
    const sampler = startCpuSampler();
    const results = {
        meta: {
            timestamp: new Date().toISOString(),
            rounds,
            browsers: {},
            videoInput: videoInfo.path
                ? { generated: true, sizeBytes: videoInfo.bytes.length, spec: "640x360 @ 30fps, 6s H.264 baseline + 440Hz AAC 48kHz, GOP=30" }
                : { generated: false, reason: videoInfo.reason },
        },
        workloads: {},
    };

    const record = (id, browser, sample) => {
        results.workloads[id] ??= {};
        results.workloads[id][browser] ??= [];
        results.workloads[id][browser].push(sample);
    };

    const instances = {};
    try {
        for (const name of browsers) {
            instances[name] = await launchBrowser(name);
            results.meta.browsers[name] = instances[name].version;
            console.error(`Started ${name}: ${instances[name].version} (pid ${instances[name].pid})`);
        }

        const runWorkload = async (id, path, fn, { clickFirst = false, warmup = false } = {}) => {
            for (let r = 0; r < rounds + (warmup ? 1 : 0); r++) {
                const isWarmup = warmup && r === 0;
                const order = r % 2 ? browsers.toReversed() : browsers;
                for (const name of order) {
                    const inst = instances[name];
                    const page = await inst.openPage(origin + path);
                    try {
                        if (clickFirst) await inst.click(page.sessionId, 60, 60);
                        const measured = await fn(inst, page.sessionId);
                        if (!isWarmup) record(id, name, measured);
                    } catch (err) {
                        if (!isWarmup) record(id, name, { error: err.message });
                        console.error(`FAIL ${name} ${id} (round ${r}): ${err.message}`);
                    } finally {
                        await inst.closePage(page.targetId);
                    }
                }
            }
        };

        if (wantedSections.has("audio")) {
            console.error("Running audio/offline-60s (with 1.0s convolver IR)...");
            await runWorkload("audio/offline-60s", "/", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, offlineAudioExpr(60, true, 1.0), 60000)),
                { warmup: true }
            );
            console.error("Running audio/offline-60s-no-conv...");
            await runWorkload("audio/offline-60s-no-conv", "/", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, offlineAudioExpr(60, false, 0), 60000))
            );
            console.error("Running audio/live-busy...");
            await runWorkload("audio/live-busy", "/", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, liveAudioBusyExpr, 20000)),
                { clickFirst: true }
            );
        }

        if (wantedSections.has("video") && videoInfo.bytes) {
            console.error("Running video/playback-inline...");
            await runWorkload("video/playback-inline", "/video", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, videoPlaybackExpr(false), 20000)),
                { warmup: true }
            );
            console.error("Running video/playback-scrolling...");
            await runWorkload("video/playback-scrolling", "/video", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, videoPlaybackExpr(true), 20000))
            );
            console.error("Running video/seek...");
            await runWorkload("video/seek", "/video", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, videoSeekExpr, 25000))
            );
        }

        if (wantedSections.has("rtc")) {
            console.error("Running rtc/datachannel-latency...");
            await runWorkload("rtc/datachannel-latency", "/rtc", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, rtcLatencyExpr, 25000)),
                { warmup: true }
            );
            console.error("Running rtc/datachannel-throughput...");
            await runWorkload("rtc/datachannel-throughput", "/rtc", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, rtcThroughputExpr, 30000))
            );
            console.error("Running rtc/video-call-local...");
            await runWorkload("rtc/video-call-local", "/rtc", (inst, sid) =>
                measureCpu(sampler, inst.pid, () => inst.eval(sid, rtcVideoCallExpr, 20000))
            );
        }
    } finally {
        for (const inst of Object.values(instances)) await inst.close();
        server.closeAllConnections();
        server.close();
        sampler.close();
        if (!opts["keep-media"] && existsSync(workDir)) {
            rmSync(workDir, { recursive: true, force: true });
        }
    }

    printSummary(results);
    if (opts.json) {
        mkdirSync(dirname(opts.json), { recursive: true });
        writeFileSync(opts.json, JSON.stringify(results, null, 2));
        console.error(`Wrote JSON report to ${opts.json}`);
    }
}

function summarizeMetric(samples, getter) {
    const ok = (samples ?? []).filter((s) => !s.error);
    if (!ok.length) return null;
    return median(ok.map(getter));
}

function fmt(val, unit = "", digits = 1) {
    if (val === null || val === undefined || !Number.isFinite(val)) return "–";
    return `${val.toFixed(digits)}${unit}`;
}

function ratioStr(b, c, lowerIsBetter = true) {
    if (b === null || c === null || !Number.isFinite(b) || !Number.isFinite(c) || c === 0) return "–";
    if (!lowerIsBetter && b === 0) return c > 0 ? "– ⚠" : "–";
    const r = lowerIsBetter ? b / c : c / b;
    return `${r.toFixed(2)}×${r > 2.0 ? " ⚠" : ""}`;
}

function printSummary(results) {
    const W = results.workloads;
    const rows = [
        ["audio/offline-60s", "wall ms (render)", (s) => s.value.renderMs, " ms", true, 1],
        ["audio/offline-60s", "CPU ms (process tree)", (s) => s.cpuMs, " ms", true, 1],
        ["audio/offline-60s", "real-time factor", (s) => s.value.rtf, "×", false, 1],
        ["audio/offline-60s", "peak amplitude", (s) => s.value.peak, "", true, 4],
        ["audio/offline-60s-no-conv", "wall ms (render)", (s) => s.value.renderMs, " ms", true, 1],
        ["audio/offline-60s-no-conv", "CPU ms (process tree)", (s) => s.cpuMs, " ms", true, 1],
        ["audio/live-busy", "CPU ms (3 s live)", (s) => s.cpuMs, " ms", true, 1],
        ["audio/live-busy", "audio drift ms", (s) => Math.abs(s.value.driftMs), " ms", true, 1],
        ["audio/live-busy", "missed deadlines", (s) => s.value.missed, "", true, 0],
        ["audio/live-busy", "jitter p95 ms", (s) => s.value.jitterP95Ms, " ms", true, 2],
        ["video/playback-inline", "CPU ms (3 s play)", (s) => s.cpuMs, " ms", true, 1],
        ["video/playback-inline", "total frames", (s) => s.value.totalFrames, "", false, 0],
        ["video/playback-inline", "dropped frames", (s) => s.value.droppedFrames, "", true, 0],
        ["video/playback-inline", "rVFC fps", (s) => s.value.rvfcFps, " fps", false, 1],
        ["video/playback-scrolling", "CPU ms (3 s scroll)", (s) => s.cpuMs, " ms", true, 1],
        ["video/playback-scrolling", "total frames", (s) => s.value.totalFrames, "", false, 0],
        ["video/playback-scrolling", "dropped frames", (s) => s.value.droppedFrames, "", true, 0],
        ["video/playback-scrolling", "rVFC fps", (s) => s.value.rvfcFps, " fps", false, 1],
        ["video/playback-scrolling", "rAF fps", (s) => s.value.rafFps, " fps", false, 1],
        ["video/seek", "seek p50 ms", (s) => s.value.p50Ms, " ms", true, 1],
        ["video/seek", "seek p95 ms", (s) => s.value.p95Ms, " ms", true, 1],
        ["video/seek", "CPU ms (10 seeks)", (s) => s.cpuMs, " ms", true, 1],
        ["rtc/datachannel-latency", "connect ms", (s) => s.value.connectMs, " ms", true, 1],
        ["rtc/datachannel-latency", "RTT p50 ms", (s) => s.value.rttP50Ms, " ms", true, 3],
        ["rtc/datachannel-latency", "RTT p95 ms", (s) => s.value.rttP95Ms, " ms", true, 3],
        ["rtc/datachannel-latency", "CPU ms (200 RTTs)", (s) => s.cpuMs, " ms", true, 1],
        ["rtc/datachannel-throughput", "throughput MB/s", (s) => s.value.throughputMBs, " MB/s", false, 2],
        ["rtc/datachannel-throughput", "elapsed ms (4 MiB)", (s) => s.value.elapsedMs, " ms", true, 1],
        ["rtc/datachannel-throughput", "CPU ms (4 MiB)", (s) => s.cpuMs, " ms", true, 1],
        ["rtc/video-call-local", "frames decoded", (s) => s.value.framesDecoded, "", false, 0],
        ["rtc/video-call-local", "remote total frames", (s) => s.value.remoteTotalFrames, "", false, 0],
        ["rtc/video-call-local", "CPU ms (2 s call)", (s) => s.cpuMs, " ms", true, 1],
    ];

    console.log(`\nMedia benchmark (median of ${rounds} rounds; ⚠ = >2× Chrome cost)`);
    console.log(`Browser: ${results.meta.browsers.browser ?? "skipped"}`);
    console.log(`Chrome:  ${results.meta.browsers.chrome ?? "skipped"}\n`);
    console.log(`| Workload | Metric | Browser | Chrome | Cost ratio (Br/Chr) |`);
    console.log(`| --- | --- | ---: | ---: | ---: |`);
    for (const [id, label, getter, unit, lowerIsBetter, digits] of rows) {
        if (!W[id]) continue;
        const b = browsers.includes("browser") ? summarizeMetric(W[id].browser, getter) : null;
        const c = browsers.includes("chrome") ? summarizeMetric(W[id].chrome, getter) : null;
        console.log(`| ${id} | ${label} | ${fmt(b, unit, digits)} | ${fmt(c, unit, digits)} | ${ratioStr(b, c, lowerIsBetter)} |`);
    }
}

await runSuite();
process.exit(0);
