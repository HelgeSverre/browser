# Web Audio, video, and WebRTC benchmarks against Chrome (#2225)

Measured on 27 December 2026 on Apple M2 Max (macOS), comparing the release `Browser` executable (`main` @ `49f26adf0`, `Browser/0.1.0`) against Google Chrome `159.0.8154.113` via `node agent/media-bench/run.mjs --rounds 3`.

## 1. Methodology & harness

The reproducible harness lives in [`agent/media-bench/run.mjs`](../media-bench/run.mjs) (docs: [`agent/media-bench/README.md`](../media-bench/README.md)):

- Drives both browsers headlessly over **CDP 1.3** (`--headless --remote-debugging-port=0` for `Browser`, `--headless=new --remote-debugging-port=0 --autoplay-policy=no-user-gesture-required` for Chrome), alternating browser order across 3 rounds with a fresh page per sample (and 1 warmup round per section).
- **Zero committed media files or site fixtures:**
  - Video inputs are generated dynamically with `ffmpeg -f lavfi` (`640×360 @ 30 fps`, 6 s, H.264 Baseline `yuv420p`, GOP=30, `faststart` + 440 Hz AAC 48 kHz) inside gitignored `agent/output/media-bench/`, served over loopback HTTP with byte-range (`206`) support, and deleted when the run ends.
  - Web Audio impulse responses and WebRTC payloads are generated in-page using deterministic seeded PRNGs.
- **Process-tree CPU & RSS:** sampled before and after each workload via macOS `libproc` (`proc_pidinfo` `PROC_PIDTASKINFO`) + `mach_timebase_info` summed across the root PID and all live descendants so Chrome's multi-process architecture (11 processes, ~755–918 MB RSS) is measured apples-to-apples against `Browser`'s in-process runtime (1 process, ~48–90 MB RSS).
- **Live audio activation:** dispatches a real CDP mouse click (`Input.dispatchMouseEvent`) before creating the `AudioContext` so sticky user activation satisfies autoplay policy in both browsers.

## 2. Results (median of 3 rounds)

`⚠` marks results exceeding **2× Chrome's cost** (or severe functional gaps preventing comparable measurement).

