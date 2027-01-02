# Presentation timing for foreground rendering

## Purpose

`BROWSER_PRESENTATION_TRACE=1` emits one compact `presentation` row to Browser
stderr for every Metal drawable. The row begins when `CAMetalLayer` supplies a
drawable and ends when Metal reports its actual presentation time. It also records:

- **Render start** immediately before Browser encodes the display list.
- **Render scheduled** immediately after Metal has accepted the command buffer.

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
presentation drawable=42 acquired=123.456789 render=123.456901 scheduled=123.458002 presented=123.466667
```

The observer is a separate process and its stdout must be retained separately.
The trace is local diagnostic output and must remain ignored.

## Reading the result

For every row, measure these spans:

1. Interval start to **Render start**. A long span identifies a stalled handoff after drawable acquisition.
2. **Render start** to **Render scheduled**. A long span identifies CPU encoding or Metal queue back pressure.
3. **Render scheduled** to **presented**. A long span identifies delayed delivery
   back to the main actor, presentation queueing, or display delay.

Correlate the **presented** time with the ScreenCaptureKit image-change
timestamps. A capture gap without a long interval or callback gap is observer
sampling behavior only when the captured pixels did not change. A long third
span requires a main-actor presentation probe before assigning it to the display.
A long second span is a rendering or Metal scheduling issue.
