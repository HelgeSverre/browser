# Media benchmarks (Web Audio, video, WebRTC)

`run.mjs` launches this browser (`Browser --headless --remote-debugging-port=0`) and Google Chrome (`--headless=new --remote-debugging-port=0`) over CDP, generates synthetic neutral media inputs on the fly, and prints side-by-side medians and cost ratios.

## Run

```sh
node agent/media-bench/run.mjs
```

Useful options:

- `--browser <path>`: path to the `Browser` executable (defaults to `.build/release/Browser`)
- `--only browser|chrome`: run a single browser
- `--section audio|video|rtc|all`: run one subset (comma-separated allowed)
- `--rounds <n>`: measured rounds per workload (default `3`, alternating browser order per round)
- `--json <path>`: write raw per-round samples to JSON
- `--keep-media` saves the generated video under `agent/output/media-bench/`. If `synthetic-640x360.mp4` already exists, the new file stays in its own subdirectory. Record the printed path and SHA-256 for future runs.
- `--video-input <path>` and `--video-sha256 <hex>` reuse a retained synthetic MP4 without running FFmpeg.

For local video calls, a dash in the summary and `null` in JSON mean a counter was unavailable. The harness sums a video RTP counter only when every matching stream reported it. A measured zero stays zero. Remote playback quality is measured independently. Run `node --test agent/media-bench/rtc-stats.test.mjs` to check these cases.

## Repeating a run with the same clip

Use the digest printed when the clip was generated or recorded in the original report's `meta.videoInput.sha256`. With that digest in `expected`, run

```sh
agent/with-benchmark-lock node agent/media-bench/run.mjs --section video --rounds 1 \
  --video-input agent/output/media-bench/synthetic-640x360.mp4 \
  --video-sha256 "$expected" --json agent/output/video-repeat.json
```

The harness reads the file once and serves those bytes to both browsers. An empty file, missing option or digest mismatch stops the run before either browser launches. The digest checks byte identity. Use a known synthetic clip because the harness cannot verify its encoding or origin. The report records reuse, byte count and SHA-256. Reused clips and neighboring files survive cleanup.

Run `node --test agent/media-bench/video-input.test.mjs` to check input handling without launching a browser.

## Inputs & isolation

- **Zero committed media files or site fixtures.**
- Video workloads generate a 6 s, 640×360 @ 30 fps H.264 baseline + 440 Hz AAC 48 kHz MP4 (GOP=30, `faststart`) using `ffmpeg` into `agent/output/media-bench/` (gitignored). By default the harness removes its temporary copy once it has read the bytes.
- Explicit video selections fail on ffmpeg errors. The default all-section run skips unavailable video and records the reason in JSON. A temporary profile cleanup warning includes the path and preserves completed measurements.
- Audio impulse responses and WebRTC payloads are generated in-page with deterministic seeded PRNGs.
- CPU time (user + system ms) and RSS are sampled across the full process tree via macOS `libproc` (`proc_pidinfo` `PROC_PIDTASKINFO`) so Chrome's multi-process renderer/GPU/audio architecture is measured apples-to-apples against this browser's in-process runtime.

## Live audio and timer control

`audio/live-busy` runs a 16 ms interval for three seconds with 12 ms of synchronous work every third tick. It requests a silent Web Audio sink to avoid relying on a physical output device. The analyser reads the signal before a final mute. A round counts toward the medians only if the context is running, its clock advances in both halves of the interval and the final analyser read detects a signal. Failed rounds print a diagnostic and retain their raw values and error in JSON.

`audio/timer-busy` runs the same interval and work without creating an audio context. Compare `missed` (intervals over 24 ms), `maxDeltaMs` and `jitterP95Ms` per round to distinguish occasional stalls from a sustained delay. A zero median can hide individual missed deadlines.

Run `node --test agent/media-bench/*.test.mjs` for the driver checks.