| Workload | Metric | Browser | Chrome | Cost ratio (Br/Chr) | Issue |
| --- | --- | ---: | ---: | ---: | --- |
| `audio/offline-60s` | wall ms (render) | 1,902.0 ms | 895.2 ms | **2.12× ⚠** | #2411 |
| `audio/offline-60s` | CPU ms (process tree) | 1,917.7 ms | 916.9 ms | **2.09× ⚠** | #2411 |
| `audio/offline-60s` | real-time factor | 31.6× | 67.0× | **2.12× ⚠** | #2411 |
| `audio/offline-60s` | peak amplitude | 0.2041 | 0.2056 | 0.99× | — |
| `audio/offline-60s-no-conv` | wall ms (render) | 1,115.0 ms | 110.5 ms | **10.09× ⚠** | #2411 |
| `audio/offline-60s-no-conv` | CPU ms (process tree) | 1,125.1 ms | 115.9 ms | **9.71× ⚠** | #2411 |
| `audio/live-busy` | CPU ms (3 s live) | 556.5 ms | 824.0 ms | 0.68× | — |
| `audio/live-busy` | audio drift ms | 1.3 ms | 22.3 ms | 0.06× | — |
| `audio/live-busy` | missed deadlines (>24 ms) | **43** | **0** | — ⚠ | #2412 |
| `audio/live-busy` | jitter p95 ms | **17.00 ms** | **2.00 ms** | **8.50× ⚠** | #2412 |
| `video/playback-inline` | CPU ms (3 s play) | 99.4 ms | 134.5 ms | 0.74× | — |
| `video/playback-inline` | total frames | **11** | **90** | **8.18× fewer ⚠** | #2413 |
| `video/playback-inline` | dropped frames | 0 | 0 | — | #2413 |
| `video/playback-inline` | `rVFC` fps | **3.7 fps** | **29.6 fps** | **8.00× slower ⚠** | #2413 |
| `video/playback-scrolling` | CPU ms (3 s scroll) | 166.0 ms | 166.2 ms | 1.00× | — |
| `video/playback-scrolling` | total frames | **11** | **90** | **8.18× fewer ⚠** | #2413 |
| `video/playback-scrolling` | dropped frames | 0 | 0 | — | #2413 |
| `video/playback-scrolling` | `rVFC` fps | **3.7 fps** | **29.3 fps** | **7.92× slower ⚠** | #2413 |
| `video/playback-scrolling` | `rAF` fps | 52.9 fps | 60.0 fps | 1.13× | — |
| `video/seek` | seek p50 ms | 5.0 ms | 5.3 ms | 0.94× | — |
| `video/seek` | seek p95 ms | 8.0 ms | 7.4 ms | 1.08× | — |
| `video/seek` | CPU ms (10 seeks) | 42.2 ms | 85.5 ms | 0.49× | — |
| `rtc/datachannel-latency` | connect ms | **963.0 ms** | **20.9 ms** | **46.08× ⚠** | #2414 |
| `rtc/datachannel-latency` | RTT p50 ms¹ | 0.000 ms | 0.200 ms | — | — |
| `rtc/datachannel-latency` | RTT p95 ms¹ | **1.000 ms** | **0.300 ms** | **3.33× ⚠** | #2414 |
| `rtc/datachannel-latency` | CPU ms (200 RTTs) | **142.4 ms** | **56.7 ms** | **2.51× ⚠** | #2414 |
| `rtc/datachannel-throughput` | throughput MB/s | **0.00 MB/s** | **13.14 MB/s** | **stall ⚠** | #2415 |
| `rtc/datachannel-throughput` | elapsed ms (4 MiB) | **15,001.0 ms** | **304.4 ms** | **49.28× ⚠** | #2415 |
| `rtc/datachannel-throughput` | CPU ms (4 MiB) | 635.9 ms | 440.8 ms | 1.44× | — |
| `rtc/video-call-local` | frames decoded | **0** | **48** | **unsupported ⚠** | #1204 / #1361 |
| `rtc/video-call-local` | remote total frames | **0** | **47** | **unsupported ⚠** | #1204 / #1361 |
| `rtc/video-call-local` | CPU ms (2 s call) | 49.9 ms | 246.1 ms | 0.20× | — |

¹ `Sources/Web/PerformanceClock.swift:4` explicitly quantizes `performance.now()` to integer milliseconds, so sub-millisecond ping-pong RTTs round to `0` or `1` ms in this browser.

## 3. Root causes & profiles for >2× Chrome results

### Web Audio: `AudioBiquad` per-sample heap allocations (#2411)

Subtracting `audio/offline-60s-no-conv` from `audio/offline-60s` isolates `AudioConvolver` at **parity with Chrome**: `787.0 ms` (`1,902.0 − 1,115.0`) vs Chrome's `784.7 ms` (`895.2 − 110.5`), **1.00×**.

Profiling 3× 60 s `audio/offline-60s-no-conv` with `/usr/bin/sample` (`1,553` samples in `ScriptOfflineAudioGraph.render`):

- `AudioGraph.render()`: `1,301` samples (83.8%)
  - `AudioBiquad.process` (`Sources/Web/AudioFilters.swift:132`): **`1,118` samples (72.0% of total render, 85.9% of `AudioGraph.render()`)**
    - `AudioFilterBank.process` (`AudioFilters.swift:93`): `852` samples
      - `AudioBiquad.Shape.transfer`: `498` samples
        - `AudioTransferFunction.init(feedforward:feedback:)` (`AudioFilters.swift:9-10`): `385` samples in `_ContiguousArrayBuffer` / `_swift_allocObject_` / `szone_malloc_should_clear`

`AudioTransferFunction` allocates `[Double]` heap arrays and `AudioFilterBank.process` recomputes and normalizes them on **every single sample** (2.88M times per 60 s render at 48 kHz). `AudioFilterHistory` also heap-allocates `[Double]` arrays for a 2nd-order filter.

