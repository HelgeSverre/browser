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
- `--keep-media`: retain the generated `agent/output/media-bench/synthetic-640x360.mp4`

## Inputs & isolation

- **Zero committed media files or site fixtures.**
- Video workloads generate a 6 s, 640×360 @ 30 fps H.264 baseline + 440 Hz AAC 48 kHz MP4 (GOP=30, `faststart`) using `ffmpeg` into `agent/output/media-bench/` (gitignored), removed automatically when the run finishes.
- Explicit video selections fail on ffmpeg errors. The default all-section run skips unavailable video and records the reason in JSON. A temporary profile cleanup warning includes the path and preserves completed measurements.
- Audio impulse responses and WebRTC payloads are generated in-page with deterministic seeded PRNGs.
- CPU time (user + system ms) and RSS are sampled across the full process tree via macOS `libproc` (`proc_pidinfo` `PROC_PIDTASKINFO`) so Chrome's multi-process renderer/GPU/audio architecture is measured apples-to-apples against this browser's in-process runtime.
