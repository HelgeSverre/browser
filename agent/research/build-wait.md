# Build wait: what builds and tests cost the agents, and what reduces it (#2677)

Researched on 29 December 2026 from seven reports: three transcript analyses (Claude Code, Codex, agy), one study of SwiftPM's own levers, one survey of prior art for many agents on one machine, and two surveys of other languages (Blood, Zig and Odin; Rust and Nim). Section 7 records what was merged the same day and what a trial measured.

Confidence marks:

- 🟢 primary source read directly (upstream repository, documentation, issue, release notes, or a first-party write-up with its own measurements), or checked on this Mac.
- 🟡 blog, forum post, third-party issue or pull request, self-reported numbers, or a search summary of a page that was not opened.
- 🔴 inference by the report's author.
- "unknown" means it was not established.

Transcript numbers are 🟢 as measurements, within the limits in 1.3. Every predicted gain is 🟡 or 🔴 until section 7 says it was measured here.

## 1. What was measured and how

### 1.1 Transcript sources

| | Claude Code | Codex | agy (Google Antigravity CLI) |
| --- | --- | --- | --- |
| Store | JSONL under `~/.claude/projects/` (7 project directories) | rollout files under `~/.codex/sessions` and `~/.codex/archived_sessions` | `brain/<id>/.system_generated/logs/transcript_full.jsonl` under `~/.gemini/antigravity` and `~/.gemini/antigravity-cli` |
| Sessions | 40 with a shell call; 324 transcript files (41 top-level, 283 subagent) | 542 (20 root, 522 subagent threads) | 465 (33 top-level, 432 swarm or subagent children) |
| Period | 12-15 14:25 UTC to 12-29 19:45 UTC; none on 12-20, 12-21, 12-28 | 12-15 to 12-29; none from 12-23 to 12-27 | 12-15 14:08 UTC to 12-29 19:50 UTC; 130 sessions start on 12-19, 188 on 12-26 |
| Shell calls | 20,357 (13,368 in subagents) | 93,066 | 21,330 |
| Shell wall time | 217.5 h; 181.8 h without background servers and app launches | 394.1 h; 265.1 h without 23 commands over 1 h | 146.7 h |
| Agent time | 241.5 h active (estimate) | 518.7 h in completed turns | 309 h active (gaps capped at 10 min) |
| Duration of a command | harness `call-started` event (4,970 calls) or the assistant message time, to the result; background tasks to their completion notice | `CommandExecution` start and end in ms | `Completed At − Created At`; for background tasks the `Duration:` of the completion notice (log mtime for 139 tasks with no notice) |
| Day buckets | UTC+1 | UTC+1 | UTC |

All dates are as recorded in the transcripts. Agents reach pool worktrees with `cd`, so sessions started in the main checkout cover them.

### 1.2 Other inputs

- 350 build logs in `.build/agent-test/*.build.log` of the main checkout and 11 pool slots, 12-27 15:43 to 12-29 20:57, from all agents (2.11).
- 29 `agent:complaint` issues filed from 12-24 to 12-29 (2.12).
- `Package.swift`, `agent/worktree`, `agent/build-env.sh`, `agent/test` and the workflows, read as they stood before the changes in section 7.
- A four-target throwaway package (`Low` ← `Mid` ← `App`, `MidTests`) built on Swift 6.4.4 to check incremental behaviour and caching flags (section 3). Nothing in the project was built for the reports.
- Web research on 12-29; each claim carries its URL and mark.

The mining scripts lived in a session scratchpad and are not in the repository.

### 1.3 Method limits

- **Wall time, not CPU time.** A command counts whole under its most expensive class. Compound commands (`edit; swift test …; tail log`) put edits and log reads into build time.
- **Parallel commands are summed.** For Claude Code, merging overlaps inside each transcript lowers build and test time from 84.1 h to 78.1 h; merging across all transcripts gives 46.1 h during which at least one Claude build or test ran. For Codex, 74.6 h of machine time had at least one SwiftPM command running (average 2.1 concurrent, peak 17).
- **Polling double counts against background builds.** In Claude Code, 29.9 h of background builds in 283 tasks overlap the sleep loops that wait for them. The range for "agent time on or waiting for builds and tests" there is 93 h (overlaps merged per transcript) to 126 h (summed).
- **Classification is by regular expression** over the shell text. Builds started inside scripts land in "everything else", so build totals are a lower bound in that respect. Claude's "indirect build/test" class keys on a fixed list of wrapper names and a 30 s floor.
- **Lock waits are mostly invisible.** `lockf` blocks silently, `agent/test` printed slot messages to stderr and compiler output to a log file. Every lock or slot figure is a floor.
- **Failure counts are pattern matches on visible output.** 2,778 Codex SwiftPM commands redirect output to a log; each category is a lower bound. Test-failure counts include intended red runs.
- **Redundancy detection is strict** (any edit, python call or mutating command counts as a reason to rebuild) and is a lower bound.
- **Load averages** are samples that agents chose to print and lean toward bad moments.
- **Each analysis sees one tool.** Contention figures exclude the other two agents and everything else on the Mac. Codex has two days of data after the tooling changes of 12-22 to 12-26.
- **`agent/test` time cannot be split** into queue wait and compile time from the transcripts. For agy, reported test time explains 8.8 h of 66.8 h.
- 63 Claude background commands (18 of them builds or tests) and 71 agy background build or test tasks have no completion notice.

## 2. Cost

### 2.1 Machine and package

| Fact | Value |
| --- | --- |
| Machine | Apple M2 Max, 12 cores (8 performance, 4 efficiency), 32 GB, macOS 15.6 |
| Toolchain at measurement | Swift 6.4.4 open-source toolchain selected through `TOOLCHAINS`; `.swift-version` pins 6.4.3; Xcode 26.3, SDK MacOSX26.2 |
| Build system | Swift Build (`--build-system swiftbuild` is the default; `native` and `xcode` are deprecated) |
| Debug compile mode | explicit module builds, incremental, batch mode, `-Onone -enable-testing -g -index-store-path` (checked on the toy log) |
| Sources | 1,297 Swift files, 561,651 lines |
| Tests | 510 files, 232,332 lines |
| Targets in `Package.swift` | 63: 28 library targets (2 in C), 8 executables (7 products), 27 test bundles. Two other reports say "33 source modules, 29 test bundles, 7 executables" (section 8) |
| External packages | one (`terminal`); no plugins, no macros, no swift-syntax |
| `unsafeFlags` | `JavaScript` (`-enforce-exclusivity=unchecked` in release), `ContentBlocking` and `VP8` (`-O` in debug), `CWebRTCDTLS` (OpenSSL paths) |
| Longest dependency chain | 8 deep: `Platform → DOM → CSS → Layout → Web → Automation → Browser → BrowserTests` |
| `Web` | depends on 11 targets; is under `Automation`, `Browser`, `Snapshot`, `Benchmarks`, `WebAPIInventory`, `WPTSupport` and six test bundles |
| Imports | 4,774 plain imports, 2 `public import`, 444 `@testable import` |
| Disk on 12-29 | 5.6 GiB free of 926 GiB; `.build` 6.1 GB in the main checkout and 24.6 GB across 11 pool slots (0.02 to 4.0 GB each); free space seen at 352 MiB |
| Per checkout, unshared | `ModuleCache.noindex` 948 MB and `SDKExplicitPrecompiledModules` 747 MB in the main checkout; `CompilationCache.noindex` 0 B |

| Module | Files | Lines |
| --- | ---: | ---: |
| `Sources/Web` | 310 | 141,462 |
| `Sources/JavaScript` | 158 | 136,520 |
| `Tests/WebTests` (one bundle, 1,714 tests) | 158 | 79,903 |
| `Sources/Layout` | 109 | 65,162 |
| `Sources/CSS` | 68 | 43,790 |
| `Sources/Browser` | 183 | 39,383 |
| `Tests/LayoutTests` | 75 | 38,239 |
| `Tests/BrowserTests` | 63 | 25,964 |
| `Tests/JavaScriptTests` | 30 | 23,513 |
| `Sources/Platform` | 7 | 11,259 |
| `Sources/DOM` | 39 | 11,046 |

- `Web` and `JavaScript` hold half of all source lines.
- `Platform/PublicSuffixRules.generated.swift` has 10,619 lines and sits in the module everything depends on. At least 40 files exceed 2,500 lines.

### 2.2 Headline per agent

| Measure | Claude Code | Codex | agy |
| --- | --- | --- | --- |
| Build and test commands | 2,677 | 7,141 | 3,351 |
| Build and test wall time | 84.1 h | 156.3 h | 102.0 h |
| Share of shell wall time | 46% of 181.8 h | 39.7% of 394.1 h; 56.5% of 265.1 h | 70% of 146.7 h |
| Sleep loops waiting for a build, test or job | 41.9 h (23%) in 913 commands | 3.1 h pure sleep or poll commands; 7.8 h in poll loops of any class | 0.7 h in shell; 643 `manage_task status` calls and 429 "still running" notices |
| Share of agent time | 126 h of 241.5 h active when summed with polling | 129.5 h with a SwiftPM command running, 25% of turn time; about 105 h (20%) with no other command running | 33% of 309 active hours |
| Median / p90 command | 15 s / 1 min 04 s in week 1; 1 min 12 s / 7 min 03 s in week 2 | 20.5 s / 198 s overall | `agent/test` 31 s / 308 s |
| Commands of 5 min or more | 296, 46.4 h (55% of build and test time) | 363, 62.7 h (40%) | 363 `agent/test` calls of 3 min or more |
| Non-zero exits | not counted | 1,991 (27.9%), 45.3 h | 1,051 (31%), 44.4 h |
| Running at once | 98.8 h of shell time once overlaps across transcripts are merged, from 179.6 h | peak 17 SwiftPM commands | up to 9 build or test commands; 23 h with two or more |

- The three build and test totals add up to 342.4 h in two weeks. The definitions differ per tool and parallel commands are summed.
- An agy session sized the whole machine for 48 hours around 12-25 from all three tools' transcripts: 1,306 build or test runs, builds in 30 of 48 hours, up to 7 sessions building at once, 14 active worktrees, about 64 GB of build output, load average 23 to 35.
- Load averages printed in Claude sessions from 12-22 on (673 samples): median 24.9, p90 67.5, 428 above 16 and 248 above 32 on 12 cores.

### 2.3 Wall time per command class

Claude Code (shares of 217.5 h):

| Class | Calls | Total h | Share | Median | p90 | Max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| sleep and polling loops | 1,096 | 47.9 | 22.0% | 1m41s | 7m00s | 48m12s |
| run a built binary | 275 | 27.0 | 12.4% | 6s | 2m10s | 10h30m |
| indirect build or test (through a wrapper or script) | 364 | 26.0 | 12.0% | 2m32s | 8m55s | 2h19m |
| `agent/test` | 575 | 21.4 | 9.8% | 56s | 6m37s | 49m01s |
| `swift build` | 862 | 20.4 | 9.4% | 23s | 4m13s | 27m38s |
| `swift test` | 820 | 15.4 | 7.1% | 23s | 2m29s | 37m07s |
| `agent/layout-atlas` | 23 | 0.7 | 0.3% | 27s | 5m47s | 6m18s |
| everything else | 11,647 | 42.0 | 19.3% | 1s | 10s | 1h23m |

- Not shown: git 3,316 calls (10.0 h), `swift-format` 384 (2.6 h), CI watch 23 (2.0 h).
- Polling waits for a build or test named in the command (516 calls, 20.1 h), a job marker or log file (402, 22.3 h; some of it benchmarks or subagent results), CI (41, 0.5 h) or other things (121, 5.0 h).
- Release builds: 248 commands, 12.3 h, median 1 min 32 s, p90 7 min 18 s.
- By checkout: main 556 commands (23.4 h), `.claude/worktrees/*` 1,224 (30.2 h), pool slots 825 (29.0 h).

Codex (shares of 394.1 h, and of 265.1 h without the long-lived commands):

| Class | Calls | Total h | Median s | p90 s | Max s | Share | Share without >1 h |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `swift test` | 5,133 | 94.9 | 18.7 | 171 | 11,336 | 24.1% | 33.9% |
| `swift build` | 1,092 | 34.9 | 42.0 | 278 | 4,917 | 8.9% | 12.7% |
| `agent/test` | 485 | 22.5 | 69.9 | 483 | 1,843 | 5.7% | 8.5% |
| `agent/layout-atlas` | 81 | 2.2 | 36.4 | 273 | 834 | 0.6% | 0.8% |
| `swiftc` ad-hoc probes | 2,150 | 35.5 | 1.4 | 19 | 49,462 | 9.0% | 1.9% |
| run a built binary | 2,123 | 14.7 | 0.5 | 23 | 1,840 | 3.7% | 5.5% |
| pure sleep or poll loops | 435 | 3.1 | 25.1 | 52 | 470 | 0.8% | 1.2% |
| all SwiftPM-invoking | 7,141 | 156.3 | 20.5 | 198 | 11,336 | 39.7% | 56.5% |

- 677 release-configuration commands take 33.9 h (median 90 s, p90 398 s).

agy:

| Class | Calls | Background | Total h | Median s | p90 s | Max s | Non-zero exit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `agent/test` | 2,085 | 1,417 | 66.8 | 31 | 308 | 1,935 | 680 |
| benchmarks | 976 | 402 | 26.1 | 7 | 264 | 10,406 | 89 |
| `swift test` | 867 | 673 | 24.0 | 30 | 178 | 10,570 | 306 |
| `swift build` | 285 | 205 | 9.5 | 40 | 292 | 1,416 | 50 |
| run a built binary | 589 | 103 | 2.6 | 2 | 24 | 3,040 | 38 |
| `agent/layout-atlas` | 44 | 27 | 1.2 | 19 | 154 | 1,573 | 7 |
| sleep and poll loops | 124 | 56 | 0.7 | 10 | 48 | 234 | 8 |

- 132 of the 147 command-hours ran as background tasks, so the agent was not blocked for all of it.
- 403 release-configuration commands took 32.7 h, benchmark chains included; 131 of 285 `swift build` calls were `-c release`.
- 1,035 of the `agent/test` calls (50%) include `SourceIndependenceTests`.

### 2.4 Duration distributions