### Web Audio: `setInterval` deadline drift under busy work (#2412)

The live audio render thread itself kept up cleanly (`1.3 ms` drift over 3 s vs Chrome's `22.3 ms`, using `0.68×` CPU). The `43` missed timer deadlines (`130` ticks vs Chrome's `188`, `17 ms` p95 jitter vs `2 ms`) come from `Sources/Web/ScriptTimers.swift:121-126`, which re-enqueues repeating timers inside `defer` *after* the callback finishes using `now() + interval` instead of advancing from the previous scheduled deadline.

### Video: frame counters & `requestVideoFrameCallback` tied to ~4 Hz `timeupdate` (#2413)

Inline video CPU cost (`0.74×` alone, `1.00×` while scrolling) and seek latency (`5.0 ms` vs `5.3 ms` p50, `0.49×` CPU) already match or beat Chrome. However, `Sources/Web/DocumentVideo.swift:488` increments `totalVideoFrames` and notifies `requestVideoFrameCallback` only inside the ~250 ms `timeupdate` timer (~4 Hz), producing `11` frames (`3.7 fps`) instead of Chrome's `90` frames (`29.6 fps`). Additionally, `VideoElement.droppedVideoFrames` (`Sources/Web/VideoElement.swift:28`) is never incremented anywhere in the codebase.

### WebRTC: ~900 ms loopback ICE/DTLS connect delay (#2414)

A timestamped trace shows all host candidates finish gathering in **6 ms**, followed by an **897 ms idle gap** before `connectionState` enters `"connecting"`:

```text
t =  3 ms: a-cand (first candidate)
t =  5 ms: a-cand (null / gathering complete)
t =  6 ms: b-cand (null / gathering complete)
t = 903 ms: a.connectionState = "connecting"
t = 914 ms: a.connectionState = "connected"
t = 915 ms: dc.onopen
```

Once checks start, ICE + DTLS + SCTP + DCEP finish in **12 ms**.

### WebRTC: SCTP unfragmented ≥4 KiB datagrams & missing `bufferedAmountDrained` (#2415)

A chunk-size sweep transferring 256 KiB over loopback data channels shows:

| Chunk size | Sent | Received | Messages | Final `bufferedAmount` | Elapsed |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1,024 B | 262,144 | 262,144 | 256 | 262,144 (never drained) | 33 ms |
| 4,096 B | 262,144 | 0 | 0 | 262,144 | 1,503 ms (timeout) |
| 8,192 B | 262,144 | 0 | 0 | 262,144 | 1,503 ms (timeout) |
| 16,384 B | 262,144 | 0 | 0 | 262,144 | 1,504 ms (timeout) |

1. `Sources/WebRTC/PeerSession.swift:638` constructs `SCTPAssociation()` without `maximumDatagramPayload`, so `SCTPAssociation.swift:95` defaults `pathMTU` to `UInt16.max` (65,535 B) and sends ≥4 KiB messages as unfragmented datagrams that are dropped.
2. `PeerTransport.Event.bufferedAmountDrained` (`Sources/WebRTC/PeerTransport.swift:134`) is never emitted anywhere in `Sources/WebRTC/`, so `bufferedAmount` never decreases and `bufferedamountlow` never fires.

### WebRTC: local video call (#1204 / #1361)

Loopback `canvas.captureStream(30)` + `addTrack()` reached `connected/connected` and fired `ontrack` (`gotTrack: true`), but transmitted **0** frames (`framesEncoded = 0`, `framesDecoded = 0`, `remoteWidth = 0`) vs Chrome's **48** decoded frames (`remoteWidth = 320`, `remoteCurrentTime = 1.94 s`). Tracked under open issues **#1204** and **#1361**.

## 4. Reproduction

```sh
node agent/media-bench/run.mjs --rounds 3
node agent/media-bench/run.mjs --section audio --rounds 3
node agent/media-bench/run.mjs --section video --rounds 3
node agent/media-bench/run.mjs --section rtc --rounds 3
```
