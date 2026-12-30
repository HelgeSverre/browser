import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { prepareVideo } from "./video-input.mjs";

function sandbox(t) {
    const dir = mkdtempSync(join(tmpdir(), "video-input-"));
    const prior = process.env.PATH;
    process.env.PATH = dir;
    t.after(() => {
        process.env.PATH = prior;
        rmSync(dir, { recursive: true, force: true });
    });
    return dir;
}

test("reuse reads only verified bytes and never probes the encoder", (t) => {
    const dir = sandbox(t);
    const input = join(dir, "retained clip.mp4");
    const marker = join(dir, "probe");
    writeFileSync(join(dir, "ffmpeg"), `#!/bin/sh\n: > "${marker}"\nexit 1\n`, { mode: 0o700 });
    const bytes = Buffer.from("retained test bytes");
    writeFileSync(input, bytes);
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const opts = { "video-input": input, "video-sha256": sha256.toUpperCase() };
    const result = prepareVideo(opts, dir, true);
    assert.deepEqual(result.bytes, bytes);
    assert.deepEqual(result.meta, { generated: false, reused: true, sizeBytes: bytes.length, sha256 });
    assert.throws(() => prepareVideo(opts, dir, false), /video section/);
    assert.throws(() => prepareVideo({ "video-input": input }, dir, true), /video-sha256/);
    assert.throws(() => prepareVideo({ "video-sha256": sha256 }, dir, true), /video-input/);
    const report = join(dir, "report.json");
    symlinkSync(input, report);
    assert.throws(() => prepareVideo({ ...opts, json: report }, dir, true), /overwrite/);
    assert.deepEqual(readFileSync(input), bytes);
    writeFileSync(input, "changed");
    assert.throws(() => prepareVideo(opts, dir, true), /mismatch/);
    assert.equal(existsSync(marker), false);
});

test("encoding cleans up its own output and preserves retained files and neighbors", (t) => {
    const dir = sandbox(t);
    const encoder = join(dir, "ffmpeg");
    const media = join(dir, "media");
    assert.equal(prepareVideo({}, media, true).meta.reason, "ffmpeg not found in PATH");
    const fake = (status) => writeFileSync(encoder,
        `#!/bin/sh\n[ "$1" = -version ] && exit 0\nfor file do :; done\nprintf new > "$file"\nexit ${status}\n`,
        { mode: 0o700 });
    fake(0);
    const opts = { "keep-media": true };
    const first = prepareVideo(opts, media, true);
    assert.equal(first.meta.generated, true);
    assert.equal(readFileSync(first.path, "utf8"), "new");
    writeFileSync(first.path, "saved");
    const neighbor = join(media, "note.txt");
    writeFileSync(neighbor, "unrelated");
    const second = prepareVideo(opts, media, true);
    assert.notEqual(second.path, first.path);
    const files = readdirSync(media);
    assert.equal(prepareVideo({}, media, true).bytes.toString(), "new");
    fake(1);
    assert.match(prepareVideo({}, media, true).meta.reason, /encoding failed/);
    assert.equal(prepareVideo({}, media, false).meta.reason, "section skipped");
    assert.deepEqual(readdirSync(media), files);
    assert.equal(readFileSync(first.path, "utf8"), "saved");
    assert.equal(readFileSync(second.path, "utf8"), "new");
    assert.equal(readFileSync(neighbor, "utf8"), "unrelated");
});
