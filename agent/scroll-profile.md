# Sustained scrolling on live news pages

Investigation [#2529](https://github.com/HelgeSverre/browser/issues/2529), 29 December 2026. M2 Max, Browser release `ff7c580dc`, temporary viewport instrumentation. All sites in the first table ran live with scripts, networking and image loads enabled. No site content is checked in.

## Method

Open a fresh profile at 1100 × 720 CSS pixels, scale 2. After native navigation installs the page, wait for the first committed document over 1,400 px tall and settle for two seconds. This allows late assets and scripts to run during scrolling. It does not guarantee network idle. Call `Viewport.scroll(to:)` at 60 Hz, targeting 20 px per tick for ten seconds or until the end. Advance by elapsed time on missed ticks. Allow 600 ms for outstanding frames. This skips physical wheel handling and gesture listeners.

Record the requested position, the offset handed to Metal in `presentSurface`, and nonzero drawable presentation times. Count consecutive changes in submitted offset, including previews. Measure gaps between changes, excluding waits before the first and after the last. The end column is the last submitted offset, which may trail the requested position. A missing timestamp is common when a window is occluded. Submission gaps locate pipeline delays, while display timing requires a visible window. A single run cannot rank sites reliably.

## Live screen

| Live address | End (px) | Changed submissions | Previews | p95 gap (ms) | Worst gap (ms) | Offset after worst (px) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| https://www.nrk.no/ | 12000 | 575 | 573 | 18 | 62 | 1900 |
| https://e24.no/ | 12000 | 68 | 0 | 258 | 671 | 6400 |
| https://www.dagbladet.no/ | 12000 | 18 | 0 | 2016 | 2016 | 4440 |
| https://www.tv2.no/ | 12000 | 32 | 0 | 1849 | 2785 | 10040 |
| https://www.kode24.no/ | 11920 | 5 | 0 | 2559 | 2559 | 5220 |
| https://www.tu.no/ | 11700 | 11 | 0 | 3224 | 3224 | 11520 |
| https://www.tek.no/ | 7202 | 206 | 205 | 29 | 58 | 3200 |
| https://www.aftenposten.no/ | 12000 | 28 | 0 | 314 | 315 | 8240 |
| https://www.bt.no/ | 12000 | 18 | 0 | 1079 | 1079 | 1460 |
| https://arstechnica.com/ | 9125 | 89 | 0 | 515 | 880 | 2720 |
| https://www.theguardian.com/international | 11840 | 10 | 0 | 1520 | 1520 | 6440 |

All runs targeted 12,000 px except Ars Technica and Tek, which reached the end earlier. Browser accepted the entire target on the other rows. VG accepted 12,000 px with no changed submissions. Nettavisen reported an implausible 1.63 billion px document height. ABC Nyheter exited with SIGSEGV before producing a trace. These three are excluded.

Runs were serialized under shared locks. The first eight live attempts required two CPU idle readings averaging at least 75%, both at least 70%. The last six screens (TV 2, Nettavisen, Aftenposten, BT, Tek and ABC) and secondary experiments allowed 60% average and 55% minimum. Runs overlapping detected compiler jobs were repeated. Background activity and changing pages still affect results.

## Why neighboring sections feel different

On NRK, 573 of 575 changing submissions were previews. The display reported 565 changing offsets with a 25 ms p95 gap and three gaps over 33.8 ms. At 1.59 seconds the display showed 1,880 px. Input kept advancing every 16.7 ms, but the next displayed offset was 1,960 px at 1.66 seconds. The 1,900 px preview reached submission about 51 ms after input and was overtaken. Meanwhile the document was preparing another frame. Even with a 452 ms p95 preparation time, scrolling usually continued because the compositor could move existing content. The trace does not establish what delayed that individual preview.

On Kode24 input lateness stayed under 3 ms while the document submitted only five different positions. The p95 preparation time was 1,489 ms. Most of that elapsed before paint. No preview filled the gaps. A lack of previews can expose the full cost of document updates.

[Viewport.presentScroll](../Sources/Browser/Viewport/Viewport.swift) needs retained content. [Content](../Sources/Browser/Viewport/Content.swift) checks for embedded document viewports and selection or search state. [LayoutEngine.scrollSnapshot](../Sources/Layout/LayoutEngine.swift) declines page-following sticky objects, automatic content visibility and unsupported recordings. These are correctness guards. A zero preview count alone cannot distinguish the reasons.

## Repeat runs and Chrome reference

Repeat the same first 12,000 px with macOS `sample` for eight seconds at 2 ms intervals. Of the Kode24 stacks in `Content.prepareFrame`, 1,130 of 1,586 passed through `Page.makeLayout`. On NRK it was 1,546 of 1,859. These are inclusive sample counts within frame preparation. Kode24 again submitted only four positions, with no previews. NRK submitted 460, including 459 previews. Sampling runs also had late input ticks, so use the original runs for timing. The profile and the original run agree on the mechanism, though individual stalls move.

Chrome 159 headless ran each live URL in a fresh profile at the same viewport and scale, with scripts enabled. After document completion and a 1.3 s settle, call `scrollTo` from `requestAnimationFrame` at the same time-based speed. Both reached 12,000 px with a worst callback timestamp gap of 17 ms. NRK reported 602 consecutive offset changes including the initial position and Kode24 reported 601. Chrome saw 38 image elements on NRK and 833 on Kode24, 656 marked lazy. Kode24 was 62,764 px tall in Chrome versus about 40,191 px in Browser. This checks whether script-visible scrolling could advance on those live pages. Chrome callback timestamps cannot establish physical presentation or a frame rate ratio.

## Controlled replay

Use a local Chrome archive captured with scripting disabled for Kode24. Remap available assets to loopback, suppress scripts and run the same path. Compare unmodified CSS, changing sticky to relative, ignoring backdrop-filter declarations and doing both. All four documents measured 59,640 px tall and reached 12,000 px. Missing resources and the absence of scripts make this a separate experiment.

| Kode24 replay | Changed submissions | Previews | p95 gap (ms) | Gaps over 33.8 ms |
| --- | ---: | ---: | ---: | ---: |
| Original | 267 | 0 | 40 | 266 |
| Without backdrop filters | 570 | 570 | 19 | 4 |
| Sticky changed to relative | 159 | 0 | 40 | 158 |
| Both changes | 563 | 563 | 33 | 4 |

The sticky-only run also had a 1.77 s outlier. The consistent change is preview availability. [Paint](../Sources/Layout/Paint.swift) rejects an entire scroll recording when a backdrop must sample the pixels behind an element. Removing that effect in the replay restored the fast path while p95 frame preparation stayed near 37 ms. This identifies one blocker in replay. Live pages can have additional blockers and much more expensive style work.

A separate NRK archive captured after scripting and scrolling was replayed without scripts. With images it had eight gaps over 33.8 ms. With images withheld it still had seven and input itself was once 942 ms late. Both documents were about 15,413 px tall. That control is inconclusive about lazy decoding on live pages.

## Next change

[Issue #2531](https://github.com/HelgeSverre/browser/issues/2531) covers retaining previews for a single in-flow backdrop blur with static content. Keep the effect correct as the viewport crosses its edges. Compare pixels and hit regions against fresh paint and require at least 450 changing submissions over ten seconds in a bounded synthetic case. Keep the existing fallback for unsupported content. No engine behavior changed in this investigation.

## Separating delivery from submission

Interim [#2548](https://github.com/HelgeSverre/browser/issues/2548) controls, release `0beb86472` on the same Mac. The session was locked. Every Browser tick reported an occluded window. Every drawable callback had a zero presentation timestamp. These runs cannot answer the foreground question.

Use the same 60 Hz schedule and viewport as above. Log the scheduled deadline, main actor delivery immediately before scrolling, changing Metal submissions, drawable timestamps matched by submission ID and window occlusion notifications. Use the Core Animation monotonic clock throughout. Input lateness is delivery minus deadline. For each delivered target, find the first subsequent submission that reaches or passes it. Count from the earliest outstanding delivery when a frame coalesces input. Include the first wait, which inter-submission gaps miss. Apply the same calculation separately to confirmed nonzero presentations.

| Run | Worst input lateness (ms) | Longest delivery to submission (ms) | Largest gap between changes (ms) | Changes |
| --- | ---: | ---: | ---: | ---: |
| Neutral, 250 ms delayed tick | 251.9 | 4.5 | 267.5 | 225 |
| Neutral, opaque covering window | 2.2 | 6.2 | 20.5 | 240 |
| Live NRK 1 | 2.1 | 736.6 | 76.3 | 540 |
| Live NRK 2 | 2.1 | 707.3 | 34.4 | 555 |
| Live NRK 3 | 2.1 | 749.9 | 24.1 | 556 |

The neutral document had 100 alternating 160 px blocks. Scroll 4,800 px in four seconds. Inject the delay once after 1.5 seconds in the first control. All three live runs reached 12,000 px in the ten-second test. Each longest wait preceded the first changing submission, already at 880, 840 or 900 px respectively. The cause remains unresolved. Repeat attempts with any sampled compiler overlap. The accepted runs began with two idle CPU readings averaging at least 75% and neither below 70%.

Windowed Chrome reached 12,000 px in 1,199 animation callbacks. Its largest callback timestamp gap was 23.4 ms and largest callback entry gap was 27.8 ms. The document reported visible throughout despite the locked session. Callback timing cannot substitute for visible presentation. Repeat both controls and three live runs with an unlocked desktop and check visibility before interpreting the difference.

### Unlocked foreground verification

Repeat with the same instrumented release, viewport, scripts, schedule and idle check. Hold the three build locks and discard runs with overlapping compiler activity. During the neutral control, delay one scheduled tick by 250 ms. For the covered control, place an opaque window over the test window during the two-second settling interval. The occlusion notification arrived 1.99 s before scrolling. All 240 covered ticks were occluded and all 240 submitted drawables returned zero presentation timestamps. All other rows stayed visible throughout.

| Run | Max lateness (ms) | First input to submission (ms) | Max later wait to submission (ms) | First input to display (ms) | Max later wait to display (ms) | Changed submissions / presentations |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Neutral delayed tick | 253.9 | 7.1 | 5.3 | 56.6 | 24.4 | 225 / 223 |
| Neutral covered | 1.3 | 5.4 | 6.8 | unavailable | unavailable | 240 / 0 |
| Live NRK 1 | 12.3 | 1322.0 | 23.8 | 1389.7 | 73.9 | 515 / 466 |
| Live NRK 2 | 1.7 | 1132.9 | 23.4 | 1477.3 | 160.6 | 528 / 413 |
| Live NRK 3 | 13.6 | 1097.3 | 20.7 | 1155.1 | 213.5 | 528 / 432 |

Later waits start with the next target beyond the first observed offset for each stage. The deliberate delay caused a 272.4 ms gap between submissions even though every delivered input reached submission within 7.1 ms. This distinguishes a late tick from a renderer delay.

On NRK all 600 ticks arrived in each run and all runs reached 12,000 px on both submission and confirmed presentation. The first changed submissions were already at 1,580, 1,360 and 1,320 px. After startup the largest gaps between changing submissions were 33.9, 33.5 and 33.7 ms. Corresponding gaps between confirmed presentations were 66.7, 158.3 and 200 ms. Of 559, 581 and 569 total submissions, 63, 134 and 106 had zero presentation timestamps. Those samples cannot prove what was visible. No one-second input delay recurred. The reproducible initial wait was downstream of input delivery. Trace preparation and the first retained preview separately before attributing that wait to a particular stage.

Windowed Chrome reached 12,000 px on the live page with 1,201 visible animation callbacks. The largest timestamp gap was 9.4 ms and the longest callback entry interval was 11.4 ms. Chrome measured 14,543 px document height versus about 14,519 in Browser. The callbacks describe script scheduling, not physical presentation.

### First changing submission

On release `2847ce38a`, measure from the first delivered input to the first changing submission with temporary `CACurrentMediaTime()` probes. Repeat the unlocked protocol above with active scripts and assets, two seconds of settling after the first long frame, and no sampled compiler overlap. Every recorded tick was visible. The control uses the alternating blocks above. In the second control sleep 100 ms inside `Content.prepareFrame` for nonzero requests.

All times are milliseconds. The columns partition the wait. Dispatch runs from input delivery to the call to `withTaskExecutorPreference`. Queue ends on entry to `Content.prepareFrame`, so it includes actor admission and executor hops. Preparation excludes snapshot recording, region extraction and indexing. Render includes obtaining a drawable and awaiting the compositor. Handoff covers the return to the main actor, preview cancellation and the final work up to submission.

| Run | Dispatch | Queue | Preparation | Snapshot | Regions | Index | Render | Handoff | Total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Neutral | 1.30 | 0.04 | 3.73 | 3.49 | 0.11 | 0.28 | 3.49 | 0.08 | 12.54 |
| Neutral delayed | 0.41 | 0.02 | 106.03 | 3.71 | 0.11 | 0.21 | 1.88 | 0.07 | 112.46 |
| Live NRK 1 | 0.40 | 1180.85 | 18.74 | 17.47 | 0.51 | 0.79 | 10.92 | 2.73 | 1232.43 |
| Live NRK 2 | 0.38 | 1104.56 | 18.31 | 17.82 | 0.42 | 0.82 | 9.98 | 1.84 | 1154.13 |
| Live NRK 3 | 0.42 | 981.05 | 18.24 | 17.77 | 0.39 | 0.80 | 8.78 | 5.67 | 1033.11 |

The injected interval measured 102.79 ms within preparation. The two control totals differed by 99.92 ms. Unaccounted time after rounding was at most 0.03 ms. Ordinary viewport paint alone took 15.84–16.34 ms within preparation on the live page. Waiting to enter preparation accounted for 95–96% of the total. The first changing submissions were already at 1,480, 1,380 and 1,240 px. All three runs reached 12,000 px. Visible Chrome reached the same offset in 1,200 callbacks with maximum timestamp and entry gaps of 17.1 and 16.4 ms. Neither submission nor callback timing measures physical display.

A separate one-second sample during startup caught the document actor executing an inserted module. Both stack samples showed a custom element upgrade callback reading geometry and triggering document layout through `ClientGeometry.currentLayout`. Three other document workers were waiting. Two samples cannot establish the share of time spent in that callback. Sampling increased the observed wait to 3.00 s, so exclude this run from the table. Issue #2566 tests whether the first preview can use committed content while the actor is busy.

### Document work before the first changing submission

On release `f0c6f6443` repeat the foreground protocol with temporary probes around synchronous script tasks, inserted modules, custom element callbacks, client box reads, layout reconstruction and scroll recording. Use the same monotonic clock for all events and the thread CPU clock within synchronous spans. Merge overlapping intervals before summing elapsed time. Count a box read and its nested layout lookup once. Never subtract CPU readings across an actor hop. The three live runs had 600 visible ticks each, no sampled build overlap and reached 12,000 px.

Times below are milliseconds relative to first input. The queue starts when the view requests document preparation at +0.39 ms in each run. The script interval is the synchronous task already running at input.

| Run | Last stationary submission | Script interval | Script CPU | Queue duration | Preparation | First change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | −116.10 | −122.08 to 1138.06 | 1259.97 | 1138.53 | 36.62 | 1187.73 |
| 2 | −114.27 | −115.92 to 34.68 | 150.58 | 34.32 | 36.71 | 82.23 |
| 3 | −117.31 | −123.20 to 1129.02 | 1251.99 | 1129.47 | 36.01 | 1177.69 |

Each final idle recording request queued at −9.12, −7.24 or −10.34 ms. Input canceled it before admission. Each returned at the end of the queue interval with no snapshot and under 0.01 ms of thread CPU. Two earlier requests per run were also canceled, one after doing 20–22 ms of recording. The on-demand snapshot within preparation cost 17.92–18.94 ms of CPU. Rendering and handoff took the remaining 12.19, 10.81 and 11.82 ms. The next revision arrived at +1238.84, +71.57 or +1236.66 ms respectively. Only run 2 changed revision before its first moving submission.

An inserted module ran in every trace. Its timing determined whether the first scroll had to wait. Each module performed 14 client box reads and four full layout rebuilds. These figures cover the whole module including work before input. The last two columns are nested within module time.

| Run | Module start | Module elapsed | Module CPU | Box reads elapsed | Rebuilds elapsed |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | −122.07 | 1260.10 | 1259.94 | 1221.13 | 1193.02 |
| 2 | 865.88 | 1314.51 | 1313.44 | 1272.77 | 1242.81 |
| 3 | −123.19 | 1252.18 | 1251.95 | 1214.41 | 1187.46 |

Between input and first change, geometry reads occupied 1102.57, 0 and 1094.30 ms respectively. The short run was executing a different script task with no geometry reads. Custom element callbacks accounted for 912–955 ms per module, overlapping geometry work. Windowed Chrome reached the same offset with 1,201 visible callbacks and a maximum callback entry interval of 12.6 ms. This measures scheduling only.

For a control, put a 24 px block before a block-level custom element and follow it with 100 sections of height 160 px. Define the element after 1.2 seconds. In its connected callback, read its offsetTop 12 times. Repeat with the preceding block set to 25 through 36 px, one change before each read. Without writes, the 12 reads cost 12.45 ms including one rebuild. With writes, they cost 75.80 ms including 12 rebuilds. Both controls had a ready preview within the two-second settling window. Issue #2570 targets reuse across these simple height changes. The live modules also had other invalidations, so the control alone cannot predict the live gain.

### Which reads still rebuild the document?

Repeat on release `9acd35caf` with the same window, idle checks and scroll schedule. Use temporary probes at the DOM dimension and rectangle getters, inline declaration writes, client geometry invalidation, candidate lookup and rebuild. Group changes by anonymous node identity since the preceding box read, starting at module entry for the first group. Record changed property names without values. An invalidation counts even when geometry was already dirty. All three foreground NRK runs had the same sequence.

| Rebuild | Trigger | Inline targets | Changes since previous read | Reuse decision |
| --- | --- | ---: | --- | --- |
| 1 | offsetWidth | 1 | One selector-state and one DOM invalidation, then overflow on the measured element | No candidate |
| 2 | offsetWidth | 2 | Right and bottom margins and maximum height on the previous element, one selector-state invalidation and overflow on the measured element | No candidate |
| 3 | offsetWidth | 2 | Same inline properties as row 2 plus 12 DOM, 48 selector-state, four other style-attribute and three child-list invalidations | No candidate |
| 4 | getBoundingClientRect | 1 | Right and bottom margins and maximum height on a different element | Provisional layout available, geometry update rejected |

The overflow writes changed both axes. Each width read was followed by clientWidth, offsetHeight and clientHeight on the same element without another rebuild. The fourth group has no intervening structural invalidation. It is the most direct opportunity for reflow with retained styles. Generalizing that path alone cannot address the first three reads.

The four rebuilds together took 1,206.56, 1,205.68 and 1,228.88 ms. First changing submissions took 1,241.13, 1,232.32 and 1,240.72 ms after input. Each run had 600 visible ticks and reached 12,000 px. Windowed Chrome reached the same offset in 1,202 visible callbacks with a maximum entry gap of 14.4 ms. These measurements include diagnostic overhead. No sampled jobs overlapped the accepted runs.

For a neutral control, use a 180 × 100 px block containing text, a following sibling and 100 trailing sections. In a custom element callback, read the block's offsetWidth, set overflow to scroll, read the four dimensions above, set right and bottom margins to 4 and 6 px and max-height to 70 px, then read the following sibling's bounding rectangle. Repeat with an empty span inserted into the block immediately after the first read.

Without insertion the initial width and final rectangle caused two rebuilds totaling 19.40 ms. A definite-size calculation handled all four intermediate dimensions. Insertion cleared the candidate and the next offsetWidth caused a third rebuild, bringing the total to 28.28 ms. Both controls rejected the final style update. Issue #2574 targets the single-block reflow while preserving fallback for structural or selector-dependent changes.

## Why the fourth module read rebuilds layout (#2577)

The change in 451e6bf0c (#2574) reduced 13 full rebuilds to one rebuild and 12 reflows in the
isolated block control. Three release trials per variant put the median time
for 13 synchronous reads at 92.92 → 57.95 ms with text and 93.67 → 57.00 ms
with an overflowing child. Live NRK still did four rebuilds per module in all
six runs, taking a median 1,204.91 → 1,205.08 ms combined.

For the fourth read, instrument the failure path of `updateGeometryStyles`
before discarding the candidate. Save the pre-invalidation match table, restore
any tentative changes, then walk the original style children with their style
parents. Compare outside elements by matched rule order and scope proximity,
recascade their styles, check for newly displayed children and compare generated
content. Count animation targets by membership in the changed subtree. This
extra traversal measures dependencies and adds latency, so exclude these runs
from speed comparisons.

Three foreground runs of the live page at 1100 × 720 and 1,200 px/s reached
12,000 px with all 600 input ticks visible each time. The shared build locks
and process monitor showed no build overlap. Chrome reached the same offset
with 1,202 visible callbacks and a maximum callback entry gap of 11.9 ms.
Callback timing does not measure frame presentation.

All three runs found the same fourth read.

- The changed element was a static, non-floating, non-replaced flex container
  under a block parent. Its right and bottom margins changed in pixels. The third
  run with sizing diagnostics identified a `calc()` maximum height, no
  transition duration or delay, no shadow root and no top-layer placement.
- Across 3,429 visited boxes, all 1,155 outside element comparisons had prior
  matches, none required scoped-rule handling and none changed matched rules.
  No outside cascaded style, generated content or hidden child visibility changed.
- All 73 animation targets were outside the changed subtree and no timeline
  synchronization was pending. Rebuilding only this subtree would discard no
  active target there. This does not establish that every animation elsewhere
  is independent of geometry.
- The direct lookup rejected the document-wide style attribute selector and
  animation flags. The ordinary traversal stopped on the target itself at the
  first changed property outside the paint-only and inset sets. All three
  changed properties meet that condition. The third run stopped
  at maximum height. Iteration order is unspecified.

### Neutral controls

In a 200 × 120 viewport use a zero-margin body, a 100 px tall overflow-auto
block containing text, an 11 px tall sibling, a 12 px tall control and an empty
block. Read the sibling's top, set right and bottom margins to 5 and 8 px and
maximum height to 70 px on the first block, then read the sibling rectangle and
first block width. The top changed from 100 to 78 px and the width became
195 px. Each row includes the initial full layout.

| Variation | Full rebuilds | Reflows | Sibling height |
| --- | ---: | ---: | ---: |
| No extra rule | 1 | 1 | 11 px |
| Style attribute selector on the control affecting its sibling | 2 | 0 | 11 px |
| Infinite opacity animation on the control | 2 | 0 | 11 px |
| Both unrelated rules | 2 | 0 | 11 px |
| Style attribute selector on the changed block affecting its sibling | 2 | 0 | 31 px |

All five cases matched fresh frames, content height and hit rectangles.

Repeat with a flex container, or use `max-height: calc(80px - 10px)`, or do
both. Each change alone forced two full layouts. With both changes, adding
the unrelated rules or the dependent sibling rule also required two full
layouts. All five variations preserved the geometry above and matched a
fresh layout.

### Next change

Keep the direct path conservative. In the ordinary traversal, defer rejection
for one static block or flex container whose only changes are physical margins
and maximum height. Rebuild the entire target subtree and rerun normal layout
so the length expression resolves against current geometry. First prove that
the rest of the cascade is unchanged, including hidden and generated content,
and reject transitions, query dependencies and animation updates that require
new boxes. Preserve the fallback if any proof fails. Measure the traversal
cost against a full rebuild before adopting this path. The other three reads
lack a candidate and need separate work.

## First motion and sustained motion after #2590

[The first-motion change](https://github.com/HelgeSverre/browser/pull/2590)
prepares a fresh recording for an expensive stationary replacement or a
previously settled frame. This makes that revision available before another
task occupies the document actor. It does not reuse the old pixels across
a revision change.

The [#2586 measurements](https://github.com/HelgeSverre/browser/issues/2586)
compare release builds `21ae0ef6d` and `f15f4e592` in three interleaved
pairs. Each accepted run stayed visible with no detected compiler overlap.
The live page used the 1100 × 720 viewport and 1200 px/s method above.
First motion measures the time from input to the first changed submission.
The last row measures the largest gap **between** changed submissions in
each run. It excludes first motion and stationary repaints at the end.

| Measurement in ms | Before | With fresh recording |
| --- | --- | --- |
| First motion during a 250 ms document task, neutral page | 237, 230, 233 | 1.32, 1.47, 1.70 |
| First motion on live NRK | 943, 1001, 871 | 6.35, 5.92, 6.05 |
| Largest subsequent gap on live NRK | 34, 39, 66 | 363, 46, 34 |

The live change cost about 61–63 ms across three recordings before input.
In a separate burst of six rapid stationary replacements only the first
was recorded. The final revision still waited 226 ms for first motion.
The visible Chrome reference advanced after 8.3 ms and its longest callback
entry gap was 10.9 ms over 1201 samples. Neither callback timing nor
submission timing measures when the monitor showed the pixels.

### Investigating a gap during motion

In the 363 ms outlier, revision 12 started at 4656 ms. Submissions reached
5680 px at 4718 ms and next changed to 6100 px at 5081 ms. The new recording
completed at 5070 ms. The original trace did not record why the intervening
previews stopped. One outlier does not establish a regression.

For [#2591](https://github.com/HelgeSverre/browser/issues/2591), distinguish
the following cases in a local release probe. Use one monotonic clock for
all stages and correlate by requested scroll position and revision.

1. Record the target and visibility at every input. Record the actual
   submitted position and preview flag in `Viewport.presentSurface`.
2. In `Viewport.presentScroll`, record the displayed and requested revisions,
   whether the frame has scroll content, and whether rendering or an existing
   preview task prevents dispatch.
3. Record compositor admission in `WindowCompositor.scroll`. If
   `ScrollContent.position` cannot project the snapped offset, check
   `snapshot.needsRasterization(at:)` at that same offset. A positive result
   means a deferred image intersects the viewport or its one-pixel guard.
   A negative result requires checking other coverage rules.
4. Compare those events with document preparation and recording start and
   end times. A long document task alone cannot explain a stall when the
   compositor can still project its retained content.

### Neutral vector coverage control

Use a 300 × 100 CSS pixel viewport and a 1300 px tall zero-margin body.
Place 16 × 16 inline SVGs at absolute vertical positions 220, 500 and
1100 px. Each should contain one filled shape. Record at the origin, paint
at 90 px, then ask the compositor to project 130 px. The first SVG enters
the visible area between those offsets. Repeat from 780 px toward 550 px
and project 490 px to exercise the second SVG in reverse. Separate SVGs
keep the first pass from warming the second. The third SVG should still
require fresh pixels if asked to project 1050 px.

On `f1444606f`, the moving paint retained a recording that could draw the
approach but could not project the newly visible vector. The candidate in
[#2600](https://github.com/HelgeSverre/browser/issues/2600) passed both
directions and kept the distant vector deferred. This checks coverage.
The contribution to elapsed time needs a separate busy-document comparison.

### Six visible runs on the live page

The 363 ms stall did **not** recur in six complete release runs on
`ffb64ee1e`. Each took 600 visible input ticks to reach 12,000 px on
NRK. Wait for two CPU readings of at least 70% idle averaging 75% or more,
hold shared locks during each run and discard detected build overlap.
Two covered runs and a visible run with only 597 ticks were excluded.
The latter had an 83.9 ms maximum gap.

| Run | Changed submissions | Largest gap (ms) | Offsets spanning it (px) | Deferred-image rejections |
| --- | ---: | ---: | --- | ---: |
| 1 | 591 | 35.4 | 11660–11700 | 0 |
| 2 | 593 | 73.8 | 7500–7580 | 4 |
| 3 | 591 | 93.1 | 7500–7600 | 5 |
| 4 | 591 | 33.7 | 9420–9460 | 0 |
| 5 | 586 | 34.2 | 10400–10440 | 0 |
| 6 | 588 | 85.0 | 7500–7580 | 4 |

On run 3 the browser recorded revision 13 near 6740 px. Revision 14
began at 5717 ms and entered frame preparation at 5928 ms. The last
changing submission before the gap was at 6238 ms. Input continued every
16–18 ms. The compositor received the existing revision 13 recording
but could not project 7520, 7540, 7560, 7580 or 7600 px. In each case
the raster coverage check failed. The revision 14 recording took 21 ms
and finished at 6318 ms. Motion resumed at 6331 ms.

All three runs with rejections first lost coverage at 7520 px. The
other three had no rejections and gaps under 36 ms. This explains the
smaller stalls here. The earlier 363 ms event lacked these probes and
cannot be attributed to the same cause with certainty. The fresh visible
Chrome reference reached 12,000 px in 1201 samples, with a maximum
callback entry gap of 13.9 ms and timestamp gap of 10.4 ms.

### Reproducing the timing gap without live content

In an 1100 × 720 viewport, use a zero-margin body 6000 px tall and one
absolutely positioned 64 × 64 inline SVG containing a filled rectangle
at y = 1500 px. When the scroll position first reaches at least 480 px,
remove the scroll listener and occupy the document task for 500 ms.
Drive 240 ticks at 20 px per tick. At 780 px the bottom of the viewport
reaches the SVG. The one-pixel guard requires raster coverage here.

Three visible release runs on `f1444606f` stopped at 760 px, rejected 16
previews and next submitted 1080 px. The gaps were 272.2, 272.8 and
271.8 ms. On `fff97815f` each run refreshed the recording once at 420 px
before the task started. This took 0.3–1.3 ms. No preview was rejected.
The worst gaps were 32.4, 33.0 and 33.0 ms. This control isolates the
timing of raster preparation. If a document task starts before coverage
can be refreshed, projection can still stall.