| Agent and class | Under 1 min | 1 to 5 min | 5 to 15 min | Over 15 min |
| --- | --- | --- | --- | --- |
| Claude `swift build` (853) | 558, 2.4 h | 228, 8.3 h | 63, 8.3 h | 4, 1.4 h |
| Claude `swift test` (811) | 615, 3.5 h | 156, 5.4 h | 36, 4.9 h | 4, 1.5 h |
| Claude `agent/test` (574) | 297, 1.6 h | 199, 7.8 h | 74, 9.7 h | 4, 2.4 h |
| Claude indirect (364) | 71, 0.8 h | 185, 7.3 h | 105, 14.2 h | 3, 3.7 h |
| Claude, all build and test (2,677) | 1,601, 8.4 h | 780, 29.2 h | 281, 37.4 h | 15, 9.0 h |
| Codex `swift build` | 614, 2.5 h | 383, 14.1 h | 78, 10.6 h | 17, 7.7 h |
| Codex `swift test` | 3,585, 14.7 h | 1,376, 51.4 h | 160, 20.3 h | 12, 8.5 h |
| Codex `agent/test` | 226, 1.1 h | 173, 7.2 h | 76, 10.8 h | 10, 3.4 h |
| Codex, all SwiftPM | 4,802, 19.3 h | 1,976, 74.4 h | 324, 43.1 h | 39, 19.6 h |

agy uses other buckets:

| Class | n | p50 | p75 | p90 | p99 | <10 s | 10–60 s | 1–3 min | 3–10 min | 10–30 min | >30 min |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `agent/test` | 2,085 | 31 s | 119 s | 308 s | 1,168 s | 568 | 729 | 425 | 283 | 78 | 2 |
| `swift test` | 867 | 30 s | 93 s | 178 s | 765 s | 178 | 378 | 227 | 69 | 11 | 4 |
| `swift build` | 285 | 40 s | 148 s | 292 s | 1,229 s | 72 | 83 | 77 | 42 | 11 | 0 |

Compiler-reported "Build complete" times, where the line reached the transcript:

| Agent | Builds | Sum | Median | p90 | Max | Note |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Claude Code | 585 | 14.1 h | 29 s | 4 min 36 s | over 15 min (1) | week 1 median 6.5 s, p90 46 s (148); week 2 median 56 s, p90 5 min 22 s (436) |
| Codex | 2,928 lines in 2,551 commands | 36.8 h | 6.7 s | 128 s | 910 s | 1,339 under 5 s, 913 of 5–60 s, 603 of 1–5 min, 73 over 5 min |
| agy | 709 | 11.0 h | 18 s | 165 s | 668 s | debug (609) p50 15 s, p90 126 s, 7.5 h; release (100) p50 117 s, p90 310 s, max 534 s, 3.6 h |

### 2.5 Compile against test inside a command

| Measure | Value |
| --- | --- |
| Claude: 890 foreground test commands that print a test time | 17.3 h wall, 6.4 h test execution (37%); the other 63% is compiling, linking or queueing |
| Claude: 357 foreground commands that print a build time | 7.2 h wall, 4.1 h reported build |
| Codex: 1,654 `swift test` commands with both times | 24.1 h: 15.1 h compile and link, 2.8 h test execution, 6.5 h neither (planning, lock waits, bundle discovery, launch) |
| Codex: test execution reported in 4,179 commands | 15.9 h, median 0.9 s |
| Codex: 555 `swift test` runs with under 3 s of build | median 3.9 s in total, 1.6 s of it overhead |
| agy: 3,524 Swift Testing runs | 12.6 h, p50 0.3 s, p90 20.6 s |
| agy: `agent/test` | 66.8 h wall, 8.8 h reported test time; about 57 h is build, slot or lock wait and SwiftPM overhead combined |
| Earlier analysis in a Claude session on 12-22, all three tools, 12-15 to 12-22 | 79 h on builds and tests; in the 2,025 commands that logged a build time, compiling took 77% and running tests 7% |
| Issue #1506 on 12-22 | "about 28% of their active time on builds and tests" |

### 2.6 Lock and queue waits

The lock regime changes three times: SwiftPM's own `.build` lock only (to 12-25); one global `build.lock` around all of `agent/test` (PR #1693, 12-25 16:19 UTC, to PR #2319, 12-26 21:19 UTC); memory-aware build and test slots (from PR #2319).

| Signal | Claude Code | Codex | agy |
| --- | --- | --- | --- |
| "Another instance of SwiftPM is already running" printed by a build or test command | 21 commands (15 on 12-22), 0.3 h command time | 190 commands, 2.1 h command time as an upper bound; for the 100 with a build time, 1.0 h beyond build and test (median 8 s, p90 108 s). 1,885 sightings in any output, 1,036 of them on 12-17 | 17 commands |
| `build-slots:` messages | 2 commands, 33 lines, about 8 min; 1 critical-pressure pause | 44 commands, 416 lines (340 throttled by memory, 76 all slots busy), about 1.6 h of 3.4 h; median 45 s, p90 360 s, max about 22 min | 47 commands: 224 `waiting`, 257 `throttled by memory`, 1 pause; about 113 min; median 65 s, p90 7 min, max 14 min |
| Global `build.lock` window | not separable | no sessions in that window | 1,268 `agent/test` calls, 36.2 h, 1.1 h of it reported test time; 19% of calls spent over 2 min outside build and test time, the worst 32 min |
| Hand-written `lockf` around commands | 163 commands, 2.5 h | 801 commands, 33.2 h (23 h in SwiftPM classes) on 12-28 and 12-29; waiting part unrecorded | 609 commands |
| Self-written queues | `heavy` wrapper: 412 commands, 17.2 h on 12-24 and 12-25; 38 commands returned still queued or running (5.5 h, 2.5 h never left the queue); `heavy wait` 52 calls, 2.7 h; `wf/await.zsh` 111 calls, 7.1 h | none found | swarm lock `/tmp/agy-swarm-build.lock` |
| `nice` or `taskpolicy -b` | 371 commands, 11.3 h | not counted | not counted |
| Process and memory checks (`pgrep swift-build`, `memory_pressure`, `uptime`) | 888 commands | 1,735 commands (859 on 12-28 and 12-29) | not counted |
| Harness wait tools | Monitor 2, ScheduleWakeup 3 | `wait` 3,192 calls, 2.8 h; `sleep` 240 calls, 7.8 h; `wait_agent` 2,176 calls, 18.1 h (subagents, not builds) | 32 `schedule` timers (7,765 s); 2,279 `swarm_wait` calls |

- Directly attributable waiting is small where it is visible: about 2.6 h in Codex and about 113 min in agy. Claude's explicit queue waiting is about 15 h (unfinished `heavy` windows, `heavy wait`, `await.zsh`), with overlap against the build time that cannot be separated.
- Claude agents wrote at least four ad-hoc queues or wrappers in one week (`heavy`, `wf/check.zsh` with `await.zsh`, `js-speed/suite`, plain `lockf`).
- An agy agent found that wrapping `agent/test` in an external file lock deadlocks it against its own internal lock.

Codex command duration by the number of other Codex SwiftPM commands already running (a correlation; busy periods also contain more cold builds):

| Others running | `swift build` median / p90 (n) | `swift test` median / p90 (n) | `agent/test` median / p90 (n) |
| --- | --- | --- | --- |
| 0 | 15 s / 372 s (402) | 9 s / 113 s (1,698) | 49 s / 472 s (156) |
| 1 | 55 s / 247 s (282) | 17 s / 142 s (1,350) | 70 s / 379 s (148) |
| 2–3 | 59 s / 261 s (270) | 28 s / 185 s (1,327) | 101 s / 540 s (154) |
| 4–7 | 71 s / 240 s (108) | 46 s / 263 s (639) | 105 s / 498 s (27) |
| 8 or more | 73 s / 575 s (30) | 173 s / 680 s (119) | — |

Time at each level: 38.3 h with one SwiftPM command, 17.5 h with two, 8.8 h with three, 10.0 h with four or more.

### 2.7 Failure taxonomy

Counts are commands whose visible output matches. "First cause" counts each failing command once.

| Category | Claude Code | Codex | agy |
| --- | --- | --- | --- |
| Compile error in Swift sources | 106 commands, 331 error lines, 1.0 h | 590 commands, 4.8 h; median 7 s to the error, p90 77 s; 75 over 1 min, 7 over 5 min. As first cause: 468, 4.0 h | first cause of 501 (48% of failures), 15.7 h |
| C compile error | — | 25, 0.1 h, all the missing OpenSSL header in fresh worktrees | — |
| Test failure reported | 528 commands | 1,342 commands, 35.8 h. As first cause: 936, 26.7 h | first cause of 408 (39%), 22.3 h |
| Non-zero exit with no recognisable cause | — | 474, 11.6 h | 95 (9%), 3.5 h |
| Tool timeout hit, command moved to the background | 130 commands, 60 of them build, test or polling (7.5 h); limits hit: 120 s 72 times, 600 s 27, 180 s 7, 590 s 5; 96 more moved for other reasons | — | 429 "still running after N s" notices |
| `timeout` wrapper, exit 124 | 19, 1.6 h | 1 (40 s); 992 SwiftPM commands carry a `timeout` wrapper (24.1 h) | 10 with timeout text, 0.8 h (test-level waits) |
| Killed or interrupted | no build visibly killed | SIGTERM 19 (1.0 h), SIGINT 24 (1.0 h), SIGKILL or lost exit status 8 (0.3 h); three clusters where several sessions lost commands in the same minute | 116 `manage_task kill`; 71 background tasks with no completion notice |
| Out of memory, explicit | none | none | none |
| Output piped into `tail`, `grep` or `head` | 1,228 of 2,325 direct build and test commands, 20.4 h; 90% in week 1, 23% in week 2 | 307 with no log file (1.1 h); 2,778 redirect to a log | 127 |
| Module cache, stale artefacts | 6 commands, none a stale module: disk full and one `no such module 'Platform'` | 1 (`.pcm` "Operation not permitted") | 3 (two missing modules, one cached-manifest disk I/O error) |
| Disk full | 2 examples on 12-22 | 1, 0.2 h (a 776 s release test build) | 2 as first cause; 3 commands in all, on 12-21 |
| Linker failure | 4 | 8, 0.1 h | "failed due to signal" in 19 commands; first cause of 3, 1.3 h |
| Compiler crash | — | 3 | — |
| Test process crash | 23, 0.9 h | 45, 0.3 h (signal 5: 19, signal 10: 14, signal 11: 1) | 24, 0.5 h |
| Test bundle load failure | 9 | 3 | 5 |
| Filter matched no test | 8 | 22, 0.2 h | 5 |
| Input file modified during the build | — | 36, 0.8 h | — |
| Flaky: failed, then passed with no edit | 2 | 14, 0.3 h | not measurable (102 failed commands rerun verbatim, none passed without an edit) |
| Repeat loops around tests to chase hangs and flakes | 231 commands, 8.4 h | — | — |
| Build output wiped (`rm -rf .build`, `swift package clean`) | 27 | 26 (12 on 12-28 and 12-29, mostly to free disk) | 53 |
| zsh errors (`no matches found`, parse errors) | 354 commands, 18 of them build or test (0.9 h) | — | — |
| `swift-format` errors | 21 of 815 commands | 61 with rule errors | — |

- Tooling failures in the classic sense (module cache, linker, bundle loading) are rare in all three. The cost is waiting.
- Memory shows up as slot throttling and one critical-pressure pause, never as a killed compiler. The Mac rebooted once on 12-23; the crash logs show memory exhaustion led by processes outside this project's builds, with compiler processes at 1 to 2 GB each.
- One orphaned `swiftpm-testing-helper` ran at 100% CPU for 20.5 h in an agy swarm worktree.
- Tests are load-sensitive: on 12-22 one web test group passed 6 of 6 runs at a load average of 69 to 124 with a fix and failed 7 of 8 at 27 to 49 without it.

### 2.8 Redundant work and build scope

Exact repeats of a build or test command with no edit in between:

| Pattern | Claude Code | Codex | agy |
| --- | --- | --- | --- |
| All strict repeats | 33, 0.7 h | 357, 8.4 h (5% of SwiftPM time) | — |
| After a successful run | 11, 0.4 h | 152, 3.8 h (median 16 s) | — |
| After a failed run | 9, 0.1 h | 205, 4.6 h (median 25 s) | 102 test-failed commands rerun verbatim |
| After a run piped into a filter | 10 (26 by a looser match, 0.2 h) | 13, under 0.1 h | — |

Exact repeats are not where the time goes. Scope is:

| Invocation | Claude Code | Codex | agy |
| --- | --- | --- | --- |
| `swift test --filter` (builds every test bundle and executable first) | 797 commands, 14.7 h (592 in week 1, 205 in week 2); 522 without `--skip-build` or `--test-product`, 8.4 h | 4,220, 73.2 h, median 19 s, p90 160 s; none after 12-22 | 629 without `--test-product` before PR #1507, 1 after |
| `swift test`, whole suite | 23, 0.7 h | 302, 7.5 h | — |
| `swift test --skip …` only | — | 188, 5.3 h | — |
| `swift test --skip-build` | — | 347, 8.3 h | — |
| `swift build --build-tests` | 427 commands, 10.4 h; 177 of them in week 2, after AGENTS.md advised against it | 13, 0.6 h | — |
| `swift build --product` or `--target` | 508, 14.2 h | 1,032, 33.6 h, median 46 s, p90 279 s | — |
| bare `swift build` | 172, 1.3 h | 66, 0.4 h | — |
| `agent/test` | 575, 21.3 h; 189 with `-p <whole bundle>`, 8.7 h | 506, 23.1 h, median 66 s, p90 464 s | 2,085, 66.8 h |
| release builds | 8 in week 1, 247 in week 2 (12.5 h) | 677, 33.9 h | 403, 32.7 h |

- In Codex, about 86 h (55% of SwiftPM time) went to `swift test` forms that build all test bundles. That is an upper bound on what a narrower build saves.
- `agent/test` builds the whole bundle of each named test; a filter narrows execution only.

### 2.9 Cold checkouts

