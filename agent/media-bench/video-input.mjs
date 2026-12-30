import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { linkSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import { join } from "node:path";

function ffmpegFailure(step, result) {
    if (result.error?.code === "ENOENT") return "ffmpeg not found in PATH";
    const detail = result.error?.message || result.stderr?.trim() || result.stdout?.trim();
    const status = result.signal ?? `exit ${result.status}`;
    return `ffmpeg ${step} failed (${status})${detail ? ": " + detail : ""}`;
}

const filename = "synthetic-640x360.mp4";
const spec = "640x360 @ 30fps, 6s H.264 baseline + 440Hz AAC 48kHz, GOP=30";

function fingerprint(bytes) {
    return createHash("sha256").update(bytes).digest("hex");
}

function checkReportPath(path, report) {
    if (!report) return;
    const out = statSync(report, { throwIfNoEntry: false });
    if (!out) return;
    const input = statSync(path);
    if (input.dev === out.dev && input.ino === out.ino) {
        throw new Error("--json would overwrite the video input");
    }
}

export function prepareVideo(opts, workDir, enabled) {
    const path = opts["video-input"];
    const expected = opts["video-sha256"];
    if (path !== undefined || expected !== undefined) {
        if (!enabled) throw new Error("--video-input requires the video section");
        if (!path || !/^[a-f0-9]{64}$/i.test(expected ?? "")) {
            throw new Error("Supply --video-input and its 64-digit --video-sha256 together");
        }
        checkReportPath(path, opts.json);
        const bytes = readFileSync(path);
        const sha256 = fingerprint(bytes);
        if (!bytes.length || sha256 !== expected.toLowerCase()) {
            throw new Error(`Empty video input or SHA-256 mismatch for ${path}`);
        }
        return { path, bytes, meta: { generated: false, reused: true, sizeBytes: bytes.length, sha256 } };
    }
    if (!enabled) return { meta: { generated: false, reason: "section skipped" } };

    const probe = spawnSync("ffmpeg", ["-version"], { encoding: "utf8" });
    if (probe.status !== 0) {
        return { meta: { generated: false, reason: ffmpegFailure("version probe", probe) } };
    }
    mkdirSync(workDir, { recursive: true });
    const scratch = mkdtempSync(join(workDir, "video-"));
    const temp = join(scratch, filename);
    const args = [
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=6",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
        "-c:v", "libx264", "-profile:v", "baseline", "-level", "3.0",
        "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30",
        "-movflags", "+faststart",
        "-c:a", "aac", "-b:a", "64k",
        "-shortest",
        temp,
    ];
    let retainScratch = false;
    try {
        const res = spawnSync("ffmpeg", args, { encoding: "utf8" });
        if (res.status !== 0) {
            return { meta: { generated: false, reason: ffmpegFailure("encoding", res) } };
        }
        const bytes = readFileSync(temp);
        const meta = { generated: true, sizeBytes: bytes.length, sha256: fingerprint(bytes), spec };
        if (!opts["keep-media"]) return { path: filename, bytes, meta };

        // Publish without replacing a previous run. A concurrent writer may
        // have claimed the conventional filename while encoding.
        const saved = join(workDir, filename);
        try {
            linkSync(temp, saved);
        } catch (error) {
            if (error.code !== "EEXIST") throw error;
            checkReportPath(saved, opts.json);
            retainScratch = true;
            return { path: temp, bytes, meta };
        }
        checkReportPath(saved, opts.json);
        return { path: saved, bytes, meta };
    } finally {
        if (!retainScratch) rmSync(scratch, { recursive: true, force: true });
    }
}
