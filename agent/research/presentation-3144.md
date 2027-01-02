# Presentation timing for foreground rendering

## Purpose

`BROWSER_PRESENTATION_TRACE=1` emits one compact `presentation` row to Browser
stderr for every Metal drawable. A process-wide `trace` sequence identifies the
record even when distinct layers reuse the Metal drawable number. The row begins
when `CAMetalLayer` supplies a drawable and ends with one outcome. It also records:

- **Render start** immediately before Browser encodes the display list.
- **Render scheduled** immediately after Metal has accepted the command buffer.
- **Presentation requested** on the main actor immediately before it calls
  `CAMetalDrawable.present()`.

The row separates drawable acquisition, GPU encoding and scheduling, and the
return to the main actor through actual display presentation. It is disabled
unless the environment variable is exactly `1`.

## Collection

Build the release app outside the timed measurement. Prefix the normal visible
Browser launch with the environment variable and retain Browser stderr. For a
manual CDP run:

```sh
BROWSER_PRESENTATION_TRACE=1 .build/release/Browser \
  --profile="$(mktemp -d)" --remote-debugging-port=0
```

Use the normal CDP driver to open a page, trigger its animation, warm up, and
measure. Run the ScreenCaptureKit observer at the same time. Browser stderr has
rows such as:

```
presentation trace=17 drawable=42 acquired=123.456789 render=123.456901 scheduled=123.458002 requested=123.458031 presented=123.466667 outcome=presented
```

The observer is a separate process and its stdout must be retained separately.
The trace is local diagnostic output and must remain ignored.

## Reading the result

For every row, measure these spans:

1. Interval start to **Render start**. A long span identifies a stalled handoff after drawable acquisition.
2. **Render start** to **Render scheduled**. A long span identifies CPU encoding or Metal queue back pressure.
3. **Render scheduled** to **presentation requested**. A long span identifies
   delayed delivery back to the main actor.
4. **Presentation requested** to **presented**. A long span identifies
   presentation queueing or display delay.

The `outcome` is `presented` when Metal supplies a positive presentation time,
`not-presented` when its callback supplies zero, or `abandoned` when Browser
releases a drawable without a callback. The `requested` timestamp is absent if
Browser never called `present()`. Keep every row in trace order when counting
skipped drawables.

Correlate the **presented** time with the ScreenCaptureKit image-change
timestamps. A capture gap without a long interval or callback gap is observer
sampling behavior only when the captured pixels did not change. A long third
span identifies a delayed return to the main actor. A long fourth span identifies
presentation queueing or display delay. A long second span is a rendering or
Metal scheduling issue.

## Foreground playback measurement

Register the page observer during warmup and let it start measuring by itself.
A debugger evaluation at the start of measurement added a 69–74 ms first
callback gap in three earlier trials. Count every callback interval, including
the first. Classifying intervals by the preceding DOM mutation misses that
interval.

Use the same monotonic clock for the drawable trace and capture timestamps.
For page callbacks, bracket a read of the page clock before and after playback
and use the offset from the shortest round trip. Keep rows with a zero
presentation timestamp in acquisition order. They represent drawables for
which Metal reported no presentation. Exclude them from display intervals.
The capture and panel clocks sample different stages, so their frames need
not line up one for one.

The following pre-request-trace evidence came from three ten-second foreground
plays per setting on the same 120 Hz display. The page and audio graph ran
throughout each measurement, with the audio output muted.

| Measurement | Fixed 60 Hz | Screen cadence |
| --- | ---: | ---: |
| Acquired drawables | 1,776 | 2,008 |
| No presentation reported | 7 | 12 |
| Maximum callback interval | 30 ms | 31 ms |
| Maximum encoding and scheduling time | 3.99 ms | 6.71 ms |
| Maximum interval between presentations | 41.67 ms | 33.33 ms |
| Presentation intervals over 40 ms | 3 | 0 |
| Captured image intervals over 40 ms | 2 | 0 |

All three long presentation intervals contained an intermediate drawable
with zero presentation time. Each had finished encoding and scheduling in
under 3 ms. The renderer had submitted work in time. The trace cannot say
whether the main actor, Core Animation or the display skipped the frame.
Using the screen cadence shortened the longest gap in these traces. Separate
runs with tracing disabled still showed occasional long capture gaps. A
follow-up should record when the main actor requests presentation before
changing layer transaction behavior.