| Measure | Value |
| --- | --- |
| Codex: first SwiftPM command in a fresh checkout | 582 checkouts, 24.6 h, median 103 s against 23 s for later commands; about 21 h above the warm median |
| Codex, `~/.codex/worktrees/*` (12-16 to 12-19) | 414 checkouts, median 115 s, p90 273 s, 19.3 h |
| Codex, sibling worktree folders (12-20, 12-21) | 59, 42 s / 322 s, 2.0 h |
| Codex, nested `agent/output/*` | 83, 33 s / 117 s, 1.2 h |
| Codex, pool slots (12-28, 12-29) | 10, 487 s / 978 s, 1.7 h; 733 commands ran in those 10 slots |
| Codex, before the pool | 763 worktree creations; a checkout served a median of 6 SwiftPM commands, 119 checkouts three or fewer |
| Claude: reported builds of 4 min or more | 76, 9.1 h: 50 in `.claude/worktrees/*`, 14 in the main checkout or elsewhere, 12 in pool slots; longest 917 s, 887 s, 831 s |
| Claude: first build or test command per worktree | 64 Claude worktrees: median 32 s, p90 4 min 34 s. 11 pool slots: median 1 min 07 s, p90 8 min 51 s |
| Claude: later commands | pool slots median 1 min 08 s, p90 6 min 26 s; Claude worktrees 24 s, 4 min 37 s. Pool slots were used on the heaviest days |
| Claude: worktrees created | 46 `agent/worktree new`, 34 `git worktree add` |
| An agent's direct measurement on 12-22 | new worktree, cold build 150 / 271 / 531 s against 4 s for a reused worktree at the same commit |
| PR #1507 measurement on 12-22 | first `WebTests` suite in a new checkout 213 s, 7 s on a warm slot |

### 2.10 Trend

Claude Code by week (background servers excluded; "build-poll" is polling for a build, test or job marker):

| Period | Sessions | Transcripts | Bash h | Build/test cmds | Build/test h | Build-poll h | Share | Median | p90 | Build+poll h per session | Cmds ≥ 5 min | cwd main / claude-wt / pool |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| Week 1 (12-15 to 12-21) | 13 | 55 | 19.1 | 921 | 9.1 | 0.6 | 51% | 15s | 1m04s | 0.8 | 16 | 219 / 702 / 0 |
| Week 2 (12-22 to 12-28) | 25 | 215 | 161.8 | 1,747 | 74.1 | 41.3 | 71% | 1m12s | 7m03s | 4.6 | 277 | 337 / 522 / 795 |
| 12-29 (partial) | 2 | 3 | 0.9 | 30 | 0.8 | 0.0 | 88% | 50s | 5m14s | 0.4 | 3 | 0 / 0 / 30 |

Claude Code by day: build and test time peaks at 27.3 h on 12-25 (633 commands, 115 of 5 min or more) and 17.7 h on 12-22 (415 commands, 67 of 5 min or more); build-poll time peaks at 18.1 h on 12-26. The median printed load average is 30.5 on 12-22, 22.0 on 12-23, 18.2 on 12-24, 15.6 on 12-25 and 10.6 on 12-26.

Codex by day (days with over 20 h of SwiftPM time or the first day after the gap) and by period:

| Day | Sessions | Build sessions | SwiftPM calls | SwiftPM h | h per build session | Median s | p90 s | Calls ≥ 5 min | Turn h | SwiftPM h / turn h |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 12-16 | 123 | 117 | 2,348 | 23.3 | 0.20 | 10 | 95 | 18 | 41.2 | 0.56 |
| 12-17 | 112 | 97 | 1,643 | 51.0 | 0.53 | 66 | 243 | 110 | 53.1 | 0.96 |
| 12-20 | 102 | 42 | 1,032 | 24.0 | 0.57 | 32 | 230 | 55 | 117.6 | 0.20 |
| 12-28 | 44 | 24 | 294 | 19.4 | 0.81 | 48 | 669 | 66 | 117.8 | 0.16 |
| 12-29 | 31 | 24 | 509 | 22.5 | 0.94 | 56 | 472 | 97 | 41.5 | 0.54 |
| 12-15 to 12-20 | | 285 | 6,127 | 108.3 | 0.38 | 18 | 167 | 187 (3%) | | 0.41 |
| 12-21 to 12-27 | | 7 | 211 | 6.1 | 0.87 | 58 | 252 | 13 (6%) | | 0.06 |
| 12-28 to 12-29 | | 47 | 803 | 41.9 | 0.89 | 54 | 543 | 163 (20%) | | 0.26 |

Reading:

- Claude: build wait per session rises about sixfold from week 1 to week 2 and the median command about fivefold. The step is on 12-22, when five or more sessions run in parallel and the disk fills.
- Codex: the median command triples (18 s to 54 s), the p90 more than triples, and one command in five takes over five minutes on 12-28 and 12-29. Calls per build session fall from 21 to 17.
- `agent/test` (12-22), pool worktrees (12-22 and 12-23) and build slots (12-25 and 12-26) change the mix: filtered `swift test` disappears, piping falls from 90% to 23%. They do not bring durations back down: Claude's p90 stays between 5 and 8 minutes on every busy day after 12-22.
- From 12-24 the wait moves from visible build commands into wrappers and polling: 412 `heavy` commands on 12-24 and 12-25, then 363 polling commands (20.2 h) on 12-26.
- Three causes change at once and cannot be separated: the codebase grows (3,855 commits in two weeks), concurrency grows (55 Claude transcripts in week 1, 215 in week 2, plus the other two tools), and release builds become routine.
- Three Claude sessions account for 86.6 h of the 126 h. The median session has 1.0 h of build plus poll, the mean 3.2 h.

### 2.11 Build logs on disk, 12-27 to 12-29

350 `agent/test` build logs from all agents: 314 completed, 36 failed.

- Build time: p50 14 s, p75 41 s, p90 131 s, max 670 s, sum 4.0 h.
- 135 builds under 10 s take 4 minutes in total. 57 builds over one minute take 180 of the 239 minutes.
- 90 no-op builds have a median of 0.5 s.
- Builds that recompile `Web`: 49, median 137 s, 144 minutes in total. Builds that do not: 265, median 9 s, 95 minutes.
- Builds that recompile a low module (`DOM`, `CSS`, `HTML`, `Layout`, `Networking`) have medians of 143 to 168 s, because they pull `Web` along.
- The logs carry no per-module timings.

| Bundle | Builds | p50 s | p90 s | Max s | Total min |
| --- | ---: | ---: | ---: | ---: | ---: |
| `WebTests` | 55 | 46 | 262 | 594 | 92 |
| `BrowserTests` | 27 | 123 | 415 | 670 | 78 |
| `JavaScriptTests` | 63 | 23 | 50 | 95 | 27 |
| `LayoutTests` | 10 | 69 | 227 | 227 | 15 |
| `NetworkingTests` | 15 | 13 | 54 | 115 | 7 |
| `CSSTests` | 20 | 2 | 77 | 84 | 6 |
| `SourceIndependenceTests` | 88 | 0 | 6 | 28 | 3 |

`WebTests` and `BrowserTests` are 26% of the builds and 71% of the build time.

`agent/output/**/*.log` across the main checkout and pool slots holds 1,892 "Build complete" lines, 46.7 h in total, max 975 s: 614 under 10 s, 518 of 10–60 s, 471 of 1–3 min, 255 of 3–10 min, 34 over 10 min. These are not deduplicated.

### 2.12 Complaint issues and earlier build-speed work

29 `agent:complaint` issues from 12-24 to 12-29: 5 about build wait (#1676, #1764, #2316, #2457, #2538), 4 about build tooling (#1690, #1763, #2473, #2530), 8 about flaky tests (#1675, #1722, #2288, #2392, #2553, #2642, #2656, #2662), 9 about other tooling, 3 not about tooling.

| Issue | Stated cost | Root cause | Outcome |
| --- | --- | --- | --- |
| #1676 | 35 min (five release builds of 278–564 s) | every probe needs a release rebuild | `Benchmarks --trace-layouts` added |
| #1690 | 30–45 min across five workers; cold `WebTests`, `BrowserTests`, `Snapshot` builds 8–13 min | no `-j` cap or shared lock | PR #1693: `-j 4` and a global `build.lock` |
| #1764 | 3–4 min per 10-PR batch | `SourceIndependenceTests` rescans the tree slowly | PR #1766: 17 s → 0.17 s; about 7 s of SwiftPM overhead remains |
| #2316 | 45+ min; one 6.4 s test run waits 24 min 22 s | the #1693 lock is held through test execution | PR #2319: memory-aware slots, build and test split |
| #2457 | 31 min in the body, about 2 h more in ten comments (18 min throttled for a 0.23 s test; 7 min wait for a 0.4 s test; two 10–12 min release rebuilds after another task replaced a slot's artefacts) | cold slots, 3 build slots, release builds outside the governor | closed 12-29 as physical contention |
| #2538 | 4 min 28 s build for a 5.1 s filtered run | a filter still builds the whole bundle | closed as a SwiftPM constraint |
| #2530 | 3+ min, polluted timings | benchmark lock released before the build | PR #2601: `agent/with-benchmark-lock` |

Flake complaints mostly name machine load as the trigger (#1675: tests take 45–47 s at load average 60 and a 5 s window expires).

| When | Change | Measured result |
| --- | --- | --- |
| 12-22, PR #1507 (#1506) | `agent/test` builds one bundle through `--test-product`; `agent/worktree` pool | declaration edit in `Web` 83 s → 30 s, in `CSS` 110 s → 11 s; first `WebTests` suite in a new checkout 213 s → 7 s on a warm slot |
| 12-22, PR #1510 (#1508) | `SourceIndependenceTests` in a dependency-free bundle | empty build folder 196 s → 27 s; after a `DOM` change 107 s → 14 s |
| 12-23, PR #1549 (#1547) | `agent/test` keeps logs and prints a summary; stale main checkout gave agents an old AGENTS.md | raw `swift test --filter` disappears from agy transcripts |
| 12-25, PR #1693 | `-j 4` and a global `lockf` | less oversubscription, then the queueing of #2316 |
| 12-26, PR #2319 | memory-aware build and test slots | worst queueing gone; waits continue (#2457) |
| 12-29, PR #2601, PR #2615 | benchmark lock wrapper; warm release slot preference | mitigations |

A shared compile cache, splitting test targets and splitting `Web` were out of scope in #1506 and #1547 and were never attempted before this research.

An agent measured on 12-22 that changing a function body in `Web`, `DOM` or `CSS` uses 3 to 6 s of compiler CPU and adding a public method to `StyleSheet` uses 198 s.

### 2.13 Structural bottlenecks

1. **Two giant modules and one giant test bundle.** Touching `Web` costs a median 137 s against 9 s otherwise, and one test costs the whole `WebTests` bundle.
2. **A deep, narrow dependency chain.** A declaration change low down recompiles nearly everything.
3. **Nothing is shared between checkouts** on 6.4.4: each has its own objects, module cache and about 1.7 GB of identical SDK modules.
4. **The governor saw only part of the load.** Three build slots at `-j 4` covered `agent/test` and `agent/layout-atlas`; plain `swift build`, release builds, `agent/worktree warm` (at `-j 12`) and benchmarks bypassed them. The gate was a polling `lockf` with no order, owner or estimate.
5. **Release builds** are whole-module: p50 117 s, p90 310 s for agy, up to 885 s cold; a slot's release artefacts are overwritten when the slot is reused.
6. **No build telemetry.** Wait and compile time had to be inferred from leftover logs.
7. **Disk is full.** Disk-full build failures are on record in all three tools.
8. **Per-invocation overhead.** `agent/test` runs two SwiftPM invocations per bundle, and `swift test list` enumerates the whole bundle before a filtered run.

## 3. What SwiftPM can and cannot do

Checked on Swift 6.4.4 unless stated. "Toy" means the four-target throwaway package.

### 3.1 Plugins

Sources: [Plugins](https://docs.swift.org/latest/documentation/packagemanagerdocs/plugins), [Writing a command plugin](https://github.com/swiftlang/swift-package-manager/blob/release/6.4.4/Sources/PackageManagerDocs/Documentation.docc/Plugins/WritingCommandPlugin.md), [Writing a build tool plugin](https://github.com/swiftlang/swift-package-manager/blob/release/6.4.4/Sources/PackageManagerDocs/Documentation.docc/Plugins/WritingBuildToolPlugin.md).

- A build tool plugin returns generator commands for one target; its outputs are generated sources and resources. It cannot replace the compile step, add compiler flags or wrap the compiler. 🟢
- A command plugin is a custom `swift package <verb>` that can ask SwiftPM to build or test and act on the result. Its extra flags equal `-Xswiftc` on the command line. 🟡
- Every plugin runs in a sandbox with no network and writes only inside its work directory, so it cannot fill a machine-wide cache without `--disable-sandbox` or an explicit write permission. 🟢 for the sandbox.
- A command plugin runs inside a `swift package` process that already holds the scratch-directory lock, sees no other worktree and has no control over the scheduler. 🟡

Verdict: plugins extend what a build produces. The problems here concern how the build runs: cache reuse across paths, scheduling across processes, memory. An external wrapper such as `agent/test` has more power than a command plugin: no sandbox, no lock held, free choice of flags, order and slots. A build tool plugin is only worth considering to replace hand-run generators such as `SpecGen`, which is unrelated to build speed.

### 3.2 Swift Build backend

- Swift Build is the SwiftPM default on `main` since March 2026 ([forum](https://forums.swift.org/t/swiftpm-development-update-default-build-system-change/85548) 🟢) and in the 6.4 release (2026-09-15 per a [news item](https://faun.dev/news/swift-64-makes-swift-build-the-swiftpm-default-subprocess-hits-10/) 🟡). `--build-system native` prints a deprecation warning; removal was planned for 2026H2 ([forum](https://forums.swift.org/t/swiftpm-on-swift-build-october-update/82889) 🟡).
- **No daemon.** SwiftPM hosts the build service in-process and closes it at the end of each command (`SwiftBuildSystem.swift` on `release/6.4.4` 🟢). Each invocation reloads the package graph, regenerates the PIF and re-plans. swift-driver's README lists compile servers as a roadmap experiment only. 🟡
- **No-op overhead grows with the target count.** 39 s against 6 s native on a 554-target graph ([swift-institute/Issues#324](https://github.com/swift-institute/Issues/issues/324) 🟡); about 9.7 s against 0.4 s on 150 local packages and 11.5 to 12.1 s against 4.9 to 6.7 s on 198 packages, still present in 6.5 and 6.6 snapshots ([rule-codes/toolchain-issues#76](https://github.com/rule-codes/toolchain-issues/issues/76), citing [swift-build #1111](https://github.com/swiftlang/swift-build/issues/1111) 🟡). The toy no-op takes 0.5 s; this package is unmeasured.
- **Test targets compile one at a time** under `swift build --build-tests`; `-j 32`, `--disable-xctest` and `--disable-index-store` do not help ([swift-build #1868](https://github.com/swiftlang/swift-build/issues/1868), open 🟢).
- **Planning lock contention** between module drivers is fixed in [swift-driver#2220](https://github.com/swiftlang/swift-driver/pull/2220), merged 2026-10-13, so likely in 6.5 ([forum](https://forums.swift.org/t/slow-incremental-builds-because-of-planning-swift-module/84803) 🟡).
- **The first error cancels a module's remaining compile jobs** ([ericodx/swift-mutation-testing#224](https://github.com/ericodx/swift-mutation-testing/issues/224) 🟡).
- **Only one product per invocation** ([forum](https://forums.swift.org/t/swiftpm-needs-a-way-to-build-more-than-one-product-at-a-time/85830) 🟢).
- Staying on `native` is not an option: it is deprecated and the build cache requires Swift Build.

### 3.3 Build directories are bound to their path

- An APFS clone (`cp -cRp`) of a warm toy `.build` to another path re-runs the driver for all three modules. 🟢
- `manifest.pif` holds 98 references to the worktree root; reusing one scratch path for a second worktree takes 218 s against 119 s cold on Swift Build, and 138 s against 203 s on `native` ([monaco #6795](https://github.com/Munyon-Canyon/monaco/issues/6795) 🟢).
- "Cloning another worktree's `.build` was tried and dropped … a clone at a new path rebuilt everything and ran slower than a cold build" ([shepherd PR #898](https://github.com/shepherd-app/shepherd/pull/898) 🟢).
- A shared `--scratch-path` does not work: one lock per scratch directory, and the plan is cached inside it ([egoist/mygo #3519](https://github.com/egoist/mygo/issues/3519), [corveil/crow PR #1960](https://github.com/corveil/crow/pull/1960) 🟡).
- [`nap`](https://github.com/jozanek/nap) rewrites paths in a cloned `.build` but supports only the native build system. 🟡
- Conclusion: fixed-path pool slots, or a fixed-path slot that sources are synced into, are the only ways to carry incremental state between branches. 🟢

### 3.4 Build cache (SE-0547) and what 6.4.4 offers

Sources, all 🟢: [proposal](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0547-swiftpm-compilation-caching.md), [acceptance](https://forums.swift.org/t/accepted-with-modifications-se-0547-swiftpm-support-for-compilation-caching/89949), [documentation](https://docs.swift.org/main/documentation/packagemanagerdocs/buildcaching), [PR #10246](https://github.com/swiftlang/swift-package-manager/pull/10246) (merged 2026-10-02).

- `swift build|test|run --enable-build-caching [--build-cache-path <dir>] [--build-cache-size-limit 50G] [--enable-build-cache-diagnostic-remarks]`; persistent through `swift package build-cache configure`.
- Off by default, Swift Build only. Caches Swift and Clang compile results in a local LLVM CAS keyed on sources, command line and imported modules.
- Prefix mapping is on whenever caching is on. The documentation names the use case: "Building the same code across several Git worktrees, each of which starts with an empty build directory".
- Default size limit is half the free disk; default location is `~/Library/Caches/org.swift.swiftpm/build-cache`.
- Remote caching was removed from the proposal; experimental plugin options exist in [Options.swift](https://github.com/swiftlang/swift-package-manager/blob/main/Sources/CoreCommands/Options.swift), and a toolchain CAS plugin is planned ([forum](https://forums.swift.org/t/compilation-caching-integration-with-toolchain-cas-plugin/89937) 🟡).
- Upstream figures on a 12-core machine, warm cache against empty: SwiftPM 68% faster, SwiftSyntax 75%, Vapor 67%.
- Ships in Swift 6.5. `release/6.5.x` snapshots dated up to 2026-12-11 are on [swift.org/install/macos](https://www.swift.org/install/macos/). `release/6.4.4` does not contain `BuildCacheConfiguration.swift`. 🟢
- Cached compiles are replayed, not skipped: linking, planning and test discovery still run. 🔴 before the trial; section 7 has the measurement.
- Behaviour of one CAS under several simultaneous builds is not stated upstream. 🔴

Checked on the toy with 6.4.4:

| Attempt | Result |
| --- | --- |
| `COMPILATION_CACHE_ENABLE_CACHING_DEFAULT=YES`, `COMPILATION_CACHE_ENABLE_CACHING=YES` or `SWIFT_ENABLE_COMPILE_CACHE=YES` in the environment | ignored; cache directory empty |
| `-Xxcbuild COMPILATION_CACHE_ENABLE_CACHING=YES` | ignored |
| `-Xswiftc -cache-compile-job -Xswiftc -cas-path <dir>` | builds; after `rm -rf .build` at the same path, 8 of 8 compile jobs are cache hits |
| same flags from a copy at another path | 8 of 8 misses |
| same, plus `-scanner-prefix-map-paths`, `-scanner-prefix-map-sdk`, `-scanner-prefix-map-toolchain` | sources remapped, keys still differ: 8 of 8 misses, because search paths stay absolute on the driver line |

Third-party reports on 6.4 (none reproduced here):

- Another set of environment variables is reported to work with `swift build`: `EnableSwiftCachingByDefault`, `CompilationCachingCASPath`, `CompilationCachingDiskSizeLimit` ([lil.tech PR #446](https://github.com/851-labs/lil.tech/pull/446) 🟡; [forum post](https://forums.swift.org/t/compile-cache-remote-service-for-swift-build/84956) 🟡). These names were not tried on the toy.
- lil.tech, M1 Pro shared with other agents 🟡: snapshot build 213 s wall / 645 s CPU without cache, 431 s / 712 s on the cold fill, 173 s / 527 s warm (18% less CPU); debug app through xcodebuild 120 s / 341 s, 101 s / 390 s, 100 s / 262 s (23% less CPU, 76% of compiles replayed); same-worktree rebuild after clean 253 s → 73 s. Two concurrent worktree builds pass `llvm-cas --validate`.
- Prefix maps under Xcode builds: a second worktree goes from 12 of 12 misses to 12 of 12 hits ([Tuist PR #13588](https://github.com/tuist/tuist/pull/13588) 🟢); 94% hits in a fresh worktree ([stim PR #864](https://github.com/appandflow/stim/pull/864) 🟢); without prefix maps other checkouts miss ([tuist#14221](https://github.com/tuist/tuist/pull/14221) 🟡). One Xcode project reports a second worktree's first build at 352 s, 246 s with a shared CAS and 89 s with prefix mapping ([monaco #3848](https://github.com/Munyon-Canyon/monaco/issues/3848) 🟡).
- [swift-package-manager #10562](https://github.com/swiftlang/swift-package-manager/issues/10562), open since 2026-09-20: `-cache-compile-job` through `-Xswiftc` fails with "SDK stat cache missing" on Swift Build and passes on `native`. [swift-makefile PR #242](https://github.com/agoodkind/swift-makefile/pull/242) moved cached builds to `native` for that reason; [stim #2396](https://github.com/appandflow/stim/issues/2396) abandoned a benchmark over it. One report also describes a broken build from the raw flag ([STRML/muesli#33](https://github.com/STRML/muesli/pull/33) 🟡). The raw flag builds on the toy, so the bug did not reproduce there.
- Stale macro expansions surviving a deleted `.build` ([rule-codes #142](https://github.com/rule-codes/toolchain-issues/issues/142) 🟡); a frontend crash with mixed mapped and unmapped batches is fixed in 6.4 ([swiftlang/swift #90700](https://github.com/swiftlang/swift/issues/90700)).
- A caveat from another tool: with prefix mapping `#filePath` resolves to the mapped path, which breaks tests that open files next to their source ([super-build](https://github.com/MikeChongCan/super-build) 🟡). Section 7 confirms it on 6.5.

Already shared or not shareable:

- `--cache-path` (dependency clones and manifests) is shared in `~/Library/Caches/org.swift.swiftpm`. 🟢
- SwiftPM 6.4.4 exposes no setting to move `SDKExplicitPrecompiledModules` or `ModuleCache.noindex`. 🔴
- sccache has no Swift support ([feature request](https://github.com/mozilla/sccache/issues/850), [investigation](https://github.com/thebrowsercompany/swift-build/issues/330) 🟡). Tuist's module cache needs a generated project ([docs](https://tuist.dev/en/docs/guides/features/cache/module-cache) 🟢). A remote CAS for `swift build` is not available and is pointless on one machine; no open-source server for the Xcode cache protocol was found ([comparison](https://tuist.dev/compare/remote-build-cache)). 🟡

### 3.5 Incremental cascade

How it works: each compile writes a `.swiftdeps` record; across modules the downstream driver compares fingerprints inside the imported `.swiftmodule` ([DependencyAnalysis](https://github.com/swiftlang/swift/blob/main/docs/DependencyAnalysis.md), [CompilerPerformance](https://github.com/swiftlang/swift/blob/main/docs/CompilerPerformance.md) 🟡).

Toy results on 6.4.4 🟢:

| Edit in `Low` | Recompiled | Downstream |
| --- | --- | --- |
| body of an internal function | 1 file in `Low` | no planning or compile; `App` and `MidTests` relink |
| new `public` function | 1 file in `Low` | `Mid`, `App`, `MidTests` all re-plan; only the file that uses `Low` recompiles |
| changed signature of a used `public` method | 1 file in `Low` | same |
| `touch` only | that file | nothing, no relink |
| `touch` only, with `-enable-incremental-file-hashing` | no file compile; module emitted | nothing |

- A `public` change re-plans every downstream module and recompiles the files that use names from the changed module. Most files in `Web`, `Layout` and `Browser` use `DOM` and `CSS` types, which matches the project measurement of 3–6 s against 198 s of compiler CPU.
- `internal` and `private` changes stay inside the module (checked). `package` cascades like `public` in a one-package project. 🟡 `@_spi` does not stop the cascade. 🔴
- `InternalImportsByDefault` ([SE-0409](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0409-access-level-on-imports.md)) reduces transitive coupling, not what a direct importer sees. 🟡
- Library evolution adds indirection across module boundaries, which the script engine's performance goals rule out, and `@testable import` relies on the non-resilient module. 🟡
- `-enable-incremental-file-hashing`: files whose mtime changed but content did not are not recompiled (checked). Community numbers: 77 s to 6.8 s after touching every source ([dahlia#691](https://github.com/dahlia-org/dahlia/pull/691)), adopted by [rules_swift#1940](https://github.com/bazelbuild/rules_swift/pull/1940) 🟡.
- Whole-module compilation at `-Onone` uses less CPU for a cold build of a stable module and recompiles the module on any edit. Unmeasured. 🔴
- `--experimental-prepare-for-indexing` runs a normal build on the toy, so 6.4.4 has no fast type-check path through SwiftPM. 🟢
- Swift Build passes `-j12` to the driver even with `swift build -j 2`; the engine's lane width limits what runs at once (checked).
- Diagnosis: `-warn-long-function-bodies=200`, `-warn-long-expression-type-checking=200`, `-debug-time-function-bodies`, `-driver-time-compilation`, `-stats-output-dir`; `swift build --experimental-trace-events-file` and `--experimental-task-backtraces` (hidden in 6.4.4; `--trace-events-file` and `--enable-task-backtraces` in 6.5 per [Understanding Build Performance](https://docs.swift.org/main/documentation/packagemanagerdocs/understandingbuildperformance)). Each flag changes the compile command line, so it needs a dedicated slot.

### 3.6 Tests

- `--filter` narrows what runs, not what is built ([forum](https://forums.swift.org/t/can-i-test-a-package-without-building-every-single-target/57921) 🟢). The hidden `--test-product <Bundle>` narrows the build (in the 6.4.4 `--help-hidden` 🟢).
- `swift build --product ATests` builds and links only that bundle; `swift test --skip-build --test-product` runs it; `--skip-build --filter` without `--test-product` fails when another bundle is missing; repeating `--test-product` runs only the last ([cmux PR #83455](https://github.com/manaflow-ai/cmux/pull/83455) 🟢, on 6.4.2). An upstream Linux bug leaves the test runner unbuilt ([swift#95338](https://github.com/swiftlang/swift/issues/95338) 🟡).
- One test target against all: 91 s and 10 CPU-min against 163 s and 24 CPU-min cold on 16 cores ([shepherd PR #898](https://github.com/shepherd-app/shepherd/pull/898) 🟢).
- Concurrent `swift test --skip-build` processes in one checkout contend on `.build/build.db` and fail with "database is locked" past llbuild's 5 s timeout; `--disable-build-manifest-caching` removes it ([d-inference PR #2488](https://github.com/Layr-Labs/d-inference/pull/2488) 🟢, on 6.4.2 with the native backend).
- Even `swift test --skip-build` takes the `.build` lock; running the built bundle directly avoids it ([CodexBar #3331](https://github.com/steipete/CodexBar/issues/3331) 🟡). Launching `swiftpm-testing-helper` directly cut time to first test from 1.26 s to 0.20 s in one project ([SwiftMutator PR #167](https://github.com/Joseph-Cursio/SwiftMutator/pull/167) 🟡).
- A built bundle is valid only for the source tree it was built from; `#filePath` and resource lookups point into the building checkout. 🔴
- Release-mode `swift test` recompiles dependencies with testability ([SwiftPM #7904](https://github.com/swiftlang/swift-package-manager/issues/7904) 🟡), which supports the "build debug" rule.
- `-enable-testing` is on for every debug module (checked); 444 `@testable import`s depend on it. Moving tests to a second package loses that and rebuilds all product modules there. 🔴

### 3.7 No jobserver, no cross-process scheduling

- Nothing in the installed driver speaks the GNU make jobserver protocol. [swift-driver#2191](https://github.com/swiftlang/swift-driver/pull/2191), merged 2026-12-03, adds it behind `-experimental-swift-driver-use-gnu-jobserver` for the driver run as an executable only; clients that schedule jobs in their own engine, which covers Swift Build and SwiftPM, are unchanged. 🟢 for the PR, 🟡 for the scope reading. The release that carries it is unknown.
- No jobserver code turned up in swift-build or swift-llbuild; llbuild's [docs](https://github.com/apple/swift-llbuild/blob/main/docs/buildsystem.rst) carry a FIXME about sharing parallelism with the compiler. 🟡
- `-j` sets the engine's lane width per process (`schedulerLaneWidthOverride` 🟢). No memory-pressure handling was found in llbuild or Swift Build. 🔴
- One SwiftPM process per scratch directory. `--ignore-lock` downgrades the wait to a warning ([blog](https://fxwx23.hatenablog.com/entry/swiftpm6-locking-package-build-directory) 🟡) and risks a corrupt build database. One PR claims the lock file lives under `$TMPDIR` ([muesli PR #33](https://github.com/STRML/muesli/pull/33) 🟡, single source).
- The `lockf` slot pool with memory-pressure admission in `agent/build-env.sh` is therefore the right mechanism, and no upstream replacement exists.
- sourcekit-lsp background indexing (default since 6.1) runs `swift-build --experimental-prepare-for-indexing` into `.build/index-build`, outside any slot accounting ([upstream doc](https://github.com/swiftlang/sourcekit-lsp/blob/main/Documentation/Enable%20Experimental%20Background%20Indexing.md) 🟢); orphaned `swift-build` processes can survive a killed server ([plumb PR #597](https://github.com/plumbkit/plumb/pull/597) 🟡); `{"backgroundIndexing": false}` turns it off ([knapsack PR #8](https://github.com/kylehughes/knapsack/pull/8) 🟡). Whether pool slots hold `index-build` directories was not checked.

### 3.8 Linking and debug information

- Each module links to a relocatable object, then into products. A body edit in a low module relinks every product and test bundle that contains it (checked).
- `-dead_strip` is passed in debug; `--disable-dead-strip` removes that pass. `--disable-index-store` removes index work no agent uses. `-debug-info-format none` or `-Xswiftc -gline-tables-only` cuts compile time, link time and disk; test crash backtraces lose detail with `none`. All three gains are unmeasured.
- The linker is Apple's ld 1230.1; no dSYM step runs in debug (checked). Dynamic products are not recommended: no debug-only switch, and `.dynamic` products have open problems on Swift Build ([xtool PR](https://github.com/xtool-org/xtool/pull/293) 🟡).

### 3.9 Replacement drivers

| Option | Gain | Loss and effort |
| --- | --- | --- |
| Bazel with rules_swift and [rules_swift_package_manager](https://github.com/cgrindel/rules_swift_package_manager) | path-independent disk cache, persistent workers, one scheduler | first-party targets need BUILD files; `embedInCode` resources, `unsafeFlags`, Swift Testing discovery and the release pipeline need porting; weeks 🟡. `--local_resources` defaults to the whole host per server ([kaeawc/ios-build #33](https://github.com/kaeawc/ios-build/issues/33), [#34](https://github.com/kaeawc/ios-build/issues/34)); rules_swift 4.2.0 clears downstream incremental state when a dependency's module digest changes, one build 134 s → 321 s ([rules_swift #1974](https://github.com/bazelbuild/rules_swift/issues/1974)) 🟡 |
| Buck2 | similar; freezes the newest actions under memory pressure on Linux ([settings reference](https://buck2.build/docs/concepts/buck_settings_reference/), [tine PR #282](https://github.com/amutable-systems/tine/pull/282) 🟡) | open-source Swift rules: unknown |
| Tuist | binary cache of whole modules; Xcode compilation cache through a local daemon ([docs](https://tuist.dev/en/docs/guides/features/cache/xcode-cache), [announcement](https://tuist.dev/blog/2025/10/22/xcode-cache): 18 to 77%, vendor numbers 🟡) | needs a generated Xcode project |
| `xcodebuild` with a shared `-derivedDataPath` | compilation caching since Xcode 26 | same engine, slower startup, one build at a time per directory |
| Prebuilt binary targets for low modules | no rebuild of `Platform`, `DOM`, `CSS` in new slots | those modules change often; blocks `@testable` |
| Hand-written ninja or llbuild manifest calling `swiftc` | full control, jobserver in ninja | reimplements explicit modules, test discovery, resources and linking. Ladybird used CMake and Ninja for its Swift experiments ([issue #933](https://github.com/LadybirdBrowser/ladybird/issues/933)) and left Swift in February 2026 ([notes](https://simonwillison.net/tags/ladybird/) 🟡) |

None is justified while the same build system gains a cross-worktree cache in 6.5.

## 4. Prior art for many agents on one machine

Most agent-specific tools below are weeks old, have 0 to 20 stars and report their own benchmarks. They are sources of designs and measurements, not dependencies.

### 4.1 Worktree managers and build caches

| Tool | What it does about build output | Evidence | Fit here |
| --- | --- | --- | --- |
| [worktrunk](https://worktrunk.dev/step/) `wt step copy-ignored` | reflink-copies gitignored files from the primary worktree | 14 GB in about 20 s; Rust first build 68 s → 3 s. 🟢 behaviour, 🟡 numbers | does not help a path-bound `.build` |
| [Warm](https://github.com/theblixguy/warm-worktrees) | pool of build checkouts at stable paths, copy-on-write clones in and out | 63.8 to 77.9% less time, 45.4 to 50.5% less disk; [HN thread](https://news.ycombinator.com/item?id=50753293) 🟡 | same idea as the pool; how it handles SwiftPM paths and mtimes is unknown |
| [agent-build](https://github.com/xiatiandeairen/agent-build) | one warm slot per project at a fixed path; each build syncs the caller's tree in, rewriting only changed files | 178 s → 45 s on a 2,400-file app; output 646 lines → 5 🟡 | the most transferable design: sync sources into a fixed-path slot |
| [super-build](https://github.com/MikeChongCan/super-build) | per-worktree DerivedData, one shared Xcode compilation cache with prefix maps; slots at one per 8 cores and 16 GB | worktree A 21.4 s with 0 of 332 hits, worktree B 11.7 s with 332 of 332 hits 🟡 | the `#filePath` caveat applies to any prefix-map plan |
| [clove](https://github.com/enezmeric/clove) | golden image as an APFS volume in a disk image, cloned per worktree | usable checkout in 1 s against 70 s 🟡 | not applicable to concurrent agents 🔴 |
| Conductor | setup scripts only ([HN](https://news.ycombinator.com/item?id=44594584), [gist](https://gist.github.com/jcdarwin/4657eef6987d221d0aca0d4ca0bf2bd6)) 🟡 | — | nothing to take |
| [vibe-kanban fork](https://github.com/yonch/vibe-kanban) | shared Cargo build dir, artefacts deleted after seven days 🟡 | — | the seven-day GC |
| Codex cloud | caches the container after the setup script for up to 12 hours ([docs](https://developers.openai.com/codex/cloud/environments) 🟢) | — | same idea as a slot warmed from `origin/main` |
| claude-squad, Crystal, Sculptor, uzi | no build-cache mechanism documented | unknown | — |

### 4.2 Field reports

- [28 Claude Code sessions on one 96 GB, 12-core Mac](https://blakecrosley.com/blog/parallel-coding-agents-one-mac-what-stalled) 🟢: load median 276, peak 1,024; compressor 37.5 GB; the disk hit zero bytes free twice; no failure traced to memory exhaustion. The author has not adopted a machine-wide build queue.
- [anthropics/claude-code #101193](https://github.com/anthropics/claude-code/issues/101193) 🟢 for what users report: seven agents queued on one cargo lock turn a 17-minute gate into over two hours; on a 16 GB machine with 16 agents, 30 of 160 checks fail without a queue and 0 with it. Tools named there: agent-slots, chill, Robosled (admission from each command's historical memory need, prints queue position and holder), acola.
- [Get the compiler off the agent's machine](https://dev.to/agentsmesh/get-the-compiler-off-the-agents-machine-5ai9) 🟡: 94 worktrees on one machine; five or six agents per machine because each Bazel server assumes it owns all cores.

### 4.3 Priority on macOS

Medians for a 3 s single-thread probe on a 12-core Mac with 28 agent sessions ([source](https://blakecrosley.com/blog/parallel-coding-agents-one-mac-what-stalled) 🟢):

| Load at start | Default | `nice 10` | Utility clamp | `taskpolicy -b` |
| --- | ---: | ---: | ---: | ---: |
| under 150 | 3.8 s | 5.7 s | 8.7 s | 17.8 s |
| 150 to 300 | 2.7 s | 6.1 s | 6.7 s | 28.8 s |
| 300 to 500 | 3.1 s | 3.3 s | 6.5 s | 60.6 s |
| 500 and over | 3.2 s | 8.3 s | 9.8 s | 668.2 s |

- `taskpolicy -b` sets `PRIO_DARWIN_BG`, which children inherit and which throttles disk I/O ([man page](https://ss64.com/mac/taskpolicy.html)). An idle-machine [benchmark](https://labs.davlgd.com/posts/2025-12-17-taskpolicy-macos/) measures 6.4x slower for `-b` and no slowdown for the utility clamp 🟡. [breenix](https://github.com/ryanbreen/breenix/pull/4677) removed `-b` and kept `nice 15` 🟡.
- [agent-coord #26](https://github.com/theontho/agent-coord/issues/26) 🟡: Apple offers no supported aggregate CPU or memory limit for a process group; hard caps need a VM.
- The SwiftPM-levers report suggests `taskpolicy -b` for warm builds (🟡, not tested). The measurements above contradict that; this document follows the measurements.

### 4.4 Memory-aware admission

| System | Mechanism | Evidence |
| --- | --- | --- |
| [loadcap](https://github.com/zhuzihao0912-ui/loadcap) | lease for cores and RAM, granted if it fits in free RAM minus headroom (15% of RAM, clamped 1.5 to 8 GB); unflagged jobs use what earlier runs needed; on swap growth or critical pressure it SIGSTOPs the newest low-priority job | 21 of 88 jobs OOM-killed without it on a 4-core 16 GB Linux host, 0 with it 🟡 |
| [orochi PR #88](https://github.com/matthauck/orochi/pull/88) | PATH shims ask a daemon; FIFO admission while free memory minus the expected growth of running builds stays above 15%; peak memory learned per repo, tool and subcommand from the last five runs; a lone build always starts | no benchmark 🟡 |
| [kache PR #1299](https://github.com/kunobi-ninja/kache/pull/1299) | under memory pressure each compile requests the whole pool, so compiles serialize | Linux 🟡 |
| systemd scopes | `MemoryHigh` on builds, `MemoryLow` on agents: agent p95 latency −54% with no build slowdown ([measured](https://github.com/Azathothas/ToolKit/issues/47)); a 32G `MemoryMax` slice ([setup](https://github.com/nisavid/dotfiles/pull/313)) | Linux 🟡 |
| ninja | pools cap concurrent link jobs ([example](https://github.com/nisavid/lemonade/pull/173)); a pressure gate is an [open request](https://github.com/ninja-build/ninja/issues/1706) | 🟡 |
| Bazel | `--local_resources=memory=` defaults to about two thirds of host RAM per server ([CLI reference](https://bazel.build/reference/command-line-reference)) | 🟡 |

What this adds to `agent/build-env.sh`:

1. Admit on predicted peak, not on current free memory: two builds admitted seconds apart both see free memory and both grow.
2. Learn the peak per product; a single test bundle and a full `swift test` differ several-fold.
3. Watch swap growth and pause the newest build with SIGSTOP. A stopped tree keeps its memory and its SwiftPM lock. 🔴
4. Tell the waiter its queue position and the holder, and run long waits in the background so tool timeouts do not trigger a re-run.

### 4.5 Job tokens

- One FIFO of tokens can feed GNU make 4.4, ninja 1.13 ([manual](https://ninja-build.org/manual.html), [PR #2506](https://github.com/ninja-build/ninja/pull/2506)) and cargo; pipe-style auth is silently ignored by ninja ([Zephyr](https://github.com/zephyrproject-rtos/zephyr/pull/121778)) 🟡. [build-jobserver](https://github.com/MikeMarcin/build-jobserver) runs one machine-wide pool behind a `ninja` wrapper.
- Weaknesses ([pace #1728](https://github.com/LASTRADA-Software/pace/issues/1728) 🟡): a light and a 5 GB translation unit cost the same token, an explicit `-j` bypasses it, killed builds leak tokens.
- Not applicable to SwiftPM (3.7). A fixed `-j` per build times a slot count is the substitute.

### 4.6 Output for agents

- ["Token Reduction Is Not Cost Reduction"](https://arxiv.org/abs/2607.12161) 🟢: the most aggressive compression cuts tool-output tokens 38.4% and raises billed cost 6.8%; token reduction correlates weakly with cost (r = 0.15).
- No study shows that structured build output reduces re-runs.
- [xcsift](https://github.com/ldomaradzki/xcsift) turns build output into JSON or TOON; a pipe hides the exit status. RTK had a [bug](https://github.com/rtk-ai/rtk/pull/5102) where its filter reported a clean build that had warnings 🟡.
- Swift diagnostics as JSON is an [open request](https://github.com/swiftlang/swift/issues/73423); SARIF is in progress ([swift #92369](https://github.com/swiftlang/swift/pull/92369), [swift-build #2070](https://github.com/swiftlang/swift-build/pull/2070)); shipping release unknown 🟡.
- [Tuist](https://tuist.dev/blog/2025/11/27/teaching-ai-to-read-xcode-builds) proposes a queryable store of build tasks; a design sketch 🟡.
- The defensible design: keep the full log, print its path, print every located error, and make reading the log cheaper than running again. `agent/test` does this.

### 4.7 IDE bridges and offloaded builds

- Xcode's MCP bridge (`xcrun mcpbridge`, Xcode 26.3) needs one running Xcode with one open project ([InfoQ](https://infoq.com/news/2026/02/xcode-26-3-agentic-coding), [Apple docs](https://developer.apple.com/documentation/xcode/giving-agentic-coding-tools-access-to-xcode) 🟡). One [test](https://dev.to/isekai_kara_no_dev/-use-xcode-mcp-instead-of-xcodebuild-to-save-disk-space-and-time-in-agentic-iOS-development-2m4j) sees an incremental build go from 22.7 s to 300.8 s after a command-line build in the same DerivedData. Not applicable to many worktrees.
- XcodeBuildMCP keeps DerivedData per worktree path, which outlives deleted worktrees ([skarol.dev](https://skarol.dev/posts/where-did-my-disk-go/), [sergdort](https://sergdort.github.io/xcode-agent-incremental-builds/) 🟡): per-path build directories need a reaper. sweetpad ([issue #343](https://github.com/sweetpad-dev/sweetpad/issues/343)) is not applicable.
- [Stim remote Macs](https://stim.appandflow.com/docs/remote-machines) sync a tree to a paired Mac and build there; supports macOS SwiftPM debug builds; placement `auto` is local until busy. Their [issue #5529](https://github.com/appandflow/stim/issues/5529) argues the bottleneck for parallel agents has moved to test execution 🟡.
- Bazel remote execution on eight Mac minis ([write-up](https://dev.to/agentsmesh/get-the-compiler-off-the-agents-machine-5ai9) 🟡); [xcode-remote](https://edc.me/posts/introducing-xcode-remote/) builds over SSH and returns one JSON object 🟡; acola reports 0 to 6% LAN overhead 🟡.
- Self-hosted runners drift from hosted CI ([pi2 #993](https://github.com/KellamA/pi2/issues/993)) and need a login session for GUI tests ([time.md PR #62](https://github.com/CodyBontecou/time.md/pull/62)) 🟡.
- Distributed Swift compilation in the style of distcc: nothing found.

### 4.8 Build-time practice in large Swift projects

- Interface modules: protocol-only modules that features import in place of concrete ones ([SwiftRocks](https://swiftrocks.com/reducing-ios-build-times-by-using-interface-targets) 🟢); a lint rule that no interface module imports an implementation module ([write-up](https://trinhngocthuyen.com/posts/tech/a-tale-of-project-build-time/) 🟡). The cost is real for an engine where layout, style and DOM share concrete types.
- Airbnb: twelve module types with dependency rules ([post](https://medium.com/airbnb-engineering/designing-for-productivity-in-a-large-scale-ios-application-9376a430a0bf) 🟡); p90 build under one minute with over 1,000 modules and a shallow tree ([post](https://gsabran.substack.com/p/moduleswift) 🟡). Point-Free [episodes 171–172](https://www.pointfree.co/episodes/ep171-modularization-part-1) 🟡.
- Test targets split or merged: the only hard data is swift-build #1868 (3.2).
- Uber, Lyft, Cash App, swift-nio, Vapor, SwiftLint: no primary write-up found.

## 5. Techniques from other languages

Applicability: **rule** (project rule), **wrapper** (tool around SwiftPM), **driver** (replacement build driver calling `swiftc`), **n/a**. Applicability is the report authors' assessment (🔴 to 🟡) unless a source is cited. None of the Swift-side proposals in this section was tested.

### 5.1 Blood

[anomalyco/blood](https://github.com/anomalyco/blood): created 2026-12-12, about 22,300 stars, self-described early pre-alpha, written for coding agents. Its speed numbers are self-reported and unverified. An unrelated [jkindrix/blood](https://github.com/jkindrix/blood) exists and is not covered.

| Technique | What it does | Applicability |
| --- | --- | --- |
| Agent-loop metric | [AGENTS.md](https://github.com/anomalyco/blood/blob/dev/AGENTS.md): "seconds from edit to complete verdict (types, ownership, reaching tests)". README claims 0.2 s to check a one-line change in 3.6 million lines 🟢 claimed, unverified | rule: measure time from edit to a trustworthy verdict |
| Query-based, content-addressed compilation ([query.blood](https://github.com/anomalyco/blood/blob/dev/pkg/core/query.blood), [invariants](https://github.com/anomalyco/blood/blob/dev/docs/invariants.md) 🟢) | every stage reads inputs through a tracked capability; the cache key is the probe plus every read, absence included; outputs split into facets (`Signature`, `Body`, `Object`, …) so a body change does not invalidate signature readers; no `stat` data in shared keys; every output-affecting environment variable registered | n/a for the engine. rule: every flag and variable that changes output belongs in the key of any cache. wrapper 🔴: digest each low module's interface and tell the agent whether its diff is body-only |
| Machine-global cache ([workflow](https://github.com/anomalyco/blood/blob/dev/docs/compiler-workflow.md#the-cache), [v0.0.23](https://github.com/anomalyco/blood/blob/dev/releases/v0.0.23.md) 🟢) | `~/.cache/blood` outside the checkout: one store per worktree, a shared object cache, pruning to 85% once over 10 GiB, stores of deleted worktrees removed; "never share incrementally patched dev binaries" | wrapper or driver: mutable incremental state per worktree, immutable content-addressed artefacts in one store; copy the pruning |
| Test selection by reachability ([policy](https://github.com/anomalyco/blood/blob/dev/compiler/drive/test_run/policy.blood), [reach cache](https://github.com/anomalyco/blood/blob/dev/compiler/drive/test_run/reach_cache.blood), [testing guide](https://github.com/anomalyco/blood/blob/dev/docs/guide/testing.md), [SKILL.md](https://github.com/anomalyco/blood/blob/dev/skills/blood/SKILL.md) 🟢) | runs a file's sibling tests and 1-hop test callers; cached verdicts skip tests whose inputs are unchanged; a bare name selecting over 500 tests is refused ("one such run cost 6,204 tests and 545 s by accident"); no match exits 2 | wrapper at target granularity: verdict cache keyed on bundle, digest of transitive sources, toolchain, flags and environment; a `--list` mode from the target graph; a fan-out cap |
| Jobserver without a daemon ([jobserver.blood](https://github.com/anomalyco/blood/blob/dev/compiler/drive_core/jobserver.blood) 🟢) | per-slot `flock` files in an owner-verified directory; the kernel releases a slot on exit, SIGKILL or OOM kill; each invocation owns one implicit token; slot count from cores, available RAM and a GiB cost per worker tier | wrapper: the closest match to the multi-agent problem. Adds kernel-owned release, the implicit token and a cost per job class to the existing slots |
| Development backend that patches a live image ([compiler README](https://github.com/anomalyco/blood/blob/dev/compiler/README.md), [unit](https://github.com/anomalyco/blood/blob/dev/compiler/dev/unit.blood), [incremental](https://github.com/anomalyco/blood/blob/dev/compiler/dev_arm64/incremental.blood), [worker](https://github.com/anomalyco/blood/blob/dev/compiler/dev/worker.blood) 🟢 that the code exists) | function-level relinking; a supervisor that exits after 30 s idle; `blood daemon` removed in [v0.0.26](https://github.com/anomalyco/blood/blob/dev/releases/v0.0.26.md), reason unknown | n/a. Lesson: prefer on-disk state to a long-lived build server per worktree |
| Output for agents ([receipt.blood](https://github.com/anomalyco/blood/blob/dev/compiler/drive/test_run/receipt.blood) 🟢) | compact output when piped; typed verdicts; `--self-profile`; AGENTS.md capped at 8 KiB; output changes tested on agent evals | wrapper and rule: one line on success, a JSON receipt with commit, selection, inputs digest and verdict |

### 5.2 Zig

Versions ([download index](https://ziglang.org/download/index.json) 🟢): 0.16.0 on 2026-04-13, 0.17.0 on 2026-10-01, 0.17.1 on 2026-11-02. Source read on [codeberg.org/ziglang/zig](https://codeberg.org/ziglang/zig). Release-note numbers are 🟡.

| Technique | What it does | Applicability |
| --- | --- | --- |
| Content-addressed cache ([Cache.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/std/Build/Cache.zig) 🟢) | manifests list every input; contents hashed only on a miss, with stat data as the fast path; known path prefixes replaced "to eliminate absolute file paths"; a shared lock lets several processes use one cache directory; a project-local and a per-user global directory. 0.17 reworks the cache ([notes](https://ziglang.org/download/0.17.0/release-notes.html)); dependencies fetch into `zig-pkg` since 0.16 ([notes](https://ziglang.org/download/0.16.0/release-notes.html)) | wrapper or driver: confirms the two properties a shared cache needs, path-free keys and concurrent access |
| Per-step memory budgets ([Step.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/std/Build/Step.zig), [Maker.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/compiler/Maker.zig) 🟢) | a step declares `max_rss`; a ready step starts when the sum fits in `--maxrss` and is queued otherwise; measured peak RSS per step is printed in `--summary`; the budget is per `zig build` process; whether the bound is enforced on children is unknown | wrapper: declare a cost per job class, hold that many GiB of slots, record each job's real peak (`/usr/bin/time -l`) next to the bound |
| Step graph and configure/make split ([devlog 2026](https://ziglang.org/devlog/2026/), [0.12.0 notes](https://ziglang.org/download/0.12.0/release-notes.html), [0.15.1 notes](https://ziglang.org/download/0.15.1/release-notes.html)) | only reachable steps run; the configured graph is cached (`zig build -h` 150 ms → 14.3 ms); `--time-report` by phase, file and declaration | wrapper 🔴: cache the wrapper's own target-to-bundle map keyed on the manifest digest |
| Incremental compilation and in-place patching | opt-in in 0.16 and 0.17 because of known miscompilations; the supported path is x86_64 Linux; Mach-O and aarch64 are future work. 500k lines: 14 s full check, 63 ms after an edit with `-fno-emit-bin`; self-build rebuilds 228 to 288 ms 🟡 | n/a for patching. driver 🔴: a check-only loop, `swiftc -typecheck` over one module against the built modules of its dependencies |
| Self-hosted debug backends ([0.15.1 notes](https://ziglang.org/download/0.15.1/release-notes.html), [devlog 2025](https://ziglang.org/devlog/2025/)) | x86_64 backend about 5x faster than LLVM; parallel code generation raises peak memory 1.08 GB → 1.35 GB; the aarch64 backend is paused 🟡 | n/a. rule: set thread count and memory budget together; audit debug flags |
| Compiler as a server ([Client.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/std/zig/Client.zig), [Server.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/std/zig/Server.zig) 🟢) | `--listen=-` keeps the compiler alive; it reports `file_system_inputs`, the files it read | n/a for the compiler. wrapper 🔴: read `.d` and `.swiftdeps` files as the input list for a verdict cache |
| `--watch` ([0.14.0 notes](https://ziglang.org/download/0.14.0/release-notes.html)) | rebuilds on input change; macOS support since 0.15 🟡 | wrapper, low value: it builds intermediate states and holds memory while idle |
| Tests ([PerThread.zig](https://codeberg.org/ziglang/zig/src/branch/master/src/Zcu/PerThread.zig), [test_runner.zig](https://codeberg.org/ziglang/zig/src/branch/master/lib/compiler/test_runner.zig) 🟢) | the filter is applied in the compiler, so unselected tests are never analysed; one binary per compile step; a per-test timeout kills, restarts and continues | n/a for the compile-time filter. wrapper: a kill-and-continue timeout. rule 🔴: fewer link steps, after measuring |
| `--fuzz` | integrated coverage-guided fuzzing 🟡 | n/a; unbounded jobs belong in the slot pool |
| "Sub-millisecond rebuilds" ([2020 thread](https://forum.dlang.org/thread/ctelroirrkqpkrlupajp@forum.dlang.org), [2022 post](https://kristoff.it/blog/zig-self-hosted-now-what/) 🟡) | six years after the first demo the feature is opt-in and unavailable for Mach-O on aarch64 | n/a: fine-grained incremental code generation is a multi-year compiler project |

### 5.3 Odin

Source read: [odin-lang/Odin](https://github.com/odin-lang/Odin) `master`, release `dev-2026-12a`.

| Technique | What it does | Applicability |
| --- | --- | --- |
| Whole program, no incremental build ([FAQ](https://odin-lang.org/docs/faq/) 🟡, [issue #1870](https://github.com/odin-lang/Odin/issues/1870#issuecomment-1171006165) 🟢) | every build checks the whole program; only entities reachable from the entry point are checked in depth and generated ([PR #7747](https://github.com/odin-lang/Odin/pull/7747) 🟢) | n/a for the model. rule: narrow test targets that depend on few modules pay for what they reach |
| Parallel front end, `-o:none`, `-use-separate-modules`, linker choice 🟢 | separate LLVM modules are the default for unoptimised builds and cost runtime speed (0.51 ms → 0.75 ms per frame, [issue #8830](https://github.com/odin-lang/Odin/issues/8830) 🟡); a [forum](https://forum.odin-lang.org/t/odin-compilation-speed-tips/1547) sample builds in 196 ms 🟡 | rule: never let a debug or test build switch to whole-module mode. n/a for linkers: `mold` and `radlink` do not target Mach-O 🟡 |
| Test selection ([runner.odin](https://github.com/odin-lang/Odin/blob/master/core/testing/runner.odin) 🟢) | selection compiled in through `-define:ODIN_TEST_NAMES`; JSON report option | n/a for compiled-in selection |
| Timings 🟢 | `-show-timings`, `-export-timings:json` or `csv` | wrapper: append a machine-readable record per build (phase times, peak RSS, cache hits) |
| `-internal-cached` (`cached.cpp` 🟢) | whole-build result cache: MD5 of every loaded file plus argument and environment manifests; if all match, the previous output is copied back | wrapper, cheap: answers "did anything change since this exact build" in the time it takes to stat the tree |
| No package manager ([FAQ](https://odin-lang.org/docs/faq/), ["Package Managers are Evil"](https://www.gingerbill.org/article/2025/09/08/package-managers-are-evil/) 🟡) | vendoring; linking information lives in source | rule: zero external packages keeps a custom driver realistic |

### 5.4 Rust and Cargo

| Technique | What it does | Applicability |
| --- | --- | --- |
| Shared `CARGO_TARGET_DIR` | builds serialize on one lock; harnesses kill the waiting process ([blog](https://parallelcode.app/blog/cargo-build-lock-parallel-worktrees/), [agent-fleet #589](https://github.com/kirmalyshev/agent-fleet/issues/589) 🟡); one team still chose it ([mako PR #3233](https://github.com/Verbiflow/mako/pull/3233)); worktree B built without error and ran worktree A's code ([DocSpring](https://docspring.com/blog/posts/rust-git-worktrees-shared-cargo-build/), [gandr PR #1372](https://github.com/gandr-lang/gandr/pull/1372) 🟡) | n/a. SwiftPM has the same lock shape ([writemd PR #18](https://github.com/danielbilek/writemd/pull/18), [SwiftPM #8528](https://github.com/swiftlang/swift-package-manager/issues/8528) 🟡) |
| `build-dir` and `artifact-dir` split | intermediates separate from final artefacts, stable since Cargo 1.91 ([changelog](https://doc.rust-lang.org/cargo/CHANGELOG.html), [build cache](https://doc.rust-lang.org/cargo/reference/build-cache.html) 🟢); `artifact-dir` unstable ([unstable features](https://doc.rust-lang.org/cargo/reference/unstable.html) 🟢) | wrapper: copy built products to a stable place that other tools read without the lock |
| Build-dir layout v2 | one directory per build unit, named by input hash; shipped in Cargo 1.100 on 2026-11-12 ([call for testing](https://blog.rust-lang.org/2026/03/13/call-for-testing-build-dir-layout-v2), [#16807](https://github.com/rust-lang/cargo/pull/16807), [#17354](https://github.com/rust-lang/cargo/pull/17354) 🟢) | driver: design lesson |
| Fine-grained locking | a lock per build unit, nightly since 1.94 ([#16155](https://github.com/rust-lang/cargo/pull/16155), [tracking #4282](https://github.com/rust-lang/cargo/issues/4282) 🟢); open deadlock [#17508](https://github.com/rust-lang/cargo/issues/17508) 🟡; goal not renewed ([goals #401](https://github.com/rust-lang/goals/issues/401) 🟡) | negative lesson: per-unit file locks across independent schedulers are hard; a temp directory then an atomic rename into a shared store fits better |
| Cross-workspace artefact cache | accepted 2026 goal, nightly only, basic crates first ([goal](https://goals.rust-lang.org/2026/cargo-cross-workspace-cache.html) 🟢); "Cargo is not well optimized for having multiple AI agents work on a given project in parallel" ([cargo #16804](https://github.com/rust-lang/cargo/issues/16804) 🟢); `-Zshared-object-storage` reportedly merged 2026-12-07 ([third-party](https://github.com/jaoppb/cranky/issues/515) 🔴); no GC for build dirs ([devkit #1888](https://github.com/vig-os/devkit/issues/1888) 🟡) | wrapper or driver: read-concurrent store, conservative start, GC as a command |
| What agent-heavy teams do | one target dir per worktree, seeded by a copy-on-write clone of a warm one, optionally a compiler cache ([spectra #1078](https://github.com/tinkworks/spectra/issues/1078) 🟡). Clone of a 40.8 GB target in 1.17 s ([techbytes](https://techbytes.app/posts/we-built-a-bare-minimum-agent-kernel/)); clone seed 5 s + 82 s build against warm sccache at 125 s, clone time grows with file count ([pagis PR #348](https://github.com/pagis-co/pagis/pull/348)); [Ohm](https://github.com/astral-experiments/ohm) reports 2.3× and warns it "may be unsound" 🟡 | wrapper, largely in place |
| Fingerprints | freshness is mtime-based; content-based is nightly ([tracking #14136](https://github.com/rust-lang/cargo/issues/14136) 🟢); a seeded clone cost about 40 crate rebuilds under mtimes ([clash-nyanpasu PR #6265](https://github.com/libnyanpasu/clash-nyanpasu/pull/6265)); a per-worktree environment variable gave 508 requests and 0 hits ([STA64 PR #2728](https://github.com/TamsynnImogen/STA64/pull/2728), [crab PR #793](https://github.com/crabbuild/crab/pull/793)) 🟡 | rule for any wrapper: freshness by content hash; keep per-checkout values out of the environment and command line of cacheable actions, or prefix-map them |
| `CARGO_INCREMENTAL` | on for `dev`, off for `release` ([profiles](https://doc.rust-lang.org/cargo/reference/profiles.html) 🟢); a shared compile cache and incremental state compete ([matklad](https://matklad.github.io/2021/09/04/fast-rust-builds.html) 🟡) | wrapper 🔴: whether SwiftPM can mix the two per target is unknown |
| sccache and alternatives | not cached: anything that links, incremental crates ([docs](https://github.com/mozilla/sccache/blob/main/docs/Rust.md) 🟡); a hit is still copied into each target dir; [kache](https://github.com/kunobi-ninja/kache) restores by reflink and single-flights identical in-progress compiles (vendor numbers 🟡); cargo-reapi ([guide](https://tamedtornado.com/guides/rust-builds-ai-coding-agents) 🟡); jobserver interplay ([sccache PR #2978](https://github.com/mozilla/sccache/pull/2978)) | wrapper: single-flight and reflink restore. Swift counterpart is SE-0547 (3.4) |
| cargo-chef ([repo](https://github.com/LukeMathWalker/cargo-chef), [post](https://lpalmieri.com/posts/fast-rust-docker-builds/) 🟡) | a dependency-only tier that stays cached | n/a mostly; the two-tier idea |
| Copy-on-write cloning ([nisshi PR #824](https://github.com/nisshi-io/nisshi/pull/824), [pagis PR #348](https://github.com/pagis-co/pagis/pull/348) 🟡) | clone, then drop workspace members' fingerprints | wrapper, in place; prune before seeding, cap the size |
| Jobserver | a pipe or FIFO of tokens ([crate docs](https://docs.rs/jobserver/latest/jobserver/), [environment variables](https://doc.rust-lang.org/cargo/reference/environment-variables.html), [rustc chapter](https://doc.rust-lang.org/rustc/jobserver.html) 🟢; [Gentoo](https://blogs.gentoo.org/mgorny/2025/11/30/one-jobserver-to-rule-them-all/) 🟡). Separate cargo invocations share one pool through `CARGO_MAKEFLAGS` ([cargo #1744](https://github.com/rust-lang/cargo/issues/1744), [PR #16843](https://github.com/rust-lang/cargo/pull/16843), [nixos PR #8](https://github.com/nickcomua/nixos/pull/8), [orochi PR #85](https://github.com/matthauck/orochi/pull/85), [godspeed-code PR #58](https://github.com/ShriD5/godspeed-code/pull/58) 🟡); [BuildBroker](https://github.com/jmmv/buildbroker/) packages it ([post](https://jmmv.dev/2026/12/standalone-make-jobserver.html)). Killed holders leak tokens (🟢); a broker with a FIFO per command reclaims them ([aither #194](https://github.com/lexoliu/aither/issues/194)); nested cargo defeats `-j1` ([bootloader #404](https://github.com/rust-osdev/bootloader/issues/404)); tokens "do not represent actual resource usage" | driver: swift-driver has the flag (3.7). wrapper: around SwiftPM a pool can only meter whole builds, which the slots do. Plan leak recovery from the start |
| Memory-aware scheduling | Cargo has none ([cargo #9157](https://github.com/rust-lang/cargo/issues/9157), [roadmap](https://goals.rust-lang.org/2026/roadmap-fast-builds.html) 🟢; [thread](https://users.rust-lang.org/t/limiting-number-of-build-jobs-based-on-memory/127789)). Teams compute jobs from RAM: one per 4 GiB ([pnpm PR #15078](https://github.com/pnpm/pnpm/pull/15078)), per 2 GiB ([futureboard PR #133](https://github.com/futureboard/futureboard-studio/pull/133)), a fixed 4 ([graphlaw PR #28](https://github.com/seanchatmangpt/graphlaw/pull/28)) 🟡. A cold gate peaks at 6.37 GB, five warm gates together at 879 MB 🟡. Disk: `-Zembed-metadata=no` ([Inside Rust](https://blog.rust-lang.org/inside-rust/2026/08/18/reducing-target-dir-size-on-nightly/)) | wrapper: the project is ahead; add admission by recorded peak and a smaller pool for cold builds and links |
| Pipelined compilation ([Rust 1.38](https://blog.rust-lang.org/2019/09/26/Rust-1.38.0/) 🟡) | dependents start when a dependency's metadata exists | Swift counterpart is the separate emit-module job ([write-up](https://medium.com/@maxwellyuchenlong/wwdc22-110364-demystifying-the-parallelization-of-xcode-builds-d3130c0fa06f) 🟡); whether SwiftPM schedules dependents off it is unknown |
| `cargo check` ([docs](https://doc.rust-lang.org/cargo/commands/cargo-check.html), [RFC 3477](https://rust-lang.github.io/rfcs/3477-cargo-check-lang-policy.html) 🟡) | skips code generation; since 1.93 takes no artefact-dir lock 🟢 | wrapper or driver: an `agent/check <Module>` that type-checks one module against the slot's modules. Section 7 reassesses it |
| Red/green queries ([dev guide](https://rustc-dev-guide.rust-lang.org/queries/incremental-compilation.html) 🟢) | compares the hash of a re-run query's output, so an unchanged result stops the invalidation | driver principle. Swift counterpart: `swiftdeps` fingerprints ([swift-driver PR #400](https://github.com/swiftlang/swift-driver/pull/400/files), [forum](https://forums.swift.org/t/optimizing-and-debugging-incremental-build-time-in-swift-5-5/49379) 🟡) |
| Relink, don't rebuild ([goal](https://goals.rust-lang.org/2026/relink-dont-rebuild.html) 🟢) | recompile dependents only when a hash of the public API changes; estimates of 7× to 35× for API-preserving edits; not in stock nightly ([rust #156940](https://github.com/rust-lang/rust/pull/156940), [#158844](https://github.com/rust-lang/rust/issues/158844) 🟡) | rule now: keep each low module's exported surface small and stable; avoid `@inlinable`, `@frozen` and `package`-wide exposure on hot-edit code 🔴. driver later |
| Parallel front end ([MCP #1005](https://github.com/rust-lang/compiler-team/issues/1005) 🟡) | nightly; memory grows with threads | n/a |
| Cranelift ([2025H2](https://goals.rust-lang.org/2025h2/production-ready-cranelift.html), [2026](https://goals.rust-lang.org/2026/improve-cg_clif-performance.html) 🟢; [Bevy](https://bevy.org/learn/quick-start/getting-started/setup/) 🟡) | about 20% less codegen time, 5% on clean builds | n/a |
| Optimised dependencies in dev 🟢 | `opt-level` per package | modest: `unsafeFlags` per target is the only knob 🔴 |
| Debug info 🟢 | `line-tables-only`; no `dsymutil` on macOS | wrapper: `-gline-tables-only` (3.8) |
| Linkers ([roadmap](https://goals.rust-lang.org/2026/roadmap-fast-builds.html) 🟢) | mold has no macOS backend; Apple's linker is already the fast one 🟡 | n/a |
| Feature unification ([cargo-hakari](https://crates.io/crates/cargo-hakari), [RFC 3692](https://rust-lang.github.io/rfcs/3692-feature-unification.html), [task PR #243](https://github.com/FastTrackStudios/task/pull/243) 🟡) | different selections build a second artefact set | rule: every agent command must build modules with identical flags. Whether `--build-tests` changes flags for library modules is unknown |
| Graph shape ([Fast Rust Builds](https://matklad.github.io/2021/09/04/fast-rust-builds.html), [Large Rust Workspaces](https://matklad.github.io/2021/08/22/large-rust-workspaces.html) 🟡; [timings](https://doc.rust-lang.org/cargo/reference/timings.html) 🟢) | "The most important property of a crate is which crates it doesn't (transitively) depend on"; link work is binaries × libraries; Bevy builds the engine as one dynamic library in development | rule, high value: split modules that everything imports into a small declarations module and an implementation module; count final artefacts |
| cargo-nextest ([archiving](https://nexte.st/docs/ci-features/archiving/) 🟢; [changelog](https://nexte.st/changelog/), [retries](https://nexte.st/docs/features/retries/) 🟡) | archive test binaries once, run them elsewhere without Cargo; partitions; a fail-then-pass test is reported flaky | wrapper: run the built bundle from a clone outside the checkout; retries with a separate flaky verdict; one JSON line per test. Tests must not bake checkout paths in at compile time |
| One integration-test binary ([post](https://matklad.github.io/2021/02/27/delete-cargo-integration-tests.html) 🟡) | merging Cargo's own cut suite compile time about 3× and disk about 5× | rule, after measuring link time per bundle |
| Affected-package selection ([determinator](https://crates.io/crates/determinator), [cargo-rail](https://github.com/loadingalias/cargo-rail), [cargo-difftests](https://dnbln.dev/cargo-difftests/) 🟡) | changed paths to affected packages, fail-safe: an unmatched path selects everything | wrapper: `swift package describe --type json` gives the target graph |
| Machine-readable output ([external tools](https://doc.rust-lang.org/nightly/cargo/reference/external-tools.html), [timings](https://doc.rust-lang.org/cargo/reference/timings.html) 🟢) | JSON messages with a `fresh` flag; `-Zbuild-analysis` logs timings and rebuild reasons as JSONL | wrapper: one JSONL record per build with wait, wall time, peak RSS and what rebuilt |

### 5.5 Nim

| Technique | What it does | Applicability |
| --- | --- | --- |
| `nimcache` ([user guide](https://nim-lang.org/docs/nimc.html) 🟢; [PR #26704](https://github.com/nim-lang/Nim/pull/26704) 🟡) | central cache keyed by project name and mode, so two checkouts of one project share one cache 🔴 | n/a: the shared-target-dir problem again |
| Compile to C | the C compiler step skips unchanged files; mechanism not in the primary docs | driver principle: write an output only when its content changed |
| Incremental compilation and Nimony ([design.md](https://github.com/nim-lang/nimony/blob/master/doc/design.md), [Nim #26199](https://github.com/nim-lang/nim/issues/26199) 🟢; [forum](https://forum.nim-lang.org/t/14042), [Wikipedia](https://en.wikipedia.org/wiki/Nim_(programming_language)), [#26933](https://github.com/nim-lang/Nim/issues/26933), [PR #26774](https://github.com/nim-lang/Nim/pull/26774) 🟡) | `nim ic` ships with Nim 2.4.0 (2026-10-28) and is usually still slower than a full build. Every phase is a separate program over text files, scheduled by a make-like tool. Interface artefact first (2.1 s → 0.75 s estimated). Only-if-changed outputs: one whole-program file caused 128 backend reruns ([PR #2560](https://github.com/nim-lang/nimony/pull/2560)). Atomic outputs ([PR #2590](https://github.com/nim-lang/nimony/pull/2590)). Ready-queue scheduling ([PR #26289](https://github.com/nim-lang/Nim/pull/26289), [PR #3440](https://github.com/nim-lang/nimony/pull/3440)) 🟡 | driver: the cleanest blueprint. rule today: no whole-program generated file that every module depends on. Whether `swiftc` output is deterministic enough for byte comparison is unknown |
| `nim check` 🟢 | syntax and semantics only | same as `cargo check` |
| `nimsuggest` ([source](https://code.ulrich.earth/christian/Nim/src/commit/34b333b1403128b84b93b6ede6f0b1378d7e67df/nimsuggest/nimsuggest.nim), [langserver](https://github.com/nim-lang/langserver) 🟡) | persistent query server | wrapper, low priority: SourceKit-LSP indexing adds unmetered load 🔴 |
| Hot code reloading ([docs](https://nim-lang.org/docs/hcr.html) 🟢) | one dynamic library per module | n/a |
| Testament megatest ([source](https://github.com/nim-lang/Nim/blob/devel/testament/testament.nim), [guide](https://nim-lang.org/docs/contributing.html) 🟡) | joins all joinable tests into one program | rule: same conclusion as the one-test-binary advice |
| Nimble ([README](https://github.com/helmenxhaquve/nimble), [options.nim](https://github.com/nim-lang/nimble/blob/master/src/nimblepkg/options.nim) 🟡) | no build-artefact cache | n/a |

### 5.6 What the five languages agree on

1. Nobody has safe concurrent builds in one build directory. Every working agent setup isolates build directories and shares through a content-addressed store or clone seeding.
2. A shared store needs keys free of absolute paths, freshness by content, and concurrent access.
3. Tokens limit CPU; memory needs a declared or learned cost per job class and a measured peak.
4. The large multipliers come from stopping at an unchanged interface. Without a driver that does it, only graph shape gives the effect.
5. Link count is a design choice: both Rust and Nim arrive at fewer test binaries.
6. A build daemon per checkout is state the agents must manage; Blood removed its own.

## 6. Ranked recommendations and what was ruled out

Ranking before the outcome in section 7. Gains are predictions (🟡 or 🔴) unless a row says measured.

| # | Recommendation | Basis | Kind | Status after 12-29 |
| --- | --- | --- | --- | --- |
| 1 | Route every build through the slots, `agent/worktree warm` included | 2.13 item 4; warm builds ran at `-j 12` outside the memory guard | wrapper | done, PR #2681 |
| 2 | Record wait, run time and peak memory for every build and test | 2.13 item 6; Odin timings, Zig `--summary`, Cargo build analysis; needed to calibrate rows 4 and 5 | wrapper | done, PR #2684 |
| 3 | One build cache shared by all worktrees (SE-0547 on 6.5) | upstream 67–75% faster clean builds; 24.6 h of cold first builds in Codex alone | toolchain | done, PR #2690; measured in 7.2 |
| 4 | Admission on recorded peak memory per product; tell the waiter the holder | orochi, loadcap, Robosled, Zig `max_rss`, Blood job tiers | wrapper | holders named (PR #2681); admission on peaks open |
| 5 | Split `Web` and `WebTests`; keep volatile API out of `DOM`, `CSS`, `Platform` | median 137 s against 9 s; 198 s against 3–6 s of CPU; #2538 | structure | open, issue #2688 in Backlog |
| 6 | Cheaper debug flags in one change: `--disable-index-store`, `--disable-dead-strip`, less debug info, `-enable-incremental-file-hashing` | 3.5, 3.8; every flag change rebuilds each slot once | wrapper | open, unmeasured |
| 7 | Run built test bundles without `swift test` planning; fewer `swift` invocations per check | nextest archives; re-plan cost; 6.5 h of "neither" in Codex | wrapper | open; first records in 7.5 |
| 8 | `nice` 5 to 10 for builds; never `taskpolicy -b` | 4.3: 668 s against 3 s | wrapper | open |
| 9 | Turn off sourcekit-lsp background indexing in pool worktrees if `index-build` directories exist | 3.7 | rule | open, unchecked |
| 10 | Verdict cache and affected-bundle selection at target granularity | Blood, Odin, determinator | wrapper | open |
| 11 | Typecheck-only command | `cargo check`, Zig check-only loop; agy: 15.7 h in commands that end in a compile error | driver | dropped for now (7.6) |
| 12 | Build slots decoupled from worktrees: sync the agent's tree into a fixed-path warm slot | agent-build, Warm | wrapper | open; less urgent with a shared cache |
| 13 | Interface modules at the worst fan-out points | SwiftRocks, relink-don't-rebuild, Nim | structure | part of row 5 |
| 14 | Overflow to a second machine, local first | Stim `auto` placement | wrapper | open, after rows 4 and 12 |

Ruled out:

- **SwiftPM plugins**: they cannot change how targets compile, share artefacts or schedule builds (3.1).
- **Cloning or sharing `.build`**: disproven on the toy and by three projects (3.3).
- **GNU jobserver for SwiftPM builds**: SwiftPM, llbuild and Swift Build do not speak the protocol (3.7).
- **A persistent compiler or build server**: SwiftPM closes its service per command; a server per worktree adds idle memory.
- **Bazel, Buck2, Tuist or a hand-written ninja driver**: a second build definition for a gain the 6.5 cache gives directly (3.9).
- **sccache, a remote cache, Tuist's module cache**: no Swift support, pointless on one machine, or needs a generated project.
- **Compiled-in test filters, a second code generator, in-place patching**: `swiftc` offers no hook.
- **Watch mode per worktree**: the warm state is already on disk; a watcher spends CPU and memory on intermediate edits.
- **Library evolution, a separate test package, dynamic products in debug**: each conflicts with `@testable import`, performance goals or the shipping layout.
- **The raw `-cache-compile-job` flag and the backport of SE-0547 to 6.4.4**: per-path hits only, and a forked SwiftPM to own.
- **Lossy output compressors**: no cost benefit shown, one known false "clean build".
- **Xcode's MCP bridge**: one build state per machine.

## 7. Outcome so far

These facts come from the work merged on 2026-12-29, not from the seven reports. Umbrella issue: #2677.

### 7.1 Merged

| PR | Issue | Change |
| --- | --- | --- |
| #2681 | #2678 | `agent/build` routes `swift build` through the memory-aware slots; `agent/worktree warm` no longer builds at `-j 12` outside them; a waiting command names each holder |
| #2684 | #2683 | one JSON record per command under a slot in `.worktrees/build-records/<date>.jsonl` (seconds waited, seconds run, peak memory across child processes, exit status); `agent/build-records` summarizes |
| #2690 | #2689 | local builds use the Swift 6.5.x snapshot of 2026-12-11 named in `agent/toolchain`, with one shared build cache in `.worktrees/build-cache` capped at 10 GB; releases and CI stay on the stable compiler in `.swift-version` |

### 7.2 Trial of the shared cache

Snapshot toolchain, `-j 4`, cold debug build of `Browser`, load average about 10. One run each.

| Cache | Wall time | Peak memory | Cache result |
| --- | ---: | ---: | --- |
| on, empty | 180 s | 3.0 GB | 32 misses |
| on, filled by a different slot at a different path | 22 s | 1.5 GB | 11 hits, 0 misses |
| off | 169 s | 2.6 GB | — |

- The cold fill costs 11 s (6.5%) over no cache in this run; the warm build is 7.7 times faster than no cache.
- The cache hits across paths, which no route on 6.4.4 achieved (3.4).

### 7.3 What 6.5 broke

| Symptom | Cause | Fix |
| --- | --- | --- |
| compiler assertion (debug-type round trip) in `Sources/Graphics/DisplayList.swift` | a function-local struct | struct moved to file scope |
| 64 failing tests: 11 repository-root lookups in 7 test bundles | prefix mapping compiles `#filePath` as `/^src/…` | a `sourceFileURL()` helper per bundle resolves the placeholder against the current directory |
| `LocalDirectoryWatcher` traps | its dispatch handlers inherit the main actor and run on a background queue, which 6.5's runtime isolation check rejects | `@Sendable` handlers |

### 7.4 Whole suite and stability

- Whole suite on 6.5 with the cache on, at the merged commit: `swift test --skip-build` exits 0, 4,951 Swift Testing tests in 29 runs, 420 s.
- Two of four full builds on the snapshot aborted for reasons outside the project's code: a code-signing internal error while the disk was nearly full, and the assertion `Wrote the same PCM with different contents` in the compiler's module cache. Both passed on retry.

### 7.5 First records after rollout

- A release build of the `Benchmarks` product peaks at 7.1 GB.
- A no-op `agent/test SourceIndependenceTests` costs 4 s in the build phase and 2 s in the test phase for 0.5 s of tests.

### 7.6 Reassessed and open

- **Dropped:** a typecheck-only command, unless records show compile errors arriving after long waits. Codex reaches a compile error in a median of 7 s.
- **Open:** admission on recorded peak memory per product (needs records); cheaper debug flags; running built test bundles without `swift test` planning; splitting `Web` and `WebTests` (issue #2688, Backlog).

### 7.7 Gaps checked after rollout

Run on 2026-12-29 at f276a6a4c in two pool slots with a fresh, empty cache, `-j 4` per build. One run each.

| Check | Result |
| --- | --- |
| Two cold debug builds of `Browser` writing one empty cache at the same time | both exit 0; 388 s and 390 s (180 s for one such build alone); 24 and 28 misses, 2 and 1 hits |
| A third cold build reading what both wrote, at another path | exit 0 in 40 s; 9 hits, 3 misses |
| Tests on that output (`CSSTests`) | 316 tests pass |
| Release build of `js`, cache empty | 209 s, 4.4 GB peak |
| The same release build in the second slot | 6 s, 0.9 GB peak; the binary evaluates `6 * 7` to 42 |
| Every product and test bundle on 6.4.4 (`.swift-version` line), no cache | exit 0 in 338 s, 4.3 GB peak |

- Concurrent writers do not corrupt the cache in this run. The 3 misses of the third build are unexplained.
- The two concurrent builds each took about twice as long as one alone, so the cache does not remove contention while it is being filled.
- The cache held 932 MB after these builds.
- Not checked: a slot on a different commit, and more than two writers.

## 8. Disagreements between sources and unknowns

### 8.1 Where the reports disagree

| Topic | Values and where each comes from |
| --- | --- |
| Target counts | `Package.swift` read on 12-29 (agy and tooling report): 63 targets, 28 library, 8 executables, 27 test bundles. SwiftPM-levers and prior-art reports: "33 source modules, 29 test bundles, 7 executables"; the levers report also writes "about 70 targets" and "60 modules". Issue #1506 on 12-22: 25 bundles and 8 executables. Section 7.4 shows 29 test runs. The rust/nim and Blood reports reuse 33 and 29. |
| Toolchain | installed 6.4.4; `.swift-version` pins 6.4.3 |
| Build slot count | 3 by the formula in `agent/build-env.sh` and in Codex output ("1/3 slots eligible"); a Claude transcript shows "2/2 busy"; the prior-art report calls the cap "1 to 2" |
| `taskpolicy -b` | suggested for warm builds in the SwiftPM-levers report (🟡, untested); measured harmful in the prior-art report (4.3) |
| Caching through environment variables on 6.4 | `COMPILATION_CACHE_*` and `SWIFT_ENABLE_COMPILE_CACHE` are ignored on the toy (levers report); `EnableSwiftCachingByDefault` and `CompilationCachingCASPath` are reported to work by a third party (prior-art report) and were not tried on the toy |
| SwiftPM #10562 | levers report: second-hand, 🔴; prior-art report: 🟢, open, reproduced on Xcode 27.0. The raw flag builds on the toy under Swift Build on 6.4.4 |
| Which toolchain carries SE-0547 | levers report: 6.5, 🟢; rust/nim report: unknown. Section 7 uses it on a 6.5.x snapshot |
| Does a body-only edit recompile dependents | listed as unknown in the rust/nim report; the toy in the levers report shows no downstream compile, only a relink |
| Expected gain from a shared cache | upstream 67–75% faster clean builds; lil.tech 18–23% less CPU and a cold fill twice as slow in wall time; levers report "well under a minute, not seconds" (🔴); trial: 169 s → 22 s, cold fill 180 s |
| Time to a compile error | Codex: median 7 s, 4.8 h in 590 commands. agy: 15.7 h in 501 commands, listed as a structural bottleneck ("found late"). Claude: 1.0 h in 106 commands |
| SwiftPM overhead of a no-op | toy 0.5 s; on-disk no-op build logs median 0.5 s; Codex 1.6 s of 3.9 s; #1764 "about 7 s"; first records 4 s + 2 s for `agent/test` |
| Cold debug build | 213 s (PR #1507, first `WebTests` suite); 150 / 271 / 531 s (an agent on 12-22); 169 s for `Browser` at `-j 4` (trial) |
| `.build` size per slot | "~2.4 GB" in the rust/nim report; 0.02 to 4.0 GB per slot and 24.6 GB over 11 slots in the tooling report |
| Share of agent time on builds and tests | #1506: about 28%; Codex 20–25% of turn time; agy 33% of active time; Claude 46% of shell time, 69% with polling |
| Forum thread on a remote cache for `swift build` | same topic number 84956 under two slugs: `compile-cache-…` (prior-art report) and `compilation-cache-…` (Blood report) |

### 8.2 Numbers that do not reconcile inside one report

| Report | Mismatch |
| --- | --- |
| Claude Code | piped output: "1,228 of 2,325" in total, but 833 of 921 in week 1 plus 405 of 1,777 in week 2 gives 1,238 of 2,698. The week 2 denominator is 1,777 there and 1,747 in the trend table |
| Claude Code | release builds: 248 commands, 12.3 h in one table; 8 + 247 = 255 commands, 12.7 h in another |
| Claude Code | `swift build --build-tests`: 427 commands, 10.4 h in the text; 266 + 177 + 1 = 444 commands, 10.9 h in the weekly table |
| Claude Code | sleep loops for a build: 41.9 h in 913 commands in the headline; the two matching rows of the polling table sum to 42.4 h in 918 calls |
| Claude Code | build and test commands: 2,677 in the distribution table, 2,698 in the trend table |
| Claude Code | `agent/test`: 21.4 h in the class table; 20.9 + 0.4 = 21.3 h in the weekly scope table |
| Codex | `agent/test`: 485 calls, 22.5 h in the class table; 506 calls, 23.1 h in the scope table (different classification priority) |
| Codex | compile errors: 590 commands show one (4.8 h); 468 have it as the first cause (4.0 h) |
| Codex | `timeout` exit 124: 1 command in the count column, "2 ended by it" in the note |
| agy | disk full: first cause of 2 commands, 3 commands in all |

The cost tables in section 2 use the figure from the table that defines the measure and name the other here.

### 8.3 Unknowns

- No-op re-plan cost and test-target serialization (swift-build #1111, #1868) on this package.
- Behaviour of one CAS under several simultaneous builds from different slots; cache hit rate under real agent traffic. The trial is one run each.
- Per-module compile time, per-bundle link time and peak memory per product. The records of PR #2684 are the source once they accumulate.
- Whether `swift build --product`, `--build-tests` and `swift run` produce identical per-module command lines, or two artefact sets in one `.build`.
- Whether SwiftPM starts dependents after the upstream emit-module job or after the whole target.
- Whether pool slots contain `index-build` directories from sourcekit-lsp.
- Whether the SwiftPM lock file lives under `$TMPDIR`.
- Which release ships `-experimental-swift-driver-use-gnu-jobserver` and SARIF diagnostics.
- Gains from `--disable-index-store`, `--disable-dead-strip`, less debug info and whole-module debug builds of stable modules.
- Whether SwiftPM #10562 affects the 6.5 snapshot path with `--enable-build-caching`; the trial did not hit it.
- How Warm handles SwiftPM's absolute paths and mtimes.
- Blood: whether the query store is shared across worktrees, why the daemon was removed, any independent benchmark. Zig: whether `max_rss` is enforced. Odin: whether `-internal-cached` reuses per-module objects.
- Controlled evidence that structured build output reduces agent re-runs: none found.
- How much of the week 2 slowdown comes from code growth, from concurrency and from release builds.
